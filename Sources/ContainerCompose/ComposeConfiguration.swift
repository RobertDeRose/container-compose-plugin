// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

import ContainerPersistence
import ContainerizationOCI
import Foundation

/// Machine defaults decoded only when creating a new guest.
struct ComposeConfiguration: LoadablePluginConfiguration {
    static let pluginId = "compose"
    /// Built from `machine-image/` by the Machine image workflow.
    ///
    /// Update this pin after the workflow publishes a changed image.
    static let defaultImage =
        "ghcr.io/robertderose/container-compose-machine@sha256:b96b54e91fd3213fc4a3cfe1e8c7b697146056177a046c82eaa1850d60e8c6dd"

    static func isValidImage(_ image: String) -> Bool {
        guard !image.isEmpty else { return false }
        return (try? Reference.parse(image)) != nil
    }

    static let defaultCPUs = 4
    static let defaultMemory = "4gb"

    var cpus: Int
    var memory: MemorySize

    init() {
        self.cpus = Self.defaultCPUs
        guard let memory = try? MemorySize(Self.defaultMemory) else {
            preconditionFailure("Invalid built-in Compose memory size")
        }
        self.memory = memory
    }

    private enum CodingKeys: String, CodingKey {
        case cpus
        case memory
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self()
        self.cpus = try container.decodeIfPresent(Int.self, forKey: .cpus) ?? defaults.cpus
        self.memory = try container.decodeIfPresent(MemorySize.self, forKey: .memory) ?? defaults.memory
        guard cpus > 0 else {
            throw DecodingError.dataCorruptedError(forKey: .cpus, in: container, debugDescription: "cpus must be positive")
        }
        guard memory.toUInt64(unit: .bytes) >= 1024 * 1024 * 1024 else {
            throw DecodingError.dataCorruptedError(forKey: .memory, in: container, debugDescription: "memory must be at least 1gb")
        }
    }
}

/// Idle policy applied to both new and existing machines.
struct ComposeIdleConfiguration: LoadablePluginConfiguration {
    static let pluginId = ComposeConfiguration.pluginId
    let idleShutdownSeconds: Int

    init() {
        idleShutdownSeconds = 0
    }

    private enum CodingKeys: String, CodingKey {
        case idleShutdownSeconds = "idle-shutdown-seconds"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        idleShutdownSeconds = try container.decodeIfPresent(Int.self, forKey: .idleShutdownSeconds) ?? Self().idleShutdownSeconds
        if idleShutdownSeconds < 0 {
            throw DecodingError.dataCorruptedError(
                forKey: .idleShutdownSeconds,
                in: container,
                debugDescription: "idle-shutdown-seconds must not be negative"
            )
        }
    }
}
