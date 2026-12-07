import Darwin
import Foundation
import Testing
@testable import sand

private let root = RootCheck.IDs(effective: 0, real: 0)
private let user = RootCheck.IDs(effective: 501, real: 501)

private func refusal(_ command: String) -> String {
    "sand \(command) refuses to run as root: it would keep its state and Tart's VMs under root's home and run tart and the config's commands as root. Run it as the user that owns the config, for example sudo -u <user> -H sand \(command) ..., or set SAND_ALLOW_ROOT=1 to run it as root anyway (sudo env SAND_ALLOW_ROOT=1 sand \(command) ...)."
}

private let allowed = "running as root because SAND_ALLOW_ROOT is 1: sand keeps its state and Tart's VMs under root's home and runs tart and the config's commands as root"

private let validateWarning = "sand validate runs as root, so it checked root's state and Tart's images, not those of the user that runs sand. Run it as that user, for example with sudo -u <user> -H. sand run, prepare, doctor and destroy refuse to run as root unless SAND_ALLOW_ROOT is 1."

@Suite struct RootCheckTests {
    @Test(arguments: [[:], ["SAND_ALLOW_ROOT": "1"], ["SAND_ALLOW_ROOT": "yes"]] as [[String: String]])
    func anOrdinaryUserIsLetThroughWhateverTheVariableSays(_ environment: [String: String]) throws {
        #expect(try RootCheck.check("run", ids: user, environment: environment) == nil)
        #expect(RootCheck.validateIssues(ids: user, environment: environment) == [])
    }

    @Test(arguments: [[:], ["SAND_ALLOW_ROOT": ""], ["SAND_ALLOW_ROOT": "0"]] as [[String: String]])
    func rootIsRefusedWithoutTheVariable(_ environment: [String: String]) {
        for command in ["run", "prepare", "destroy", "doctor"] {
            #expect(throws: CommandFailure(problems: [refusal(command)], exitCode: EX_CONFIG)) {
                try RootCheck.check(command, ids: root, environment: environment)
            }
        }
    }

    @Test func rootIsLetThroughWithTheVariableAndToldSo() throws {
        #expect(try RootCheck.check("run", ids: root, environment: ["SAND_ALLOW_ROOT": "1"]) == allowed)
    }

    @Test func anyOtherValueIsRefusedByName() {
        #expect(throws: CommandFailure(problems: ["sand prepare refuses to run as root: SAND_ALLOW_ROOT must be 0 or 1, not 'yes'."])) {
            try RootCheck.check("prepare", ids: root, environment: ["SAND_ALLOW_ROOT": "yes"])
        }
    }

    @Test(arguments: [[:], ["SAND_ALLOW_ROOT": "1"]] as [[String: String]])
    func aSetUserIDCopyIsAlwaysRefused(_ environment: [String: String]) {
        let message = "sand destroy refuses to run as root from a set-user-id binary, which SAND_ALLOW_ROOT does not change; remove the bit with sudo chmod u-s /opt/sand/bin/sand."
        #expect(throws: CommandFailure(problems: [message])) {
            try RootCheck.check("destroy", ids: .init(effective: 0, real: 501), environment: environment, program: "/opt/sand/bin/sand")
        }
    }

    @Test func validateOnlyWarns() {
        #expect(RootCheck.validateIssues(ids: root, environment: [:]) == [.init(severity: .warning, message: validateWarning)])
        #expect(RootCheck.validateIssues(ids: root, environment: ["SAND_ALLOW_ROOT": "1"]) == [.init(severity: .warning, message: allowed)])
    }

    @Test(arguments: [[:], ["SAND_ALLOW_ROOT": "1"]] as [[String: String]])
    func validateWarnsThatASetUserIDCopyIsAlwaysRefused(_ environment: [String: String]) {
        let message = "sand validate runs as root from a set-user-id binary, which sand run, prepare, doctor and destroy refuse whatever SAND_ALLOW_ROOT says; remove the bit with sudo chmod u-s /opt/sand/bin/sand."
        #expect(RootCheck.validateIssues(ids: .init(effective: 0, real: 501), environment: environment, program: "/opt/sand/bin/sand") == [.init(severity: .warning, message: message)])
    }

    @Test func theProcessIDsAreReadWhenNoneAreGiven() {
        #expect(RootCheck.IDs.process == .init(effective: geteuid(), real: getuid()))
    }
}

// Sand.main in a child process that RootCheck takes for root, so no test needs to run as root.
@Suite(.removesTemporaryFolders) struct RootCheckExitTests {
    private static func stdout(_ result: ExitTest.Result?) -> String {
        result.map { String(decoding: $0.standardOutputContent, as: UTF8.self) } ?? ""
    }

    @Test(arguments: [(["run"], "run"), (["prepare"], "prepare"), (["run", "--dry-run"], "run"), (["destroy"], "destroy"), (["doctor"], "doctor")])
    func eachCommandRefusesRootBeforeItLooksAtAnything(_ command: [String], name: String) async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EX_CONFIG), observing: [\.standardOutputContent, \.standardErrorContent]) { [command = command as [String], host = host as String] in
            unsetenv("SAND_ALLOW_ROOT")
            let path = try SandExitCodeTests.prepareHost(in: host, config: nil, tools: [])
            await RootCheck.$current.withValue(.init(effective: 0, real: 0)) {
                await Sand.main(command + ["--config", path, "--log-file", host + "/sand.log"])
            }
        }
        #expect(SandExitCodeTests.stderr(result) == "Error: \(refusal(name))\n")
        #expect(Self.stdout(result) == "")
        #expect(!FileManager.default.fileExists(atPath: host + "/sand.log"))
    }

    @Test(arguments: [(["run"], "tart, ssh, scp"), (["prepare"], "tart"), (["run", "--dry-run"], "tart"), (["destroy"], "tart")])
    func theVariableLetsRootThroughWithAWarningInTheLog(_ command: [String], missing: String) async throws {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EX_CONFIG), observing: [\.standardErrorContent]) { [command = command as [String], host = host as String] in
            setenv("SAND_ALLOW_ROOT", "1", 1)
            let path = try SandExitCodeTests.prepareHost(in: host, config: nil, tools: [])
            await RootCheck.$current.withValue(.init(effective: 0, real: 0)) {
                await Sand.main(command + ["--config", path, "--log-file", host + "/sand.log"])
            }
        }
        #expect(SandExitCodeTests.stderr(result) == "Error: required commands not found in PATH: \(missing)\n")
        let log = try String(contentsOfFile: host + "/sand.log", encoding: .utf8)
        #expect(log.split(separator: "\n").contains { $0.contains(" [warning] ") && $0.hasSuffix(" \(allowed)") }, "\(log)")
    }

    @Test func doctorShowsTheLetThroughAsAWarning() async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EXIT_FAILURE), observing: [\.standardErrorContent]) { [host = host as String] in
            setenv("SAND_ALLOW_ROOT", "1", 1)
            let path = try SandExitCodeTests.prepareHost(in: host, config: nil, tools: [])
            await RootCheck.$current.withValue(.init(effective: 0, real: 0)) {
                await Sand.main(["doctor", "--config", path])
            }
        }
        let output = SandExitCodeTests.stderr(result)
        #expect(output.contains("sand doctor found issues:\n- [warning] \(allowed)\n- [error] "), "\(output)")
    }

    @Test(arguments: [false, true])
    func validateAsRootOnlyWarns(_ allow: Bool) async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) { [allow = allow as Bool, host = host as String] in
            if allow {
                setenv("SAND_ALLOW_ROOT", "1", 1)
            } else {
                unsetenv("SAND_ALLOW_ROOT")
            }
            let path = try SandExitCodeTests.prepareHost(in: host, config: ConfigYAML.script() + "host: { memory: unlimited }\n", tools: [])
            await RootCheck.$current.withValue(.init(effective: 0, real: 0)) {
                await Sand.main(["validate", "--config", path, "--host-memory-gb", "64", "--host-cores", "8"])
            }
        }
        let output = Self.stdout(result)
        #expect(output.hasPrefix("Config is valid, with "), "\(output)")
        #expect(output.contains("\n- [warning] \(allow ? allowed : validateWarning)\n"), "\(output)")
    }

    @Test(arguments: [["run", "--help"], ["--help"]])
    func helpNeverMeetsTheCheck(_ arguments: [String]) async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) { [arguments = arguments as [String]] in
            unsetenv("SAND_ALLOW_ROOT")
            await RootCheck.$current.withValue(.init(effective: 0, real: 0)) {
                await Sand.main(arguments)
            }
        }
        #expect(Self.stdout(result).contains(arguments.first == "run" ? "--watch-config" : "SUBCOMMANDS:"))
    }

    // ssh starts sand as its own password helper through main, before any command is parsed.
    @Test func thePasswordHelperNeverMeetsTheCheck() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            unsetenv("SAND_ALLOW_ROOT")
            await RootCheck.$current.withValue(.init(effective: 0, real: 0)) {
                await Sand.main(arguments: ["admin@10.0.0.1's password: "], environment: [SSHAskpass.passwordVariable: "secret"])
            }
        }
        #expect(Self.stdout(result) == "secret\n")
    }
}
