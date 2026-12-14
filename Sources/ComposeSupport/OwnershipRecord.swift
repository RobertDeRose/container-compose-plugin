// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Records the machine identity established on first boot.
///
/// The image and account fields detect configuration changes before boot.
/// The random token distinguishes guests with identical configurations.
package struct OwnershipRecord: Codable, Equatable, Sendable {
    package let machineID: String
    package let imageDigest: String
    package let username: String
    package let uid: UInt32
    package let gid: UInt32
    package let token: UUID

    /// Creates an identity with a fresh token unless restoring an existing one.
    package init(machineID: String, imageDigest: String, username: String, uid: UInt32, gid: UInt32, token: UUID = UUID()) {
        self.machineID = machineID
        self.imageDigest = imageDigest
        self.username = username
        self.uid = uid
        self.gid = gid
        self.token = token
    }

    /// Compares immutable machine fields.
    ///
    /// The caller checks the guest marker separately.
    package func matches(machineID: String, imageDigest: String, username: String, uid: UInt32, gid: UInt32) -> Bool {
        self.machineID == machineID && self.imageDigest == imageDigest && self.username == username
            && self.uid == uid && self.gid == gid
    }

    /// The lowercase UUID string stored in the guest marker.
    package var guestToken: String { token.uuidString.lowercased() }
}

/// Stores a machine identity under the container service's application root.
package struct OwnershipStore: Sendable {
    /// The directory shared with the machine initialization lock.
    package let directory: URL
    package var file: URL { directory.appendingPathComponent("machine.json") }

    /// Locates the state directory without creating it.
    ///
    /// - Parameter appRoot: The application root reported by the running service.
    package init(appRoot: URL) {
        directory = appRoot.appendingPathComponent("plugin-state/compose", isDirectory: true)
    }

    /// Loads the machine identity recorded by the plugin.
    ///
    /// - Returns: The stored identity, or `nil` if the record is absent.
    /// - Throws: A read or decoding error if the record cannot be loaded.
    package func load() throws -> OwnershipRecord? {
        do {
            return try JSONDecoder().decode(OwnershipRecord.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    /// Saves the initial identity while the caller holds the initialization lock.
    ///
    /// - Throws: An encoding or filesystem error, including an existing record.
    ///   A permissions error can occur after the file has been written.
    package func saveNew(_ record: OwnershipRecord) throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let data = try JSONEncoder().encode(record)
        try data.write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
