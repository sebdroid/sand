import Darwin
import Foundation

enum ConfigFileSafety {
    // privateKeyCommand and a script secret's command make the config the first thing sand runs on the host, so whoever
    // can edit it can run code as sand's user.
    static func issues(for config: Config, at path: String, euid: uid_t = geteuid()) -> [ConfigValidationIssue] {
        var info = stat()
        guard let setting = hostCommand(in: config), stat(path, &info) == 0 else {
            return []
        }
        let user = userName(euid)
        let permissions = info.st_mode & 0o777
        if permissions & 0o022 != 0 {
            return [.init(
                severity: .warning,
                message: "\(path) can be changed by other users (mode \(String(permissions, radix: 8))) and sets \(setting), which sand runs as \(user); run chmod 600 \(path)."
            )]
        }
        guard info.st_uid != euid, info.st_uid != 0 else {
            return []
        }
        let owner = userName(info.st_uid)
        // Handing the run user's file to root would leave that user unable to read it.
        if euid == 0 {
            return [.init(
                severity: .warning,
                message: "\(path) is owned by \(owner) and sets \(setting), which sand runs as root; run sand as \(owner), for example with sudo -u \(owner) -H, or give root's sand its own copy of the config, owned by root with mode 600."
            )]
        }
        return [.init(
            severity: .warning,
            message: "\(path) is owned by \(owner) and sets \(setting), which sand runs as \(user); run chown \(user) \(path)."
        )]
    }

    static func hostCommand(in config: Config) -> String? {
        if config.github.contains(where: { $0.privateKeyCommand != nil }) {
            return "privateKeyCommand"
        }
        for entry in config.script {
            if let name = entry.secretNames.first(where: { entry.secrets[$0]?.command != nil }) {
                return "secrets.\(name).command of \(entry.label)"
            }
        }
        return nil
    }

    private static func userName(_ uid: uid_t) -> String {
        guard let entry = getpwuid(uid), let name = entry.pointee.pw_name else {
            return "uid \(uid)"
        }
        return String(cString: name)
    }
}
