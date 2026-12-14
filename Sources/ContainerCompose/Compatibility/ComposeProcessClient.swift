// Copyright © 2025-2026 Apple Inc. and the container project authors.
// Modifications copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// Adapted from ContainerAPIClient/ClientProcess.swift and ContainerXPC/XPCClient.swift.
// SPDX-License-Identifier: Apache-2.0

import ComposeSupport
import ContainerAPIClient
import ContainerResource
import ContainerXPC
import Containerization
import ContainerizationError
import ContainerizationOS
import Darwin
import Foundation

/// Adapts upstream process routes for cancellable waits and handle transfer.
struct ComposeProcessClient: Sendable {
    private let connection = ComposeXPCConnection()

    init() {}

    static func killRequest(containerID: String, processID: String, signal: Int32) throws -> XPCMessage {
        // Keep the unmodified host's string wire contract and translate by name,
        // not by Darwin's signal numbers, which differ from Linux's.
        guard let name = Signal.platformName(signal), Signal.linux[name] != nil else {
            throw ContainerizationError(.invalidArgument, message: "unsupported host signal: \(signal)")
        }
        let request = XPCMessage(route: XPCRoute.containerKill.rawValue)
        request.set(key: XPCKeys.id.rawValue, value: containerID)
        request.set(key: XPCKeys.processIdentifier.rawValue, value: processID)
        request.set(key: XPCKeys.signal.rawValue, value: "SIG\(name)")
        return request
    }

    func createProcess(
        containerId: String,
        processId: String,
        configuration: ProcessConfiguration,
        stdio: [FileHandle?]
    ) async throws -> any ClientProcess {
        let request = XPCMessage(route: XPCRoute.containerCreateProcess.rawValue)
        request.set(key: XPCKeys.id.rawValue, value: containerId)
        request.set(key: XPCKeys.processIdentifier.rawValue, value: processId)
        request.set(key: XPCKeys.processConfig.rawValue, value: try JSONEncoder().encode(configuration))
        try Self.transfer(stdio, to: request)
        try await connection.send(request)
        return ComposeRemoteProcess(containerID: containerId, id: processId, connection: connection)
    }

    /// Transfers guest handles to XPC and closes the local originals even on partial failure.
    static func transfer(_ stdio: [FileHandle?], to request: XPCMessage, duplicate: (Int32) -> xpc_object_t? = { xpc_fd_create($0) }) throws {
        defer { for handle in stdio { try? handle?.close() } }
        let keys: [XPCKeys] = [.stdin, .stdout, .stderr]
        guard stdio.count <= keys.count else {
            throw ContainerizationError(.invalidArgument, message: "at most three stdio handles are supported")
        }
        for (index, handle) in stdio.enumerated() {
            guard let handle else { continue }
            // xpc_fd_create duplicates the descriptor. Close the FileHandle,
            // not its raw descriptor, so later cleanup cannot close a reused fd.
            guard let descriptor = duplicate(handle.fileDescriptor) else {
                throw ContainerizationError(.internalError, message: "failed to transfer process stdio")
            }
            xpc_dictionary_set_value(request.underlying, keys[index].rawValue, descriptor)
        }
    }
}

private struct ComposeRemoteProcess: ClientProcess {
    let containerID: String
    let id: String
    let connection: ComposeXPCConnection

    private func request(_ route: XPCRoute) -> XPCMessage {
        let request = XPCMessage(route: route.rawValue)
        request.set(key: XPCKeys.id.rawValue, value: containerID)
        request.set(key: XPCKeys.processIdentifier.rawValue, value: id)
        return request
    }

    func start() async throws {
        try await connection.send(request(.containerStartProcess))
    }

    func kill(_ signal: Int32) async throws {
        let message = try ComposeProcessClient.killRequest(containerID: containerID, processID: id, signal: signal)
        try await connection.send(message, timeout: .seconds(5))
    }

    func resize(_ size: Terminal.Size) async throws {
        let message = request(.containerResize)
        message.set(key: XPCKeys.width.rawValue, value: UInt64(size.width))
        message.set(key: XPCKeys.height.rawValue, value: UInt64(size.height))
        try await connection.send(message)
    }

    func wait() async throws -> Int32 {
        let reply = try await connection.send(request(.containerWait), timeout: nil)
        return Int32(reply.int64(key: XPCKeys.exitCode.rawValue))
    }
}

private final class ComposeXPCConnection: Sendable {
    private nonisolated(unsafe) let connection: xpc_connection_t

    init() {
        connection = xpc_connection_create_mach_service("com.apple.container.apiserver", nil, 0)
        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_activate(connection)
    }

    deinit { xpc_connection_cancel(connection) }

    @discardableResult
    func send(_ message: XPCMessage, timeout: Duration? = .seconds(60)) async throws -> XPCMessage {
        do {
            return try await AsyncReply.wait(timeout: timeout) { completion in
                xpc_connection_send_message_with_reply(self.connection, message.underlying, nil) { reply in
                    do {
                        guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else {
                            throw ContainerizationError(
                                .interrupted,
                                message: XPCMessage(object: reply).errorKeyDescription() ?? "process service disconnected"
                            )
                        }
                        let response = XPCMessage(object: reply)
                        try response.error()
                        completion(.success(response))
                    } catch {
                        completion(.failure(error))
                    }
                }
            }
        } catch is AsyncReply.TimedOut {
            throw ContainerizationError(.timeout, message: "timed out waiting for the container process service")
        }
    }
}
