// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

import ComposeSupport
import ContainerAPIClient
import ContainerResource
import Darwin
import Foundation
import Logging

/// Relays a Docker socket or published port connection through guest stdio.
///
/// The guest process's stdin and stdout are pipes that this process copies
/// to and from the connection. The runtime turns a closed stdin pipe into
/// EOF in the guest, but not a half-closed socket, and Docker clients
/// half-close hijacked streams (`exec` without `-i` does so immediately).
enum ComposeGuestBridge {
    static let outputDrainTimeout: Duration = .seconds(3)
    static let disconnectPollInterval: Duration = .seconds(1)

    private static let activation = "GO"
    static let activationLine = Data("\(activation)\n".utf8)

    /// Lets the relay dial only after the host has received the startup reply.
    ///
    /// A queued start can outlive both termination requests. In that case
    /// stdin is already closed, so the script exits without connecting.
    static func configuration(script: String, arguments: [String]) -> ProcessConfiguration {
        let guarded = """
            IFS= read -r activation && [[ "$activation" == "\(activation)" ]] || exit 1
            \(script)
            """
        return ComposeEnvironment.daemonProcess(executable: "/bin/bash", arguments: ["-c", guarded, "relay"] + arguments)
    }

    /// Starts a guest relay and takes ownership of the connection on success.
    ///
    /// - Throws: A startup error, leaving the connection open for a retry.
    static func bridge(_ connection: Int32, containerID: String, configuration: ProcessConfiguration, log: Logger) async throws {
        let guest = try await ComposePipedProcess.start(containerID: containerID, configuration: configuration, initialInput: activationLine, log: log)
        await relay(connection, process: guest.process, input: guest.input, output: guest.output, log: log)
    }

    /// Relays guest stdio until exit, disconnect or a failed wait.
    ///
    /// The relay owns all three descriptors. Client EOF closes only guest
    /// stdin. A guest that stops reading can still send a response. After
    /// guest output EOF, allow one grace period for the exit reply before
    /// requesting termination.
    static func relay(
        _ connection: Int32,
        process: any ClientProcess,
        input: Int32,
        output: Int32,
        disconnectPollInterval: Duration = Self.disconnectPollInterval,
        gracePeriod: Duration = ProcessCancellationController.defaultGracePeriod,
        outputDrainTimeout: Duration = Self.outputDrainTimeout,
        log: Logger
    ) async {
        defer {
            _ = close(output)
            _ = close(connection)
        }
        let termination = ProcessCancellationController(process: process, gracePeriod: gracePeriod, log: log)
        let wake: ComposeRelayPipe
        do {
            wake = try ComposeRelayPipe()
            // A readiness check alone cannot prevent a large write blocking.
            for fd in [connection, input, output] {
                _ = try ComposeOSFile(fd: fd).makeNonBlocking()
            }
        } catch {
            _ = close(input)
            log.warning("Cannot set up relay I/O", metadata: ["error": "\(error)"])
            termination.cancel()
            await termination.waitForCompletion()
            return
        }
        let wakeWriter = wake.takeWriteEnd()
        let wakeReader = wake.takeOwnedEnd()
        defer { _ = close(wakeReader) }

        enum Event {
            case exited
            case waitFailed(any Error)
            case disconnected
            case outputEnded
            case exitDeadline
        }
        let (events, end) = AsyncStream.makeStream(of: Event.self)
        let waiter = Task {
            do {
                _ = try await process.wait()
                termination.processExited()
                end.yield(.exited)
            } catch {
                end.yield(.waitFailed(error))
            }
        }
        let clientToGuest = Task {
            let result = await onThread { pump(from: connection, to: input, wake: wakeReader) }
            _ = close(input)
            if result == .readFailed { end.yield(.disconnected) }
        }
        let guestToClient = Task {
            let result = await onThread { pump(from: output, to: connection, wake: wakeReader) }
            end.yield(result == .endOfInput ? .outputEnded : .disconnected)
        }
        // A quiet Docker event stream may never write to a disconnected client.
        let monitor = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: disconnectPollInterval) } catch { return }
                if peerClosed(connection) {
                    end.yield(.disconnected)
                    return
                }
            }
        }
        var iterator = events.makeAsyncIterator()
        var event = await iterator.next()
        monitor.cancel()
        await monitor.value
        if case .outputEnded = event {
            // Our own SHUT_WR also makes a zero-length send report EPIPE.
            // Stop probing first, then give the exit reply time to arrive.
            _ = shutdown(connection, SHUT_WR)
            let deadline = Task {
                do { try await Task.sleep(for: gracePeriod) } catch { return }
                end.yield(.exitDeadline)
            }
            event = await iterator.next()
            deadline.cancel()
        }
        end.finish()

        if case .waitFailed(let error) = event {
            log.warning("Waiting for the guest relay failed", metadata: ["error": "\(error)"])
        }
        if !termination.exitConfirmed {
            termination.cancel()
            await termination.waitForCompletion()
            if !termination.exitConfirmed {
                log.warning("Guest relay exit unconfirmed after termination", metadata: ["id": "\(process.id)"])
            }
        }
        // An unconfirmed wait can ignore cancellation. Neither copy task
        // depends on that reply, and both must finish before descriptors close.
        waiter.cancel()
        _ = await completes(guestToClient, within: outputDrainTimeout)
        try? wakeWriter.close()
        _ = shutdown(connection, SHUT_RDWR)
        await clientToGuest.value
        await guestToClient.value
    }

    enum PumpEnd: Equatable {
        case endOfInput
        case readFailed
        case writeFailed
        case cancelled
    }

    /// Copies bytes until EOF, an I/O error or closure of the wake pipe.
    ///
    /// Interruptible copies require nonblocking descriptors. Omit the wake
    /// pipe only for blocking copies.
    static func pump(from source: Int32, to destination: Int32, wake: Int32 = -1) -> PumpEnd {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            guard ready(source, for: POLLIN, wake: wake) else { return .cancelled }
            let count = buffer.withUnsafeMutableBytes { read(source, $0.baseAddress, $0.count) }
            if count == 0 { return .endOfInput }
            if count < 0 {
                if errno == EINTR || (wake >= 0 && errno == EAGAIN) { continue }
                return .readFailed
            }
            var offset = 0
            while offset < count {
                guard ready(destination, for: POLLOUT, wake: wake) else { return .cancelled }
                let written = buffer.withUnsafeBytes { bytes -> Int in
                    guard let base = bytes.baseAddress else { return -1 }
                    return write(destination, base + offset, count - offset)
                }
                if written < 0, errno == EINTR || (wake >= 0 && errno == EAGAIN) { continue }
                guard written > 0 else { return .writeFailed }
                offset += written
            }
        }
    }

    private static func ready(_ fd: Int32, for event: Int32, wake: Int32) -> Bool {
        guard wake >= 0 else { return true }
        var descriptors = [
            pollfd(fd: fd, events: Int16(event), revents: 0),
            pollfd(fd: wake, events: Int16(POLLIN), revents: 0),
        ]
        while true {
            let count = poll(&descriptors, 2, -1)
            if count < 0, errno == EINTR { continue }
            return count > 0 && descriptors[1].revents == 0
        }
    }

    /// Waits for `task` for at most `timeout`, and returns whether it finished.
    ///
    /// The caller can wake a blocked copy when the deadline expires, then join it.
    static func completes(_ task: Task<Void, Never>, within timeout: Duration) async -> Bool {
        do {
            try await AsyncReply.wait(timeout: timeout) { reply in
                Task {
                    await task.value
                    reply(.success(()))
                }
            }
            return true
        } catch {
            return false
        }
    }

    /// Runs blocking I/O on its own thread instead of the cooperative pool.
    static func onThread<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(returning: body())
            }
        }
    }

    /// Returns whether the client has closed both directions.
    ///
    /// A client that only shut down writing (hijacked attach after stdin EOF) still
    /// reads. A Unix socket reports a full close at once; a TCP connection only
    /// after keepalive finds the peer gone (see `ComposePortListener`).
    static func peerClosed(_ connection: Int32) -> Bool {
        send(connection, "", 0, 0) < 0 && errno == EPIPE
    }
}

/// A running guest process with two descriptors owned by its caller.
struct ComposePipedProcess {
    let process: any ClientProcess
    let input: Int32
    let output: Int32

    /// Starts one guest process on a fresh connection to survive API server restarts.
    ///
    /// - Parameters:
    ///   - containerID: Running container that hosts the guest process.
    ///   - configuration: Command and environment for the relay or watcher.
    ///   - initialInput: A short control message to write only after startup succeeds.
    ///   - log: Destination for termination diagnostics if startup fails.
    /// - Returns: The started process and the local ends of its stdin and stdout pipes.
    /// - Throws: An allocation, transfer, startup or write error after cleaning up local resources.
    static func start(containerID: String, configuration: ProcessConfiguration, initialInput: Data? = nil, log: Logger) async throws -> Self {
        let input = try ComposeRelayPipe()
        let output = try ComposeRelayPipe()
        let process = try await ComposeProcessClient().createProcess(
            containerId: containerID,
            processId: UUID().uuidString.lowercased(),
            configuration: configuration,
            stdio: [input.takeReadEnd(), output.takeWriteEnd(), nil]
        )
        return try await start(process, input: input.takeOwnedEnd(), output: output.takeOwnedEnd(), initialInput: initialInput, log: log)
    }

    /// Takes ownership of both local pipe ends and hands them to the caller on success.
    static func start(_ process: any ClientProcess, input: Int32, output: Int32, initialInput: Data? = nil, log: Logger) async throws -> Self {
        do {
            try await process.start()
            if let initialInput {
                try Task.checkCancellation()
                try FileHandle(fileDescriptor: input, closeOnDealloc: false).write(contentsOf: initialInput)
            }
            return Self(process: process, input: input, output: output)
        } catch {
            // EOF stops a watcher or an unconfirmed relay even if neither
            // signal request reaches the runtime.
            _ = close(input)
            _ = close(output)
            let termination = ProcessCancellationController(process: process, log: log)
            termination.cancel()
            await termination.waitForCompletion()
            throw error
        }
    }
}

/// Owns a close-on-exec pipe until both ends have been handed off.
///
/// Deinitialization closes any end still held if setup fails.
final class ComposeRelayPipe {
    private var readEnd: Int32
    private var writeEnd: Int32

    init() throws {
        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else {
            throw POSIXError.fromErrno()
        }
        for descriptor in descriptors {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        }
        readEnd = descriptors[0]
        writeEnd = descriptors[1]
    }

    deinit {
        if readEnd >= 0 { _ = close(readEnd) }
        if writeEnd >= 0 { _ = close(writeEnd) }
    }

    /// Transfers the read end to `createProcess` for one use.
    func takeReadEnd() -> FileHandle {
        defer { readEnd = -1 }
        return FileHandle(fileDescriptor: readEnd, closeOnDealloc: true)
    }

    /// Transfers the write end to a file handle that closes it on release.
    func takeWriteEnd() -> FileHandle {
        defer { writeEnd = -1 }
        return FileHandle(fileDescriptor: writeEnd, closeOnDealloc: true)
    }

    /// Returns the end that was not transferred.
    ///
    /// The caller must close it.
    func takeOwnedEnd() -> Int32 {
        if readEnd >= 0 {
            defer { readEnd = -1 }
            return readEnd
        }
        defer { writeEnd = -1 }
        return writeEnd
    }
}
