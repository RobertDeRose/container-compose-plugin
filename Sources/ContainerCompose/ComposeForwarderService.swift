// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

import ContainerizationError
import Darwin
import Foundation
import Logging

/// Runs the Docker socket and published port forwarders.
///
/// Both share a machine session and drain their connections together.
enum ComposeForwarderService {
    /// Runs until interrupted or until another forwarder owns the endpoint.
    ///
    /// The first SIGTERM, SIGINT or SIGHUP releases the endpoint and drains open
    /// connections. A second signal forces immediate exit.
    static func serve(endpoint: ComposeSocketEndpoint = ComposeSocketEndpoint()) async throws {
        LoggingSystem.bootstrap { label in StreamLogHandler.standardError(label: label) }
        let log = Logger(label: "container.compose.socket")
        // The daemon inherits the directory of the Compose invocation that
        // spawned it. Nothing here uses a relative path, so release it rather
        // than hold it open for the daemon's lifetime.
        guard FileManager.default.changeCurrentDirectoryPath("/") else {
            throw ContainerizationError(.invalidState, message: "cannot change to the root directory")
        }
        umask(0o077)
        signal(SIGPIPE, SIG_IGN)

        let runDirectory = endpoint.path.removingLastComponent()
        try FileManager.default.createDirectory(
            atPath: runDirectory.string,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // A forwarder being replaced releases the lock just after its socket.
        guard
            let lock = try await ComposeSocketLock.acquire(
                path: endpoint.lockPath,
                identity: ComposeSocketIdentity.current(),
                waitingUpTo: .seconds(2)
            )
        else {
            log.info("Docker socket forwarder is already running", metadata: ["socket": "\(endpoint.path)"])
            return
        }
        let listener = try ComposeSocketListener.bind(path: endpoint.path)
        log.info("Docker socket forwarder started", metadata: ["socket": "\(endpoint.path)", "pid": "\(getpid())"])

        // An XPC connection does not survive an API server restart, so each
        // preparation uses a new process runner, as each port check does.
        let session = ComposeMachineSession {
            let snapshot = try await ComposeMachineManager().ensureReady(log: log)
            return try snapshot.requiredContainerID
        }
        let connections = ComposeConnectionTracker(log: log) {
            log.info("Docker socket forwarder stopped")
            exit(0)
        }
        let ports = ComposePortForwarder(
            source: ComposeGuestPortSource(log: log),
            connections: connections,
            log: log
        )
        let sockets = ComposeSocketForwarder(session: session, connections: connections, log: log) {
            ports.nudge()
        }
        connections.whenDraining { ports.stop() }
        Task { await ports.run() }

        // The listener is closed by the accept source's cancel handler, as
        // dispatch requires, on a queue the signal handler can wait on.
        let acceptSource = DispatchSource.makeReadSource(
            fileDescriptor: listener.descriptor,
            queue: DispatchQueue(label: "container.compose.socket.accept")
        )
        let acceptClosed = DispatchGroup()
        acceptSource.setEventHandler {
            while let connection = listener.accept() {
                sockets.accepted(connection)
            }
        }
        acceptClosed.enter()
        acceptSource.setCancelHandler {
            listener.close()
            acceptClosed.leave()
        }
        acceptSource.resume()

        let queue = DispatchQueue(label: "container.compose.socket")
        var sources: [DispatchSourceProtocol] = [acceptSource]
        for signalNumber in [SIGTERM, SIGINT, SIGHUP] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: queue)
            source.setEventHandler {
                acceptSource.cancel()
                acceptClosed.wait()
                log.info("Docker socket forwarder stopping", metadata: ["signal": "\(signalNumber)"])
                // Draining closes the port listeners before the lock is
                // released, so a replacement can bind every endpoint at once.
                connections.drain()
                lock.release()
            }
            source.resume()
            sources.append(source)
        }

        defer { withExtendedLifetime(sources) {} }
        while true {
            try await Task.sleep(for: .seconds(3600))
        }
    }
}

/// Accepts one pending connection on a non-blocking listening socket as
/// a blocking, close-on-exec descriptor without SIGPIPE, or returns nil
/// when none is pending.
func acceptConnection(on descriptor: Int32) -> Int32? {
    while true {
        let connection = Darwin.accept(descriptor, nil, nil)
        if connection < 0 {
            if errno == EINTR || errno == ECONNABORTED {
                continue
            }
            return nil
        }
        // Darwin inherits O_NONBLOCK. The first-byte probe needs a blocking
        // socket until the relay takes over and polls both directions.
        _ = fcntl(connection, F_SETFL, fcntl(connection, F_GETFL) & ~O_NONBLOCK)
        _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
        var enabled: Int32 = 1
        _ = setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        return connection
    }
}

/// Tracks connections across both forwarders.
///
/// The first drain stops both accept queues before checking the count. A second
/// drain forces immediate exit.
final class ComposeConnectionTracker: @unchecked Sendable {
    private let log: Logger
    private let finish: @Sendable () -> Void
    private let lock = NSLock()
    private var activeConnections = 0
    private enum Phase {
        case accepting
        case stopping
        case draining
        case finished
    }
    private var phase = Phase.accepting
    private var onDrain: [@Sendable () -> Void] = []

    /// `finish` runs once, when the drain has nothing left to wait for.
    init(log: Logger, finish: @escaping @Sendable () -> Void) {
        self.log = log
        self.finish = finish
    }

    /// Registers a connection synchronously before its accept callback returns.
    func track(_ connection: Int32, forward: @escaping @Sendable (Int32) async -> Void) {
        guard opened() else {
            _ = close(connection)
            return
        }
        Task {
            defer { closed() }
            await forward(connection)
        }
    }

    @discardableResult
    func opened() -> Bool {
        lock.withLock {
            guard phase == .accepting || phase == .stopping else { return false }
            activeConnections += 1
            return true
        }
    }

    func closed() {
        let last = lock.withLock {
            activeConnections -= 1
            guard phase == .draining, activeConnections == 0 else { return false }
            phase = .finished
            return true
        }
        if last { finish() }
    }

    /// Registers work to stop accepting connections when draining begins.
    func whenDraining(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { onDrain.append(action) }
    }

    func drain() {
        let (previous, actions) = lock.withLock {
            let previous = phase
            phase = previous == .accepting ? .stopping : .finished
            defer { onDrain.removeAll() }
            return (previous, onDrain)
        }
        switch previous {
        case .finished:
            return
        case .stopping, .draining:
            finish()
            return
        case .accepting:
            break
        }
        // A callback can finish a connection and then admit another. Only
        // after the accept queues stop is a zero count final.
        for action in actions { action() }
        let pending = lock.withLock { () -> Int? in
            guard phase == .stopping else { return nil }
            phase = activeConnections == 0 ? .finished : .draining
            return activeConnections
        }
        guard let pending else { return }
        if pending == 0 {
            finish()
        } else {
            log.info("Waiting for open connections", metadata: ["connections": "\(pending)"])
        }
    }
}

/// Caches the Compose machine's backing container and serializes preparation
/// so concurrent first connections boot the machine once.
actor ComposeMachineSession {
    private let prepare: @Sendable () async throws -> String
    private var containerID: String?
    private var preparation: Task<String, Error>?

    init(prepare: @escaping @Sendable () async throws -> String) {
        self.prepare = prepare
    }

    func containerID(replacing stale: String?) async throws -> String {
        if let stale, containerID == stale {
            containerID = nil
        }
        if let containerID {
            return containerID
        }
        if let preparation {
            return try await preparation.value
        }
        let task = Task { try await prepare() }
        preparation = task
        defer { preparation = nil }
        let prepared = try await task.value
        containerID = prepared
        return prepared
    }
}
