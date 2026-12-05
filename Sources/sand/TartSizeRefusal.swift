import Foundation

// tart set refuses a disk smaller than the image's and, for a size below the image's or Apple's minimum, a CPU count
// or memory size. Only a change to the config can cure that, so sand says it once instead of retrying the boot.
struct TartSizeRefusal: LocalizedError, Equatable, Sendable {
    let key: String
    let sentence: String

    var errorDescription: String? {
        "tart refuses \(key): \"\(sentence)\""
    }

    init(key: String, sentence: String) {
        self.key = key
        self.sentence = sentence
    }

    init?(_ error: Error) {
        guard case let .failed(_, _, stderr, command)? = error as? ProcessRunnerError, command.prefix(2) == ["tart", "set"] else {
            return nil
        }
        for line in stderr.split(whereSeparator: \.isNewline) {
            let sentence = line.trimmingCharacters(in: .whitespaces).escapingControlCharacters()
            let lowered = sentence.lowercased()
            if lowered.contains("should be larger than the current disk size") {
                self.init(key: "vm.diskSizeGb", sentence: sentence)
                return
            }
            if lowered.contains("vm should have"), lowered.contains("at minimum") {
                self.init(key: lowered.contains("cpu cores") ? "vm.hardware.cpuCores" : "vm.hardware.ramGb", sentence: sentence)
                return
            }
        }
        return nil
    }
}
