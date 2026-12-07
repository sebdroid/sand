import Foundation
import Synchronization

// What a script entry's command gets besides its own text: SAND_VM_NAME, and each secret as an environment variable
// that the prelude reads from standard input, so no value is in an argument on the Mac or in the guest.
struct ScriptInput: Sendable {
    struct Secret: Sendable, Equatable {
        let name: String
        let value: String
    }

    var secrets: [Secret] = []

    var values: [String] {
        secrets.map(\.value)
    }

    func commandInput(vm: String, names: [String]) -> CommandInput {
        let byName = Dictionary(secrets.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        let exported = CommandInput.exporting(names.map { Secret(name: $0, value: byName[$0] ?? "") })
        return CommandInput(prelude: "export SAND_VM_NAME=\(Self.quoted(vm))\n" + exported.prelude, standardInput: exported.standardInput)
    }

    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

extension CommandInput {
    // Every value ends with a newline, the last one too, since read fails on a last line without one. A value that is
    // not one line fails the command as a missing one does, rather than sending only its first line.
    static func exporting(_ secrets: [ScriptInput.Secret]) -> CommandInput {
        if let split = secrets.first(where: { $0.value.unicodeScalars.contains { $0 == "\n" || $0 == "\r" || $0 == "\0" } }) {
            return CommandInput(
                prelude: "echo 'sand: secret \(split.name) holds a line break or a NUL byte, so it cannot be sent as one line' >&2; exit 1\n",
                standardInput: .data(Data())
            )
        }
        let prelude = secrets.map { secret in
            "IFS= read -r \(secret.name) || { echo 'sand: secret \(secret.name) did not arrive on standard input' >&2; exit 1; }\nexport \(secret.name)\n"
        }.joined()
        let text = secrets.map { $0.value + "\n" }.joined()
        return CommandInput(prelude: prelude, standardInput: .data(Data(text.utf8)))
    }
}

enum ScriptSecretError: Error, Equatable, CustomStringConvertible {
    case unreadableFile(path: String, reason: String)
    case command(GitHubAppKeyError)
    case empty
    case lineBreak

    var description: String {
        switch self {
        case let .unreadableFile(path, reason):
            return "could not read \(path): \(reason)"
        case let .command(error):
            return error.description
        case .empty:
            return "the value is empty"
        case .lineBreak:
            return "the value holds a line break or a NUL byte, which the command could not read as one line"
        }
    }
}

// Each secret is read on the Mac, at start and at each config check, the file one directly and the command one
// as a privateKeyCommand is run: without a shell, in a process group of its own, with the same time limit.
enum ScriptSecretLoader {
    static func load(_ secret: Config.ScriptSecret, runner: PrivateKeyCommand = PrivateKeyCommand()) async throws(ScriptSecretError) -> String {
        var bytes: [UInt8]
        if let command = secret.command {
            do {
                let program = try PrivateKeyCommand.resolve(command.first ?? "")
                bytes = try await runner.run(program: program, arguments: Array(command.dropFirst()))
            } catch {
                throw .command(error)
            }
        } else {
            let path = secret.path ?? ""
            do {
                bytes = Array(try Data(contentsOf: URL(fileURLWithPath: path)))
            } catch {
                throw .unreadableFile(path: path, reason: fileErrorReason(error))
            }
        }
        defer { bytes.zeroize() }
        return try value(from: bytes)
    }

    // Trailing line ends are dropped, as a file or a command usually ends with one.
    static func value(from bytes: [UInt8]) throws(ScriptSecretError) -> String {
        var end = bytes.endIndex
        while end > bytes.startIndex, bytes[end - 1] == UInt8(ascii: "\n") || bytes[end - 1] == UInt8(ascii: "\r") {
            end -= 1
        }
        let kept = bytes[bytes.startIndex..<end]
        guard !kept.isEmpty else {
            throw .empty
        }
        guard !kept.contains(where: { $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") || $0 == 0 }) else {
            throw .lineBreak
        }
        return String(decoding: kept, as: UTF8.self)
    }

    // The secrets of each served entry that keeps a VM running, by entry name. The first one that cannot be read
    // stops the start, or refuses the reload, with the line sand doctor prints for it.
    static func loadAll(config: Config, only: [String], runner: PrivateKeyCommand = PrivateKeyCommand()) async throws -> [String: ScriptInput] {
        var inputs: [String: ScriptInput] = [:]
        for entry in config.script where entry.resolvedWarm > 0 && Config.serves(entry.name, only: only) {
            var input = ScriptInput()
            for name in entry.secretNames {
                guard let secret = entry.secrets[name] else {
                    continue
                }
                do {
                    input.secrets.append(.init(name: name, value: try await load(secret, runner: runner)))
                } catch {
                    throw CommandFailure(problems: [failureLine(entry: entry, name: name, secret: secret, error)])
                }
            }
            inputs[entry.name] = input
        }
        return inputs
    }

    static func failureLine(entry: Config.ScriptEntry, name: String, secret: Config.ScriptSecret, _ error: ScriptSecretError) -> String {
        "\(entry.label): secrets.\(name).\(secret.setting): \(error)"
    }
}

// The values one served entry's VMs get. A loop reads them once, as its command starts, so a command keeps the values
// it started with while a config change that needs no reload puts new ones in place for the next VM.
final class ScriptInputHolder: Sendable {
    private let input: Mutex<ScriptInput>

    init(_ input: ScriptInput = ScriptInput()) {
        self.input = Mutex(input)
    }

    var current: ScriptInput {
        input.withLock { $0 }
    }

    // The names of the secrets whose value differs from the one held.
    func adopt(_ new: ScriptInput) -> [String] {
        input.withLock { held in
            let before = Dictionary(held.secrets.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
            let changed = new.secrets.filter { before[$0.name] != $0.value }.map(\.name)
            held = new
            return changed
        }
    }
}

// The values of each served script entry, by entry name, as sand runs with them or as a reload's check read them.
struct ScriptInputs: Sendable {
    struct Adopted: Sendable, Equatable {
        let entry: String
        let secret: String
        // The setting that names the secret and its entry, never the value.
        let setting: String
    }

    private var held: [String: (entry: Config.ScriptEntry, holder: ScriptInputHolder)] = [:]

    static func load(config: Config, only: [String], runner: PrivateKeyCommand = PrivateKeyCommand()) async throws -> ScriptInputs {
        let loaded = try await ScriptSecretLoader.loadAll(config: config, only: only, runner: runner)
        var inputs = ScriptInputs()
        for entry in config.script {
            if let input = loaded[entry.name] {
                inputs.held[entry.name] = (entry, ScriptInputHolder(input))
            }
        }
        return inputs
    }

    func holder(for entry: String) -> ScriptInputHolder? {
        held[entry]?.holder
    }

    // Takes the values `loaded` holds for each entry these hold too, and returns each secret whose value changed.
    func adopt(_ loaded: ScriptInputs) -> [Adopted] {
        held.values.flatMap { entry, holder -> [Adopted] in
            guard let new = loaded.held[entry.name] else {
                return []
            }
            return holder.adopt(new.holder.current).compactMap { name in
                entry.secrets[name].map { Adopted(entry: entry.name, secret: name, setting: "secrets.\(name).\($0.setting) of \(entry.label)") }
            }
        }.sorted { $0.setting < $1.setting }
    }
}
