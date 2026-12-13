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
    let stdin: Pipe?
    let outputs: [Pipe]
    let drained: AsyncStream<Void>
    let console: Terminal?
    let inputFlags: Int32?

    /// The process client consumes and closes these guest ends during transfer.
    var stdio: [FileHandle?] {
        [stdin?.fileHandleForReading] + outputs.map { $0.fileHandleForWriting }
    }

    static func create(tty: Bool, stdoutRewriter: ComposeHelpOutput.Rewriter? = nil) throws -> Self {
        let console = tty ? try Terminal(descriptor: STDIN_FILENO) : nil
        let input = Pipe()
        let source = ComposeOSFile(fd: STDIN_FILENO)
        let destination = ComposeOSFile(fd: input.fileHandleForWriting.fileDescriptor)
        // A guest can close stdin while the host is still writing.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let flags = try source.makeNonBlocking()
        do {
            try console?.setraw()
        } catch {
            _ = fcntl(STDIN_FILENO, F_SETFL, flags)
            throw error
        }
        FileHandle.standardInput.readabilityHandler = { handle in
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: Int(getpagesize())) { buffer in
                streamStdin(from: source, to: destination, buffer: buffer) {
                    handle.readabilityHandler = nil
                    try? input.fileHandleForWriting.close()
                }
            }
        }

        let (drained, completion) = AsyncStream<Void>.makeStream()
        var outputs = [output(to: .standardOutput, rewriter: stdoutRewriter, completion: completion)]
        if !tty {
            outputs.append(output(to: .standardError, rewriter: nil, completion: completion))
        }
        return Self(stdin: input, outputs: outputs, drained: drained, console: console, inputFlags: flags)
    }

    /// Copies a guest output stream and reports EOF or a failed host write once.
    static func output(
        to destination: FileHandle,
        rewriter: ComposeHelpOutput.Rewriter?,
        completion: AsyncStream<Void>.Continuation
    ) -> Pipe {
        // Turn a downstream close into EPIPE without changing the process signal handler.
        _ = fcntl(destination.fileDescriptor, F_SETNOSIGPIPE, 1)
        let pipe = Pipe()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            let chunk = data.isEmpty ? rewriter?.finish() : rewriter?.process(data) ?? data
            do {
                if let chunk, !chunk.isEmpty { try destination.write(contentsOf: chunk) }
                guard data.isEmpty else { return }
                handle.readabilityHandler = nil
            } catch {
                // An early downstream close must also wake a blocked guest writer.
                handle.readabilityHandler = nil
                try? handle.close()
            }
            completion.yield()
        }
        return pipe
    }

    func handleProcess(process: ClientProcess, log: Logger) async throws -> Int32 {
        let signals = AsyncSignalHandler.create(notify: [SIGTERM, SIGINT, SIGUSR1, SIGUSR2, SIGWINCH])
        let signalStream = signals.signals
        let cancellation = ProcessCancellationController(process: process, log: log)
        defer { signals.cancel() }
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
        if let inputFlags {
            FileHandle.standardInput.readabilityHandler = nil
            _ = fcntl(STDIN_FILENO, F_SETFL, inputFlags)
        }
        for output in outputs { output.fileHandleForReading.readabilityHandler = nil }
        try console?.reset()
    }

    func waitForOutput() async throws {
        guard !outputs.isEmpty else { return }
        try await Timeout.run(seconds: 3) {
            for await _ in drained.prefix(outputs.count) {}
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

    func makeNonBlocking() throws -> Int32 {
        let flags = fcntl(fd, F_GETFL)
        guard flags != -1 else {
            throw POSIXError.fromErrno()
        }

        if fcntl(fd, F_SETFL, flags | O_NONBLOCK) == -1 {
            throw POSIXError.fromErrno()
        }
        return flags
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
