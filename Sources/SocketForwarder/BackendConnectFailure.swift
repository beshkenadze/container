//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the container project authors.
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

import Foundation
import NIOCore
import NIOPosix
import Network
import Synchronization

/// Explains why the forwarder could not reach the container.
///
/// A launchd agent without macOS Local Network permission gets `EHOSTUNREACH` for the container's
/// address, which looks like a routing fault. Network.framework reports the real reason: the path
/// is unsatisfied with `localNetworkDenied` (TN3179).
enum BackendConnectFailure {
    static let localNetworkDeniedMessage =
        "macOS Local Network privacy denied this process access to the container network. "
        + "Allow container-runtime-linux in System Settings > Privacy & Security > Local Network"

    static func isHostUnreachable(_ error: any Error) -> Bool {
        if let error = error as? IOError {
            return error.errnoCode == EHOSTUNREACH
        }
        if let error = error as? NIOConnectionError {
            return error.connectionErrors.contains { isHostUnreachable($0.error) }
        }
        return false
    }

    static func message(for error: any Error, server: SocketAddress, localNetworkDenied: Bool) -> String {
        guard localNetworkDenied else {
            return "backend - connect failed: \(error)"
        }
        return "backend - connect to \(server) failed: \(localNetworkDeniedMessage)"
    }

    /// Asks Network.framework whether Local Network privacy blocks the path to `server`.
    static func localNetworkDenied(server: SocketAddress, timeout: TimeInterval = 2) async -> Bool {
        guard let host = server.ipAddress, let rawPort = server.port, let port = NWEndpoint.Port(rawValue: UInt16(rawPort)) else {
            return false
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let queue = DispatchQueue(label: "com.apple.container.socketforwarder.local-network-probe")
        return await withCheckedContinuation { continuation in
            let finished = FinishFlag()
            let finish: @Sendable () -> Void = {
                guard !finished.value.exchange(true, ordering: .acquiringAndReleasing) else { return }
                let denied = connection.currentPath?.unsatisfiedReason == .localNetworkDenied
                connection.cancel()
                continuation.resume(returning: denied)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready, .waiting, .failed: finish()
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout, execute: finish)
        }
    }
}

private final class FinishFlag: Sendable {
    let value = Atomic<Bool>(false)
}
