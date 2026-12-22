import Foundation

extension Date {
    /// A calendar day such as "Dec 21, 2026". The year is dropped when it matches the reference date's year.
    func dayLabel(in timeZone: TimeZone, omittingYearOf reference: Date? = nil) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let omitsYear = reference.map { calendar.isDate(self, equalTo: $0, toGranularity: .year) } ?? false
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
        if !omitsYear { style = style.year() }
        style.timeZone = timeZone
        return formatted(style)
    }
}

/// OpenAI's report covers the whole account, but can trail the current day.
/// It has no per-model prices, so spend always comes from local history.
struct CodexAccountUsage: Decodable, Sendable {
    let lifetimeTokens: Int64?
    let peakDailyTokens: Int64?
    let peakDate: Date?
    let currentStreakDays: Int64?
    let longestStreakDays: Int64?
    let periods: [Period]
    /// Today on its own, matching the provider summary. OpenAI can already be on tomorrow, which leaves this Mac's
    /// count for today out of the totals but not out of this figure.
    private(set) var today: Day?
    private let counts: [Date: Int64]
    var latestDay: Day? { periods.first?.days.last }

    // As new days arrive the page boundaries move. Keep the date being browsed on screen.
    func periodIndex(containing date: Date?) -> Int? {
        guard let date else { return periods.indices.first }
        return periods.firstIndex { $0.start <= date && date <= $0.end } ?? periods.indices.first
    }

    /// The reported count for the calendar day at `now`.
    func tokens(on now: Date, timeZone: TimeZone = .current) -> Int64? {
        counts[Day.key(for: now, in: timeZone)]
    }

    /// Fills the days after OpenAI's latest report with this Mac's counts. The account total already includes this
    /// Mac, so the two are never added together. Today keeps the larger count because its report can still be growing.
    /// Earlier gaps stay empty: OpenAI's days can start at another hour, so a later report may already hold that use.
    func filled(
        fromThisMac local: [(date: Date, tokens: Int64)], now: Date, timeZone: TimeZone = .current
    ) -> CodexAccountUsage {
        let today = Day.key(for: now, in: timeZone)
        let latest = latestDay?.date ?? .distantPast
        var counts = counts
        var filled: Set<Date> = []
        for day in local {
            let date = Day.key(for: day.date, in: timeZone)
            guard date >= latest else { continue }
            let isToday = date == today
            if let reported = counts[date] {
                guard isToday, day.tokens > reported else { continue }
            } else {
                // An idle Mac says nothing about a missing report, except that today has no count yet.
                guard isToday || day.tokens > 0 else { continue }
            }
            counts[date] = day.tokens
            filled.insert(date)
        }
        var usage = CodexAccountUsage(self, counts: counts, thisMac: filled)
        let reported = self.counts[today]
        let onThisMac = local.last { Day.key(for: $0.date, in: timeZone) == today }?.tokens
        if let onThisMac, onThisMac > reported ?? -1 {
            usage.today = Day(date: today, tokens: onThisMac, thisMacOnly: true)
        } else if let reported {
            usage.today = Day(date: today, tokens: reported)
        }
        return usage
    }

    struct Day: Sendable {
        let date: Date
        let tokens: Int64?
        /// The count covers only this Mac until OpenAI reports the day.
        var thisMacOnly = false

        // OpenAI supplies calendar labels without a time zone. Preserve them across travel and DST.
        var label: String { Self.label(for: date) }

        static func label(for date: Date, omittingYearOf reference: Date? = nil) -> String {
            date.dayLabel(in: .gmt, omittingYearOf: reference)
        }

        /// The key for a local calendar day, in the same form as OpenAI's date labels.
        static func key(for date: Date, in timeZone: TimeZone) -> Date {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let day = calendar.dateComponents([.year, .month, .day], from: date)
            calendar.timeZone = .gmt
            return calendar.date(from: day) ?? date
        }
    }

    private struct Summary: Decodable {
        let lifetimeTokens: Int64?
        let peakDailyTokens: Int64?
        let currentStreakDays: Int64?
        let longestStreakDays: Int64?
    }

    private struct Bucket: Decodable {
        let startDate: String
        let tokens: Int64
    }

    private enum CodingKeys: CodingKey { case summary, dailyUsageBuckets }

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        let summary = try data.decode(Summary.self, forKey: .summary)
        lifetimeTokens = summary.lifetimeTokens
        peakDailyTokens = summary.peakDailyTokens
        currentStreakDays = summary.currentStreakDays
        longestStreakDays = summary.longestStreakDays
        guard [lifetimeTokens, peakDailyTokens, currentStreakDays, longestStreakDays].allSatisfy({ ($0 ?? 0) >= 0 })
        else { throw QuotaError.invalidResponse }

        let buckets = try data.decodeIfPresent([Bucket].self, forKey: .dailyUsageBuckets) ?? []
        let format = Date.ISO8601FormatStyle().year().month().day()
        var counts: [Date: Int64] = [:]
        for bucket in buckets {
            guard bucket.tokens >= 0, bucket.startDate.utf8.count == 10,
                let date = try? format.parse(bucket.startDate), format.format(date) == bucket.startDate,
                counts.updateValue(bucket.tokens, forKey: date) == nil
            else { throw QuotaError.invalidResponse }
        }
        guard
            lifetimeTokens != nil || peakDailyTokens != nil || currentStreakDays != nil || longestStreakDays != nil
                || !counts.isEmpty
        else {
            throw QuotaError.invalidResponse
        }
        peakDate = counts.lazy.filter { $0.value == summary.peakDailyTokens }.map(\.key).min()
        periods = Self.periods(counts)
        self.counts = counts
    }

    private init(_ report: CodexAccountUsage, counts: [Date: Int64], thisMac: Set<Date>) {
        lifetimeTokens = report.lifetimeTokens
        currentStreakDays = report.currentStreakDays
        longestStreakDays = report.longestStreakDays
        // The record is the account's. This Mac's count can include other accounts, so it never sets the peak.
        peakDailyTokens = report.peakDailyTokens
        peakDate = report.peakDate
        periods = Self.periods(counts, thisMac: thisMac)
        self.counts = counts
    }

    private static func periods(_ counts: [Date: Int64], thisMac: Set<Date> = []) -> [Period] {
        var pages: [Period] = []
        for date in counts.keys.sorted(by: >) {
            if let previous = pages.last, date >= previous.start { continue }
            pages.append(Period(through: date, counts: counts, thisMac: thisMac))
        }
        return pages
    }

    struct Period: Sendable {
        let start: Date
        let end: Date
        let days: [Day]
        let week: Total
        let month: Total

        // The GMT keys represent date labels only. A missing report is different from a reported zero.
        fileprivate init(through end: Date, counts: [Date: Int64], thisMac: Set<Date>) {
            self.end = end
            start = end.addingTimeInterval(-29 * 86_400)
            days = (0..<30).reversed().map { offset in
                let date = end.addingTimeInterval(-Double(offset) * 86_400)
                return Day(date: date, tokens: counts[date], thisMacOnly: thisMac.contains(date))
            }
            week = Total(days.suffix(7))
            month = Total(days[...])
        }
    }

    struct Total: Sendable {
        let days: Int
        let reported: Int
        let tokens: Int64?
        /// Includes a day counted on this Mac. OpenAI's days can start at another hour, so it can overlap a reported day.
        let estimated: Bool

        fileprivate init(_ days: ArraySlice<Day>) {
            self.days = days.count
            estimated = days.contains(where: \.thisMacOnly)
            let counts = days.compactMap(\.tokens)
            reported = counts.count
            var total: Int64 = 0
            for count in counts {
                guard count <= Int64.max - total else {
                    tokens = nil
                    return
                }
                total += count
            }
            tokens = counts.isEmpty ? nil : total
        }
    }
}
