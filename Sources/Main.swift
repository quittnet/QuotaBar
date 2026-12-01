import AppKit

@main
enum QuotaBar {
    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--capture-claude-quota"]) {
            let order = ClaudeQuotaSource.CaptureOrder.current()
            let observedAt = Date()
            guard ProviderSelection.saved(in: .standard) != .codex else { return }
            let environment = ProcessInfo.processInfo.environment
            guard environment["QUOTABAR_SKIP_NESTED_CAPTURE"] != "1" else { return }
            // A copied settings.json can still invoke another profile's absolute wrapper.
            // The running Claude process determines the sign-in, including when it uses the default.
            let inherited = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.hasPrefix("/") ? $0 : nil }
            let profile =
                inherited.map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true)
            let file = ClaudeQuotaSource.cacheFile(for: profile, configuration: inherited)
            let payload: Data
            do {
                payload = try readStatusLine()
            } catch {
                try? ClaudeQuotaSource.invalidate(file: file, order: order, now: observedAt)
                exit(1)
            }
            do {
                try ClaudeQuotaSource.capture(statusLine: payload, file: file, order: order, now: observedAt)
                return
            } catch {
                exit(1)
            }
        }
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.setActivationPolicy(.accessory)
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }

    private static func readStatusLine() throws -> Data {
        let input = FileHandle.standardInput
        let maxBytes = 1024 * 1024
        var payload = Data()
        while let chunk = try input.read(upToCount: 16 * 1024), !chunk.isEmpty {
            guard chunk.count <= maxBytes - payload.count else { throw CocoaError(.fileReadTooLarge) }
            payload.append(chunk)
        }
        return payload
    }
}
