import Foundation

/// A struct that represents a it reports its rtmp status.
@dynamicMemberLookup
public struct RTMPStatus: Sendable {
    /// The string that represents a specific event.
    public let code: String
    /// The string that is either "status" or "error".
    public let level: String
    /// The string that is code description.
    public let description: String

    private let data: AMFObject?

    init?(_ data: AMFObject?) {
        guard let data, let code = Self.amfString(data["code"]) else {
            return nil
        }
        // go2rtc/nginx-rtmp often omits `level` on onStatus; treat as success status.
        let level = Self.amfString(data["level"]) ?? "status"
        self.data = data
        self.code = code
        self.level = level
        self.description = Self.amfString(data["description"]) ?? ""
    }

    init(code: String, level: String, description: String) {
        self.code = code
        self.level = level
        self.description = description
        self.data = nil
    }

    private static func amfString(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let s = value as? String { return s }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional, let child = mirror.children.first {
            return amfString(child.value)
        }
        return nil
    }

    public subscript(dynamicMember key: String) -> String? {
        guard let value = data?[key] else { return nil }
        return Self.amfString(value)
    }

    public subscript(dynamicMember key: String) -> Double? {
        guard let value = data?[key] as? Double else {
            return nil
        }
        return value
    }
}
