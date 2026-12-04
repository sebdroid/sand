import Foundation

actor GitHubCredentialCache {
    static let refreshMargin: TimeInterval = 300

    struct Scope: Hashable, Sendable {
        let apiURL: String
        let app: GitHubApp
        let organization: String
        let repository: String?

        init(apiURL: String, app: GitHubApp, organization: String, repository: String?) {
            self.apiURL = apiURL
            self.app = app
            self.organization = organization.lowercased()
            self.repository = repository?.lowercased()
        }
    }

    struct Installation: Hashable, Sendable {
        let apiURL: String
        let app: GitHubApp
        let id: Int
    }

    struct AccessToken: Sendable {
        let value: String
        let expiresAt: Date?
    }

    private let now: @Sendable () -> Date
    private var installationIDs: [Scope: Int] = [:]
    private var tokens: [Installation: AccessToken] = [:]
    private var pendingLookups: [Scope: Task<Int, Error>] = [:]
    private var pendingMints: [Installation: Task<AccessToken, Error>] = [:]

    init(now: @escaping @Sendable () -> Date = Date.init) {
        self.now = now
    }

    func installationID(for scope: Scope, lookup: @escaping @Sendable () async throws -> Int) async throws -> Int {
        if let id = installationIDs[scope] {
            return id
        }
        if let pending = pendingLookups[scope] {
            return try await pending.value
        }
        let task = Task { try await lookup() }
        pendingLookups[scope] = task
        defer { pendingLookups[scope] = nil }
        let id = try await task.value
        installationIDs[scope] = id
        return id
    }

    func accessToken(for installation: Installation, mint: @escaping @Sendable () async throws -> AccessToken) async throws -> String {
        if let token = tokens[installation], isFresh(token) {
            return token.value
        }
        tokens[installation] = nil
        if let pending = pendingMints[installation] {
            return try await pending.value.value
        }
        let task = Task { try await mint() }
        pendingMints[installation] = task
        defer { pendingMints[installation] = nil }
        let token = try await task.value
        if isFresh(token) {
            tokens[installation] = token
        }
        return token.value
    }

    func dropToken(_ value: String) {
        tokens = tokens.filter { $0.value.value != value }
    }

    func dropInstallation(_ installation: Installation) {
        tokens[installation] = nil
        installationIDs = installationIDs.filter { scope, id in
            !(scope.apiURL == installation.apiURL && scope.app == installation.app && id == installation.id)
        }
    }

    private func isFresh(_ token: AccessToken) -> Bool {
        guard let expiresAt = token.expiresAt else {
            return false
        }
        return expiresAt.timeIntervalSince(now()) > Self.refreshMargin
    }
}
