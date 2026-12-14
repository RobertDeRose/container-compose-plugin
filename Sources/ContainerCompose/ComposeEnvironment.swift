// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

import ContainerResource
import ContainerizationError
import Foundation
import SystemPackage

/// Host-to-machine path and environment policy for the Compose process.
struct ComposeEnvironment: Sendable {
    let workingDirectory: String
    let variables: [String: String]

    static let innerDockerHost = "unix:///etc/docker/docker.sock"
    private static let linuxPath = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

    /// Guest environment shared by readiness probes, watchers and relays.
    static let guestDaemonEnvironment: [String: String] = [
        "DOCKER_HOST": innerDockerHost,
        "DOCKER_CONFIG": "/root/.docker",
        "HOME": "/root",
        "PATH": linuxPath,
    ]

    static func daemonProcess(executable: String, arguments: [String]) -> ProcessConfiguration {
        ProcessConfiguration(
            executable: executable,
            arguments: arguments,
            environment: guestDaemonEnvironment.map { "\($0.key)=\($0.value)" }.sorted()
        )
    }

    /// Builds the guest environment and process directory from one normalized path.
    ///
    /// - Throws: An invalid argument error outside the mounted home directory.
    init(hostEnvironment: [String: String], homeDirectory: FilePath, currentDirectory: FilePath) throws {
        let home = homeDirectory.lexicallyNormalized()
        let current = currentDirectory.lexicallyNormalized()
        guard current == home || current.starts(with: home) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "Compose working directory \(current) is outside the mounted host home \(home)"
            )
        }
        workingDirectory = current.string
        var environment = hostEnvironment
        // Compose runs as guest root. Keep host connection settings and the
        // macOS SSH agent out of that session.
        for key in ["DOCKER_CONTEXT", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH", "SSH_AUTH_SOCK", "GIT_SSH_COMMAND", "OLDPWD"] {
            environment.removeValue(forKey: key)
        }

        // Guest tools need the inner daemon and Linux executables, but Compose
        // resolves project paths relative to the user's mounted home.
        environment.merge(Self.guestDaemonEnvironment) { _, guest in guest }
        environment["HOME"] = home.string
        environment["PWD"] = workingDirectory
        environment["TMPDIR"] = "/tmp"
        environment["TMP"] = "/tmp"
        environment["TEMP"] = "/tmp"

        variables = environment
    }
}
