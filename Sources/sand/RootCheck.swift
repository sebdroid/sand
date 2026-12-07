import Darwin
import Foundation

// Each command that starts tart, reads state or runs the config's commands checks this before it opens its log file,
// so a refused root run leaves no root-owned file behind. Sand.main must not check it: ssh starts sand there as its
// password helper.
enum RootCheck {
    static let variable = "SAND_ALLOW_ROOT"

    // The effective id decides who owns what sand makes. The real id tells sudo or a root job, where the variable
    // counts, from a set-user-id copy, where whoever starts it could set the variable.
    struct IDs: Equatable, Sendable {
        let effective: uid_t
        let real: uid_t

        static var process: IDs {
            IDs(effective: geteuid(), real: getuid())
        }
    }

    // Lets tests stand for root without being root.
    @TaskLocal static var current: IDs?

    static let allowed = "running as root because \(variable) is 1: sand keeps its state and Tart's VMs under root's home and runs tart and the config's commands as root"

    // Returns the warning to log when root is let through, and nil for any other user.
    static func check(
        _ command: String, ids: IDs = RootCheck.current ?? .process, environment: [String: String] = ProcessInfo.processInfo.environment,
        program: String = Bundle.main.executablePath ?? "sand"
    ) throws -> String? {
        guard ids.effective == 0 else {
            return nil
        }
        guard ids.real == 0 else {
            throw CommandFailure(problems: [
                "sand \(command) refuses to run as root from a set-user-id binary, which \(variable) does not change; remove the bit with sudo chmod u-s \(program)."
            ])
        }
        switch environment[variable] ?? "" {
        case "1":
            return allowed
        case "", "0":
            throw CommandFailure(problems: [
                "sand \(command) refuses to run as root: it would keep its state and Tart's VMs under root's home and run tart and the config's commands as root. Run it as the user that owns the config, for example sudo -u <user> -H sand \(command) ..., or set \(variable)=1 to run it as root anyway (sudo env \(variable)=1 sand \(command) ...)."
            ])
        case let value:
            throw CommandFailure(problems: ["sand \(command) refuses to run as root: \(variable) must be 0 or 1, not '\(value)'."])
        }
    }

    // validate starts nothing and loads no key, so it only warns.
    static func validateIssues(
        ids: IDs = RootCheck.current ?? .process, environment: [String: String] = ProcessInfo.processInfo.environment,
        program: String = Bundle.main.executablePath ?? "sand"
    ) -> [ConfigValidationIssue] {
        guard ids.effective == 0 else {
            return []
        }
        guard ids.real == 0 else {
            return [.init(
                severity: .warning,
                message: "sand validate runs as root from a set-user-id binary, which sand run, prepare, doctor and destroy refuse whatever \(variable) says; remove the bit with sudo chmod u-s \(program)."
            )]
        }
        if environment[variable] == "1" {
            return [.init(severity: .warning, message: allowed)]
        }
        return [.init(
            severity: .warning,
            message: "sand validate runs as root, so it checked root's state and Tart's images, not those of the user that runs sand. Run it as that user, for example with sudo -u <user> -H. sand run, prepare, doctor and destroy refuse to run as root unless \(variable) is 1."
        )]
    }
}
