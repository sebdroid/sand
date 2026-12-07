import Foundation

// Text that came from a setup step, made safe to print: a name, path or value a step wrote must not move the cursor,
// clear the screen or start a line that looks like one of sand's own, so every control character is spelled out and
// each value stays on one line inside double quotes.
enum StepText {
    static let limit = 256

    static func escaped(_ text: String, limit: Int = StepText.limit) -> String {
        var result = ""
        var count = 0
        for scalar in text.unicodeScalars {
            if count == limit {
                result += "..."
                break
            }
            count += 1
            switch scalar.value {
            case 0x0A:
                result += "\\n"
            case 0x00...0x1F, 0x7F...0x9F:
                result += String(format: "\\x%02X", scalar.value)
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func quoted(_ text: String, limit: Int = StepText.limit) -> String {
        "\"\(escaped(text, limit: limit))\""
    }
}
