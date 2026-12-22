import SwiftUI

/// One Codex history: OpenAI's daily totals for the account, with this Mac filling days not reported yet.
struct CodexAccountHistory: View {
    let usage: CodexAccountUsage
    let today: Date
    /// This Mac's scan skipped some records, so the days it fills can be low.
    let localPartial: Bool
    let selectedEnd: Date?
    let selectEnd: @MainActor (Date?) -> Void
    @LocalState private var selectedDay: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let index = usage.periodIndex(containing: selectedEnd) {
                overview(usage.periods[index], index: index)
            } else if let lifetime = usage.lifetimeTokens {
                HistoryOverview(
                    title: "Lifetime", value: lifetime.formatted(.number), unit: lifetime == 1 ? "token" : "tokens",
                    spokenTitle: "Lifetime", spokenValue: HistoryText.tokens(lifetime),
                    identifier: "account-lifetime", help: "The lifetime total reported by OpenAI.",
                    provider: .codex, selection: .constant(nil)
                ) {}
            }
            HistoryStatGrid(stats: stats)
            if localPartial,
                usage.today?.thisMacOnly == true || usage.periods.first?.days.contains(where: \.thisMacOnly) == true
            {
                Text("* Partial. Some records on this Mac couldn’t be read.")
                    .font(.caption).foregroundStyle(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("account-local-partial")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Codex tokens")
        .accessibilityIdentifier("codex-account-history")
    }

    private func overview(_ period: CodexAccountUsage.Period, index: Int) -> some View {
        let total = period.month
        let end = CodexAccountUsage.Day.label(for: period.end)
        let title =
            coverage(total) ?? (period.end == today ? "Last 30 days" : "30 days to " + shortLabel(period.end))
        return HistoryOverview(
            title: title, value: amount(total, format: { $0.formatted(.number) }),
            unit: total.tokens == nil ? nil : total.tokens == 1 ? "token" : "tokens",
            spokenTitle: title + ", through " + end,
            spokenValue: spokenAmount(total), identifier: "account-total-30",
            help: "OpenAI’s daily counts for your account through \(end)."
                + (total.estimated ? " " + Self.estimateNote : ""),
            provider: .codex,
            days: period.days.map {
                HistoryDay(
                    date: $0.date, tokens: $0.tokens,
                    label: $0.label + ($0.thisMacOnly ? " · this Mac so far" : ""),
                    partial: $0.thisMacOnly && localPartial)
            },
            firstDayLabel: shortLabel(period.start),
            lastDayLabel: period.end == today ? "Today" : shortLabel(period.end),
            chartLabel: "Daily Codex tokens, 30 days", chartIdentifier: "account-daily-chart",
            selection: $selectedDay
        ) {
            if usage.periods.count > 1 { pager(index) }
        }
    }

    private func pager(_ index: Int) -> some View {
        HStack(spacing: 2) {
            pageButton("Earlier dates", image: "chevron.backward", identifier: "account-earlier") {
                if usage.periods.indices.contains(index + 1) { selectEnd(usage.periods[index + 1].end) }
            }
            .disabled(index == usage.periods.count - 1)
            pageButton("Later dates", image: "chevron.forward", identifier: "account-later") {
                selectEnd(index > 1 ? usage.periods[index - 1].end : nil)
            }
            .disabled(index == 0)
        }
    }

    private func pageButton(
        _ title: LocalizedStringKey, image: String, identifier: String, action: @escaping @MainActor () -> Void
    ) -> some View {
        Button {
            selectedDay = nil
            action()
        } label: {
            Label(title, systemImage: image)
                .labelStyle(.iconOnly)
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(title)
        .accessibilityIdentifier(identifier)
    }

    private var stats: [HistoryStat] {
        var stats = usage.periods.isEmpty ? [] : [todayStat]
        if let index = usage.periodIndex(containing: selectedEnd) {
            let period = usage.periods[index]
            let week = period.week
            let end = CodexAccountUsage.Day.label(for: period.end)
            stats.append(
                HistoryStat(
                    label: coverage(week)
                        ?? (period.end == today ? "Last 7 days" : "7 days to " + shortLabel(period.end)),
                    value: amount(week, format: { HistoryText.compact($0) }),
                    spokenLabel: (coverage(week) ?? "7 days") + ", through " + end,
                    spokenValue: spokenAmount(week), identifier: "account-total-7",
                    help: amount(week, format: HistoryText.tokens) + " through " + end
                        + (week.estimated ? ". " + Self.estimateNote : "")))
        }
        if let peak = usage.peakDailyTokens {
            let day = usage.peakDate.map { CodexAccountUsage.Day.label(for: $0) }
            stats.append(
                HistoryStat(
                    label: usage.peakDate.map { "Peak · " + shortLabel($0) } ?? "Peak day",
                    value: HistoryText.compact(peak), spokenLabel: "Peak day",
                    spokenValue: (day.map { $0 + ", " } ?? "") + HistoryText.tokens(peak),
                    identifier: "account-peak"))
        }
        if !usage.periods.isEmpty, let lifetime = usage.lifetimeTokens {
            stats.append(
                HistoryStat(
                    label: "Lifetime", value: HistoryText.compact(lifetime), spokenLabel: "Lifetime",
                    spokenValue: HistoryText.tokens(lifetime), identifier: "account-lifetime"))
        }
        for (label, days, identifier) in [
            ("Current streak", usage.currentStreakDays, "account-streak"),
            ("Longest streak", usage.longestStreakDays, "account-longest-streak"),
        ] {
            guard let days else { continue }
            let duration = days.formatted(.number) + (days == 1 ? " day" : " days")
            stats.append(
                HistoryStat(
                    label: label, value: duration, spokenLabel: label, spokenValue: duration, identifier: identifier))
        }
        return stats
    }

    private var todayStat: HistoryStat {
        let day = usage.today ?? usage.periods.first?.days.last { $0.date == today }
        guard let day, let tokens = day.tokens else {
            return HistoryStat(
                label: "Today", value: "—", spokenLabel: "Today", spokenValue: "No report yet",
                identifier: "account-today", help: "OpenAI hasn’t reported today yet.")
        }
        let exact = HistoryText.tokens(tokens)
        let partial = day.thisMacOnly && localPartial
        return HistoryStat(
            label: "Today", value: HistoryText.compact(tokens) + (partial ? "*" : ""), spokenLabel: "Today",
            spokenValue: exact + (day.thisMacOnly ? ", this Mac so far" : "") + (partial ? ", partial" : ""),
            identifier: "account-today",
            help: exact
                + (day.thisMacOnly ? " on this Mac so far. Other devices appear once OpenAI reports today." : ""))
    }

    /// Names the days with data when a period has gaps, so a subtotal never reads as a full total.
    private func coverage(_ total: CodexAccountUsage.Total) -> String? {
        guard total.reported != total.days else { return nil }
        return "\(total.reported) of \(total.days) days"
    }

    private static let estimateNote =
        "≈ means it includes this Mac’s count for days OpenAI hasn’t fully reported. OpenAI’s days can start at "
        + "another hour, so some use can count twice until then."

    private func amount(_ total: CodexAccountUsage.Total, format: (Int64) -> String) -> String {
        Self.amount(total, partial: localPartial, format: format)
    }

    private func spokenAmount(_ total: CodexAccountUsage.Total) -> String {
        Self.spokenAmount(total, partial: localPartial)
    }

    static func amount(
        _ total: CodexAccountUsage.Total, partial: Bool, format: (Int64) -> String
    ) -> String {
        guard let tokens = total.tokens else { return total.reported == 0 ? "No report" : "Out of range" }
        return total.estimated ? "≈" + format(tokens) + (partial ? "*" : "") : format(tokens)
    }

    static func spokenAmount(_ total: CodexAccountUsage.Total, partial: Bool) -> String {
        guard total.estimated, let tokens = total.tokens else {
            return amount(total, partial: partial, format: HistoryText.tokens)
        }
        return "estimated " + HistoryText.tokens(tokens) + (partial ? ", partial" : "")
    }

    private func shortLabel(_ date: Date) -> String {
        CodexAccountUsage.Day.label(for: date, omittingYearOf: today)
    }
}
