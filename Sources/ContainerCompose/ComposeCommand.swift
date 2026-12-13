// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

import ArgumentParser
import ContainerAPIClient
import ContainerPersistence
import ContainerizationError
import Foundation
import Logging
import SystemPackage

/// Parses host options and forwards the remaining arguments unchanged to Compose.
package struct ComposeCommand: AsyncParsableCommand {
    package static let configuration = CommandConfiguration(
        commandName: "compose",
        abstract: "Run Docker Compose inside a persistent container machine",
        usage: "container compose [--completions <bash|zsh|fish> | --install-path | --socket-path | <subcommand> ...]",
        discussion: """
            Compose arguments are forwarded to the Docker Compose CLI inside the
            shared machine. The machine remains running after `compose down`.

            EXAMPLES:
              container compose up -d
              container compose -f compose.yaml config
              container compose exec api sh
              container compose version
              container machine stop compose
              compose_socket="$(container compose --socket-path)" &&
                  export DOCKER_HOST="$compose_socket"
            """,
        version: ComposeVersion.current
    )

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Print a completion script for bash, zsh, or fish; cannot be combined with Compose arguments or --socket-path",
            valueName: "bash|zsh|fish"
        ),
        completion: .list(ComposeCompletionShell.allCases.map(\.rawValue))
    )
    var completions: ComposeCompletionShell? = nil

    @Flag(
        name: .long,
        help: "Print the host Docker endpoint, starting its forwarder if needed; cannot be combined with --completions or Compose arguments"
    )
    var socketPath = false

    // Started by --socket-path; runs the forwarder in the foreground.
    @Flag(name: .customLong("serve-socket"), help: .hidden)
    var serveSocket = false

    @Flag(name: .long, help: "Print the external plugin installation directory for the running container host")
    var installPath = false

    // Once capture starts, options belong to Compose or its guest command.
    // Do not inspect or reinterpret them as plugin options.
    @Argument(
        parsing: .captureForPassthrough,
        help: ArgumentHelp("Docker Compose subcommand and arguments", valueName: "subcommand")
    )
    var arguments: [String] = []

    package init() {}

    /// Handles a host request or propagates the guest command's exit status.
    ///
    /// - Throws: A validation or runtime error, or the forwarded command's exit code.
    package func run() async throws {
        try await run(compose: Self.runCompose)
    }

    func run(
        compose: ([String]) async throws -> Int32,
        publishSocket: () throws -> String = Self.publishSocket,
        serveSocket serve: () async throws -> Void = { try await ComposeForwarderService.serve() }
    ) async throws {
        if serveSocket {
            guard completions == nil, !socketPath, !installPath, arguments.isEmpty else {
                throw ValidationError("--serve-socket cannot be combined with other options or Compose arguments")
            }
            try await serve()
            return
        }
        if installPath {
            guard completions == nil, !socketPath, arguments.isEmpty else {
                throw ValidationError("--install-path cannot be combined with other options or Compose arguments")
            }
            let health = try await ClientHealthCheck.ping()
            print(health.installRoot.appendingPathComponent("libexec/container-plugins/compose").path)
            return
        }
        if let completions {
            guard !socketPath, arguments.isEmpty else {
                throw ValidationError("--completions cannot be combined with Compose arguments or --socket-path")
            }
            print(ComposeCompletionProvider.script(for: completions), terminator: "")
            return
        }

        if socketPath {
            guard arguments.isEmpty else {
                throw ValidationError("--socket-path cannot be combined with Compose arguments")
            }
            print(try publishSocket())
            return
        }

        throw ArgumentParser.ExitCode(try await compose(arguments))
    }

    /// Publishes the host endpoint without booting the guest.
    ///
    /// Startup failures also print the endpoint. Callers must check the exit status.
    ///
    /// - Throws: A launcher error if the socket could not be started.
    private static func publishSocket() throws -> String {
        let endpoint = ComposeSocketEndpoint()
        do {
            try ComposeSocketLauncher.ensureRunning(endpoint: endpoint)
        } catch {
            print(endpoint.dockerHost)
            throw error
        }
        return endpoint.dockerHost
    }

    private static func runCompose(arguments: [String]) async throws -> Int32 {
        LoggingSystem.bootstrap { label in StreamLogHandler.standardError(label: label) }
        let log = Logger(label: "container.compose")
        // The user command's guest context is settled here, once, before the
        // machine is touched: a directory outside the home mount fails
        // without booting anything, and machine readiness never depends on it.
        let environment = try ComposeEnvironment(
            hostEnvironment: ProcessInfo.processInfo.environment,
            homeDirectory: FilePath(FileManager.default.homeDirectoryForCurrentUser.path),
            currentDirectory: FilePath(FileManager.default.currentDirectoryPath)
        )
        // The forwarder also mirrors published ports onto localhost, so start
        // it for Compose users who never export DOCKER_HOST.
        do {
            try ComposeSocketLauncher.ensureRunning()
        } catch {
            log.warning("Docker socket forwarder is unavailable; localhost forwarding may be unavailable", metadata: ["error": "\(error)"])
        }
        let processRunner = ComposeProcessRunner()
        let manager = ComposeMachineManager(processRunner: processRunner)
        let snapshot = try await manager.ensureReady(log: log)
        // The machine may have just booted; let the forwarder watch its ports.
        ComposeSocketEndpoint().notifyForwarder()
        return try await processRunner.run(
            snapshot: snapshot,
            arguments: arguments,
            environment: environment,
            log: log
        )
    }
}
