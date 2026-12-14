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
import ContainerizationExtras
import ContainerizationOS
import Darwin
import Foundation
import Logging

/// Connects the host terminal or pipeline to a single forwarded Compose command.
struct ComposeProcessIO: Sendable {
    typealias OutputResult = Result<Void, any Error>

    let stdin: Pipe?
    let outputs: [Pipe]
    let drained: AsyncStream<OutputResult>
    let console: Terminal?
    let restoreBlockingInput: Bool

    /// The process client consumes and closes these guest ends during transfer.
    var stdio: [FileHandle?] {
        [stdin?.fileHandleForReading] + outputs.map { $0.fileHandleForWriting }
    }

    static func create(tty: Bool, stdoutRewriter: ComposeHelpOutput.Rewriter? = nil) throws -> Self {
        let console = tty ? try Terminal(descriptor: STDIN_FILENO) : nil
        let input = Pipe()
        let source = ComposeOSFile(fd: STDIN_FILENO)
        let destination = ComposeOSFile(fd: input.fileHandleForWriting.fileDescriptor)
        let restoreBlockingInput = try source.makeNonBlocking()
        do {
            try console?.setraw()
        } catch {
            if restoreBlockingInput { source.restoreBlockingMode() }
            throw error
        }
        // Treat broken pipes as write errors in this CLI process. Setting
        // F_SETNOSIGPIPE on inherited output would affect the parent too.
        signal(SIGPIPE, SIG_IGN)
        FileHandle.standardInput.readabilityHandler = { handle in
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: Int(getpagesize())) { buffer in
                streamStdin(from: source, to: destination, buffer: buffer) {
                    handle.readabilityHandler = nil
                    try? input.fileHandleForWriting.close()
                }
            }
        }

        let (drained, completion) = AsyncStream<OutputResult>.makeStream()
        var outputs = [output(to: .standardOutput, rewriter: stdoutRewriter, completion: completion)]
        if !tty {
            outputs.append(output(to: .standardError, rewriter: nil, completion: completion))
        }
        return Self(stdin: input, outputs: outputs, drained: drained, console: console, restoreBlockingInput: restoreBlockingInput)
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
                    let status = try await waitForExit(of: process, signals: signalStream, cancellation: cancellation, log: log)
                    try await waitForOutput()
                    return status
                },
                onCancel: {
                    cancellation.cancel()
                })
            await cancellation.waitForCompletion()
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
        if stdin != nil {
            FileHandle.standardInput.readabilityHandler = nil
            if restoreBlockingInput { ComposeOSFile(fd: STDIN_FILENO).restoreBlockingMode() }
        }
        for output in outputs { output.fileHandleForReading.readabilityHandler = nil }
        try console?.reset()
    }

    func waitForOutput() async throws {
        guard !outputs.isEmpty else { return }
        try await Timeout.run(seconds: 3) {
            // Let the other stream finish so a failed write does not cut off diagnostics.
            var firstFailure: (any Error)?
            for await result in drained.prefix(outputs.count) {
                if case .failure(let error) = result, firstFailure == nil {
                    firstFailure = error
                }
            }
            if let firstFailure { throw firstFailure }
        }
    }

    static func streamStdin(
        from: ComposeOSFile,
        to: ComposeOSFile,
        buffer: UnsafeMutableBufferPointer<UInt8>,
        onErrorOrEOF: () -> Void,
    ) {
        while true {
            let (bytesRead, action) = from.read(buffer)
            if bytesRead > 0 {
                let view = UnsafeMutableBufferPointer(
                    start: buffer.baseAddress,
                    count: bytesRead
                )

                let (bytesWritten, _) = to.write(view)
                if bytesWritten != bytesRead {
                    onErrorOrEOF()
                    return
                }
            }

            switch action {
            case .error(_), .eof, .brokenPipe:
                onErrorOrEOF()
                return
            case .again:
                return
            case .success:
                break
            }
        }
    }
}

struct ComposeOSFile: Sendable {
    private let fd: Int32

    enum IOAction: Equatable {
        case eof
        case again
        case success
        case brokenPipe
        case error(_ errno: Int32)
    }

    init(fd: Int32) {
        self.fd = fd
    }

    /// Returns whether this call enabled nonblocking I/O.
    func makeNonBlocking() throws -> Bool {
        let flags = fcntl(fd, F_GETFL)
        guard flags != -1 else {
            throw POSIXError.fromErrno()
        }

        guard flags & O_NONBLOCK == 0 else { return false }
        if fcntl(fd, F_SETFL, flags | O_NONBLOCK) == -1 {
            throw POSIXError.fromErrno()
        }
        return true
    }

    /// Preserve any other flags changed by a launcher sharing this descriptor.
    func restoreBlockingMode() {
        let flags = fcntl(fd, F_GETFL)
        guard flags != -1 else { return }
        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
    }

    func write(_ buffer: UnsafeMutableBufferPointer<UInt8>) -> (wrote: Int, action: IOAction) {
        guard !buffer.isEmpty, let base = buffer.baseAddress else {
            return (0, .success)
        }

        var bytesWrote: Int = 0
        while true {
            let n = Darwin.write(
                self.fd,
                base.advanced(by: bytesWrote),
                buffer.count - bytesWrote
            )
            if n == -1 {
                if errno == EAGAIN || errno == EIO {
                    return (bytesWrote, .again)
                }
                return (bytesWrote, .error(errno))
            }

            if n == 0 {
                return (bytesWrote, .brokenPipe)
            }

            bytesWrote += n
            if bytesWrote < buffer.count {
                continue
            }
            return (bytesWrote, .success)
        }
    }

    func read(_ buffer: UnsafeMutableBufferPointer<UInt8>) -> (read: Int, action: IOAction) {
        guard !buffer.isEmpty, let base = buffer.baseAddress else {
            return (0, .success)
        }

        var bytesRead: Int = 0
        while true {
            let n = Darwin.read(
                self.fd,
                base.advanced(by: bytesRead),
                buffer.count - bytesRead
            )
            if n == -1 {
                if errno == EAGAIN || errno == EIO {
                    return (bytesRead, .again)
                }
                return (bytesRead, .error(errno))
            }

            if n == 0 {
                return (bytesRead, .eof)
            }

            bytesRead += n
            if bytesRead < buffer.count {
                continue
            }
            return (bytesRead, .success)
        }
    }
}
