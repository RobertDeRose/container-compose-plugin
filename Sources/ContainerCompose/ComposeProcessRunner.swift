// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

import ContainerAPIClient
import ContainerResource
import ContainerizationError
import ContainerizationExtras
import Darwin
import Foundation
import Logging
import MachineAPIClient

final class ComposeProcessCancellation: @unchecked Sendable {
    private let process: any ClientProcess
    private let lock = NSLock()
    private var killStarted = false

    init(process: any ClientProcess) {
        self.process = process
    }

    func cancel() {
        lock.withLock {
            guard !killStarted else { return }
            killStarted = true
            Task {
                try? await process.kill(SIGKILL)
            }
        }
    }
}

struct ComposeCapturedProcess: Sendable, Equatable {
    let exitCode: Int32
    let output: String
}

extension MachineSnapshot {
    /// The backing container for operations requiring a running machine.
    var requiredContainerID: String {
        get throws {
            guard let containerId else {
                throw ContainerizationError(.invalidState, message: "Compose machine is running but has no backing container ID")
            }
            return containerId
        }
    }
}

/// Runs Docker Compose as a process inside the persistent machine container.
struct ComposeProcessRunner: Sendable {
    private let client: ComposeProcessClient

    init(client: ComposeProcessClient = ComposeProcessClient()) {
        self.client = client
    }

    func run(
        snapshot: MachineSnapshot,
        arguments: [String],
        environment: ComposeEnvironment,
        log: Logger
    ) async throws -> Int32 {
        let containerId = try snapshot.requiredContainerID

        let tty = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
        // Compose must receive piped stdin for commands such as `exec -T` and
        // `-f -`, even when the host stdin is not a TTY.
        // Help is still streamed; only stdout of an exact Compose help request
        // is rewritten so it names the host command.
        let io = try ComposeProcessIO.create(
            tty: tty,
            stdoutRewriter: ComposeHelpOutput.isHelpRequest(arguments) ? ComposeHelpOutput.Rewriter() : nil
        )
        defer {
            try? io.close()
        }

        let process = try await client.createProcess(
            containerId: containerId,
            processId: UUID().uuidString.lowercased(),
            configuration: ProcessConfiguration(
                executable: "/usr/bin/docker",
                arguments: ["compose"] + arguments,
                environment: environment.variables.map { "\($0.key)=\($0.value)" },
                workingDirectory: environment.workingDirectory,
                terminal: tty,
                user: .id(uid: 0, gid: 0)
            ),
            stdio: io.stdio
        )

        return try await io.handleProcess(process: process, log: log)
    }

    /// Captures bounded output from a short guest setup or diagnostic command.
    func capture(
        snapshot: MachineSnapshot,
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String,
        timeout: Duration = .seconds(5),
        maxOutputBytes: Int = 1024 * 1024
    ) async throws -> ComposeCapturedProcess {
        let containerId = try snapshot.requiredContainerID

        let stdout = Pipe()
        let stderr = Pipe()
        let process = try await client.createProcess(
            containerId: containerId,
            processId: UUID().uuidString.lowercased(),
            configuration: ProcessConfiguration(
                executable: executable,
                arguments: arguments,
                environment: environment.map { "\($0.key)=\($0.value)" },
                workingDirectory: workingDirectory,
                terminal: false,
                user: .id(uid: 0, gid: 0)
            ),
            stdio: [nil, stdout.fileHandleForWriting, stderr.fileHandleForWriting]
        )

        return try await Self.capture(
            process: process,
            stdout: stdout,
            stderr: stderr,
            timeout: timeout,
            maxOutputBytes: maxOutputBytes
        )
    }

    /// Runs a shell script as root in the machine and captures its output.
    func runShell(
        snapshot: MachineSnapshot,
        script: String,
        timeout: Duration = .seconds(10)
    ) async throws -> ComposeCapturedProcess {
        try await capture(
            snapshot: snapshot,
            executable: "/bin/sh",
            arguments: ["-c", script],
            environment: ComposeEnvironment.guestDaemonEnvironment,
            workingDirectory: "/",
            timeout: timeout
        )
    }

    static func capture(
        process: any ClientProcess,
        stdout: Pipe,
        stderr: Pipe,
        timeout: Duration,
        maxOutputBytes: Int
    ) async throws -> ComposeCapturedProcess {
        let cancellation = ComposeProcessCancellation(process: process)
        defer {
            try? stdout.fileHandleForReading.close()
            try? stderr.fileHandleForReading.close()
        }

        let stopCapture: @Sendable () -> Void = {
            cancellation.cancel()
            try? stdout.fileHandleForReading.close()
            try? stderr.fileHandleForReading.close()
        }

        enum ResultPart {
            case stdout(Data)
            case stderr(Data)
            case exit(Int32)
        }

        do {
            return try await Timeout.run(for: timeout) {
                try await withTaskCancellationHandler {
                    try await withThrowingTaskGroup(of: ResultPart.self) { group in
                        do {
                            try Task.checkCancellation()
                            try await process.start()
                            try Task.checkCancellation()
                            group.addTask { .stdout(try await readPipe(stdout, maxBytes: maxOutputBytes)) }
                            group.addTask { .stderr(try await readPipe(stderr, maxBytes: maxOutputBytes)) }
                            group.addTask { .exit(try await process.wait()) }

                            // Observe a failed wait immediately even if a pipe is
                            // still open. Successful exit still requires both EOFs.
                            var output = Data()
                            var diagnostic = Data()
                            var status: Int32?
                            for try await part in group {
                                switch part {
                                case .stdout(let data): output = data
                                case .stderr(let data): diagnostic = data
                                case .exit(let code): status = code
                                }
                            }
                            guard let status else { throw CancellationError() }
                            let text = String(decoding: output, as: UTF8.self) + String(decoding: diagnostic, as: UTF8.self)
                            return ComposeCapturedProcess(exitCode: status, output: text)
                        } catch {
                            // Wake blocked readers before the group joins them.
                            stopCapture()
                            throw error
                        }
                    }
                } onCancel: {
                    stopCapture()
                }
            }
        } catch is CancellationError {
            guard !Task.isCancelled else {
                throw CancellationError()
            }
            throw ContainerizationError(
                .timeout,
                message: "process did not exit within \(timeout)"
            )
        }
    }

    private static func readPipe(_ pipe: Pipe, maxBytes: Int) async throws -> Data {
        // A blocking read can occupy the last worker needed to run the
        // process wait or timeout. Closing the reader wakes this thread.
        try await ComposeGuestBridge.onThread {
            Result { try readAll(from: pipe.fileHandleForReading, maxBytes: maxBytes) }
        }.get()
    }

    static func readAll(from handle: FileHandle, maxBytes: Int) throws -> Data {
        guard maxBytes >= 0 else {
            throw ContainerizationError(.invalidArgument, message: "captured process output limit must not be negative")
        }
        var data = Data()
        data.reserveCapacity(min(maxBytes, 64 * 1024))
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            guard chunk.count <= maxBytes - data.count else {
                throw ContainerizationError(
                    .internalError,
                    message: "captured process output exceeded \(maxBytes) bytes"
                )
            }
            data.append(chunk)
        }
        return data
    }
}
