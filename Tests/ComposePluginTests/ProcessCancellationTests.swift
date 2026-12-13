// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

import ContainerAPIClient
import ContainerizationOS
import Darwin
import Logging
import Testing

@testable import ContainerCompose

extension ComposeProcessIO {
    static var withoutStreams: Self {
        Self(stdin: nil, outputs: [], drained: AsyncStream { $0.finish() }, console: nil, inputFlags: nil)
    }
}

@Suite("Process cancellation", .serialized)
struct ProcessCancellationTests {
    @Test
    func cancellationBeforeStartupAcknowledgementEscalatesOnce() async throws {
        let process = CancellationTestProcess()
        let cancellation = ProcessCancellationController(
            process: process,
            gracePeriod: .milliseconds(10)
        )

        cancellation.cancel()
        cancellation.cancel()
        for _ in 0..<20 where await process.recordedSignals().count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await process.recordedSignals() == [SIGTERM, SIGKILL])
    }

    @Test
    func confirmedExitDisarmsEscalation() async throws {
        let process = CancellationTestProcess()
        let cancellation = ProcessCancellationController(process: process, gracePeriod: .milliseconds(80))
        cancellation.cancel()
        for _ in 0..<30 where await process.recordedSignals().isEmpty {
            try await Task.sleep(for: .milliseconds(1))
        }
        cancellation.processExited()
        try await Task.sleep(for: .milliseconds(120))
        #expect(await process.recordedSignals() == [SIGTERM])
    }

    @Test
    func cancellationAfterExitDoesNotSignal() async throws {
        let process = CancellationTestProcess()
        let cancellation = ProcessCancellationController(process: process, gracePeriod: .milliseconds(1))
        cancellation.processExited()
        cancellation.cancel()
        try await Task.sleep(for: .milliseconds(10))
        #expect(await process.recordedSignals().isEmpty)
    }

    @Test
    func signalDuringStartupIsForwarded() async throws {
        let process = BlockingStartProcess()
        let io = ComposeProcessIO.withoutStreams
        let task = Task {
            try await io.handleProcess(
                process: process,
                log: Logger(label: "process-signal-test")
            )
        }

        for _ in 0..<20 where !(await process.startEntered) {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await process.startEntered else {
            task.cancel()
            _ = try? await task.value
            Issue.record("process startup did not begin")
            return
        }
        raise(SIGUSR2)
        await process.releaseStart()

        for _ in 0..<20 where await process.recordedSignals().isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let signals = await process.recordedSignals()
        task.cancel()
        _ = try? await task.value
        #expect(signals.first == SIGUSR2)
    }

    @Test(arguments: [1, 2])
    func stalledResizeDoesNotBlockSignalsOrExit(stallOn: Int) async throws {
        let (parent, console) = try Terminal.create()
        defer {
            try? parent.handle.close()
            try? console.handle.close()
        }
        let io = ComposeProcessIO(stdin: nil, outputs: [], drained: AsyncStream { $0.finish() }, console: console, inputFlags: nil)
        let process = BlockingStartProcess(stallOnResize: stallOn)
        let task = Task { try await io.handleProcess(process: process, log: Logger(label: "test.resize")) }
        defer { task.cancel() }
        try await waitUntil { await process.startEntered }
        await process.releaseStart()
        try await waitUntil { await process.resizeCount == 1 }
        if stallOn == 2 {
            raise(SIGWINCH)
            try await waitUntil { await process.resizeCount == 2 }
        }
        try await waitUntil { await process.waitEntered }
        raise(SIGUSR2)
        try await waitUntil { await process.recordedSignals() == [SIGUSR2] }
        #expect(try await task.value == 0)
        #expect(await process.resizeCancelled)
    }
}

private actor CancellationTestProcess: ClientProcess {
    nonisolated let id = "mock"
    private var signals = [Int32]()

    func start() async throws {}

    func resize(_ size: Terminal.Size) async throws {}

    func kill(_ signal: Int32) async throws {
        signals.append(signal)
    }

    func wait() async throws -> Int32 { 0 }

    func recordedSignals() -> [Int32] { signals }
}

private actor BlockingStartProcess: ClientProcess {
    nonisolated let id = "blocking-start"
    private let stallOnResize: Int?
    private(set) var startEntered = false
    private(set) var waitEntered = false
    private(set) var resizeCount = 0
    private(set) var resizeCancelled = false
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var signals = [Int32]()
    private var exitCode: Int32?
    private var waitContinuation: CheckedContinuation<Int32, Never>?

    init(stallOnResize: Int? = nil) {
        self.stallOnResize = stallOnResize
    }

    func start() async throws {
        startEntered = true
        guard exitCode == nil else { return }
        await withCheckedContinuation { continuation in
            startContinuation = continuation
        }
    }

    func releaseStart() {
        startContinuation?.resume()
        startContinuation = nil
    }

    func resize(_ size: Terminal.Size) async throws {
        resizeCount += 1
        guard resizeCount == stallOnResize else { return }
        defer { resizeCancelled = Task.isCancelled }
        try await Task.sleep(for: .seconds(15))
    }

    func kill(_ signal: Int32) async throws {
        signals.append(signal)
        exitCode = 0
        startContinuation?.resume()
        startContinuation = nil
        waitContinuation?.resume(returning: 0)
        waitContinuation = nil
    }

    func wait() async throws -> Int32 {
        waitEntered = true
        if let exitCode {
            return exitCode
        }
        return await withCheckedContinuation { continuation in
            waitContinuation = continuation
        }
    }

    func recordedSignals() -> [Int32] { signals }
}
