// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

import ContainerizationError
import Foundation
import SystemPackage
import Testing

@testable import ContainerCompose

@Suite("Compose environment")
struct ComposeEnvironmentTests {
    @Test
    func hostSSHAgentIsNotForwardedToComposeEnvironment() throws {
        let environment = try ComposeEnvironment(
            hostEnvironment: [
                "SSH_AUTH_SOCK": "/private/tmp/agent.sock",
                "GIT_SSH_COMMAND": "ssh -A",
                "PATH": "/host/bin",
            ],
            homeDirectory: FilePath("/Users/tester"),
            currentDirectory: FilePath("/Users/tester/project")
        )
        #expect(environment.variables["SSH_AUTH_SOCK"] == nil)
        #expect(environment.variables["GIT_SSH_COMMAND"] == nil)
        #expect(environment.variables["PATH"] != "/host/bin")
    }

    @Test
    func composeHelpUsesHostCommandAndSubcommandArgument() {
        #expect(
            ComposeCommand.usageString(for: ComposeCommand.self)
                == "container compose [--completions <bash|zsh|fish> | --install-path | --socket-path | <subcommand> ...]"
        )
    }

    @Test
    func workingDirectoryMustBeVisibleInMachine() throws {
        let cwd = try ComposeEnvironment(
            hostEnvironment: [:],
            homeDirectory: FilePath("/Users/tester"),
            currentDirectory: FilePath("/Users/tester/other/../project")
        )

        #expect(cwd.workingDirectory == "/Users/tester/project")
        #expect(cwd.variables["PWD"] == cwd.workingDirectory)
    }

    @Test
    func workingDirectoryOutsideHomeIsRejected() {
        #expect(throws: ContainerizationError.self) {
            _ = try ComposeEnvironment(
                hostEnvironment: [:],
                homeDirectory: FilePath("/Users/tester"),
                currentDirectory: FilePath("/private/tmp/project")
            )
        }
    }

    @Test
    func environmentUsesInnerDockerEndpointAndPreservesComposeValues() throws {
        let environment = try ComposeEnvironment(
            hostEnvironment: [
                "COMPOSE_PROJECT_NAME": "demo",
                "DOCKER_HOST": "unix:///host/docker.sock",
                "DOCKER_CONTEXT": "desktop-linux",
                "DOCKER_TLS_VERIFY": "1",
                "DOCKER_CONFIG": "/Users/tester/.docker",
                "SSH_AUTH_SOCK": "/private/tmp/agent.sock",
                "TMPDIR": "/var/folders/host",
                "USER_SETTING": "kept",
            ],
            homeDirectory: FilePath("/Users/tester"),
            currentDirectory: FilePath("/Users/tester/project")
        )

        #expect(environment.variables["COMPOSE_PROJECT_NAME"] == "demo")
        #expect(environment.variables["USER_SETTING"] == "kept")
        #expect(environment.variables["DOCKER_HOST"] == "unix:///etc/docker/docker.sock")
        #expect(environment.variables["DOCKER_CONTEXT"] == nil)
        #expect(environment.variables["DOCKER_TLS_VERIFY"] == nil)
        #expect(environment.variables["DOCKER_CONFIG"] == "/root/.docker")
        #expect(environment.variables["SSH_AUTH_SOCK"] == nil)
        #expect(environment.variables["TMPDIR"] == "/tmp")
        #expect(environment.variables["HOME"] == "/Users/tester")
        #expect(environment.variables["PWD"] == "/Users/tester/project")
    }
}
