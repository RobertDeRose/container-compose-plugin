// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

import ContainerAPIClient
import ContainerXPC
import ContainerizationError
import ContainerizationOS
import Darwin
import Foundation
import Logging
import Testing
import XPC

@testable import ContainerCompose

@Suite("Compose process lifecycle")
struct ComposeProcessLifecycleTests {
    @Test
    func startupFailurePreservesTheOriginalError() async throws {
        let process = MockClientProcess(startFails: true)
        do {
            _ = try await ComposeProcessIO.withoutStreams.handleProcess(process: process, log: Logger(label: "test.start"))
            Issue.record("A failed startup was reported as success")
        } catch let error as ContainerizationError {
            #expect(error.isCode(.interrupted))
        }
        #expect(await process.recordedSignals() == [SIGTERM, SIGKILL])
    }

    @Test
    func lostStartupReplyClosesPipesBeforeTerminatingTheGuest() async throws {
        let input = try ComposeRelayPipe()
        let output = try ComposeRelayPipe()
        let guestInput = input.takeReadEnd()
        let guestOutput = output.takeWriteEnd()
        let process = MockClientProcess(startFails: true) {
            #expect(await waitForPipePeerClosure(guestInput.fileDescriptor, events: POLLIN))
            #expect(await waitForPipePeerClosure(guestOutput.fileDescriptor, events: POLLOUT))
        }
        let guest = ComposePipedProcess(process: process, input: input.takeOwnedEnd(), output: output.takeOwnedEnd())
        await #expect(throws: ContainerizationError.self) {
            try await guest.start(initialInput: ComposeGuestBridge.activationLine, log: Logger(label: "test.start"))
        }
        try #require(await waitForPipePeerClosure(guestInput.fileDescriptor, events: POLLIN))
        #expect(try guestInput.readToEnd() == nil)
        #expect(await process.recordedSignals() == [SIGTERM, SIGKILL])
    }

    @Test(arguments: [true, false])
    func successfulStartupHandsOffBothPipes(relay: Bool) async throws {
        let input = try ComposeRelayPipe()
        let output = try ComposeRelayPipe()
        let guestInput = input.takeReadEnd()
        let guestOutput = output.takeWriteEnd()
        let guest = ComposePipedProcess(process: MockClientProcess(), input: input.takeOwnedEnd(), output: output.takeOwnedEnd())
        try await guest.start(initialInput: relay ? ComposeGuestBridge.activationLine : nil, log: Logger(label: "test.start"))
        defer { close(guest.output) }
        #expect(!pipePeerClosed(guestInput.fileDescriptor, events: POLLIN))
        #expect(!pipePeerClosed(guestOutput.fileDescriptor, events: POLLOUT))
        close(guest.input)
        #expect(try guestInput.readToEnd() == (relay ? ComposeGuestBridge.activationLine : nil))
    }

    @Test
    func failedActivationClosesPipesAndTerminatesTheGuest() async throws {
        let input = try ComposeRelayPipe()
        let output = try ComposeRelayPipe()
        try input.takeReadEnd().close()
        let writer = input.takeOwnedEnd()
        _ = fcntl(writer, F_SETNOSIGPIPE, 1)
        try #require(await waitForPipePeerClosure(writer, events: POLLOUT))
        let guestOutput = output.takeWriteEnd()
        let process = MockClientProcess {
            #expect(await waitForPipePeerClosure(guestOutput.fileDescriptor, events: POLLOUT))
        }
        let guest = ComposePipedProcess(process: process, input: writer, output: output.takeOwnedEnd())
        await #expect(throws: (any Error).self) {
            try await guest.start(initialInput: ComposeGuestBridge.activationLine, log: Logger(label: "test.start"))
        }
        #expect(await process.recordedSignals() == [SIGTERM, SIGKILL])
    }

    @Test(arguments: [true, false])
    func transferClosesEveryLocalHandle(partialFailure: Bool) throws {
        let pipes = [Pipe(), Pipe(), Pipe()]
        let handles = pipes.map { $0.fileHandleForWriting }
        let second = handles[1].fileDescriptor
        try autoreleasepool {
            let message = XPCMessage(route: "test")
            if partialFailure {
                #expect(throws: ContainerizationError.self) {
                    try ComposeProcessClient.transfer(handles, to: message) { fd in
                        fd == second ? nil : xpc_fd_create(fd)
                    }
                }
            } else {
                try ComposeProcessClient.transfer(handles, to: message)
            }
        }
        // Once XPC releases its copies, every reader should see EOF even
        // though the original FileHandle objects are still alive.
        for pipe in pipes {
            var reader = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            try #require(poll(&reader, 1, 1000) == 1)
            #expect(reader.revents & Int16(POLLHUP) != 0)
        }
    }

    @Test
    func outputDrainsBothStreamsAndRewritesOnlyStdout() async throws {
        let stdout = Pipe()
        let stderr = Pipe()
        let (drained, completion) = AsyncStream<ComposeProcessIO.OutputResult>.makeStream()
        let outputs = [
            ComposeProcessIO.output(to: stdout.fileHandleForWriting, rewriter: .init(), completion: completion),
            ComposeProcessIO.output(to: stderr.fileHandleForWriting, rewriter: nil, completion: completion),
        ]
        let io = ComposeProcessIO(stdin: nil, outputs: outputs, drained: drained, console: nil)
        for output in outputs {
            try output.fileHandleForWriting.write(contentsOf: Data("docker comp".utf8))
            try output.fileHandleForWriting.write(contentsOf: Data("ose\ndocker compose".utf8))
            try output.fileHandleForWriting.close()
        }
        _ = try await io.handleProcess(process: MockClientProcess(), log: Logger(label: "test.output"))
        try io.close()
        try stdout.fileHandleForWriting.close()
        try stderr.fileHandleForWriting.close()
        #expect(try stdout.fileHandleForReading.readToEnd() == Data("container compose\ncontainer compose".utf8))
        #expect(try stderr.fileHandleForReading.readToEnd() == Data("docker compose\ndocker compose".utf8))
    }

    @Test(arguments: [true, false])
    func failedHostWritePreservesDiagnostics(guestExited: Bool) async throws {
        let destination = Pipe()
        let diagnostics = Pipe()
        let (drained, completion) = AsyncStream<ComposeProcessIO.OutputResult>.makeStream()
        // Writing to a read end fails without sending SIGPIPE to the test runner.
        let output = ComposeProcessIO.output(to: destination.fileHandleForReading, rewriter: nil, completion: completion)
        let stderr = ComposeProcessIO.output(to: diagnostics.fileHandleForWriting, rewriter: nil, completion: completion)
        let io = ComposeProcessIO(stdin: nil, outputs: [output, stderr], drained: drained, console: nil)
        defer { try? io.close() }
        let idle = ScriptedClientProcess(exitOn: SIGTERM)
        let exited = MockClientProcess()
        let cancellation = ProcessCancellationController(process: exited)
        let log = Logger(label: "test.output")
        let command = Task {
            if guestExited {
                return try await io.waitForCompletion(
                    of: exited, signals: AsyncStream { $0.finish() }, cancellation: cancellation, log: log
                )
            }
            return try await io.handleProcess(process: idle, log: log)
        }
        defer { command.cancel() }
        if guestExited { try await waitUntil { cancellation.exitConfirmed } }
        try output.fileHandleForWriting.write(contentsOf: Data("payload".utf8))
        if !guestExited {
            // Release the wait even if the guest never receives the expected signal.
            let terminated: Void? = try? await waitUntil { await !idle.signals.isEmpty }
            await idle.exit()
            #expect(terminated != nil)
        }
        try #require(await waitForPipePeerClosure(output.fileHandleForWriting.fileDescriptor, events: POLLOUT))
        try stderr.fileHandleForWriting.write(contentsOf: Data("diagnostic".utf8))
        try stderr.fileHandleForWriting.close()
        do {
            _ = try await command.value
            Issue.record("A host write failure was lost")
        } catch {
            #expect((error as NSError).domain == NSPOSIXErrorDomain)
            #expect((error as NSError).code == EBADF)
        }
        #expect(await exited.recordedSignals().isEmpty)
        #expect(await idle.signals == (guestExited ? [] : [SIGTERM]))
        try diagnostics.fileHandleForWriting.close()
        #expect(try diagnostics.fileHandleForReading.readToEnd() == Data("diagnostic".utf8))
    }

    @Test
    func incompleteDrainCannotReportSuccess() async throws {
        let (drained, completion) = AsyncStream<ComposeProcessIO.OutputResult>.makeStream()
        let io = ComposeProcessIO(stdin: nil, outputs: [Pipe(), Pipe()], drained: drained, console: nil)
        completion.yield(.success(()))
        completion.finish()
        await #expect(throws: CancellationError.self) {
            try await io.handleProcess(process: MockClientProcess(), log: Logger(label: "test.drain"))
        }
    }

    @Test
    func cancelledDrainCannotReportSuccess() async throws {
        let (pending, waiting) = AsyncStream.makeStream(of: Void.self)
        let (results, completion) = AsyncStream<ComposeProcessIO.OutputResult>.makeStream()
        let drained = AsyncStream<ComposeProcessIO.OutputResult>(unfolding: {
            waiting.finish()
            var iterator = results.makeAsyncIterator()
            return await iterator.next()
        })
        let io = ComposeProcessIO(stdin: nil, outputs: [Pipe()], drained: drained, console: nil)
        let command = Task { try await io.handleProcess(process: MockClientProcess(), log: Logger(label: "test.drain")) }
        for await _ in pending {}
        command.cancel()
        await #expect(throws: CancellationError.self) { try await command.value }
        completion.finish()
    }

    @Test
    func closingInputStopsABlockedWriterBeforeRestoringStdin() async {
        await #expect(processExitsWith: .success) {
            let host = Pipe()
            guard dup2(host.fileHandleForReading.fileDescriptor, STDIN_FILENO) >= 0 else { exit(1) }
            let io = try ComposeProcessIO.create(tty: false)
            guard let guest = io.stdin?.pipe else { exit(1) }
            let sender = host.fileHandleForWriting.fileDescriptor
            _ = try ComposeOSFile(fd: sender).makeNonBlocking()
            let bytes = [UInt8](repeating: 1, count: 4096)
            // Hold the guest reader open without consuming any data.
            try await waitUntil {
                let count = write(sender, bytes, bytes.count)
                guard count < 0, errno == EAGAIN else { return false }
                var writer = pollfd(fd: guest.fileHandleForWriting.fileDescriptor, events: Int16(POLLOUT), revents: 0)
                return poll(&writer, 1, 0) == 0
            }
            try io.close()
            guard fcntl(STDIN_FILENO, F_GETFL) & O_NONBLOCK == 0,
                await waitForPipePeerClosure(guest.fileHandleForReading.fileDescriptor, events: POLLIN)
            else { exit(1) }
        }
    }

    @Test
    func pipedInputForwardsTheLastBytesAndEOF() async {
        await #expect(processExitsWith: .success) {
            let host = Pipe()
            let payload = Data("last line".utf8)
            try host.fileHandleForWriting.write(contentsOf: payload)
            try host.fileHandleForWriting.close()
            guard dup2(host.fileHandleForReading.fileDescriptor, STDIN_FILENO) >= 0 else { exit(1) }
            let io = try ComposeProcessIO.create(tty: false)
            defer { try? io.close() }
            guard let guest = io.stdin?.pipe.fileHandleForReading,
                await waitForPipePeerClosure(guest.fileDescriptor, events: POLLIN),
                try guest.readToEnd() == payload
            else { exit(1) }
        }
    }

    @Test
    func closingInputPreservesLauncherFlagChanges() async {
        await #expect(processExitsWith: .success) {
            // The launcher retains a descriptor sharing the command's stdin flags.
            guard let file = tmpfile() else { exit(1) }
            defer { fclose(file) }
            let retained = fileno(file)
            guard dup2(retained, STDIN_FILENO) >= 0 else { exit(1) }
            for initial in [Int32(0), O_NONBLOCK] {
                guard fcntl(retained, F_SETFL, initial) == 0 else { exit(1) }
                let io = try ComposeProcessIO.create(tty: false)
                guard fcntl(retained, F_GETFL) & O_NONBLOCK != 0 else { exit(1) }
                // Clear a pre-existing nonblocking bit while changing append mode.
                let requested = O_APPEND | (initial == 0 ? O_NONBLOCK : 0)
                guard fcntl(retained, F_SETFL, requested) == 0 else { exit(1) }
                try io.close()
                guard fcntl(retained, F_GETFL) & (O_NONBLOCK | O_APPEND) == O_APPEND else { exit(1) }
            }
        }
    }

    @Test
    func closedDownstreamPipeReleasesGuestWriterWithoutChangingSharedFlags() async {
        await #expect(processExitsWith: .success) {
            // Restore the default only in the child so a regression cannot kill the test runner.
            signal(SIGPIPE, SIG_DFL)
            let destination = Pipe()
            try destination.fileHandleForReading.close()
            // Retain a second descriptor just as a parent sharing the pipe would.
            let writer = destination.fileHandleForWriting.fileDescriptor
            guard dup2(writer, STDOUT_FILENO) >= 0 else { exit(1) }
            let io = try ComposeProcessIO.create(tty: false)
            defer { try? io.close() }
            let output = io.outputs[0]
            try io.outputs[1].fileHandleForWriting.close()
            try output.fileHandleForWriting.write(contentsOf: Data("payload".utf8))
            _ = try await io.handleProcess(process: MockClientProcess(), log: Logger(label: "test.output"))
            guard fcntl(writer, F_GETNOSIGPIPE) == 0,
                pipePeerClosed(output.fileHandleForWriting.fileDescriptor, events: POLLOUT)
            else {
                exit(1)
            }
        }
    }

    @Test
    func captureCancellationKillsBeforeStartupAcknowledgement() async throws {
        let process = MockClientProcess()
        let cancellation = ComposeProcessCancellation(process: process)

        cancellation.cancel()
        for _ in 0..<20 where await process.recordedSignals().isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await process.recordedSignals() == [SIGKILL])
    }

    @Test
    func capturedOutputLimitKillsTheProcess() async throws {
        let stdout = Pipe()
        let stderr = Pipe()
        let process = MockClientProcess {
            try? stderr.fileHandleForWriting.close()
        }
        // Keep the initial write small enough to fit before the reader starts.
        let limit = 256
        stdout.fileHandleForWriting.write(Data(repeating: 1, count: limit + 1))
        try stdout.fileHandleForWriting.close()
        defer { try? stderr.fileHandleForWriting.close() }
        let clock = ContinuousClock()
        let start = clock.now

        await #expect(throws: ContainerizationError.self) {
            try await ComposeProcessRunner.capture(
                process: process,
                stdout: stdout,
                stderr: stderr,
                timeout: .seconds(5),
                maxOutputBytes: limit
            )
        }
        #expect(clock.now - start < .seconds(1))
        for _ in 0..<20 where await process.recordedSignals().isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await process.recordedSignals() == [SIGKILL])
    }

    @Test(arguments: [true, false])
    func captureEndsWithBothWritersOpen(waitFails: Bool) async throws {
        let stdout = Pipe()
        let stderr = Pipe()
        defer {
            try? stdout.fileHandleForWriting.close()
            try? stderr.fileHandleForWriting.close()
        }
        do {
            _ = try await ComposeProcessRunner.capture(
                process: ScriptedClientProcess(waitFails: waitFails), stdout: stdout, stderr: stderr,
                timeout: waitFails ? .seconds(2) : .milliseconds(100), maxOutputBytes: 1_024
            )
            Issue.record("Capture completed while both writers were open")
        } catch let error as ContainerizationError {
            #expect(error.isCode(waitFails ? .interrupted : .timeout))
        }
        #expect(await waitForPipePeerClosure(stdout.fileHandleForWriting.fileDescriptor, events: POLLOUT))
        #expect(await waitForPipePeerClosure(stderr.fileHandleForWriting.fileDescriptor, events: POLLOUT))
    }

    @Test
    func successfulCaptureDrainsBothStreamsInDisplayOrder() async throws {
        let stdout = Pipe()
        let stderr = Pipe()
        stderr.fileHandleForWriting.write(Data("diagnostic".utf8))
        try stderr.fileHandleForWriting.close()
        stdout.fileHandleForWriting.write(Data("out".utf8))
        try stdout.fileHandleForWriting.close()

        let result = try await ComposeProcessRunner.capture(
            process: MockClientProcess(), stdout: stdout, stderr: stderr,
            timeout: .seconds(2), maxOutputBytes: 1_024
        )
        #expect(result.exitCode == 0)
        #expect(result.output == "outdiagnostic")
    }

    @Test
    func capturedOutputAcceptsTheLimit() throws {
        let pipe = Pipe()
        let limit = 256
        pipe.fileHandleForWriting.write(Data(repeating: 1, count: limit))
        try pipe.fileHandleForWriting.close()

        let output = try ComposeProcessRunner.readAll(
            from: pipe.fileHandleForReading,
            maxBytes: limit
        )
        #expect(output.count == limit)
    }

    @Test(.timeLimit(.minutes(1)))
    func startupTimeoutKillsTheProcess() async throws {
        let process = BlockingComposeProcess()
        let stdout = Pipe()
        let stderr = Pipe()
        try stdout.fileHandleForWriting.close()
        try stderr.fileHandleForWriting.close()

        do {
            _ = try await ComposeProcessRunner.capture(
                process: process,
                stdout: stdout,
                stderr: stderr,
                timeout: .milliseconds(20),
                maxOutputBytes: 1_024
            )
            Issue.record("timed out capture unexpectedly succeeded")
        } catch let error as ContainerizationError {
            #expect(error.isCode(.timeout))
        }
        #expect(await process.recordedSignals() == [SIGKILL])
    }
}

private actor MockClientProcess: ClientProcess {
    nonisolated let id = "mock"
    private let startFails: Bool
    private let onKill: @Sendable () async -> Void
    private var signals = [Int32]()

    init(startFails: Bool = false, onKill: @escaping @Sendable () async -> Void = {}) {
        self.startFails = startFails
        self.onKill = onKill
    }

    func start() async throws {
        if startFails { throw ContainerizationError(.interrupted, message: "missing start reply") }
    }

    func resize(_ size: Terminal.Size) async throws {}

    func kill(_ signal: Int32) async throws {
        signals.append(signal)
        await onKill()
    }

    func wait() async throws -> Int32 { 0 }

    func recordedSignals() -> [Int32] { signals }
}

private actor BlockingComposeProcess: ClientProcess {
    nonisolated let id = "blocking"
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var signals = [Int32]()

    func start() async throws {
        await withCheckedContinuation { continuation in
            startContinuation = continuation
        }
    }

    func resize(_ size: Terminal.Size) async throws {}

    func kill(_ signal: Int32) async throws {
        signals.append(signal)
        startContinuation?.resume()
        startContinuation = nil
    }

    func wait() async throws -> Int32 { 0 }

    func recordedSignals() -> [Int32] { signals }
}

/// Checks the peer without reading buffered data or writing to a closed pipe.
private func pipePeerClosed(_ fd: Int32, events: Int32) -> Bool {
    var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
    return poll(&descriptor, 1, 0) == 1 && descriptor.revents & Int16(POLLHUP | POLLERR) != 0
}

/// Concurrent posix_spawn calls can keep a pipe end alive until exec closes its copy.
func waitForPipePeerClosure(_ fd: Int32, events: Int32) async -> Bool {
    let closed: Void? = try? await waitUntil { pipePeerClosed(fd, events: events) }
    return closed != nil
}
