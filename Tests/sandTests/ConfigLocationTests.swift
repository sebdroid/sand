import ArgumentParser
import Darwin
import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ConfigLocationTests {
    private struct Places {
        let lookup: ConfigLookup
        let current: String
        let folder: String
        let home: String

        init(environment: [String: String] = [:]) throws {
            let current = try TemporaryFolders.make("cwd").path
            let home = try TemporaryFolders.make("home").path
            lookup = ConfigLookup(currentDirectory: current, accountHome: home, environment: environment)
            self.current = "\(current)/sand.yml"
            folder = "\(home)/.config/sand/config.yml"
            self.home = "\(home)/sand.yml"
        }

        func write(_ path: String, _ contents: String = "script: []\n") throws {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(contents.utf8).writeUnsynced(to: URL(fileURLWithPath: path))
        }
    }

    private let validator = ConfigValidator(detector: GuestOSDetector(tartHome: TemporaryFolders.path("tart")))
    private let logger = Logger(label: "sand", minimumLevel: .critical)

    private func start(_ config: String?, in lookup: ConfigLookup, arguments: [String] = ["sand", "run"]) throws -> (start: Run.StartConfig, location: ConfigLocation, restartArguments: [String]) {
        try Run.startConfig(config: config, lookup: lookup, arguments: arguments, only: [], validator: validator, carry: nil, logger: logger, lookupLogger: logger)
    }

    @Test func onlyTheCurrentDirectorysFileIsFound() throws {
        let places = try Places()
        try places.write(places.current)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.current, unread: []))
    }

    @Test func onlyTheConfigFoldersFileIsFound() throws {
        let places = try Places()
        try places.write(places.folder)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.folder, unread: []))
    }

    @Test func theCurrentDirectoryWinsOverTheConfigFolder() throws {
        let places = try Places()
        try places.write(places.current)
        try places.write(places.folder)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.current, unread: [places.folder]))
    }

    @Test func aFolderNamedLikeTheConfigIsPassedOver() throws {
        let places = try Places()
        try FileManager.default.createDirectory(atPath: places.current, withIntermediateDirectories: true)
        try places.write(places.folder)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.folder, unread: []))
    }

    @Test func onlyTheHomeFileIsFound() throws {
        let places = try Places()
        try places.write(places.home)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.home, unread: []))
    }

    @Test func theConfigFolderWinsOverTheHomeFile() throws {
        let places = try Places()
        try places.write(places.folder)
        try places.write(places.home)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.folder, unread: [places.home]))
    }

    @Test func theCurrentDirectoryWinsOverTheHomeFile() throws {
        let places = try Places()
        try places.write(places.current)
        try places.write(places.home)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.current, unread: [places.home]))
    }

    @Test func aFolderNamedLikeTheHomeFileIsPassedOver() throws {
        let places = try Places()
        try FileManager.default.createDirectory(atPath: places.home, withIntermediateDirectories: true)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .notFound([places.current, places.folder, places.home]))
    }

    @Test func noFileNamesAllThreePlaces() throws {
        let places = try Places()

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .notFound([places.current, places.folder, places.home]))
    }

    @Test func anAbsoluteHOMEMovesTheHomeFile() throws {
        let home = try TemporaryFolders.make("env-home").path
        let places = try Places(environment: ["HOME": home])
        try places.write(places.home)
        try places.write("\(home)/sand.yml")

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found("\(home)/sand.yml", unread: []))
    }

    @Test func xdgConfigHomeDoesNotMoveTheHomeFile() throws {
        let base = try TemporaryFolders.make("xdg").path
        let places = try Places(environment: ["XDG_CONFIG_HOME": base])
        try places.write(places.home)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.home, unread: []))
        #expect(ConfigLocation.lookup(nil, in: places.lookup).looked == places.home)
        try FileManager.default.removeItem(atPath: places.home)
        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .notFound([places.current, "\(base)/sand/config.yml", places.home]))
    }

    @Test func runningInTheHomeFolderListsItsFileOnce() throws {
        let home = try TemporaryFolders.make("home").path
        let lookup = ConfigLookup(currentDirectory: home, accountHome: home, environment: [:])

        #expect(ConfigLocation.lookup(nil, in: lookup) == .notFound(["\(home)/sand.yml", "\(home)/.config/sand/config.yml"]))
        #expect(throws: CommandFailure(problems: ["config file not found: looked for \(home)/sand.yml or \(home)/.config/sand/config.yml"])) {
            try ConfigLocation.lookup(nil, in: lookup).path()
        }
        try Data("script: []\n".utf8).writeUnsynced(to: URL(fileURLWithPath: "\(home)/sand.yml"))
        #expect(ConfigLocation.lookup(nil, in: lookup) == .found("\(home)/sand.yml", unread: []))
    }

    @Test func aHomeReachedThroughALinkToTheCurrentFolderIsListedOnce() throws {
        let current = try TemporaryFolders.make("cwd").path
        let link = "\(try TemporaryFolders.make("link").path)/home"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: current)
        let lookup = ConfigLookup(currentDirectory: current, accountHome: "/nonexistent", environment: ["HOME": link])

        #expect(ConfigLocation.lookup(nil, in: lookup) == .notFound(["\(current)/sand.yml", "\(link)/.config/sand/config.yml"]))
    }

    @Test func anAbsoluteXDGConfigHomeIsTheConfigFoldersParent() throws {
        let base = try TemporaryFolders.make("xdg").path
        let places = try Places(environment: ["XDG_CONFIG_HOME": base])
        try places.write(places.folder)
        try places.write("\(base)/sand/config.yml")

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found("\(base)/sand/config.yml", unread: []))
    }

    // The XDG Base Directory Specification treats an empty value as unset and a relative one as invalid.
    @Test func anEmptyOrRelativeXDGConfigHomeFallsBackToTheHomeFolder() throws {
        for value in ["", "relative/config"] {
            let places = try Places(environment: ["XDG_CONFIG_HOME": value])
            try places.write(places.folder)

            #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.folder, unread: []), "XDG_CONFIG_HOME=\(value)")
        }
    }

    @Test func anAbsoluteHOMEWinsOverTheAccountsHomeFolder() throws {
        let home = try TemporaryFolders.make("env-home").path
        let places = try Places(environment: ["HOME": home])
        try places.write(places.folder)
        try places.write("\(home)/.config/sand/config.yml")

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found("\(home)/.config/sand/config.yml", unread: []))
    }

    @Test func anEmptyOrRelativeHOMEFallsBackToTheAccountsHomeFolder() throws {
        for value in ["", "relative/home"] {
            let places = try Places(environment: ["HOME": value])
            try places.write(places.folder)

            #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.folder, unread: []), "HOME=\(value)")
        }
    }

    @Test func anExplicitPathIsUsedAsGivenAndNeverFallsBack() throws {
        let places = try Places()
        try places.write(places.current)
        try places.write(places.folder)
        let location = ConfigLocation.lookup("/nonexistent/sand.yml", in: places.lookup)

        #expect(location == .given("/nonexistent/sand.yml"))
        #expect(throws: CommandFailure(problems: ["config file not found: /nonexistent/sand.yml"], exitCode: 1)) {
            try Validate.parse(["--config", "/nonexistent/sand.yml"]).run(lookup: places.lookup)
        }
    }

    // MARK: Each command when nothing is found

    @Test func validateNamesAllPlacesAndExitsOne() throws {
        let places = try Places()

        #expect(throws: CommandFailure(problems: ["config file not found: looked for \(places.current), \(places.folder) or \(places.home)"], exitCode: 1)) {
            try Validate.parse([]).run(lookup: places.lookup)
        }
    }

    @Test func runAndDestroyNameAllPlacesAndExitWithTheConfigCode() throws {
        let places = try Places()
        let failure = CommandFailure(problems: ["config file not found: looked for \(places.current), \(places.folder) or \(places.home)"], exitCode: EX_CONFIG)

        #expect(throws: failure) { try start(try Run.parse([]).config, in: places.lookup) }
        #expect(throws: failure) { try Destroy.configPath(try Destroy.parse([]).config, lookup: places.lookup, logger: logger) }
    }

    @Test func doctorWarnsWithAllPlacesSoItDoesNotFail() async throws {
        let places = try Places()
        let doctor = try Doctor.parse([])

        let issues = await doctor.checkConfig(ConfigLocation.lookup(doctor.config, in: places.lookup))

        #expect(issues == [ConfigValidationIssue(severity: .warning, message: "No config file at \(places.current), \(places.folder) or \(places.home); pass --config to check one.")])
    }

    @Test func everyCommandLooksUpTheConfigWhenNoneIsGiven() throws {
        #expect(try Run.parse([]).config == nil)
        #expect(try Destroy.parse([]).config == nil)
        #expect(try Validate.parse([]).config == nil)
        #expect(try Doctor.parse([]).config == nil)
    }

    // MARK: Which file was used

    static let warning = ConfigValidationIssue(severity: .warning, message: "w")
    static let error = ConfigValidationIssue(severity: .error, message: "e")

    @Test func validateNamesAConfigTheLookupFoundAndOnlyThatOne() {
        #expect(Validate.heading(issues: [], location: .found("/h/.config/sand/config.yml", unread: [])) == "Config /h/.config/sand/config.yml is valid.")
        #expect(Validate.heading(issues: [Self.error], location: .found("/h/.config/sand/config.yml", unread: [])) == "sand validate found issues in /h/.config/sand/config.yml:")
        #expect(Validate.heading(issues: [], location: .given("/etc/sand.yml")) == "Config is valid.")
        #expect(Validate.heading(issues: [Self.error], location: .given("/etc/sand.yml")) == "sand validate found issues:")
    }

    // A config that only warns is valid and validate exits 0, so its heading says so instead of reading as a failure.
    @Test func validateAndDoctorCallAConfigWithOnlyWarningsValid() {
        let found = ConfigLocation.found("/h/.config/sand/config.yml", unread: [])
        let given = ConfigLocation.given("/etc/sand.yml")

        #expect(Validate.heading(issues: [Self.warning], location: given) == "Config is valid, with 1 warning:")
        #expect(Validate.heading(issues: [Self.warning, Self.warning, Self.warning], location: given) == "Config is valid, with 3 warnings:")
        #expect(Validate.heading(issues: [Self.warning], location: found) == "Config /h/.config/sand/config.yml is valid, with 1 warning:")
        #expect(Validate.heading(issues: [Self.warning, Self.warning], location: found) == "Config /h/.config/sand/config.yml is valid, with 2 warnings:")
        #expect(Validate.heading(issues: [Self.warning, Self.error], location: given) == "sand validate found issues:")
        #expect(Validate.heading(issues: [Self.error, Self.warning], location: found) == "sand validate found issues in /h/.config/sand/config.yml:")

        #expect(Doctor.heading(issues: []) == "Your system is ready to run sand.")
        #expect(Doctor.heading(issues: [Self.warning]) == "Your system is ready to run sand, with 1 warning:")
        #expect(Doctor.heading(issues: [Self.warning, Self.warning]) == "Your system is ready to run sand, with 2 warnings:")
        #expect(Doctor.heading(issues: [Self.warning, Self.error]) == "sand doctor found issues:")
        #expect(Doctor.heading(issues: [Self.error]) == "sand doctor found issues:")
        #expect(Doctor.heading(issues: [Self.warning], configFound: false) == "sand doctor found issues:")
    }

    @Test func destroyLogsAConfigTheLookupFoundAndOnlyThatOne() throws {
        let places = try Places()
        try places.write(places.folder)
        let lines = try LogLines()
        let logger = Logger(label: "sand.destroy", minimumLevel: .info, sink: lines.sink)

        #expect(try Destroy.configPath(nil, lookup: places.lookup, logger: logger) == places.folder)
        #expect(try Destroy.configPath(places.current, lookup: places.lookup, logger: logger) == places.current)
        #expect(lines.count(" sand.destroy config ") == 1)
        #expect(lines.count("config \(places.folder)") == 1)
    }

    // MARK: A second config file left unread

    @Test func allThreeFilesLeaveTheTwoLaterOnesUnread() throws {
        let places = try Places()
        try places.write(places.current)
        try places.write(places.folder)
        try places.write(places.home)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.current, unread: [places.folder, places.home]))
    }

    @Test func aFolderNamedLikeALaterPlaceIsNotUnread() throws {
        let places = try Places()
        try places.write(places.current)
        try FileManager.default.createDirectory(atPath: places.folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: places.home, withIntermediateDirectories: true)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.current, unread: []))
    }

    @Test func theHomeFileIsTheOnlyUnreadOneWhenTheCurrentFolderHasNone() throws {
        let places = try Places()
        try places.write(places.folder)
        try places.write(places.home)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.folder, unread: [places.home]))
    }

    @Test func theCurrentFolderBeingTheHomeLeavesTheConfigFoldersFileUnread() throws {
        let home = try TemporaryFolders.make("home").path
        let lookup = ConfigLookup(currentDirectory: home, accountHome: home, environment: [:])
        for path in ["\(home)/sand.yml", "\(home)/.config/sand/config.yml"] {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data("script: []\n".utf8).writeUnsynced(to: URL(fileURLWithPath: path))
        }

        #expect(ConfigLocation.lookup(nil, in: lookup) == .found("\(home)/sand.yml", unread: ["\(home)/.config/sand/config.yml"]))
    }

    @Test func theSameFileReachedThroughAFolderLinkIsNotUnread() throws {
        let places = try Places()
        try places.write(places.current)
        let link = "\(try TemporaryFolders.make("link").path)/home"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: (places.current as NSString).deletingLastPathComponent)
        let lookup = ConfigLookup(currentDirectory: (places.current as NSString).deletingLastPathComponent, accountHome: "/nonexistent", environment: ["HOME": link])

        #expect(ConfigLocation.lookup(nil, in: lookup) == .found(places.current, unread: []))
    }

    @Test func aLaterPlaceThatIsALinkToTheFoundFileIsNotUnread() throws {
        let places = try Places()
        try places.write(places.current)
        try FileManager.default.createDirectory(atPath: (places.folder as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: places.folder, withDestinationPath: places.current)
        try FileManager.default.createSymbolicLink(atPath: places.home, withDestinationPath: places.folder)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.current, unread: []))
    }

    @Test func aLaterPlaceThatIsAHardLinkToTheFoundFileIsNotUnread() throws {
        let places = try Places()
        try places.write(places.folder)
        try FileManager.default.linkItem(atPath: places.folder, toPath: places.home)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.folder, unread: []))
    }

    @Test func twoLaterPlacesThatAreOneFileAreListedOnce() throws {
        let places = try Places()
        try places.write(places.current)
        try places.write(places.folder)
        try FileManager.default.createSymbolicLink(atPath: places.home, withDestinationPath: places.folder)

        #expect(ConfigLocation.lookup(nil, in: places.lookup) == .found(places.current, unread: [places.folder]))
    }

    @Test func aGivenPathHasNoUnreadFileWhateverTheLookupHolds() throws {
        let places = try Places()
        try places.write(places.current)
        try places.write(places.folder)
        try places.write(places.home)

        #expect(ConfigLocation.lookup(places.folder, in: places.lookup) == .given(places.folder))
        #expect(ConfigLocation.lookup(places.folder, in: places.lookup).unreadWarning == nil)
        #expect(ConfigLocation.lookup(places.folder, in: places.lookup).unreadIssues.isEmpty)
    }

    @Test func theWarningNamesTheFileThatRunsAndTheOneLeftUnread() {
        let one = ConfigLocation.found("/w/sand.yml", unread: ["/h/.config/sand/config.yml"])
        let two = ConfigLocation.found("/w/sand.yml", unread: ["/h/.config/sand/config.yml", "/h/sand.yml"])

        #expect(one.unreadWarning == "/h/.config/sand/config.yml is also a config file, but sand runs /w/sand.yml; remove one of them.")
        #expect(two.unreadWarning == "/h/.config/sand/config.yml and /h/sand.yml are also config files, but sand runs /w/sand.yml; keep only one of them.")
        #expect(one.unreadIssues == [ConfigValidationIssue(severity: .warning, message: one.unreadWarning ?? "")])
        #expect(ConfigLocation.found("/w/sand.yml", unread: []).unreadWarning == nil)
        #expect(ConfigLocation.notFound(["/w/sand.yml"]).unreadWarning == nil)
    }

    @Test func validateCallsAConfigWithAnUnreadFileValidWithOneWarning() throws {
        let location = ConfigLocation.found("/w/sand.yml", unread: ["/h/sand.yml"])

        #expect(Validate.heading(issues: location.unreadIssues, location: location) == "Config /w/sand.yml is valid, with 1 warning:")
    }

    @Test func doctorWarnsOnceAndStillPassesTheConfig() async throws {
        let places = try Places()
        let yaml = ConfigYAML.script() + "host: { memory: unlimited }\n"
        try places.write(places.current, yaml)
        try places.write(places.home, yaml)
        let doctor = try Doctor.parse([])
        let location = ConfigLocation.lookup(doctor.config, in: places.lookup)
        let warning = ConfigValidationIssue(severity: .warning, message: "\(places.home) is also a config file, but sand runs \(places.current); remove one of them.")

        #expect(await doctor.checkConfig(location) == [warning])
        #expect(Doctor.heading(issues: [warning]) == "Your system is ready to run sand, with 1 warning:")
        #expect(await doctor.checkConfig(.given(places.current)) == [])
    }

    @Test func runKeepsTheWarningInTheLocationAndOutOfTheConfigsWarnings() throws {
        let places = try Places()
        try places.write(places.current, ReloadSamples.first)
        try places.write(places.folder, ReloadSamples.third)
        let first = try start(nil, in: places.lookup)

        #expect(first.location.unreadWarning == "\(places.folder) is also a config file, but sand runs \(places.current); remove one of them.")
        #expect(!first.start.warnings.contains { $0.message.contains("also a config file") })
    }

    @Test func runAndPrepareLogTheWarningOnceEvenWhenTheConfigFailsToLoad() throws {
        let places = try Places()
        try places.write(places.current, "script: [\n")
        try places.write(places.folder)
        let lines = try LogLines()
        let lookupLogger = Logger(label: "sand", minimumLevel: .info, sink: lines.sink)

        #expect(throws: CommandFailure.self) {
            try Run.startConfig(config: nil, lookup: places.lookup, arguments: ["sand", "run"], only: [], validator: validator, carry: nil, logger: logger, lookupLogger: lookupLogger)
        }
        #expect(lines.count("\(places.folder) is also a config file, but sand runs \(places.current); remove one of them.") == 1)
    }

    @Test func validateStillNamesTheUnreadFileWhenTheConfigFailsToLoad() throws {
        let places = try Places()
        try places.write(places.current, "script: [\n")
        try places.write(places.home)

        let failure = #expect(throws: CommandFailure.self) { try Validate.parse([]).run(lookup: places.lookup) }
        #expect(failure?.exitCode == 1)
        #expect(failure?.problems.last == "\(places.home) is also a config file, but sand runs \(places.current); remove one of them.")
        #expect(failure?.problems.count == 2)
    }

    // The warning belongs to the lookup, not to the config. A reload checks the config's text, restarts with --config and
    // asks a validate with --config, none of which look anything up, and only a warning naming an unknown key refuses.
    @Test func aReloadIsNotRefusedBecauseAFileIsLeftUnread() throws {
        let places = try Places()
        try places.write(places.current, ReloadSamples.first)
        try places.write(places.folder, ReloadSamples.third)
        let first = try start(nil, in: places.lookup, arguments: ["/usr/local/bin/sand", "run", "--watch-config"])

        #expect(first.location == .found(places.current, unread: [places.folder]))
        #expect(first.restartArguments == ["/usr/local/bin/sand", "run", "--watch-config", "--config", places.current])
        let restarted = try Run.parse(Array(first.restartArguments.dropFirst(2)))
        let second = try start(restarted.config, in: places.lookup, arguments: first.restartArguments)
        #expect(second.location == .given(places.current))
        #expect(second.location.unreadWarning == nil)
        let text = try #require(first.location.unreadWarning)
        #expect(!ConfigKeys.namesAnUnknownKey(text))
    }

    // MARK: Reload

    // The controller watches the file sand started with, and a restart runs it even when ./sand.yml has appeared since.
    @Test func aReloadCarriesTheFoundPathSoTheNewProcessDoesNotLookAgain() throws {
        let places = try Places()
        try places.write(places.folder, ReloadSamples.first)
        let first = try start(nil, in: places.lookup, arguments: ["/usr/local/bin/sand", "run", "--watch-config"])

        #expect(first.location == .found(places.folder, unread: []))
        #expect(first.start.snapshot.path == places.folder)
        #expect(first.restartArguments == ["/usr/local/bin/sand", "run", "--watch-config", "--config", places.folder])
        try places.write(places.current, ReloadSamples.third)
        let restarted = try Run.parse(Array(first.restartArguments.dropFirst(2)))
        let second = try start(restarted.config, in: places.lookup, arguments: first.restartArguments)
        #expect(restarted.watchConfig)
        #expect(second.location == .given(places.folder))
        #expect(second.start.snapshot.path == places.folder)
        #expect(second.restartArguments == first.restartArguments)
    }

    @Test func aReloadCarriesTheHomeFilePath() throws {
        let places = try Places()
        try places.write(places.home, ReloadSamples.first)
        let first = try start(nil, in: places.lookup, arguments: ["/usr/local/bin/sand", "run", "--watch-config"])

        #expect(first.location == .found(places.home, unread: []))
        #expect(first.restartArguments == ["/usr/local/bin/sand", "run", "--watch-config", "--config", places.home])
    }

    @Test func aReloadKeepsAGivenPathAsItWasWritten() {
        let arguments = ["/usr/local/bin/sand", "run", "-c", "~/sand.yml"]

        #expect(ConfigLocation.given("~/sand.yml").restartArguments(arguments) == arguments)
    }
}
