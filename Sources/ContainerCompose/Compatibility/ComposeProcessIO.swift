//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the container project authors.
// Modifications copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// Adapted from ContainerAPIService/Client/ProcessIO.swift.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import ContainerAPIClient
import ContainerizationOS
import Darwin
import Foundation
import Logging

/// Connects the host terminal or pipeline to a single forwarded Compose command.
struct ComposeProcessIO: Sendable {
    typealias OutputResult = Result<Void, any Error>

    let stdin: Input?
    let outputs: [Pipe]
    let drained: AsyncStream<OutputResult>
    let console: Terminal?

    /// The process client consumes and closes these guest ends during transfer.
    var stdio: [FileHandle?] {
        [stdin?.pipe.fileHandleForReading] + outputs.map { $0.fileHandleForWriting }
    }

    static func create(tty: Bool, stdoutRewriter: ComposeHelpOutput.Rewriter? = nil) throws -> Self {
        let console = tty ? try Terminal(descriptor: STDIN_FILENO) : nil
        // Ignore SIGPIPE locally so inherited output flags stay unchanged.
        signal(SIGPIPE, SIG_IGN)
        let input = try Input(console: console)
        let (drained, completion) = AsyncStream<OutputResult>.makeStream()
        var outputs = [output(to: .standardOutput, rewriter: stdoutRewriter, completion: completion)]
        if !tty {
            outputs.append(output(to: .standardError, rewriter: nil, completion: completion))
        }
        return Self(stdin: input, outputs: outputs, drained: drained, console: console)
    }

    /// Copies a guest output stream and reports EOF or a failed host write once.
    static func output(
        to destination: FileHandle,
        rewriter: ComposeHelpOutput.Rewriter?,
        completion: AsyncStream<OutputResult>.Continuation
    ) -> Pipe {
        let pipe = Pipe()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            let chunk = data.isEmpty ? rewriter?.finish() : rewriter?.process(data) ?? data
            do {
                if let chunk, !chunk.isEmpty { try destination.write(contentsOf: chunk) }
                guard data.isEmpty else { return }
                handle.readabilityHandler = nil
            } catch {
                // Wake a blocked guest writer even if the host cannot save its output.
                handle.readabilityHandler = nil
                try? handle.close()
                // FileHandle wraps POSIX errors. Only EPIPE is a normal early close.
                let failure = error as NSError
                let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError ?? failure
                if cause.domain != NSPOSIXErrorDomain || cause.code != EPIPE {
                    completion.yield(.failure(cause))
                    return
                }
            }
            completion.yield(.success(()))
        }
        return pipe
    }

    func handleProcess(process: ClientProcess, log: Logger) async throws -> Int32 {
        // Buffer signals during startup. Own the sources directly so a failed
        // start can finish the stream without reentering the handler's lock.
        let (signalStream, sender) = AsyncStream.makeStream(of: Int32.self)
        let sources = [SIGTERM, SIGINT, SIGUSR1, SIGUSR2, SIGWINCH].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number)
            source.setEventHandler { sender.yield(number) }
            source.resume()
            return source
        }
        defer {
            for source in sources { source.cancel() }
            sender.finish()
        }
        let cancellation = ProcessCancellationController(process: process, log: log)
        do {
            let status = try await withTaskCancellationHandler(
                operation: {
                    try Task.checkCancellation()
                    try await process.start()
                    try Task.checkCancellation()
                    return try await waitForCompletion(of: process, signals: signalStream, cancellation: cancellation, log: log)
                },
                onCancel: {
                    cancellation.cancel()
                })
            await cancellation.waitForCompletion()
            try Task.checkCancellation()
            return status
        } catch {
            // A failed start or wait does not confirm exit: the guest process
            // may still be running. Terminate it, with the same bounded
            // escalation as a cancelled command, before giving up on it.
            // After a confirmed exit, or when cancellation already started
            // this, it is a no-op.
            cancellation.cancel()
            await cancellation.waitForCompletion()
            throw error
        }
    }

    /// Observes host writes and exit for a started guest.
    ///
    /// Exit or a write failure starts the drain deadline. The caller joins
    /// any termination requests before releasing the command's pipes.
    func waitForCompletion(
        of process: any ClientProcess,
        signals: AsyncStream<Int32>,
        cancellation: ProcessCancellationController,
        log: Logger
    ) async throws -> Int32 {
        enum Event {
            case exit(Int32)
            case output(OutputResult)
            case deadline
        }

        return try await withThrowingTaskGroup(of: Event.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                .exit(try await waitForExit(of: process, signals: signals, cancellation: cancellation, log: log))
            }
            var pending = outputs.count
            var status: Int32?
            var writeFailure: (any Error)?
            var deadlineStarted = false
            let readOutput: @Sendable () async throws -> Event = {
                var iterator = drained.makeAsyncIterator()
                guard let result = await iterator.next() else { throw CancellationError() }
                return .output(result)
            }
            if pending > 0 { group.addTask(operation: readOutput) }
            do {
                while let event = try await group.next() {
                    switch event {
                    case .exit(let code):
                        status = code
                    case .output(let result):
                        pending -= 1
                        if case .failure(let error) = result, writeFailure == nil {
                            writeFailure = error
                            cancellation.cancel()
                        }
                        if pending > 0 { group.addTask(operation: readOutput) }
                    case .deadline:
                        throw CancellationError()
                    }
                    if let status, pending == 0 {
                        if let writeFailure { throw writeFailure }
                        return status
                    }
                    if !deadlineStarted && (status != nil || writeFailure != nil) {
                        deadlineStarted = true
                        group.addTask {
                            try await Task.sleep(for: .seconds(3))
                            return .deadline
                        }
                    }
                }
                throw CancellationError()
            } catch {
                // A failed wait or a late diagnostic cannot erase the original write error.
                throw writeFailure ?? error
            }
        }
    }

    /// Forwards signals and terminal changes independently until the guest wait ends.
    private func waitForExit(
        of process: any ClientProcess,
        signals: AsyncStream<Int32>,
        cancellation: ProcessCancellationController,
        log: Logger
    ) async throws -> Int32 {
        try await withThrowingTaskGroup(of: Void.self) { group in
            // Read the current size on demand. One pending change covers a burst of resizes.
            let (resizes, resize) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            if let console {
                group.addTask {
                    // A short command can exit before its first resize.
                    try? await process.resize(console.size)
                    for await _ in resizes {
                        guard !Task.isCancelled else { return }
                        do {
                            try await process.resize(console.size)
                        } catch {
                            guard !Task.isCancelled else { return }
                            log.error("Failed to resize terminal", metadata: ["error": "\(error)"])
                        }
                    }
                }
            }
            group.addTask {
                for await signal in signals {
                    guard !Task.isCancelled else { return }
                    if signal == SIGWINCH, console != nil {
                        resize.yield()
                        continue
                    }
                    do {
                        try await process.kill(signal)
                    } catch {
                        guard !Task.isCancelled else { return }
                        log.error("Failed to forward signal", metadata: ["signal": "\(signal)", "error": "\(error)"])
                    }
                }
            }
            defer { group.cancelAll() }
            let status = try await process.wait()
            cancellation.processExited()
            return status
        }
    }

    func close() throws {
        stdin?.close()
        for output in outputs { output.fileHandleForReading.readabilityHandler = nil }
        try console?.reset()
    }
}

extension ComposeProcessIO {
    /// Copies stdin on a dedicated thread until EOF or an explicit stop.
    struct Input: Sendable {
        let pipe = Pipe()
        private let wake = Pipe()
        private let finished = DispatchGroup()
        private let restoreBlocking: Bool

        init(console: Terminal?) throws {
            _ = try ComposeOSFile(fd: pipe.fileHandleForWriting.fileDescriptor).makeNonBlocking()
            let source = ComposeOSFile(fd: STDIN_FILENO)
            restoreBlocking = try source.makeNonBlocking()
            do {
                try console?.setraw()
            } catch {
                if restoreBlocking { source.restoreBlockingMode() }
                throw error
            }

            finished.enter()
            Thread.detachNewThread { [pipe, wake, finished] in
                let writer = pipe.fileHandleForWriting
                _ = ComposeOSFile.pump(from: STDIN_FILENO, to: writer.fileDescriptor, wake: wake.fileHandleForReading.fileDescriptor)
                try? writer.close()
                finished.leave()
            }
        }

        /// Wake either poll and join the worker before changing shared stdin flags.
        func close() {
            try? wake.fileHandleForWriting.close()
            finished.wait()
            if restoreBlocking { ComposeOSFile(fd: STDIN_FILENO).restoreBlockingMode() }
        }
    }
}
