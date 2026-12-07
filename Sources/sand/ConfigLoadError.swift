import Foundation
import Yams

protocol ConfigEnum: RawRepresentable<String>, CaseIterable, Decodable {}

extension ConfigEnum {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let decoded = Self(rawValue: value) else {
            let allowed = Self.allCases.map(\.rawValue)
            let expected = allowed.count > 1 ? allowed.dropLast().joined(separator: ", ") + " or " + allowed.last! : allowed.joined()
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "expected \(expected), found \(value)")
        }
        self = decoded
    }
}

struct RunnersSectionRemoved: Error, Equatable {
    static let message = "runners is no longer read: move each entry to a runner type with a github or script entry, then remove the runners section. docs/moving-from-runners.md in the sand repository shows how."
}

extension Config {
    static func describeLoadError(_ error: Error) -> String {
        switch error {
        case is RunnersSectionRemoved:
            return RunnersSectionRemoved.message
        case let error as DecodingError:
            switch error {
            case let .keyNotFound(key, context):
                return located(context.codingPath + [key], "required key is missing")
            case let .typeMismatch(type, context):
                return located(context.codingPath, "expected \(expectation(type))")
            case let .valueNotFound(type, context):
                return located(context.codingPath, "expected \(expectation(type)), found no value")
            case let .dataCorrupted(context):
                if let yamlError = context.underlyingError as? YamlError {
                    return describe(yamlError)
                }
                return located(context.codingPath, context.debugDescription)
            @unknown default:
                return error.localizedDescription
            }
        case let error as YamlError:
            return describe(error)
        default:
            return error.localizedDescription
        }
    }

    private static func describe(_ error: YamlError) -> String {
        switch error {
        case let .scanner(_, problem, mark, _), let .parser(_, problem, mark, _), let .composer(_, problem, mark, _):
            return "line \(mark.line), column \(mark.column): not valid YAML (\(problem))"
        default:
            return "not valid YAML (\(error))"
        }
    }

    private static func expectation(_ type: Any.Type) -> String {
        switch type {
        case is Int.Type:
            return "an integer"
        case is Double.Type:
            return "a number"
        case is Bool.Type:
            return "true or false"
        case is String.Type:
            return "a string"
        case is Node.Mapping.Type:
            return "a mapping"
        case is Node.Sequence.Type:
            return "a list"
        case is Node.Scalar.Type:
            return "a single value"
        default:
            return "\(type)"
        }
    }

    private static func located(_ path: [CodingKey], _ problem: String) -> String {
        var result = ""
        for key in path {
            if let index = key.intValue {
                result += "[\(index)]"
            } else {
                result += result.isEmpty ? key.stringValue : ".\(key.stringValue)"
            }
        }
        return result.isEmpty ? problem : "\(result): \(problem)"
    }
}
