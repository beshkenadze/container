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

import ContainerPersistence
import ContainerizationError
import ContainerizationOCI
import Foundation
import NIOHTTP1
import Synchronization
import Testing

@testable import ContainerImagesService

@Suite("RegistryAuthenticator")
struct RegistryAuthenticatorTests {
    private final class Recorder: Sendable {
        let lookups = Mutex<[String]>([])
        let attempts = Mutex<[String?]>([])

        func record(_ auth: Authentication?) async throws {
            let token = try await auth?.token()
            attempts.withLock { $0.append(token) }
        }
    }

    private struct StoredCredentials: Authentication {
        func token() async throws -> String { "keychain-user" }
    }

    private static let vminit = "\(VminitConfig.publicRepository):0.60.1"
    private static let stored = StoredCredentials()

    private static func authenticator(
        _ recorder: Recorder,
        environment: [String: String] = [:],
        timeout: Duration = .seconds(5),
        lookup: @escaping @Sendable (String) throws -> Authentication? = { _ in stored }
    ) -> RegistryAuthenticator {
        RegistryAuthenticator(environment: environment, keychainTimeout: timeout) { host in
            recorder.lookups.withLock { $0.append(host) }
            return try lookup(host)
        }
    }

    private static let unauthorized = RegistryClient.Error.invalidStatus(url: "https://ghcr.io/v2/", .unauthorized)

    @Test func publicVminitPullSucceedsWithoutKeychain() async throws {
        let recorder = Recorder()
        let result = try await Self.authenticator(recorder).withAuthentication(ref: Self.vminit, anonymousFirst: true) { auth in
            try await recorder.record(auth)
            return "pulled"
        }
        #expect(result == "pulled")
        #expect(recorder.lookups.withLock { $0 }.isEmpty)
        #expect(recorder.attempts.withLock { $0 } == [nil])
    }

    @Test func publicVminitRetriesWithKeychainCredentialsOnUnauthorized() async throws {
        let recorder = Recorder()
        let result = try await Self.authenticator(recorder).withAuthentication(ref: Self.vminit, anonymousFirst: true) { auth in
            try await recorder.record(auth)
            guard auth != nil else { throw Self.unauthorized }
            return "pulled"
        }
        #expect(result == "pulled")
        #expect(recorder.lookups.withLock { $0 } == ["ghcr.io"])
        #expect(recorder.attempts.withLock { $0 } == [nil, "keychain-user"])
    }

    @Test func publicVminitWithoutStoredCredentialsKeepsRegistryError() async throws {
        let recorder = Recorder()
        await #expect(throws: RegistryClient.Error.self) {
            try await Self.authenticator(recorder, lookup: { _ in nil }).withAuthentication(ref: Self.vminit, anonymousFirst: true) { auth -> String? in
                try await recorder.record(auth)
                throw Self.unauthorized
            }
        }
        #expect(recorder.lookups.withLock { $0 } == ["ghcr.io"])
        #expect(recorder.attempts.withLock { $0 } == [nil])
    }

    @Test func privateRegistryLooksUpKeychainBeforeTheFirstRequest() async throws {
        let recorder = Recorder()
        let result = try await Self.authenticator(recorder).withAuthentication(ref: "registry.example.com/team/app:1", anonymousFirst: true) { auth in
            try await recorder.record(auth)
            return "pulled"
        }
        #expect(result == "pulled")
        #expect(recorder.lookups.withLock { $0 } == ["registry.example.com"])
        #expect(recorder.attempts.withLock { $0 } == ["keychain-user"])
    }

    @Test func otherGhcrRepositoryIsNotAnonymousFirst() async throws {
        let recorder = Recorder()
        _ = try await Self.authenticator(recorder).withAuthentication(ref: "ghcr.io/apple/private:1", anonymousFirst: true) { auth in
            try await recorder.record(auth)
            return "pulled"
        }
        #expect(recorder.attempts.withLock { $0 } == ["keychain-user"])
    }

    @Test func pushOfVminitUsesKeychainFirst() async throws {
        let recorder = Recorder()
        _ = try await Self.authenticator(recorder).withAuthentication(ref: Self.vminit) { auth in
            try await recorder.record(auth)
            return "pushed"
        }
        #expect(recorder.attempts.withLock { $0 } == ["keychain-user"])
    }

    @Test func environmentCredentialsWinWithoutKeychain() async throws {
        let recorder = Recorder()
        let environment = [
            "CONTAINER_REGISTRY_HOST": "ghcr.io",
            "CONTAINER_REGISTRY_USER": "env-user",
            "CONTAINER_REGISTRY_TOKEN": "env-token",
        ]
        _ = try await Self.authenticator(recorder, environment: environment).withAuthentication(ref: Self.vminit, anonymousFirst: true) { auth in
            try await recorder.record(auth)
            return "pulled"
        }
        #expect(recorder.lookups.withLock { $0 }.isEmpty)
        let expected = try await BasicAuthentication(username: "env-user", password: "env-token").token()
        #expect(recorder.attempts.withLock { $0 } == [expected])
    }

    @Test func privateRegistryWithoutCredentialsReportsMissingCredentials() async throws {
        let recorder = Recorder()
        do {
            _ = try await Self.authenticator(recorder, lookup: { _ in nil }).withAuthentication(ref: "registry.example.com/team/app:1") { _ -> String? in
                throw Self.unauthorized
            }
            Issue.record("expected error")
        } catch let error as ContainerizationError {
            #expect(error.message.contains("no credentials found for host registry.example.com"))
        }
    }

    @Test func keychainWaitingForApprovalFailsInsteadOfHanging() async throws {
        let recorder = Recorder()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await Self.authenticator(
                recorder, timeout: .milliseconds(200),
                lookup: { _ in
                    release.wait()
                    return Self.stored
                }
            ).withAuthentication(ref: "registry.example.com/team/app:1") { auth -> String? in
                try await recorder.record(auth)
                return "pulled"
            }
            Issue.record("expected timeout")
        } catch let error as ContainerizationError {
            #expect(error.code == .timeout)
            #expect(error.message.contains("registry.example.com"))
        }
        #expect(clock.now - start < .seconds(5))
        #expect(recorder.attempts.withLock { $0 }.isEmpty)
    }

    @Test func requestsWaitingForTheSameHostShareOneKeychainLookup() async throws {
        let recorder = Recorder()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let authenticator = Self.authenticator(
            recorder, timeout: .milliseconds(200),
            lookup: { _ in
                release.wait()
                return Self.stored
            })
        for _ in 0..<3 {
            await #expect(throws: ContainerizationError.self) {
                try await authenticator.withAuthentication(ref: "registry.example.com/team/app:1") { _ in "pulled" }
            }
        }
        #expect(recorder.lookups.withLock { $0 } == ["registry.example.com"])
    }
}
