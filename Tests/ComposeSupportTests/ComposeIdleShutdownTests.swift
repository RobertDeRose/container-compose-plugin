// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing

@Suite("Compose idle shutdown")
struct ComposeIdleShutdownTests {
    @Test
    func disabledByDefault() throws {
        #expect(try runScript(timeout: "0").isEmpty)
    }

    @Test
    func powersOffAfterTenMinutesWithoutContainers() throws {
        #expect(try runScript() == "600 poweroff --no-wall\n")
    }

    @Test(arguments: ["container", "client", "daemon-error", "socket-error", "final-client", "final-container", "final-daemon-error"])
    func activityOrAnInconclusiveProbeResetsTheEntireTimer(scenario: String) throws {
        // Activity at 600s clears the timer. The next clean sample at
        // 1200s starts a new interval, so poweroff is first valid at 1800s.
        #expect(try runScript(scenario: scenario) == "1800 poweroff --no-wall\n")
    }

    private func runScript(scenario: String = "idle", timeout: String = "600") throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let script = root.appendingPathComponent("machine-image/container-compose-idle-shutdown")
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("compose-idle-shutdown-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        // Source the unmodified watcher so fake sleep can advance the same
        // shell's clock and abort a broken loop without leaving a child behind.
        let fixture = temp.appendingPathComponent("fixture.sh")
        let harness = #"""
            tick=0
            clock() { echo "$tick"; }
            advance() {
                tick=$((tick + 600))
                [ "$tick" -le 1800 ] || exit 42
            }
            record() { printf '%s %s\n' "$tick" "$*" >> "$LOG"; }
            probe() {
                sockets=$COMPOSE_IDLE_SHUTDOWN_UNIX_SOCKETS_FILE
                : > "$sockets"
                [ "$tick" = 600 ] || return 0
                # Docker runs in a subshell. Remember a second probe at
                # the same tick across command substitutions.
                phase=
                if [ -f "$SEEN" ]; then phase=final-; fi
                : > "$SEEN"
                case "$SCENARIO" in
                    "$phase"container) echo container-id ;;
                    "$phase"client) printf '00000000: 00000003 00000000 00000000 0001 03 123 /etc/docker/docker.sock\n' > "$sockets" ;;
                    "$phase"daemon-error) return 1 ;;
                    socket-error) rm "$sockets" ;;
                esac
                return 0
            }
            . "$WATCHER"
            """#
        try Data(harness.utf8).write(to: fixture)
        let log = temp.appendingPathComponent("systemctl.log")
        try Data().write(to: log)
        let environment = [
            "PATH": "/usr/bin:/bin",
            "WATCHER": script.path,
            "LOG": log.path,
            "SCENARIO": scenario,
            "SEEN": temp.appendingPathComponent("seen").path,
            "COMPOSE_IDLE_SHUTDOWN_DOCKER_BIN": "probe",
            "COMPOSE_IDLE_SHUTDOWN_DATE_BIN": "clock",
            "COMPOSE_IDLE_SHUTDOWN_UNIX_SOCKETS_FILE": temp.appendingPathComponent("unix").path,
            "COMPOSE_IDLE_SHUTDOWN_SYSTEMCTL_BIN": "record",
            "COMPOSE_IDLE_SHUTDOWN_SLEEP_BIN": "advance",
            "COMPOSE_IDLE_SHUTDOWN_IDLE_SECONDS": timeout,
        ]
        let status = try runShell(fixture.path, environment: environment)
        try #require(status == 0)
        return try String(contentsOf: log, encoding: .utf8)
    }

    /// Runs the script with `/bin/sh` and returns its exit code, or -1 if a signal ended it.
    ///
    /// On macOS the plugin tests run in this process, and Foundation's `Process`
    /// passes every inheritable descriptor to its child, so a socket one of them has
    /// just accepted could stay open in the shell. The child gets only stdio from
    /// /dev/null instead.
    private func runShell(_ path: String, environment: [String: String]) throws -> Int32 {
        #if os(macOS)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", O_RDWR, 0)
        }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

        let argv: [UnsafeMutablePointer<CChar>?] = (["/bin/sh", path] as [String]).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv + envp {
                free(pointer)
            }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, "/bin/sh", &actions, &attributes, argv, envp)
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO)
        }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        return status & 0x7f == 0 ? (status >> 8) & 0xff : -1
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [path]
        process.environment = environment
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
        #endif
    }
}
