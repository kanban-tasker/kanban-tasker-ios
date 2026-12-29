import Foundation

enum AppVersionInfo {
    static var currentDisplayValue: String {
        displayValue(infoDictionary: Bundle.main.infoDictionary ?? [:])
    }

    static var currentVersionDisplayValue: String {
        versionDisplayValue(infoDictionary: Bundle.main.infoDictionary ?? [:])
    }

    static var currentBuildDisplayValue: String {
        buildDisplayValue(infoDictionary: Bundle.main.infoDictionary ?? [:])
    }

    nonisolated static func versionDisplayValue(infoDictionary: [String: Any]) -> String {
        let version = normalizedString(infoDictionary["CFBundleShortVersionString"])
        return version.isEmpty ? "Unknown" : version
    }

    nonisolated static func buildDisplayValue(infoDictionary: [String: Any]) -> String {
        let build = normalizedString(infoDictionary["CFBundleVersion"])
        return build.isEmpty ? "Unknown" : build
    }

    nonisolated static func displayValue(infoDictionary: [String: Any]) -> String {
        let version = normalizedString(infoDictionary["CFBundleShortVersionString"])
        let build = normalizedString(infoDictionary["CFBundleVersion"])

        switch (version.isEmpty, build.isEmpty) {
        case (false, false):
            return build == version ? version : "\(version) (\(build))"
        case (false, true):
            return version
        case (true, false):
            return build
        case (true, true):
            return "Unknown"
        }
    }

    nonisolated private static func normalizedString(_ value: Any?) -> String {
        guard let string = value as? String else { return "" }
        return string.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
