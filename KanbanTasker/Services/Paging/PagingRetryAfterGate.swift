import Foundation

/// Read-side backpressure only. No timers, automatic retries or mutation replay.
/// The API client owns this actor across board/query/window navigation. A new
/// authentication generation cannot inherit an old account's retry deadline.
actor PagingRetryAfterGate {
    struct Owner: Hashable, Sendable {
        let userID: Int?
        let generation: UInt64
    }

    private struct Key: Hashable {
        let owner: Owner
        // A 429 can be account-wide; a 503 preparation deadline is route-specific.
        let route: String?
    }
    private struct Deadline {
        let date: Date
        let status: Int
    }
    private var deadlines: [Key: Deadline] = [:]

    func check(owner: Owner, path: String, now: Date = Date()) throws {
        deadlines = deadlines.filter { $0.value.date > now }
        let candidates = [deadlines[Key(owner: owner, route: nil)],
                          deadlines[Key(owner: owner, route: path)]].compactMap { $0 }
        guard let deadline = candidates.max(by: { $0.date < $1.date }) else { return }
        throw APIError.requestFailed(deadline.status,
            "Please wait a moment and try again.", path: path)
    }

    func record(status: Int, retryAfter: String?, owner: Owner, path: String,
                now: Date = Date()) {
        guard status == 429 || status == 503,
              let date = Self.deadline(retryAfter, now: now), date > now else { return }
        deadlines = deadlines.filter { $0.value.date > now }
        let key = Key(owner: owner, route: status == 429 ? nil : path)
        // A concurrent short response must not shorten the longer server deadline.
        if let existing = deadlines[key], existing.date >= date { return }
        deadlines[key] = Deadline(date: date, status: status)
    }

    nonisolated static func isPagedRead(method: String?, path: String, hasPageSize: Bool = false) -> Bool {
        method == "GET" && (hasPageSize || path.hasSuffix("/page") || path.hasPrefix("/api/v1/agenda/")
                           || path == "/api/v1/paging/capabilities")
    }

    nonisolated static func deadline(_ value: String?, now: Date) -> Date? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (48...57).contains($0) }),
           let seconds = TimeInterval(value), seconds.isFinite {
            return now.addingTimeInterval(seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        formatter.isLenient = false
        return formatter.date(from: value)
    }
}
