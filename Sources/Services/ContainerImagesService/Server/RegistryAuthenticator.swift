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

import ContainerAPIClient
import ContainerPersistence
import ContainerizationError
import ContainerizationOCI
import Foundation
import Synchronization

/// Chooses registry credentials for an image operation.
///
/// Credentials from the environment win. The standard public init image is fetched anonymously
/// first, so a cold start does not depend on the Keychain. Every other reference looks up the
/// Keychain before the first request. A Keychain lookup that waits for user approval, which a
/// background service may never get, fails after `keychainTimeout` instead of blocking the request.
struct RegistryAuthenticator: Sendable {
    typealias KeychainLookup = @Sendable (_ host: String) throws -> Authentication?

    static let anonymousFirstRepositories: Set<String> = [VminitConfig.publicRepository]

    let environment: [String: String]
    let keychainTimeout: Duration
    let keychainLookup: KeychainLookup
    private let pendingLookups = PendingKeychainLookups()

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        keychainTimeout: Duration = .seconds(60),
        keychainLookup: @escaping KeychainLookup = Self.systemKeychainLookup
    ) {
        self.environment = environment
        self.keychainTimeout = keychainTimeout
        self.keychainLookup = keychainLookup
    }

    static let systemKeychainLookup: KeychainLookup = { host in
        do {
            return try KeychainHelper(securityDomain: Constants.keychainID).lookup(hostname: host)
        } catch let err as KeychainHelper.Error {
            guard case .keyNotFound = err else {
                throw ContainerizationError(.internalError, message: "error querying keychain for \(host)", cause: err)
            }
            return nil
        }
    }

    func withAuthentication<T>(
        ref: String,
        anonymousFirst: Bool = false,
        _ body: @Sendable @escaping (_ auth: Authentication?) async throws -> T?
    ) async throws -> T? {
        let reference = try Reference.parse(ref)
        guard let host = reference.resolvedDomain else {
            throw ContainerizationError(.invalidArgument, message: "no host specified in image reference: \(reference)")
        }
        if let authentication = authenticationFromEnv(host: host) {
            return try await body(authentication)
        }
        if anonymousFirst && Self.anonymousFirstRepositories.contains("\(host)/\(reference.path)") {
            do {
                return try await body(nil)
            } catch let err as RegistryClient.Error where Self.isAuthorizationFailure(err) {
                guard let authentication = try await lookupKeychain(host: host) else {
                    throw err
                }
                return try await body(authentication)
            }
        }

        let authentication = try await lookupKeychain(host: host)
        do {
            return try await body(authentication)
        } catch let err as RegistryClient.Error where Self.isAuthorizationFailure(err) && authentication == nil {
            throw ContainerizationError(.internalError, message: "\(String(describing: err)), no credentials found for host \(host)")
        }
    }

    private static func isAuthorizationFailure(_ err: RegistryClient.Error) -> Bool {
        guard case .invalidStatus(_, let status, _) = err else {
            return false
        }
        return status == .unauthorized || status == .forbidden
    }

    private func authenticationFromEnv(host: String) -> Authentication? {
        guard environment["CONTAINER_REGISTRY_HOST"] == host else {
            return nil
        }
        guard let user = environment["CONTAINER_REGISTRY_USER"], let password = environment["CONTAINER_REGISTRY_TOKEN"] else {
            return nil
        }
        return BasicAuthentication(username: user, password: password)
    }

    /// `SecItemCopyMatching` cannot be cancelled, so it runs on its own thread and the request
    /// stops waiting for it after the timeout. The thread ends when the Keychain prompt is answered.
    /// Requests for a host share the lookup in progress, so retries do not pile up blocked threads.
    private func lookupKeychain(host: String) async throws -> Authentication? {
        let pending = pendingLookups.lookup(host: host, keychainLookup)
        let timeout = keychainTimeout
        let result: Result<Authentication?, any Error> = await withCheckedContinuation { continuation in
            let resumed = ResumeFlag()
            let resume: @Sendable (Result<Authentication?, any Error>) -> Void = { result in
                if !resumed.value.exchange(true, ordering: .acquiringAndReleasing) {
                    continuation.resume(returning: result)
                }
            }
            Task {
                resume(await pending.result)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout.timeInterval) {
                resume(
                    .failure(
                        ContainerizationError(
                            .timeout,
                            message: """
                                the Keychain did not return the credentials for \(host) within \(timeout); \
                                it is probably waiting for approval to let this background service read them. \
                                Approve the Keychain dialog on the Mac's screen and retry, \
                                or set CONTAINER_REGISTRY_HOST, CONTAINER_REGISTRY_USER and CONTAINER_REGISTRY_TOKEN
                                """
                        )))
            }
        }
        return try result.get()
    }
}

private final class PendingKeychainLookups: Sendable {
    private let tasks = Mutex<[String: Task<Authentication?, any Error>]>([:])

    func lookup(host: String, _ keychainLookup: @escaping RegistryAuthenticator.KeychainLookup) -> Task<Authentication?, any Error> {
        tasks.withLock { tasks in
            if let task = tasks[host] {
                return task
            }
            let task = Task<Authentication?, any Error> {
                defer { self.tasks.withLock { _ = $0.removeValue(forKey: host) } }
                return try await withCheckedThrowingContinuation { continuation in
                    Thread.detachNewThread {
                        continuation.resume(with: Result { try keychainLookup(host) })
                    }
                }
            }
            tasks[host] = task
            return task
        }
    }
}

private final class ResumeFlag: Sendable {
    let value = Atomic<Bool>(false)
}

extension Duration {
    fileprivate var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
