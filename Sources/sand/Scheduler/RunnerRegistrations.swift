import Foundation

enum DeleteAnswer: Sendable, Equatable {
    case deleted
    case notFound
    case busy(String)
    case held(Hold)
    case failed(String)
}

enum RunnerCheck: Sendable, Equatable {
    case gone
    case exists
    case held(Hold)
    case failed(String)
}

enum NameLookup: Sendable, Equatable {
    case none
    case found([Int])
    case held(Hold)
    case failed(String)
}

enum RegistrationAnswer: Sendable, Equatable {
    case registered(JITRunner)
    case nameTaken
    case held(Hold)
    case heldBeforeSending(Hold)
    case failed(String)
}

struct RecordedRegistration: Codable, Sendable, Equatable {
    let apiURL: String
    let app: GitHubApp
    let scope: RunnerScope
    let runnerName: String
    let runnerId: Int?
}

protocol RunnerRegistrations: Sendable {
    func register(apiURL: String, app: GitHubApp, scope: RunnerScope, name: String, labels: [String], runnerGroup: String?) async -> RegistrationAnswer
    func delete(_ registration: RecordedRegistration) async -> DeleteAnswer
    func check(_ registration: RecordedRegistration) async -> RunnerCheck
    func find(_ registration: RecordedRegistration) async -> NameLookup
}

struct RegistrationApp: Sendable {
    let host: GitHubHost
    let auth: GitHubAuthenticating
    var log: (@Sendable (LogLevel, String) -> Void)? = nil
}

// One GitHubService per API URL, App and scope, sharing the credential cache and holds with the demand
// clients, so polling and registration use one token per installation and one view of the limits.
actor GitHubRegistrations: RunnerRegistrations {
    private struct AppKey: Hashable {
        let apiURL: String
        let app: GitHubApp
    }

    private struct ServiceKey: Hashable {
        let app: AppKey
        let scope: RunnerScope
    }

    private let apps: [AppKey: RegistrationApp]
    private let session: URLSessionProtocol
    private let credentials: GitHubCredentialCache
    private let holds: GitHubHolds
    private var services: [ServiceKey: GitHubService] = [:]

    // The session is the demand session, so no URL cache can answer a runner lookup.
    init(apps: [RegistrationApp], session: URLSessionProtocol, credentials: GitHubCredentialCache, holds: GitHubHolds) {
        self.apps = Dictionary(apps.map { (AppKey(apiURL: $0.host.apiURL, app: $0.auth.app), $0) }, uniquingKeysWith: { first, _ in first })
        self.session = session
        self.credentials = credentials
        self.holds = holds
    }

    func register(apiURL: String, app: GitHubApp, scope: RunnerScope, name: String, labels: [String], runnerGroup: String?) async -> RegistrationAnswer {
        guard let service = service(apiURL: apiURL, app: app, scope: scope) else {
            return .failed(Self.unknownApp(apiURL: apiURL, app: app))
        }
        do {
            return .registered(try await service.jitRunner(name: name, labels: labels, runnerGroup: runnerGroup))
        } catch GitHubServiceError.httpError(status: 409, _, _) {
            return .nameTaken
        } catch GitHubServiceError.held(let hold) {
            return .held(hold)
        } catch GitHubServiceError.heldBeforeSending(let hold) {
            return .heldBeforeSending(hold)
        } catch {
            return .failed("the registration of \(name) failed: \(error.localizedDescription)")
        }
    }

    func delete(_ registration: RecordedRegistration) async -> DeleteAnswer {
        guard let id = registration.runnerId else {
            return .failed("runner \(registration.runnerName) has no recorded id")
        }
        guard let service = service(for: registration) else {
            return .failed(Self.unknownApp(apiURL: registration.apiURL, app: registration.app))
        }
        return await service.deleteRunner(id: id)
    }

    func check(_ registration: RecordedRegistration) async -> RunnerCheck {
        guard let id = registration.runnerId else {
            return .failed("runner \(registration.runnerName) has no recorded id")
        }
        guard let service = service(for: registration) else {
            return .failed(Self.unknownApp(apiURL: registration.apiURL, app: registration.app))
        }
        return await service.runner(id: id)
    }

    func find(_ registration: RecordedRegistration) async -> NameLookup {
        guard let service = service(for: registration) else {
            return .failed(Self.unknownApp(apiURL: registration.apiURL, app: registration.app))
        }
        return await service.runnerIDs(named: registration.runnerName)
    }

    private func service(for registration: RecordedRegistration) -> GitHubService? {
        service(apiURL: registration.apiURL, app: registration.app, scope: registration.scope)
    }

    private func service(apiURL: String, app: GitHubApp, scope: RunnerScope) -> GitHubService? {
        let appKey = AppKey(apiURL: apiURL, app: app)
        let key = ServiceKey(app: appKey, scope: scope)
        if let service = services[key] {
            return service
        }
        guard let registrationApp = apps[appKey] else {
            return nil
        }
        let organization: String
        let repository: String?
        switch scope {
        case .organization(let name):
            (organization, repository) = (name, nil)
        case .repository(let fullName):
            let owner = JobRouting.owner(of: fullName)
            (organization, repository) = (owner, String(fullName.dropFirst(owner.count + 1)))
        }
        let service = GitHubService(
            auth: registrationApp.auth,
            session: session,
            organization: organization,
            repository: repository,
            host: registrationApp.host,
            credentials: credentials,
            holds: holds,
            cachePolicy: .reloadIgnoringLocalCacheData,
            log: registrationApp.log
        )
        services[key] = service
        return service
    }

    private static func unknownApp(apiURL: String, app: GitHubApp) -> String {
        "this config names no App \(app) on \(apiURL)"
    }
}
