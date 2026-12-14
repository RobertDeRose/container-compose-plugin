// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

import ContainerAPIClient
import ContainerizationError
import ContainerizationOS
import Darwin
import Foundation
import Logging
import Testing

@testable import ContainerCompose

/// Serialized: these tests bind real ports, and one test's ephemeral port
/// can be a port another test just closed and expects to stay closed.
@Suite("Published port forwarder", .serialized)
struct ComposePortForwarderTests {
    @Test
    func reportParsingKeepsEachPortsAddress() {
        let report = "ports 0.0.0.0/80 ::/80 127.0.0.1/4000 ::1/5000 192.168.64.2/8080 0.0.0.0/0 x/70000 junk "
        #expect(
            ComposeGuestPortSource.targets(fromReport: report)
                == [80: "127.0.0.1", 4000: "127.0.0.1", 5000: "::1", 8080: "192.168.64.2"]
        )
        #expect(ComposeGuestPortSource.targets(fromReport: "ports ") == [:])
        #expect(ComposeGuestPortSource.targets(fromReport: "sh: tr: not found") == nil)
    }

    @Test(arguments: [
        (["::"], "::1"),
        (["::1", "127.0.0.1"], "127.0.0.1"),
        (["192.168.64.2", "::1"], "::1"),
        (["192.168.64.2", "10.0.0.5"], "10.0.0.5"),
        (["127.0.0.2"], "127.0.0.2"),
    ])
    func targetPrefersWildcardThenLoopback(addresses: [String], target: String) {
        #expect(ComposeGuestPortSource.target(for: addresses) == target)
    }

    @Test
    func watchScriptExitsWhenStdinCloses() async throws {
        // Only the lifeline prologue: the scan needs a Linux /proc.
        let prologue = ComposeGuestPortSource.watchScript.components(separatedBy: "\n").prefix(3).joined(separator: "\n")
        let stdin = try closeOnExecPipe()
        let watcher = try IsolatedChild.spawn("/bin/sh", ["-c", prologue + "\nwhile :; do sleep 1; done"], stdin: stdin[0])
        defer { watcher.kill() }
        close(stdin[0])
        try await Task.sleep(for: .milliseconds(300))
        #expect(await watcher.status(within: .zero) == nil)
        close(stdin[1])
        #expect(await watcher.status(within: .seconds(5)) != nil)
    }

    @Test
    func watchScriptIsValidShell() throws {
        let shell = try IsolatedChild.spawn("/bin/sh", ["-n", "-c", ComposeGuestPortSource.watchScript])
        #expect(shell.waitForExit() == 0)
    }

    @Test
    func linesSplitsInputAndClosesAtEndOfInput() async throws {
        let descriptors = try closeOnExecPipe()
        let lines = ComposeGuestPortSource.lines(from: descriptors[0], timeout: .seconds(10))
        let text = "ports 80\npor"
        _ = text.withCString { write(descriptors[1], $0, strlen($0)) }
        _ = "ts 443\npartial".withCString { write(descriptors[1], $0, strlen($0)) }
        close(descriptors[1])
        var received: [ComposeGuestPortSource.LineEvent] = []
        for await event in lines {
            received.append(event)
        }
        #expect(received == [.line("ports 80"), .line("ports 443")])
    }

    /// A watcher that keeps sending heartbeats would hold a reader that
    /// ignored cancellation open forever.
    @Test
    func linesStopsReadingWhenItsConsumerIsCancelled() async throws {
        let descriptors = try closeOnExecPipe()
        let writer = descriptors[1]
        defer { close(writer) }
        _ = fcntl(writer, F_SETNOSIGPIPE, 1)
        let lines = ComposeGuestPortSource.lines(from: descriptors[0], timeout: .seconds(60))
        let consumer = Task {
            for await _ in lines {}
        }
        _ = "ports 80\n".withCString { write(writer, $0, strlen($0)) }
        try await Task.sleep(for: .milliseconds(100))
        consumer.cancel()
        await consumer.value

        // The reader closes its end, so writes fail instead of filling the pipe.
        var closed = false
        for _ in 0..<100 where !closed {
            closed = "ports 80\n".withCString { write(writer, $0, strlen($0)) } < 0 && errno == EPIPE
            if !closed {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(closed)
    }

    @Test
    func linesEndsWhenInputStalls() async throws {
        let descriptors = try closeOnExecPipe()
        defer { close(descriptors[1]) }
        let lines = ComposeGuestPortSource.lines(from: descriptors[0], timeout: .seconds(1))
        let started = ContinuousClock.now
        var received: [ComposeGuestPortSource.LineEvent] = []
        for await event in lines {
            received.append(event)
        }
        #expect(received == [.stalled])
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test
    func acceptedConnectionsUseKeepalive() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try #require(bind(listener, $0, length) == 0)
                try #require(listen(listener, 1) == 0)
                try #require(getsockname(listener, $0, &length) == 0)
            }
        }
        let client = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(client) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, length) }
        }
        try #require(connected == 0)
        let connection = try #require(ComposePortListener.accept(listener))
        defer { close(connection) }

        func option(_ level: Int32, _ name: Int32) -> Int32 {
            var value: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(connection, level, name, &value, &size)
            return value
        }
        #expect(option(SOL_SOCKET, SO_KEEPALIVE) != 0)
        #expect(option(IPPROTO_TCP, TCP_KEEPALIVE) == ComposePortListener.keepaliveIdleSeconds)
        #expect(option(IPPROTO_TCP, TCP_NODELAY) != 0)
    }

    @Test(arguments: [
        ("0.0.0.0", true), ("::", true), ("127.0.0.1", true), ("127.0.0.2", true), ("::1", true),
        ("::ffff:127.0.0.1", true), ("192.168.1.10", false), ("fe80::1", false),
    ])
    func loopbackCoverage(address: String, covers: Bool) {
        #expect(ComposeHostPorts.coversLoopback(address) == covers)
    }

    /// The listener is opened by a child process: the forwarder ignores its
    /// own sockets, and a real conflict comes from another program.
    @Test
    func anotherProcessesWildcardListenerIsSeenWithoutConnecting() async throws {
        let stdin = try closeOnExecPipe()
        let stdout = try closeOnExecPipe()
        let child = try IsolatedChild.spawn(
            "/usr/bin/python3",
            [
                "-c",
                "import socket,sys; s=socket.socket(); s.bind(('0.0.0.0',0)); s.listen(1); print(s.getsockname()[1], flush=True); sys.stdin.read()",
            ],
            stdin: stdin[0],
            stdout: stdout[1]
        )
        close(stdin[0])
        close(stdout[1])
        defer {
            close(stdin[1])
            close(stdout[0])
            child.kill()
        }
        let line = await ComposeGuestBridge.onThread { () -> String in
            var line = [UInt8]()
            var byte: UInt8 = 0
            while read(stdout[0], &byte, 1) == 1, byte != UInt8(ascii: "\n") {
                line.append(byte)
            }
            return String(decoding: line, as: UTF8.self)
        }
        let port = try #require(UInt16(line))

        #expect(ComposeHostPorts.listeners(excluding: getpid()).contains(.init(address: "0.0.0.0", port: port)))
        #expect(ComposeHostPorts.loopbackPortsInUse().contains(port))
    }

    @Test
    func bindFailsWhenAnotherProgramHoldsTheIPv6Loopback() throws {
        var other: Int32 = -1
        var port: UInt16 = 0
        // Find a port whose ::1 address another socket can hold.
        for _ in 0..<5 where other < 0 {
            let candidate = try TCPServer.freePort()
            let descriptor = socket(AF_INET6, SOCK_STREAM, 0)
            var enabled: Int32 = 1
            setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &enabled, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = candidate.bigEndian
            address.sin6_addr = in6addr_loopback
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
            if bound == 0, listen(descriptor, 1) == 0 {
                other = descriptor
                port = candidate
            } else {
                Darwin.close(descriptor)
            }
        }
        try #require(other >= 0)
        defer { Darwin.close(other) }

        #expect(throws: (any Error).self) {
            _ = try ComposePortListener.bind(port: port) { Darwin.close($0) }
        }
        // The IPv4 half was released, not left bound. Pass a PID that is
        // never ours so this process's own sockets are listed.
        #expect(!ComposeHostPorts.listeners(excluding: -1).contains(.init(address: "127.0.0.1", port: port)))
    }

    @Test
    func relayTargetsThePublishedAddress() {
        let configuration = ComposePortForwarder.relayConfiguration(address: "::1", port: 4000)
        #expect(configuration.executable == "/bin/bash")
        #expect(configuration.arguments.suffix(3) == ["relay", "::1", "4000"])
        #expect(!configuration.terminal)
    }

    @Test(arguments: ["", "NO\n", "GO"])
    func unconfirmedRelayNeverConnects(prefix: String) async throws {
        let server = try TCPServer()
        defer { server.close() }
        let configuration = ComposePortForwarder.relayConfiguration(address: "127.0.0.1", port: server.port)
        let input = Pipe()
        try input.fileHandleForWriting.write(contentsOf: Data(prefix.utf8))
        try input.fileHandleForWriting.close()
        let relay = try IsolatedChild.spawn(configuration.executable, configuration.arguments, stdin: input.fileHandleForReading.fileDescriptor)
        defer { relay.kill() }
        let status = try #require(await relay.status(within: .seconds(3)))
        #expect(status != 0)
        // Even a short-lived connection would still be in the accept queue.
        var listener = pollfd(fd: server.descriptor, events: Int16(POLLIN), revents: 0)
        #expect(poll(&listener, 1, 0) == 0)
    }

    /// Runs the relay script with the host's bash and a host socat.
    private static func runRelay(port: UInt16, input: Data, halfClose: Bool) async throws -> (Data?, Bool) {
        let hostSocat = try #require(Self.hostSocat)
        let configuration = ComposePortForwarder.relayConfiguration(address: "127.0.0.1", port: port)
        let stdin = try closeOnExecPipe()
        let stdout = try closeOnExecPipe()
        let relay = try IsolatedChild.spawn(
            "/bin/bash",
            Array(configuration.arguments),
            stdin: stdin[0],
            stdout: stdout[1],
            environment: ["PATH=\(URL(fileURLWithPath: hostSocat).deletingLastPathComponent().path):/usr/bin:/bin"]
        )
        close(stdin[0])
        close(stdout[1])
        var writer: Int32? = stdin[1]
        defer {
            if let writer { close(writer) }
            relay.kill()
        }
        let request = ComposeGuestBridge.activationLine + input
        _ = fcntl(stdin[1], F_SETNOSIGPIPE, 1)
        #expect(request.withUnsafeBytes { write(stdin[1], $0.baseAddress, $0.count) } == request.count)
        if halfClose {
            close(stdin[1])
            writer = nil
        }
        // The reader thread owns and closes the output end.
        let reading = Task {
            await ComposeGuestBridge.onThread { () -> Data in
                defer { close(stdout[0]) }
                var output = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = read(stdout[0], &buffer, buffer.count)
                    guard count > 0 else { return output }
                    output.append(contentsOf: buffer[0..<count])
                }
            }
        }
        let finished = await ComposeGuestBridge.completes(Task { _ = await reading.value }, within: .seconds(5))
        let output = finished ? await reading.value : nil
        // The relay exits on its own once the server's side ends.
        let exited = await relay.status(within: .seconds(1)) != nil
        return (output, exited)
    }

    @Test(.enabled(if: hostSocat != nil))
    func relayKeepsReadingAfterTheClientHalfCloses() async throws {
        let server = try TCPServer()
        defer { server.close() }
        // Answer once the client half-closes. Blocking I/O stays off the
        // shared executor.
        let echo = Task {
            await ComposeGuestBridge.onThread { Self.echoAfterEndOfInput(server) }
        }
        let (output, exited) = try await Self.runRelay(port: server.port, input: Data("hello".utf8), halfClose: true)
        await echo.value
        #expect(output == Data("echo:hello".utf8))
        #expect(exited)
    }

    private static func echoAfterEndOfInput(_ server: TCPServer) {
        guard let connection = server.acceptOne() else { return }
        defer { Darwin.close(connection) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        var received = Data()
        while true {
            let count = read(connection, &buffer, buffer.count)
            guard count > 0 else { break }
            received.append(contentsOf: buffer[0..<count])
        }
        usleep(500_000)
        let reply = Data("echo:".utf8) + received
        _ = reply.withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
    }

    /// A close-delimited reply must end, and the relay exit, while the
    /// client still has its writing side open.
    @Test(.enabled(if: hostSocat != nil), arguments: [false, true])
    func relayEndsWhenTheServerCloses(serverFirst: Bool) async throws {
        let server = try TCPServer()
        defer { server.close() }
        let reply = Task {
            await ComposeGuestBridge.onThread {
                guard let connection = server.acceptOne() else { return }
                if !serverFirst {
                    var buffer = [UInt8](repeating: 0, count: 64)
                    _ = read(connection, &buffer, buffer.count)
                }
                _ = "HTTP/1.0 200 OK\r\n\r\nbody".withCString { write(connection, $0, strlen($0)) }
                Darwin.close(connection)
            }
        }
        let (output, exited) = try await Self.runRelay(
            port: server.port,
            input: serverFirst ? Data() : Data("GET / HTTP/1.0\r\n\r\n".utf8),
            halfClose: false
        )
        await reply.value
        #expect(output == Data("HTTP/1.0 200 OK\r\n\r\nbody".utf8))
        #expect(exited)
    }

    static let hostSocat = ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":")
        .map { URL(fileURLWithPath: String($0)).appendingPathComponent("socat").path }
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    @Test
    func listenerServesBothLoopbackAddresses() async throws {
        let accepted = AcceptedPeers()
        // Parallel tests can take a probed port before it is bound; retry.
        var bound: (UInt16, ComposePortListener)?
        for _ in 0..<5 where bound == nil {
            let candidate = try TCPServer.freePort()
            if let listener = try? ComposePortListener.bind(
                port: candidate,
                onAccept: { connection in
                    accepted.record(ComposePortListener.isLoopbackPeer(connection))
                    Darwin.close(connection)
                })
            {
                bound = (candidate, listener)
            }
        }
        let (port, listener) = try #require(bound)
        defer { listener.close() }

        for address in ["127.0.0.1", "::1"] {
            let client = try TCPServer.connect(address: address, port: port)
            Darwin.close(client)
        }
        for _ in 0..<100 where accepted.count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(accepted.values == [true, true])

        listener.close()
        #expect(throws: (any Error).self) {
            Darwin.close(try TCPServer.connect(address: "127.0.0.1", port: port))
        }
    }

    // MARK: Watcher outcomes

    @Test
    func shutdownDuringCreationSkipsWatcherStart() async throws {
        let source = ComposeGuestPortSource(log: Logger(label: "test.watcher"))
        let input = try ComposeRelayPipe()
        let output = try ComposeRelayPipe()
        let guestInput = input.takeReadEnd()
        let guestOutput = output.takeWriteEnd()
        let process = ScriptedClientProcess()
        // Model a creation reply arriving after the forwarder began draining.
        source.stopWatching()
        let guest = ComposePipedProcess(process: process, input: input.takeOwnedEnd(), output: output.takeOwnedEnd())
        let outcome = try await source.startAndFollow(guest) { _ in Issue.record("Unexpected watcher report") }
        #expect(outcome == .stopped)
        #expect(await !process.started)
        #expect(await process.signals.isEmpty)
        #expect(await waitForPipePeerClosure(guestInput.fileDescriptor, events: POLLIN))
        #expect(await waitForPipePeerClosure(guestOutput.fileDescriptor, events: POLLOUT))
    }

    @Test(arguments: [true, false])
    func shutdownClosesWatcherPipesEvenWhenKillFails(stopBeforeRegistration: Bool) async throws {
        let source = ComposeGuestPortSource(log: Logger(label: "test.watcher"))
        let output = try closeOnExecPipe()
        let lifeline = try closeOnExecPipe()
        defer {
            close(output[1])
            close(lifeline[0])
        }
        let process = ScriptedClientProcess(killFails: true)
        let reports = Reports()
        _ = "ports 0.0.0.0/80\n".withCString { write(output[1], $0, strlen($0)) }
        if stopBeforeRegistration { source.stopWatching() }
        let watcher = Task {
            await source.follow(process: process, reader: output[0], lifeline: lifeline[1]) { targets in
                reports.record(targets)
                source.stopWatching()
            }
        }
        // The guest cannot exit until it sees EOF. Release its wait even if the check fails.
        let closed = await waitForPipePeerClosure(lifeline[0], events: POLLIN)
        await process.exit()
        #expect(await watcher.value == .stopped)
        #expect(closed)
        #expect(await process.signals == [SIGKILL])
        #expect(reports.values == (stopBeforeRegistration ? [] : [[80: "127.0.0.1"]]))
        #expect(await waitForPipePeerClosure(output[1], events: POLLOUT))
    }

    /// A watcher that reported and then went quiet is stalled, not a
    /// successful check, and is ended.
    @Test(.timeLimit(.minutes(1)))
    func followReportsAStalledWatcher() async throws {
        let output = try closeOnExecPipe()
        let lifeline = try closeOnExecPipe()
        defer {
            close(output[1])
            close(lifeline[0])
        }
        let process = ScriptedClientProcess()
        _ = "ports 0.0.0.0/80\n".withCString { write(output[1], $0, strlen($0)) }
        let reports = Reports()
        let outcome = await ComposeGuestPortSource(log: Logger(label: "test.watcher")).follow(
            process: process,
            reader: output[0],
            lifeline: lifeline[1],
            heartbeatTimeout: .milliseconds(100)
        ) { reports.record($0) }
        #expect(outcome == .stalled)
        #expect(reports.values == [[80: "127.0.0.1"]])
        #expect(await process.signals == [SIGKILL])
        // The lifeline was closed, which ends the watcher at its EOF.
        var byte: UInt8 = 0
        #expect(read(lifeline[0], &byte, 1) == 0)
    }

    /// Output that ends because the watcher exited is a normal end.
    @Test(.timeLimit(.minutes(1)))
    func followConfirmsAnExitedWatcher() async throws {
        let output = try closeOnExecPipe()
        let lifeline = try closeOnExecPipe()
        defer { close(lifeline[0]) }
        let process = ScriptedClientProcess()
        _ = "ports 0.0.0.0/80\n".withCString { write(output[1], $0, strlen($0)) }
        close(output[1])
        await process.exit()
        let reports = Reports()
        let outcome = await ComposeGuestPortSource(log: Logger(label: "test.watcher")).follow(
            process: process,
            reader: output[0],
            lifeline: lifeline[1],
            heartbeatTimeout: .seconds(10)
        ) { reports.record($0) }
        #expect(outcome == .exited(reported: true))
        #expect(reports.values == [[80: "127.0.0.1"]])
        #expect(await process.signals.isEmpty)
    }

    /// A failed wait does not confirm exit; the watcher is still ended.
    @Test(.timeLimit(.minutes(1)))
    func followDoesNotTreatAFailedWaitAsExit() async throws {
        let output = try closeOnExecPipe()
        let lifeline = try closeOnExecPipe()
        defer {
            close(output[1])
            close(lifeline[0])
        }
        let process = ScriptedClientProcess(waitFails: true)
        let outcome = await ComposeGuestPortSource(log: Logger(label: "test.watcher")).follow(
            process: process,
            reader: output[0],
            lifeline: lifeline[1],
            heartbeatTimeout: .seconds(10)
        ) { _ in }
        #expect(outcome == .waitFailed)
        #expect(await process.signals == [SIGKILL])
    }

    // MARK: Orchestration

    /// Repeated report-then-fail cycles must not bypass the failure limit:
    /// the listeners close after `failureLimit` such watchers in a row.
    @Test(arguments: [
        ComposePortForwarder.WatchOutcome.stalled,
        .waitFailed,
        .exited(reported: false),
    ])
    func watchersThatDoNotEndNormallyCountTowardsTheFailureLimit(outcome: ComposePortForwarder.WatchOutcome) async throws {
        let port = try TCPServer.freePort()
        let source = ScriptedPortSource(
            states: Array(repeating: .running(containerID: "machine"), count: ComposePortForwarder.failureLimit),
            targets: [port: "127.0.0.1"]
        )
        let forwarder = Self.makeForwarder(source: source)
        let running = Task { await forwarder.run() }
        defer {
            forwarder.stop()
            running.cancel()
        }

        for round in 1...ComposePortForwarder.failureLimit {
            try await waitUntil { source.watches == round }
            #expect(forwarder.forwardedPorts == [port])
            source.end(outcome)
        }
        try await waitUntil { forwarder.forwardedPorts.isEmpty }
        try await waitUntil { source.parked }
        #expect(forwarder.forwardedPorts.isEmpty)
    }

    /// A watcher that exits after reporting is a successful check and
    /// resets the failure count.
    @Test
    func aNormallyEndedWatcherResetsTheFailureCount() async throws {
        let port = try TCPServer.freePort()
        let source = ScriptedPortSource(
            states: Array(repeating: .running(containerID: "machine"), count: 4),
            targets: [port: "127.0.0.1"]
        )
        let forwarder = Self.makeForwarder(source: source)
        let running = Task { await forwarder.run() }
        defer {
            forwarder.stop()
            running.cancel()
        }

        for outcome in [ComposePortForwarder.WatchOutcome.stalled, .stalled, .exited(reported: true), .stalled] {
            try await waitUntil { source.watches == source.ended + 1 }
            source.end(outcome)
        }
        try await waitUntil { source.parked }
        #expect(forwarder.forwardedPorts == [port])
    }

    /// The state check must have found the machine stopped, or three checks
    /// must have failed, before the listeners close.
    @Test
    func aStoppedMachineClosesTheListeners() async throws {
        let port = try TCPServer.freePort()
        let source = ScriptedPortSource(
            states: [.running(containerID: "machine"), .unknown, .stopped],
            targets: [port: "127.0.0.1"]
        )
        let forwarder = Self.makeForwarder(source: source)
        let running = Task { await forwarder.run() }
        defer {
            forwarder.stop()
            running.cancel()
        }

        try await waitUntil { source.watches == 1 }
        #expect(forwarder.forwardedPorts == [port])
        source.end(.exited(reported: true))
        try await waitUntil { source.parked }
        #expect(forwarder.forwardedPorts.isEmpty)
        #expect(source.stopped == false)
        forwarder.stop()
        #expect(source.stopped)
    }

    @Test
    func stopReleasesThePublishedPortBeforeReturning() async throws {
        let port = try TCPServer.freePort()
        let source = ScriptedPortSource(states: [.running(containerID: "machine")], targets: [port: "127.0.0.1"])
        let forwarder = Self.makeForwarder(source: source)
        let running = Task { await forwarder.run() }
        defer {
            forwarder.stop()
            running.cancel()
        }
        try await waitUntil { forwarder.forwardedPorts == [port] }
        forwarder.stop()
        let replacement = try ComposePortListener.bind(port: port) { close($0) }
        defer { replacement.close() }
        await running.value
        #expect(forwarder.forwardedPorts.isEmpty)
    }

    private static func makeForwarder(source: ScriptedPortSource) -> ComposePortForwarder {
        let log = Logger(label: "test.port-forwarder")
        return ComposePortForwarder(
            source: source,
            connections: ComposeConnectionTracker(log: log) {},
            log: log,
            minimumRetryDelay: .milliseconds(1),
            maximumRetryDelay: .milliseconds(2)
        )
    }
}

/// Polls the condition for up to five seconds.
func waitUntil(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !(await condition()) {
        guard ContinuousClock.now < deadline else {
            throw ConditionNotMet()
        }
        try await Task.sleep(for: .milliseconds(1))
    }
}

struct ConditionNotMet: Error {}

private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [[UInt16: String]] = []

    func record(_ targets: [UInt16: String]) {
        lock.withLock { reports.append(targets) }
    }

    var values: [[UInt16: String]] { lock.withLock { reports } }
}

/// A guest process that exits only on `exitOn` or when told to. On exit, and
/// on a failed wait, it closes `closingOnExit`, as the runtime closes the
/// stdout pipe of a process it has stopped tracking. Shared by the forwarder
/// tests.
actor ScriptedClientProcess: ClientProcess {
    nonisolated let id = "scripted"
    private(set) var started = false
    private let exitOn: Int32?
    private let closingOnExit: Int32?
    private let waitFails: Bool
    private let killFails: Bool
    private(set) var signals: [Int32] = []
    private var exited = false
    private var descriptorClosed = false
    private var waiters: [CheckedContinuation<Int32, Never>] = []

    init(exitOn: Int32? = SIGKILL, closingOnExit: Int32? = nil, waitFails: Bool = false, killFails: Bool = false) {
        self.exitOn = exitOn
        self.closingOnExit = closingOnExit
        self.waitFails = waitFails
        self.killFails = killFails
    }

    func start() async throws { started = true }
    func resize(_ size: Terminal.Size) async throws {}

    func kill(_ signal: Int32) async throws {
        signals.append(signal)
        if killFails { throw ContainerizationError(.interrupted, message: "signal delivery failed") }
        if signal == exitOn {
            exit()
        }
    }

    func exit() {
        guard !exited else { return }
        exited = true
        closeDescriptor()
        for waiter in waiters {
            waiter.resume(returning: 137)
        }
        waiters = []
    }

    func wait() async throws -> Int32 {
        if waitFails {
            // The pipe of a process the service lost track of stays open;
            // close it here so a test does not wait out the drain timeout.
            closeDescriptor()
            throw ContainerizationError(.interrupted, message: "service disconnected")
        }
        if exited {
            return 137
        }
        return await withCheckedContinuation { waiters.append($0) }
    }

    private func closeDescriptor() {
        guard let closingOnExit, !descriptorClosed else { return }
        descriptorClosed = true
        close(closingOnExit)
    }
}

/// A port source whose machine states are scripted and whose watchers end when the test says so.
///
/// Once the states are used up, the state check parks until the forwarder stops.
private final class ScriptedPortSource: ComposePortSource, @unchecked Sendable {
    private let lock = NSLock()
    private var states: [ComposePortForwarder.MachineState]
    private let targets: [UInt16: String]
    private var outcomes: [ComposePortForwarder.WatchOutcome] = []
    private var watchCount = 0
    private var endedCount = 0
    private var isParked = false
    private var isStopped = false

    // The tests poll these from another task while the forwarder writes
    // them, so every read takes the same lock as the writers.
    var watches: Int { lock.withLock { watchCount } }
    var ended: Int { lock.withLock { endedCount } }
    var parked: Bool { lock.withLock { isParked } }
    var stopped: Bool { lock.withLock { isStopped } }

    init(states: [ComposePortForwarder.MachineState], targets: [UInt16: String]) {
        self.states = states
        self.targets = targets
    }

    func machineState() async -> ComposePortForwarder.MachineState {
        if let state = lock.withLock({ states.isEmpty ? nil : states.removeFirst() }) {
            return state
        }
        lock.withLock { isParked = true }
        while !stopped {
            try? await Task.sleep(for: .milliseconds(1))
        }
        return .stopped
    }

    func watch(
        containerID: String,
        report: @escaping @Sendable ([UInt16: String]) async -> Void
    ) async -> ComposePortForwarder.WatchOutcome {
        // Counted once the report is applied, so a test that saw the count
        // can check the listeners.
        await report(targets)
        lock.withLock { watchCount += 1 }
        while true {
            if let outcome = lock.withLock({ outcomes.isEmpty ? nil : outcomes.removeFirst() }) {
                lock.withLock { endedCount += 1 }
                return outcome
            }
            if stopped {
                return .exited(reported: false)
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    func end(_ outcome: ComposePortForwarder.WatchOutcome) {
        lock.withLock { outcomes.append(outcome) }
    }

    func stopWatching() {
        lock.withLock { isStopped = true }
    }
}

private final class AcceptedPeers: @unchecked Sendable {
    private let lock = NSLock()
    private var peers: [Bool] = []

    func record(_ loopback: Bool) {
        lock.withLock { peers.append(loopback) }
    }

    var count: Int { lock.withLock { peers.count } }
    var values: [Bool] { lock.withLock { peers } }
}

/// A child process that inherits only its specified standard streams.
///
/// Leaking a descriptor across a concurrent spawn can prevent another test from
/// seeing EOF.
struct IsolatedChild: Sendable {
    let pid: pid_t

    static func spawn(
        _ path: String,
        _ arguments: [String],
        stdin: Int32? = nil,
        stdout: Int32? = nil,
        environment: [String] = ["PATH=/usr/bin:/bin"]
    ) throws -> IsolatedChild {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for (source, target) in [(stdin, STDIN_FILENO), (stdout, STDOUT_FILENO)] {
            if let source {
                posix_spawn_file_actions_adddup2(&actions, source, target)
            } else {
                posix_spawn_file_actions_addopen(&actions, target, "/dev/null", O_RDWR, 0)
            }
        }
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A process group of its own lets `kill` reach its children too.
        // Signals start unblocked and at their defaults, whatever the test
        // runner ignores.
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        )
        posix_spawnattr_setpgroup(&attributes, 0)

        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0) } + [nil]
        defer {
            for pointer in argv + envp {
                free(pointer)
            }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO)
        }
        return IsolatedChild(pid: pid)
    }

    /// Returns the exit status once the child exits, or nil if it is still
    /// running after `timeout`.
    func status(within timeout: Duration) async -> Int32? {
        let deadline = ContinuousClock.now + timeout
        while true {
            var status: Int32 = 0
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid || (result < 0 && errno == ECHILD) {
                return status
            }
            guard ContinuousClock.now < deadline else {
                return nil
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Waits for the child to exit and returns its exit code, or -1 if a
    /// signal ended it, as `Process.terminationStatus` does.
    func waitForExit() -> Int32 {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        return status & 0x7f == 0 ? (status >> 8) & 0xff : -1
    }

    /// Kills the child's process group and reaps the child.
    func kill() {
        _ = Darwin.kill(-pid, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)
    }
}

/// A pipe whose ends a process spawned by a concurrent test cannot inherit.
func closeOnExecPipe() throws -> [Int32] {
    var descriptors: [Int32] = [-1, -1]
    try #require(pipe(&descriptors) == 0)
    for descriptor in descriptors {
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
    }
    return descriptors
}

/// A blocking IPv4 loopback listener on an ephemeral port.
private struct TCPServer: Sendable {
    let descriptor: Int32
    let port: UInt16

    init(port requested: UInt16 = 0) throws {
        descriptor = socket(AF_INET, SOCK_STREAM, 0)
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = requested.bigEndian
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        let fd = descriptor
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(descriptor, 4) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        port = UInt16(bigEndian: address.sin_port)
    }

    static func freePort() throws -> UInt16 {
        let server = try TCPServer()
        server.close()
        return server.port
    }

    /// Accepts a connection that a process spawned by a concurrent test cannot inherit, so closing it reaches the peer.
    ///
    /// Darwin has no accept4, so a spawn between the two calls can still inherit it;
    /// tests spawn with POSIX_SPAWN_CLOEXEC_DEFAULT, which passes only stdio.
    func acceptOne() -> Int32? {
        // A broken startup handshake must fail the test instead of blocking accept.
        var listener = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&listener, 1, 5_000) == 1 else { return nil }
        let connection = accept(descriptor, nil, nil)
        guard connection >= 0 else { return nil }
        _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
        return connection
    }

    func close() {
        Darwin.close(descriptor)
    }

    static func connect(address: String, port: UInt16) throws -> Int32 {
        if address.contains(":") {
            var target = sockaddr_in6()
            target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            target.sin6_family = sa_family_t(AF_INET6)
            target.sin6_port = port.bigEndian
            inet_pton(AF_INET6, address, &target.sin6_addr)
            let descriptor = socket(AF_INET6, SOCK_STREAM, 0)
            let result = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard result == 0 else {
                Darwin.close(descriptor)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return descriptor
        }
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        inet_pton(AF_INET, address, &target.sin_addr)
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        let result = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(descriptor)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return descriptor
    }
}
