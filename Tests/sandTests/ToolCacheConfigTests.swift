import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ToolCacheConfigTests {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("fixtures")

    private func load(_ yaml: String) throws -> Config {
        try Config.load(path: writeTempFile(contents: yaml).path)
    }

    private func runner(_ toolCache: String, mounts: String = "") -> String {
        """
        runners:
          - name: slot
            vm:
              source: { type: local, name: golden }
              toolCache: \(toolCache)\(mounts)
            provisioner: { type: script, config: { run: ./job.sh } }
        """
    }

    private func toolCacheIssues(_ yaml: String) throws -> [ConfigValidationIssue] {
        ConfigValidator().validate(try load(yaml)).filter { $0.message.contains("toolCache") }
    }

    private func imageFile() throws -> String {
        let url = try TemporaryFolders.make("images").appendingPathComponent("tool-cache.img")
        try Data("img".utf8).write(to: url)
        return url.path
    }

    @Test func theBlockDecodesInARunnersEntryWithTheTildeExpanded() throws {
        let config = try load(runner("{ image: ~/tool-cache.img, enabled: true }"))
        let toolCache = try #require(config.runners.first?.vm.toolCache)
        #expect(toolCache.image == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("tool-cache.img").path)
        #expect(toolCache.enabled == true)
        #expect(config.keyIssues.isEmpty)
    }

    @Test func aTypeInheritsTheDefaultsBlockAndOneThatSetsItsOwnReplacesItAsAWhole() throws {
        let config = try load("""
            defaults:
              vm:
                source: { type: local, name: golden }
                toolCache: { image: /images/tool-cache.img }
            runnerTypes:
              - name: mac
              - name: ubuntu
                vm: { guest: linux, toolCache: { enabled: false } }
            github:
              - appId: 1
                privateKeyPath: /dev/null
                organizations: [acme]
            """)
        let types = config.resolvedRunnerTypes
        #expect(types[0].vm?.toolCache?.activeImage == "/images/tool-cache.img")
        #expect(types[1].vm?.toolCache?.image == nil)
        #expect(types[1].vm?.toolCache?.activeImage == nil)
        #expect(config.keyIssues.isEmpty)
    }

    @Test func enabledDefaultsToOnWhenAnImageIsSetAndFalseTurnsItOff() {
        #expect(Config.ToolCache(image: "/a.img").activeImage == "/a.img")
        #expect(Config.ToolCache(image: "/a.img", enabled: false).activeImage == nil)
        #expect(Config.ToolCache(image: nil).isEnabled == false)
    }

    @Test func aMistypedKeyInsideTheBlockIsNamedWithTheClosestOne() throws {
        let issues = try load(runner("{ imag: /a.img }")).keyIssues
        #expect(issues == [.init(severity: .warning, message: "runner slot: unknown key 'vm.toolCache.imag'; did you mean 'vm.toolCache.image'?")])
    }

    @Test(arguments: ["sample_full_config.yml", "sample_runner_types_full_config.yml"])
    func theFullFixturesSetTheBlock(file: String) throws {
        let config = try Config.load(path: Self.fixtures.appendingPathComponent(file).path)
        let vms = config.runners.map(\.vm) + config.resolvedRunnerTypes.compactMap(\.vm)
        let image = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/sand/tool-cache.img").path
        #expect(vms.contains { $0.toolCache?.activeImage == image && $0.toolCache?.builds == true })
        #expect(config.keyIssues.isEmpty)
        #expect(ConfigValidator().validate(config).filter { $0.message.contains("toolCache") && $0.severity == .error }.isEmpty)
    }

    @Test func anExistingImageFileGivesNoIssue() throws {
        #expect(try toolCacheIssues(runner("{ image: \(try imageFile()) }")).isEmpty)
    }

    @Test func anEmptyPathIsRefused() throws {
        #expect(try toolCacheIssues(runner(#"{ image: "" }"#)) == [.init(severity: .error, message: "runner slot: vm.toolCache.image must not be empty.")])
    }

    @Test func aColonInThePathIsRefused() throws {
        let issues = try toolCacheIssues(runner(#"{ image: "/images/a:b.img" }"#))
        #expect(issues.filter { $0.severity == .error } == [.init(
            severity: .error,
            message: "runner slot: vm.toolCache.image must not contain ':', which Tart reads as the start of disk options: /images/a:b.img."
        )])
    }

    @Test func aDirectoryIsRefused() throws {
        let directory = try TemporaryFolders.make("not-an-image").path
        #expect(try toolCacheIssues(runner("{ image: \(directory) }")) == [.init(
            severity: .error,
            message: "runner slot: vm.toolCache.image must be a disk image file, not a directory: \(directory)."
        )])
    }

    @Test func enabledWithoutAnImageBuildsTheDefaultImage() throws {
        let config = try load(runner("{ enabled: true }"))
        let toolCache = try #require(config.runners.first?.vm.toolCache)
        #expect(toolCache.activeImage == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/sand/tool-cache/macos-arm64.img").path)
        #expect(toolCache.build == true)
        #expect(toolCache.builds)
        #expect(ConfigValidator().validate(config).filter { $0.message.contains("toolCache") }.isEmpty)
    }

    @Test func buildFalseWithoutAnImageIsRefused() throws {
        #expect(try toolCacheIssues(runner("{ enabled: true, build: false }")) == [.init(
            severity: .error,
            message: "runner slot: vm.toolCache.build is false, but vm.toolCache.image is not set; name the disk image to clone, or remove build: false to have sand build one."
        )])
    }

    // MARK: The builder keys

    @Test func everyBuilderKeyDecodesAndTheTokenPathIsExpanded() throws {
        let config = try load(runner("""
            { enabled: true, build: true, defaults: github@abcdef0, tools: { add: { Python: ["3.10.*"] }, remove: { go: ["*"] } },
                actions: { add: [ruby/setup-ruby@v1], remove: [github/codeql-action], dotComTokenPath: ~/token },
                script: "echo hi", refresh: 3d }
            """))
        let toolCache = try #require(config.runners.first?.vm.toolCache)
        #expect(toolCache.actions?.dotComTokenPath == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("token").path)
        #expect(config.keyIssues.isEmpty)
        let spec = try #require(ToolCacheBuildSpec(toolCache))
        #expect(spec.defaults == .pinned("abcdef0"))
        #expect(spec.add == [.python: ["3.10.*"]])
        #expect(spec.remove == [.go: ["*"]])
        #expect(spec.actionsAdd.map(\.text) == ["ruby/setup-ruby@v1"])
        #expect(spec.actionsRemove == ["github_codeql-action"])
        #expect(spec.script == "echo hi")
        #expect(spec.refresh == .every(ConfigDuration(seconds: 3 * 86_400)))
        #expect(try toolCacheIssues(runner("{ enabled: true, defaults: github@abcdef0, tools: { add: { Python: [\"3.10.*\"] } }, refresh: 3d }")).isEmpty)
    }

    @Test func theBuilderDefaultsApplyWhenTheKeysAreLeftOut() throws {
        let toolCache = try #require(try load(runner("{ enabled: true }")).runners.first?.vm.toolCache)
        let spec = try #require(ToolCacheBuildSpec(toolCache))
        #expect(spec.defaults == .github)
        #expect(spec.refresh == .every(ConfigDuration(seconds: 7 * 86_400)))
        #expect(spec.add.isEmpty && spec.remove.isEmpty && spec.actionsAdd.isEmpty && spec.script == nil)
    }

    // A config that names its own image and none of the new keys must do exactly what it did before the builder.
    @Test func aConfigWithoutTheNewKeysBehavesAsBefore() throws {
        let missing = try TemporaryFolders.make("images").appendingPathComponent("later.img").path
        let config = try load(runner("{ image: \(missing) }"))
        let toolCache = try #require(config.runners.first?.vm.toolCache)
        #expect(toolCache.activeImage == missing)
        #expect(toolCache.build == nil)
        #expect(!toolCache.builds)
        #expect(ToolCacheBuildSpec(toolCache) == nil)
        #expect(ConfigValidator().validate(config).filter { $0.message.contains("toolCache") } == [
            .init(severity: .warning, message: "vm.toolCache.image \(missing) does not exist yet; macOS VMs boot without the tool cache until it does."),
        ])
        #expect(try load(runner("{ image: /a.img, enabled: false }")).runners.first?.vm.toolCache?.activeImage == nil)
    }

    @Test func anImageSandBuildsGivesNoDoesNotExistWarning() throws {
        let missing = try TemporaryFolders.make("images").appendingPathComponent("later.img").path
        #expect(try toolCacheIssues(runner("{ image: \(missing), build: true }")).isEmpty)
    }

    @Test func builderKeysUnderBuildFalseOrBesideANamedImageAreOneWarning() throws {
        let image = try imageFile()
        #expect(try toolCacheIssues(runner("{ image: \(image), build: false, defaults: none, refresh: 1d }")) == [.init(
            severity: .warning,
            message: "runner slot: vm.toolCache.defaults and vm.toolCache.refresh are ignored, since build is false; sand never builds this image."
        )])
        #expect(try toolCacheIssues(runner("{ image: \(image), script: echo }")) == [.init(
            severity: .warning,
            message: "runner slot: vm.toolCache.script is ignored, since an image named without build: true is used as it is; sand never builds this image."
        )])
    }

    @Test(arguments: [
        ("{ enabled: true, tools: { add: { java: [\"21.*\"] } } }", "runner slot: vm.toolCache.tools.add.java: sand does not cache Java, since setup-java downloads from each vendor's own API; the tools are go, node, python, ruby."),
        ("{ enabled: true, tools: { remove: { dotnet: [\"8.*\"] } } }", "runner slot: vm.toolCache.tools.remove.dotnet is not a tool sand caches; the tools are go, node, python, ruby."),
        ("{ enabled: true, tools: { add: { python: [\"3.x\"] } } }", "runner slot: vm.toolCache.tools.add.python: the version pattern '3.x' may only use digits, '.', '*' and '?'; write it as GitHub's toolset files do, such as 3.12.*."),
        ("{ enabled: true, tools: { add: { python: [\"3.13t\"] } } }", "runner slot: vm.toolCache.tools.add.python: the version pattern '3.13t' names a free-threaded build, which GitHub's macOS builds offer only as a separate framework that sand does not install; write it as GitHub's toolset files do, such as 3.12.*."),
        ("{ enabled: true, tools: { add: { node: [\"\"] } } }", "runner slot: vm.toolCache.tools.add.node: the version pattern '' must not be empty; write it as GitHub's toolset files do, such as 3.12.*."),
        ("{ enabled: true, defaults: github@main }", "runner slot: vm.toolCache.defaults must be github, none, or github@ followed by 7 to 40 lowercase hex characters of an actions/runner-images commit, not 'github@main'."),
        ("{ enabled: true, refresh: always }", "runner slot: vm.toolCache.refresh: always would rebuild the image on every start of sand; use an interval such as 7d, or never."),
        ("{ enabled: true, actions: { add: [actions/checkout] } }", "runner slot: vm.toolCache.actions.add: 'actions/checkout' is not owner/repo@ref or owner/repo/path@ref."),
        ("{ enabled: true, actions: { remove: [checkout] } }", "runner slot: vm.toolCache.actions.remove: 'checkout' is not owner/repo."),
        ("{ image: /images/cache.img.lock.json, build: true }", "runner slot: vm.toolCache.image must not contain '.lock.json', which sand uses for the files it keeps next to the image: /images/cache.img.lock.json."),
    ])
    func eachBadBuilderValueIsAnError(toolCache: String, message: String) throws {
        let issues = try toolCacheIssues(runner(toolCache))
        #expect(issues.filter { $0.severity == .error }.map(\.message) == [message])
    }

    @Test func aBadRefreshNamesTheIntervalForms() throws {
        let issues = try toolCacheIssues(runner("{ enabled: true, refresh: soon }"))
        #expect(issues.map(\.message) == ["runner slot: vm.toolCache.refresh must be an interval or never, not 'soon'. An interval is \(ConfigDuration.acceptedForms)"])
    }

    @Test func defaultsNoneWithNothingAddedIsAWarning() throws {
        #expect(try toolCacheIssues(runner("{ enabled: true, defaults: none }")) == [.init(severity: .warning, message: "runner slot: vm.toolCache.defaults is none and nothing is added, so sand builds an empty tool cache.")])
        #expect(try toolCacheIssues(runner("{ enabled: true, defaults: none, script: echo }")).isEmpty)
    }

    @Test func twoVMsNamingOneImageWithDifferentSpecsAreRefusedByName() throws {
        let config = try load("""
            runners:
              - name: one
                vm: { source: { type: local, name: golden }, toolCache: { enabled: true } }
                provisioner: { type: script, config: { run: ./job.sh } }
              - name: two
                vm: { source: { type: local, name: other }, toolCache: { enabled: true, tools: { remove: { go: ["*"] } } } }
                provisioner: { type: script, config: { run: ./job.sh } }
              - name: three
                vm: { source: { type: local, name: other }, toolCache: { enabled: true, refresh: never } }
                provisioner: { type: script, config: { run: ./job.sh } }
            """)
        let image = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/sand/tool-cache/macos-arm64.img").path
        #expect(ConfigValidator().validate(config).filter { $0.message.contains("toolCache") }.map(\.message) == [
            "vm.toolCache.image \(image) is used by runner one and runner two with different build, defaults, tools, actions or script; an image is built one way, so give them the same settings or different images.",
        ])
    }

    @Test func twoBuiltImagesWithOneStemInOneFolderAreRefused() throws {
        let folder = try TemporaryFolders.make("images").path
        let config = try load("""
            runners:
              - name: one
                vm: { source: { type: local, name: golden }, toolCache: { image: \(folder)/cache.img, build: true } }
                provisioner: { type: script, config: { run: ./job.sh } }
              - name: two
                vm: { source: { type: local, name: golden }, toolCache: { image: \(folder)/cache, build: true } }
                provisioner: { type: script, config: { run: ./job.sh } }
              - name: three
                vm: { source: { type: local, name: golden }, toolCache: { image: \(folder)/other.img, build: true } }
                provisioner: { type: script, config: { run: ./job.sh } }
            """)
        #expect(ConfigValidator().validate(config).filter { $0.severity == .error }.map(\.message) == [
            "vm.toolCache.image \(folder)/cache.img and \(folder)/cache are built by sand in one folder with the same name before the extension, so their downloads and build files would mix; give one of them another name.",
        ])
    }

    @Test func aBuiltImageAndTheSameImageUsedAsItIsAreRefused() throws {
        let image = try imageFile()
        let config = try load("""
            runners:
              - name: one
                vm: { source: { type: local, name: golden }, toolCache: { image: \(image), build: true } }
                provisioner: { type: script, config: { run: ./job.sh } }
              - name: two
                vm: { source: { type: local, name: golden }, toolCache: { image: \(image) } }
                provisioner: { type: script, config: { run: ./job.sh } }
            """)
        #expect(ConfigValidator().validate(config).contains { $0.severity == .error && $0.message.contains("used by runner one and runner two") })
    }

    @Test func privateActionsOnAnImageThatRunnersOfTwoOwnersCloneAreAWarning() throws {
        let config = try load("""
            defaults:
              vm:
                source: { type: local, name: golden }
                toolCache: { enabled: true, actions: { add: [acme/private@v1] } }
            runnerTypes:
              - name: mac
            github:
              - appId: 1
                privateKeyPath: /dev/null
                organizations: [acme, other]
            """)
        let image = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/sand/tool-cache/macos-arm64.img").path
        #expect(ConfigValidator().validate(config).filter { $0.message.contains("actions.add") }.map(\.message) == [
            "vm.toolCache.actions.add puts actions on \(image), which the runners of acme on github.com and other on github.com all clone; every job of every runner whose VMs use this image can read them, so give runners that must not share private actions an image of their own.",
        ])
    }

    @Test func aWritableMountInsideTheFolderOfABuiltImageIsRefused() throws {
        let folder = try TemporaryFolders.make("images")
        let image = folder.appendingPathComponent("cache.img").path
        let inside = folder.appendingPathComponent("work").path
        let issues = try toolCacheIssues(runner("{ image: \(image), build: true }", mounts: "\n      mounts: [{ host: \(inside), name: work, mode: rw }]"))
        #expect(issues.map(\.message) == ["runner slot: the writable mount \(inside) is inside \(folder.path), where sand keeps the downloads it builds vm.toolCache.image \(image) from; a job could change what goes onto the image. Set mode: ro, or move the image to a folder of its own."])
        #expect(try toolCacheIssues(runner("{ image: \(image) }", mounts: "\n      mounts: [{ host: \(inside), name: work, mode: rw }]")).count == 1)
    }

    @Test func aMistypedBuilderKeyIsNamed() throws {
        let issues = try load(runner("{ enabled: true, actions: { dotcomTokenPath: /t } }")).keyIssues
        #expect(issues == [.init(severity: .warning, message: "runner slot: unknown key 'vm.toolCache.actions.dotcomTokenPath'; did you mean 'vm.toolCache.actions.dotComTokenPath'?")])
    }

    @Test func anImageInsideAWritableMountIsRefusedAndInsideAReadOnlyOneIsNot() throws {
        let image = try imageFile()
        let folder = URL(fileURLWithPath: image).deletingLastPathComponent().path
        let writable = try toolCacheIssues(runner("{ image: \(image) }", mounts: "\n      mounts: [{ host: \(folder), name: shared, mode: rw }]"))
        #expect(writable == [.init(
            severity: .error,
            message: "runner slot: vm.toolCache.image \(image) is inside the writable mount \(folder); a job could change the image that every later VM clones. Set mode: ro, or move the image out of the mount."
        )])
        let readOnly = try toolCacheIssues(runner("{ image: \(image) }", mounts: "\n      mounts: [{ host: \(folder), name: shared, mode: ro }]"))
        #expect(readOnly.isEmpty)
    }

    @Test func aWritableMountOfAnotherTypeIsRefusedToo() throws {
        let image = try imageFile()
        let folder = URL(fileURLWithPath: image).deletingLastPathComponent().path
        let config = try load("""
            runnerTypes:
              - name: mac
                vm: { source: { type: local, name: golden }, toolCache: { image: \(image) } }
              - name: ubuntu
                vm: { source: { type: local, name: noble }, guest: linux, mounts: [{ host: \(folder), name: shared, mode: rw }] }
            github:
              - appId: 1
                privateKeyPath: /dev/null
                organizations: [acme]
            """)
        let issues = ConfigValidator().validate(config).filter { $0.message.contains("toolCache") }
        #expect(issues.map(\.message) == ["runnerType ubuntu: vm.toolCache.image \(image) is inside the writable mount \(folder); a job could change the image that every later VM clones. Set mode: ro, or move the image out of the mount."])
    }

    @Test func aMissingImageIsOneWarningForEveryVMThatUsesIt() throws {
        let missing = try TemporaryFolders.make("images").appendingPathComponent("later.img").path
        let config = try load("""
            runners:
              - name: one
                vm: { source: { type: local, name: golden }, toolCache: { image: \(missing) } }
                provisioner: { type: script, config: { run: ./job.sh } }
              - name: two
                vm: { source: { type: local, name: golden }, toolCache: { image: \(missing) } }
                provisioner: { type: script, config: { run: ./job.sh } }
            """)
        let issues = ConfigValidator().validate(config).filter { $0.message.contains("toolCache") }
        #expect(issues == [.init(severity: .warning, message: "vm.toolCache.image \(missing) does not exist yet; macOS VMs boot without the tool cache until it does.")])
    }

    @Test func anImageOnlyALinuxTypeInheritsGivesNoWarning() throws {
        let missing = try TemporaryFolders.make("images").appendingPathComponent("later.img").path
        let config = try load("""
            defaults:
              vm:
                source: { type: local, name: golden }
                toolCache: { image: \(missing) }
            runnerTypes:
              - name: mac
                vm: { source: { type: local, name: golden }, toolCache: { enabled: false } }
              - name: ubuntu
                vm: { source: { type: local, name: noble }, guest: linux }
            github:
              - appId: 1
                privateKeyPath: /dev/null
                organizations: [acme]
            """)
        #expect(ConfigValidator().validate(config).filter { $0.message.contains("toolCache") }.isEmpty)
    }

    @Test func aMissingImageWithAColonIsOnlyItsError() throws {
        let issues = try toolCacheIssues(runner(#"{ image: "/images/a:b.img" }"#))
        #expect(issues.map(\.severity) == [.error])
    }

    private static let diskSize = "vm.diskSizeGb does not grow a macOS guest's own disk while vm.toolCache attaches a disk, because the Tart guest agent grows that disk at boot only when no other APFS disk is attached, so the guest keeps its image's disk size. Use an image with a larger disk, or set vm.toolCache.enabled: false for this VM."

    @Test func aDiskSizeWithTheToolCacheOnAMacOSVMIsAWarningThatSaysWhy() throws {
        let image = try imageFile()
        let config = try load("""
            defaults:
              vm:
                source: { type: local, name: golden }
                toolCache: { image: \(image) }
            runnerTypes:
              - name: mac
                vm: { source: { type: local, name: golden }, diskSizeGb: 120 }
              - name: plain
                vm: { source: { type: local, name: golden }, diskSizeGb: 120, toolCache: { enabled: false } }
              - name: ubuntu
                vm: { source: { type: local, name: noble }, guest: linux, diskSizeGb: 120 }
            runners:
              - name: slot
                vm: { source: { type: local, name: golden }, diskSizeGb: 80, toolCache: { image: \(image) } }
                provisioner: { type: script, config: { run: ./job.sh } }
            github:
              - appId: 1
                privateKeyPath: /dev/null
                organizations: [acme]
            """)
        let issues = ConfigValidator().validate(config).filter { $0.message.contains("vm.diskSizeGb") }
        #expect(issues == [
            .init(severity: .warning, message: "runner slot: \(Self.diskSize)"),
            .init(severity: .warning, message: "runnerType mac: \(Self.diskSize)"),
        ])
    }

    // A built image is attached like a hand-made one, so a VM that gets it keeps its own disk size all the same.
    @Test func aDiskSizeBesideAnImageSandBuildsIsTheSameWarning() throws {
        let config = try load("""
            runnerTypes:
              - name: mac
                vm: { source: { type: local, name: golden }, diskSizeGb: 120, toolCache: { enabled: true } }
              - name: named
                vm: { source: { type: local, name: golden }, diskSizeGb: 120, toolCache: { image: /tmp/sand-built.img, build: true } }
            github:
              - appId: 1
                privateKeyPath: /dev/null
                organizations: [acme]
            """)
        #expect(config.resolvedRunnerTypes.allSatisfy { $0.vm?.toolCache?.builds == true })
        let issues = ConfigValidator().validate(config).filter { $0.message.contains("vm.diskSizeGb") }
        #expect(issues == [
            .init(severity: .warning, message: "runnerType mac: \(Self.diskSize)"),
            .init(severity: .warning, message: "runnerType named: \(Self.diskSize)"),
        ])
    }

    @Test func sandValidateAndDoctorBothSayIt() throws {
        let image = try imageFile()
        let path = try writeTempFile(contents: runner("{ image: \(image) }").replacingOccurrences(of: "toolCache:", with: "diskSizeGb: 80\n      toolCache:")).path
        let validated = ConfigValidator(detector: GuestOSDetector()).validate(try Config.loadForCommand(path: path))
        let doctored = try Doctor.parse(["--config", path]).loadConfig(.given(path)).issues

        #expect(validated.contains(.init(severity: .warning, message: "runner slot: \(Self.diskSize)")))
        #expect(doctored.contains(.init(severity: .warning, message: "runner slot: \(Self.diskSize)")))
    }

    @Test func enabledFalseSkipsEveryCheck() throws {
        let directory = try TemporaryFolders.make("not-an-image").path
        #expect(try toolCacheIssues(runner("{ image: \(directory), enabled: false }")).isEmpty)
        #expect(try toolCacheIssues(runner(#"{ image: "", enabled: false }"#)).isEmpty)
    }
}
