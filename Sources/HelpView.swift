import SwiftUI

struct HelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Using the menu bar")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            entry(
                "Left-click",
                "Click a badge to open the dropdown. With Details collapsed, click the other badge to switch providers or the selected badge to close. With Details expanded, either badge closes or reopens the dropdown on the last provider you viewed."
            )
            entry(
                "Right-click",
                "Switch a current percentage between amount left and amount used. A two-finger click or Control-click does the same. You can also click a percentage inside the dropdown."
            )
            entry(
                "Refresh · ⌘R",
                "Refresh now and restart the three-minute countdown. Esc goes back one page or closes the usage view. Clicking outside closes the dropdown."
            )
            Divider()
            Text("Reading your usage")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            entry(
                "Percentages",
                "The menu bar shows each provider’s 5-hour limit when available. Otherwise it shows the limit with the least remaining. Choose \(MenuBarLimits.both.title) in Settings to show the other windows alongside the 5-hour limit. Three dots mean QuotaBar is checking. A dash means it has no current reading."
            )
            entry(
                "Pace forecast",
                "The solid bar shows your current percentage. The tick and the text beside the countdown estimate where it will be at reset if your pace holds. You can turn off Pace Forecast in Settings."
            )
            entry(
                "Providers and tokens",
                "Details → Tokens shows your whole Codex account, as reported by OpenAI. This Mac’s sessions fill in the latest days until OpenAI reports them. ≈ marks totals that include them and can count some use twice until then. Older Codex versions show this Mac’s history instead. Point at a bar to read that day, or at a rounded figure for the exact count. Claude tokens and all spend come from this Mac. Settings → Daily usage controls the line under each provider."
            )
            entry(
                "Resets",
                "The time under each bar counts down to its scheduled reset. Use Reset spends an available Codex reset only after you confirm."
            )
        }
        .padding(17)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func entry(_ title: String, _ explanation: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.callout.weight(.semibold))
            Text(explanation).font(.callout).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
