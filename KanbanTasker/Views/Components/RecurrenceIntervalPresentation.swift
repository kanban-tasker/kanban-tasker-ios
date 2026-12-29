/// Display-only copy; hiding an inactive interval must not reset its draft value.
nonisolated enum RecurrenceIntervalPresentation {
    static func intervalLabel(kind: String?, interval: Int) -> String? {
        guard let kind else { return nil }
        let unit: String
        switch kind.lowercased() {
        case "none": return nil
        case "daily": unit = interval == 1 ? "day" : "days"
        case "weekly": unit = interval == 1 ? "week" : "weeks"
        case "monthly": unit = interval == 1 ? "month" : "months"
        default: return "Repeat interval: \(interval)"
        }
        return "Every \(interval) \(unit)"
    }
}
