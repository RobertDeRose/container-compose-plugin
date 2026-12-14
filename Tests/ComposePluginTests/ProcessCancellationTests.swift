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
        Self(stdin: nil, outputs: [], drained: AsyncStream { $0.finish() }, console: nil, restoreBlockingInput: false)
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

    // Signals reach every handler in a process. Keep them out of concurrent suites.
    @Test
    func cancellationDuringStartupReturnsAfterEscalation() async {
        await #expect(processExitsWith: .success) {
            let process = BlockingStartProcess()
            let task = Task {
                try await ComposeProcessIO.withoutStreams.handleProcess(process: process, log: Logger(label: "test.startup"))
            }
            try await waitUntil { await process.startEntered }
            task.cancel()
            do {
                _ = try await task.value
                exit(1)
            } catch is CancellationError {
                guard await process.recordedSignals() == [SIGTERM, SIGKILL] else { exit(1) }
            }
        }
    }

    @Test
    func signalDuringStartupIsForwarded() async {
        await #expect(processExitsWith: .success) {
            let process = BlockingStartProcess()
            let task = Task {
                try await ComposeProcessIO.withoutStreams.handleProcess(process: process, log: Logger(label: "test.startup"))
            }
            defer { task.cancel() }
            try await waitUntil { await process.startEntered }
            kill(getpid(), SIGUSR2)
            await process.releaseStart()
            try await waitUntil { await process.recordedSignals() == [SIGUSR2] }
            guard try await task.value == 0 else { exit(1) }
        }
    }

    @Test
    func stalledInitialResizeDoesNotBlockSignalsOrExit() async {
        await #expect(processExitsWith: .success) {
            try await ProcessCancellationTests.checkStalledResize(stallOn: 1)
        }
    }

    @Test
    func stalledWindowChangeDoesNotBlockSignalsOrExit() async {
        await #expect(processExitsWith: .success) {
            try await ProcessCancellationTests.checkStalledResize(stallOn: 2)
        }
    }

    private static func checkStalledResize(stallOn: Int) async throws {
        let (parent, console) = try Terminal.create()
        defer {
            try? parent.handle.close()
            try? console.handle.close()
        }
        let io = ComposeProcessIO(stdin: nil, outputs: [], drained: AsyncStream { $0.finish() }, console: console, restoreBlockingInput: false)
        let process = BlockingStartProcess(stallOnResize: stallOn)
        let task = Task { try await io.handleProcess(process: process, log: Logger(label: "test.resize")) }
        defer { task.cancel() }
        try await waitUntil { await process.startEntered }
        await process.releaseStart()
        try await waitUntil { await process.resizeCount == 1 }
        if stallOn == 2 {
            kill(getpid(), SIGWINCH)
            try await waitUntil { await process.resizeCount == 2 }
        }
        try await waitUntil { await process.waitEntered }
        kill(getpid(), SIGUSR2)
        try await waitUntil { await process.recordedSignals() == [SIGUSR2] }
        guard try await task.value == 0, await process.resizeCancelled else { exit(1) }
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
