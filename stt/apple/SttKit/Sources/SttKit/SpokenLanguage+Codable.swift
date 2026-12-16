import Foundation

/// Stored as its code, `"nl"` or `"en"` (`recording.json`, `contexts.json`). An unknown code
/// does not decode, so a file from a newer version with another language is never read as
/// Dutch and saved over.
extension SpokenLanguage: Codable {
    /// The language's code in files.
    public var code: String {
        switch self {
        case .nl: "nl"
        case .en: "en"
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let code = try container.decode(String.self)
        switch code {
        case "nl": self = .nl
        case "en": self = .en
        default:
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "unknown language \(code)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(code)
    }
}
