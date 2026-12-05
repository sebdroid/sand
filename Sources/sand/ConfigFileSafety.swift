import Darwin
import Foundation

enum ConfigFileSafety {
    // privateKeyCommand makes the config the first thing sand runs on the host, so whoever can edit it can run code as sand's user.
    static func issues(for config: Config, at path: String) -> [ConfigValidationIssue] {
        let runsCommand = config.runners.contains { runner in
            runner.provisioner.type == .github && runner.provisioner.github?.privateKeyCommand != nil
        } || config.github.contains { $0.privateKeyCommand != nil }
        var info = stat()
        guard runsCommand, stat(path, &info) == 0 else {
            return []
        }
        let user = userName(geteuid())
        let permissions = info.st_mode & 0o777
        if permissions & 0o022 != 0 {
            return [.init(
                severity: .warning,
                message: "\(path) can be changed by other users (mode \(String(permissions, radix: 8))) and sets privateKeyCommand, which sand runs as \(user); run chmod 600 \(path)."
            )]
        }
        if info.st_uid != geteuid(), info.st_uid != 0 {
            return [.init(
                severity: .warning,
                message: "\(path) is owned by \(userName(info.st_uid)) and sets privateKeyCommand, which sand runs as \(user); run chown \(user) \(path)."
            )]
        }
        return []
    }

    private static func userName(_ uid: uid_t) -> String {
        guard let entry = getpwuid(uid), let name = entry.pointee.pw_name else {
            return "uid \(uid)"
        }
        return String(cString: name)
    }
}
