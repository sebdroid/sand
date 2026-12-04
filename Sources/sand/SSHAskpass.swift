import Foundation

enum SSHAskpass {
    static let passwordVariable = "SAND_ASKPASS_PASSWORD"

    static let helperPath = Bundle.main.executablePath

    enum Reply: Equatable {
        case password(String)
        case decline
    }

    static func environment(password: String, helperPath: String) -> [String: String] {
        [
            "SSH_ASKPASS": helperPath,
            "SSH_ASKPASS_REQUIRE": "force",
            passwordVariable: password
        ]
    }

    static func reply(environment: [String: String], arguments: [String]) -> Reply? {
        guard let password = environment[passwordVariable] else {
            return nil
        }
        // ssh passes the prompt as the only argument; host key and confirmation prompts must not get the password.
        guard arguments.count == 1, arguments[0].lowercased().contains("password") else {
            return .decline
        }
        return .password(password)
    }

    static func respond(_ reply: Reply, to output: FileHandle) -> Int32 {
        switch reply {
        case let .password(password):
            output.write(Data((password + "\n").utf8))
            return 0
        case .decline:
            return 1
        }
    }
}
