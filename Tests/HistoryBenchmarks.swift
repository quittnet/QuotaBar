import Foundation

/// Compile this same harness against both revisions with -O. Times cover read(), including file validation.
@main
struct HistoryBenchmarks {
    private struct Measurement: Encodable {
        let provider: String
        let messages: Int
        let coldMilliseconds: Double
        let unchangedMedianMilliseconds: Double
        let appendMilliseconds: Double
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quotabar-bench-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = ISO8601DateFormatter().date(from: "2026-11-18T15:00:00Z")!
        let messages = 50_000
        var measurements: [Measurement] = []
        for provider in ["codex", "claude"] {
            let home = root.appendingPathComponent(provider)
            let log = home.appendingPathComponent(
                provider == "codex" ? "sessions/history.jsonl" : "projects/history.jsonl")
            try FileManager.default.createDirectory(
                at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            func row(_ id: Int) -> String {
                if provider == "codex" {
                    return #"{"timestamp":"2026-11-18T14:00:00Z","type":"token_usage_record","#
                        + #""payload":{"thread_id":"t","response_id":"\#(id)","#
                        + #""usage":{"total_tokens":1}}}"#
                }
                return #"{"timestamp":"2026-11-18T14:00:00Z","type":"assistant","#
                    + #""message":{"id":"\#(id)","model":"test","stop_reason":"end_turn","#
                    + #""usage":{"input_tokens":0,"output_tokens":1}}}"#
            }
            try ((0..<messages).map(row).joined(separator: "\n") + "\n").write(
                to: log, atomically: true, encoding: .utf8)
            let codex = TokenHistory(home: home, calendar: calendar)
            let claude = ClaudeTokenHistory(home: home, calendar: calendar)
            func time(expected: Int64) throws -> Double {
                let start = ContinuousClock.now
                let totals = try provider == "codex" ? codex.read(now: now) : claude.read(now: now)
                let duration = start.duration(to: ContinuousClock.now).components
                precondition(totals.allTime == expected && totals.today == expected && !totals.partial)
                return Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
            }
            let cold = try time(expected: Int64(messages))
            var warm: [Double] = []
            for _ in 0..<21 { warm.append(try time(expected: Int64(messages))) }
            let stream = try FileHandle(forWritingTo: log)
            try stream.seekToEnd()
            try stream.write(contentsOf: Data((row(messages) + "\n").utf8))
            try stream.close()
            measurements.append(
                Measurement(
                    provider: provider, messages: messages, coldMilliseconds: cold,
                    unchangedMedianMilliseconds: warm.sorted()[warm.count / 2],
                    appendMilliseconds: try time(expected: Int64(messages + 1))))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(measurements), as: UTF8.self))
    }
}
