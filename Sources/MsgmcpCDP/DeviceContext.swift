import Foundation

/// The item context the contract allows. It deliberately carries no IP, user agent, device
/// model or location: the server would not store them and they widen the privacy surface.
public struct DeviceContext: Sendable, Equatable {
    public static let libraryName = "msgmcp-ios"
    public static let libraryVersion = "0.1.0"

    public var appVersion: String?
    public var appBuild: String?
    public var osName: String?
    public var osVersion: String?
    public var locale: String?
    public var timezone: String?

    public init(
        appVersion: String? = nil, appBuild: String? = nil, osName: String? = nil,
        osVersion: String? = nil, locale: String? = nil, timezone: String? = nil
    ) {
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.osName = osName
        self.osVersion = osVersion
        self.locale = locale
        self.timezone = timezone
    }

    public static func current(bundle: Bundle = .main) -> DeviceContext {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #if os(iOS)
        let osName = "iOS"
        #elseif os(macOS)
        let osName = "macOS"
        #else
        let osName = "unknown"
        #endif
        return DeviceContext(
            appVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            appBuild: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            osName: osName,
            osVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            locale: Locale.current.identifier.replacingOccurrences(of: "_", with: "-"),
            timezone: TimeZone.current.identifier
        )
    }

    /// Context strings are capped at 64 characters; values are truncated rather than letting
    /// one long build string get every event rejected with context_invalid.
    var json: JSONValue {
        func clip(_ value: String?) -> JSONValue? {
            guard let value, !value.isEmpty else { return nil }
            return .string(String(String.UnicodeScalarView(value.unicodeScalars.prefix(64))))
        }
        func group(_ fields: [String: String?]) -> JSONValue? {
            let members = fields.compactMapValues { clip($0) }
            return members.isEmpty ? nil : .object(members)
        }
        var context: [String: JSONValue] = [
            "library": ["name": .string(Self.libraryName), "version": .string(Self.libraryVersion)],
        ]
        context["app"] = group(["version": appVersion, "build": appBuild])
        context["os"] = group(["name": osName, "version": osVersion])
        context["locale"] = clip(locale)
        context["timezone"] = clip(timezone)
        return .object(context)
    }
}
