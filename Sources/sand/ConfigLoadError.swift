import Foundation
import Yams

extension Config {
    static func describeLoadError(_ error: Error) -> String {
        switch error {
        case let error as DecodingError:
            let path: [CodingKey]
            let context: DecodingError.Context
            switch error {
            case .keyNotFound(let key, let keyContext):
                path = keyContext.codingPath + [key]
                context = keyContext
            case .typeMismatch(_, let typeContext),
                 .valueNotFound(_, let typeContext),
                 .dataCorrupted(let typeContext):
                path = typeContext.codingPath
                context = typeContext
            @unknown default:
                return error.localizedDescription
            }
            return "\(format(path)): \(context.debugDescription)"
        case let error as YamlError:
            return String(describing: error)
        default:
            return error.localizedDescription
        }
    }

    private static func format(_ path: [CodingKey]) -> String {
        var result = ""
        for key in path {
            if let index = key.intValue {
                result += "[\(index)]"
            } else {
                result += result.isEmpty ? key.stringValue : ".\(key.stringValue)"
            }
        }
        return result.isEmpty ? "config" : result
    }
}
