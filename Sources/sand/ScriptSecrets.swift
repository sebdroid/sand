import Foundation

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

    // Every value ends with a newline, the last one too, since read fails on a last line without one.
    func commandInput(vm: String, names: [String]) -> CommandInput {
        var prelude = "export SAND_VM_NAME=\(Self.quoted(vm))\n"
        for name in names {
            prelude += "IFS= read -r \(name) || { echo 'sand: secret \(name) did not arrive on standard input' >&2; exit 1; }\nexport \(name)\n"
        }
        let byName = Dictionary(secrets.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        let text = names.map { (byName[$0] ?? "") + "\n" }.joined()
        return CommandInput(prelude: prelude, standardInput: .data(Data(text.utf8)))
    }

    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
