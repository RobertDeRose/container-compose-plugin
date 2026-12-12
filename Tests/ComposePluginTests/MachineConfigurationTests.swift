// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

import ContainerAPIClient
import ContainerPersistence
import ContainerResource
import ContainerVersion
import ContainerizationError
import ContainerizationOCI
import Foundation
import MachineAPIClient
import SystemPackage
import Testing

@testable import ContainerCompose

struct MachineConfigurationTests {
    @Test
    func composeConfigurationUsesDaemonRoots() throws {
        let health = try JSONDecoder().decode(
            SystemHealth.self,
            from: Data(
                #"{"appRoot":"/tmp/app","installRoot":"/tmp/install","logRoot":null,"apiServerVersion":"test","apiServerCommit":"test","apiServerBuild":"debug","apiServerAppName":"test"}"#
                    .utf8)
        )
        let files = ComposeMachineManager.configurationFiles(for: health)
        #expect(
            files.map(\.string) == [
                "/tmp/app/config/config.toml",
                "/tmp/install/etc/container/config.toml",
            ])
    }

    @Test
    func idleShutdownSecondsDecodeFromConfiguration() throws {
        let data = Data(#"{"idle-shutdown-seconds":600}"#.utf8)
        let configuration = try JSONDecoder().decode(ComposeIdleConfiguration.self, from: data)
        #expect(configuration.idleShutdownSeconds == 600)
    }

    @Test(arguments: ["cpus = 0", "memory = \"128mb\"", "memory = \"invalid\""])
    func reuseReadsTheIdlePolicyIndependentlyOfCreationDefaults(setting: String) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).toml")
        defer { try? FileManager.default.removeItem(at: file) }
        try "[plugin.compose]\n\(setting)\nidle-shutdown-seconds = 45\n".write(to: file, atomically: true, encoding: .utf8)
        let paths = [FilePath(file.path)]
        let policy: ComposeIdleConfiguration = try await ConfigurationLoader.loadForPlugin(configurationFiles: paths)
        #expect(policy.idleShutdownSeconds == 45)
        await #expect(throws: ContainerizationError.self) {
            let _: ComposeConfiguration = try await ConfigurationLoader.loadForPlugin(configurationFiles: paths)
        }
    }

    @Test
    func onlyCreationValidatesTheImageOverride() throws {
        let configuration = try MachineConfiguration(
            id: "compose",
            image: ImageDescription(
                reference: ComposeConfiguration.defaultImage,
                descriptor: .init(mediaType: "application/vnd.oci.image.manifest.v1+json", digest: "sha256:\(String(repeating: "a", count: 64))", size: 1)
            ),
            platform: .init(arch: "arm64", os: "linux"),
            userSetup: .init(username: "test", uid: 501, gid: 20)
        )
        let defaults = ComposeConfiguration()
        let snapshot = MachineSnapshot(
            configuration: configuration, status: .stopped,
            bootConfig: try MachineConfig(cpus: defaults.cpus, memory: defaults.memory, homeMount: .rw, virtualization: false, kernelPath: nil)
        )
        let record = ComposeMachineOwnership.record(for: snapshot)
        let plan = ComposeMachineManager.plan
        #expect(try plan(snapshot, record, "not a reference") == .reuse(record))
        #expect(try plan(nil, nil, nil) == .create(ComposeConfiguration.defaultImage))
        #expect(throws: ContainerizationError.self) { try plan(nil, nil, "not a reference") }
        #expect(throws: ContainerizationError.self) { try plan(snapshot, nil, nil) }
        #expect(throws: ContainerizationError.self) { try plan(nil, record, nil) }
    }

    @Test
    func defaultComposeImageIsAccepted() {
        // Pinned by digest so every new machine gets the image CI published.
        #expect(ComposeConfiguration.defaultImage.hasPrefix("ghcr.io/robertderose/container-compose-machine@sha256:"))
        #expect(ComposeConfiguration.isValidImage(ComposeConfiguration.defaultImage))
    }

    @Test
    func customComposeImageReferenceIsAccepted() {
        #expect(ComposeConfiguration.isValidImage("registry.example/compose-machine:dev"))
        #expect(ComposeConfiguration.isValidImage("registry.example/compose-machine@sha256:\(String(repeating: "a", count: 64))"))
        #expect(!ComposeConfiguration.isValidImage("not a reference"))
    }

    @Test
    func emptyComposeImageIsRejected() {
        #expect(!ComposeConfiguration.isValidImage(""))
    }

    @Test(arguments: [0, -1])
    func invalidCPUCountsAreRejected(cpus: Int) {
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(ComposeConfiguration.self, from: Data("{\"cpus\":\(cpus)}".utf8))
        }
    }

    @Test
    func invalidIdleTimeoutIsRejected() {
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(ComposeIdleConfiguration.self, from: Data(#"{"idle-shutdown-seconds":-1}"#.utf8))
        }
    }

}
