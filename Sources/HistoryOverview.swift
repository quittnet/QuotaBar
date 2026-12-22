import SwiftUI

/// One calendar day in the Details chart. A missing report is different from a reported zero.
struct HistoryDay {
    let date: Date
    let tokens: Int64?
    let label: String
    /// Some of this Mac's records couldn't be read, so the count can be low.
    var partial = false

    var title: String { label + (partial ? "*" : "") }
    var spoken: String { label + ", " + (tokens.map(HistoryText.tokens) ?? "No report") + (partial ? ", partial" : "") }
}

/// A secondary figure below the chart. VoiceOver and the tooltip carry the exact amount.
struct HistoryStat {
    let label: String
    let value: String
    let spokenLabel: String
    let spokenValue: String
    let identifier: String
    var help: String?
}

enum HistoryText {
    static func tokens(_ count: Int64) -> String {
        count.formatted(.number) + (count == 1 ? " token" : " tokens")
    }

    /// Three significant digits are enough to compare periods at a glance, such as 4.05B.
    static func compact(_ count: Int64, locale: Locale = .current) -> String {
        guard count >= 10_000 else { return count.formatted(.number.locale(locale)) }
        return count.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)).locale(locale))
    }
}

/// The headline total and its daily chart. Pointing at a day replaces the headline with that day's count,
/// so the chart needs no second readout and the panel keeps its height.
struct HistoryOverview<Accessory: View>: View {
    let title: String
    let value: String
    var unit: String?
    let spokenTitle: String
    let spokenValue: String
    let identifier: String
    let help: String
    let provider: UsageProvider
    var days: [HistoryDay] = []
    var firstDayLabel = ""
    var lastDayLabel = ""
    var chartLabel = ""
    var chartIdentifier = ""
    @Binding var selection: Date?
    @ViewBuilder let accessory: Accessory

    var body: some View {
        let selected = days.first { $0.date == selection }
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 2) {
                    Text(verbatim: selected?.title ?? title)
                        .font(.callout).foregroundStyle(.caption)
                        .accessibilityHidden(true)
                    Spacer(minLength: 0)
                    accessory
                }
                .frame(minHeight: 20)
                headline(selected)
            }
            if !days.isEmpty {
                DailyTokenChart(
                    days: days, provider: provider, firstDayLabel: firstDayLabel, lastDayLabel: lastDayLabel,
                    label: chartLabel, identifier: chartIdentifier, selection: $selection)
            }
        }
    }

    private func headline(_ selected: HistoryDay?) -> some View {
        let amount = selected.map { $0.tokens?.formatted(.number) ?? "No report" } ?? value
        let suffix = selected.map { $0.tokens == nil ? nil : $0.tokens == 1 ? "token" : "tokens" } ?? unit
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(verbatim: amount).font(.system(size: 24, weight: .semibold))
            if let suffix {
                Text(verbatim: suffix).font(.callout).foregroundStyle(.caption)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .help(help)
        // The chart reports the selected day. This element always describes the whole period.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenTitle)
        .accessibilityValue(spokenValue)
        .accessibilityIdentifier(identifier)
    }
}

struct HistoryStatGrid: View {
    let stats: [HistoryStat]

    var body: some View {
        // Four figures make two even rows instead of leaving one alone.
        let columns = stats.count == 4 ? 2 : 3
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 9) {
            ForEach(Array(stride(from: 0, to: stats.count, by: columns)), id: \.self) { start in
                GridRow {
                    ForEach(start..<start + columns, id: \.self) { index in
                        if stats.indices.contains(index) {
                            tile(stats[index])
                        } else {
                            // Keep a short last row on the same column widths.
                            Color.clear.frame(height: 0).frame(maxWidth: .infinity).accessibilityHidden(true)
                        }
                    }
                }
            }
        }
    }

    private func tile(_ stat: HistoryStat) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: stat.label).font(.subheadline).foregroundStyle(.caption)
            Text(verbatim: stat.value).font(.system(size: 14, weight: .semibold))
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .help(stat.help ?? stat.spokenValue)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(stat.spokenLabel)
        .accessibilityValue(stat.spokenValue)
        .accessibilityIdentifier(stat.identifier)
    }
}

private struct DailyTokenChart: View {
    let days: [HistoryDay]
    let provider: UsageProvider
    let firstDayLabel: String
    let lastDayLabel: String
    let label: String
    let identifier: String
    @Binding var selection: Date?
    @LocalState private var hovering = false
    @FocusState private var focused: Bool
    @Environment(\.layoutDirection) private var layoutDirection

    private static let peakLabelHeight: CGFloat = 14

    private func select(_ index: Int) {
        selection = days[min(days.count - 1, max(0, index))].date
    }

    var body: some View {
        let selected = days.firstIndex { $0.date == selection }
        let index = selected ?? days.count - 1
        VStack(spacing: 3) {
            GeometryReader { geometry in
                bars(selected: selected, height: geometry.size.height - Self.peakLabelHeight)
                    .contentShape(Rectangle())
                    .onContinuousHover { hover($0, width: geometry.size.width) }
            }
            .frame(height: 66)
            Divider()
            HStack {
                Text(verbatim: firstDayLabel)
                Spacer(minLength: 8)
                Text(verbatim: lastDayLabel)
            }
            .font(.caption).foregroundStyle(.caption)
        }
        .focusable()
        .focused($focused)
        .onChange(of: focused) { if !focused && !hovering { selection = nil } }
        // A click keeps the day under the pointer without leaving a focus ring around the chart.
        .simultaneousGesture(TapGesture().onEnded { focused = false })
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            let forward: KeyEquivalent = layoutDirection == .rightToLeft ? .leftArrow : .rightArrow
            select(press.key == forward ? index + 1 : index - 1)
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(days[index].spoken)
        .accessibilityAdjustableAction { direction in
            select(direction == .increment ? index + 1 : index - 1)
        }
        .accessibilityIdentifier(identifier)
        .help("Move across the chart or use the arrow keys to read each day.")
    }

    private func hover(_ phase: HoverPhase, width: CGFloat) {
        guard case .active(let point) = phase else {
            hovering = false
            selection = nil
            return
        }
        hovering = true
        let position = point.x / max(1, width)
        select(Int((layoutDirection == .rightToLeft ? 1 - position : position) * CGFloat(days.count)))
    }

    private func bars(selected: Int?, height: CGFloat) -> some View {
        let maximum = days.compactMap(\.tokens).max() ?? 0
        let peak = maximum > 0 ? days.firstIndex { $0.tokens == maximum } : nil
        return HStack(alignment: .bottom, spacing: 2) {
            ForEach(days.indices, id: \.self) { index in
                let fraction = Double(days[index].tokens ?? 0) / Double(max(1, maximum))
                column(days[index], selected: selected.map { $0 == index }, height: max(2, height * fraction))
                    .overlay(alignment: peakAlignment(index)) {
                        if index == peak {
                            // The tallest bar gives the chart its scale.
                            Text(verbatim: HistoryText.compact(maximum) + (days[index].partial ? "*" : ""))
                                .font(.caption).foregroundStyle(.caption)
                                .fixedSize()
                                .frame(height: Self.peakLabelHeight, alignment: .top)
                        }
                    }
            }
        }
    }

    /// Near either end, the peak label grows inward instead of leaving the card.
    private func peakAlignment(_ index: Int) -> Alignment {
        if index < 2 { return .topLeading }
        return index >= days.count - 2 ? .topTrailing : .top
    }

    /// `selected` is nil until a day is chosen, so every bar rests at full strength.
    private func column(_ day: HistoryDay, selected: Bool?, height: CGFloat) -> some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: 2, topTrailingRadius: 2)
        return ZStack(alignment: .bottom) {
            if selected == true {
                // Even a day with no visible bar needs a clear selection.
                shape.fill(.quaternary).padding(.top, Self.peakLabelHeight)
            }
            shape
                .fill(day.tokens == nil ? Color.secondary : Color(nsColor: provider.accentColor))
                .opacity(selected == false ? 0.4 : 1)
                .frame(height: height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}
