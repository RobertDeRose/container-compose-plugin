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

import ContainerizationOS
import Darwin
import Foundation

/// Nonblocking I/O shared by forwarded commands and guest relays.
struct ComposeOSFile: Sendable {
    private let fd: Int32

    init(fd: Int32) {
        self.fd = fd
    }

    /// Returns whether this call enabled nonblocking I/O.
    func makeNonBlocking() throws -> Bool {
        let flags = fcntl(fd, F_GETFL)
        guard flags != -1 else {
            throw POSIXError.fromErrno()
        }

        guard flags & O_NONBLOCK == 0 else { return false }
        if fcntl(fd, F_SETFL, flags | O_NONBLOCK) == -1 {
            throw POSIXError.fromErrno()
        }
        return true
    }

    /// Preserve any other flags changed by a launcher sharing this descriptor.
    func restoreBlockingMode() {
        let flags = fcntl(fd, F_GETFL)
        guard flags != -1 else { return }
        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
    }

    enum PumpEnd: Equatable {
        case endOfInput
        case readFailed
        case writeFailed
        case cancelled
    }

    /// Copies bytes until EOF, an I/O error or closure of the wake pipe.
    ///
    /// Interruptible copies require nonblocking descriptors. Omit the wake
    /// pipe only for blocking copies.
    static func pump(from source: Int32, to destination: Int32, wake: Int32 = -1) -> PumpEnd {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            guard ready(source, for: POLLIN, wake: wake) else { return .cancelled }
            let count = buffer.withUnsafeMutableBytes { read(source, $0.baseAddress, $0.count) }
            if count == 0 { return .endOfInput }
            if count < 0 {
                if errno == EINTR || (wake >= 0 && errno == EAGAIN) { continue }
                return .readFailed
            }
            var offset = 0
            while offset < count {
                guard ready(destination, for: POLLOUT, wake: wake) else { return .cancelled }
                let written = buffer.withUnsafeBytes { bytes -> Int in
                    guard let base = bytes.baseAddress else { return -1 }
                    return write(destination, base + offset, count - offset)
                }
                if written < 0, errno == EINTR || (wake >= 0 && errno == EAGAIN) { continue }
                guard written > 0 else { return .writeFailed }
                offset += written
            }
        }
    }

    private static func ready(_ fd: Int32, for event: Int32, wake: Int32) -> Bool {
        guard wake >= 0 else { return true }
        var descriptors = [
            pollfd(fd: fd, events: Int16(event), revents: 0),
            pollfd(fd: wake, events: Int16(POLLIN), revents: 0),
        ]
        while true {
            let count = poll(&descriptors, 2, -1)
            if count < 0, errno == EINTR { continue }
            return count > 0 && descriptors[1].revents == 0
        }
    }
}
