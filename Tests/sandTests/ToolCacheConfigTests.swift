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
        #expect(vms.contains { $0.toolCache?.activeImage == image })
        #expect(config.keyIssues.isEmpty)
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

    @Test func enabledWithoutAnImageIsRefused() throws {
        #expect(try toolCacheIssues(runner("{ enabled: true }")) == [.init(
            severity: .error,
            message: "runner slot: vm.toolCache.enabled is true, but vm.toolCache.image is not set; name the disk image to clone, or remove enabled."
        )])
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

    @Test func enabledFalseSkipsEveryCheck() throws {
        let directory = try TemporaryFolders.make("not-an-image").path
        #expect(try toolCacheIssues(runner("{ image: \(directory), enabled: false }")).isEmpty)
        #expect(try toolCacheIssues(runner(#"{ image: "", enabled: false }"#)).isEmpty)
    }
}
