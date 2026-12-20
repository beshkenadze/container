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
import Testing

@testable import SocketForwarder

struct BackendConnectFailureTest {
    private let server = try! SocketAddress(ipAddress: "192.168.64.7", port: 6443)

    @Test func recognizesHostUnreachable() {
        #expect(BackendConnectFailure.isHostUnreachable(IOError(errnoCode: EHOSTUNREACH, reason: "connect")))
        #expect(!BackendConnectFailure.isHostUnreachable(IOError(errnoCode: ECONNREFUSED, reason: "connect")))
    }

    @Test func namesLocalNetworkPrivacyOnlyWhenTheSystemReportsIt() {
        let error = IOError(errnoCode: EHOSTUNREACH, reason: "connect")
        let denied = BackendConnectFailure.message(for: error, server: server, localNetworkDenied: true)
        #expect(denied.contains("192.168.64.7"))
        #expect(denied.contains("Local Network"))
        let other = BackendConnectFailure.message(for: error, server: server, localNetworkDenied: false)
        #expect(other.hasPrefix("backend - connect failed:"))
        #expect(!other.contains("Local Network"))
    }

    @Test func reachableListenerIsNotReportedAsDenied() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let listener = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let address = try #require(listener.localAddress)
        let clock = ContinuousClock()
        let start = clock.now
        #expect(await BackendConnectFailure.localNetworkDenied(server: address, timeout: 10) == false)
        #expect(clock.now - start < .seconds(5))
        try await listener.close()
        try await group.shutdownGracefully()
    }
}
