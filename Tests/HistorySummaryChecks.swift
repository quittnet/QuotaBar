import Foundation

@main
struct HistorySummaryChecks {
    static func main() throws {
        memoBoundaries()
        try readers()
        try indexTransactions()
        print("History summaries invalidate on edits, clock changes, day boundaries and database transactions.")
    }

    private static func memoBoundaries() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let now = ISO8601DateFormatter().date(from: "2026-11-01T05:30:00Z")!
        let totals = TokenTotals(allTime: 1, month: 1, week: 1, yesterday: 0, today: 1, partial: false)
        let memo = TokenTotalsMemo(
            key: "file", calendar: calendar, now: now, nextSample: nil, partial: false, totals: totals)
        precondition(memo.until == ISO8601DateFormatter().date(from: "2026-11-02T05:00:00Z")!)
        precondition(memo.value(for: "file", calendar: calendar, now: now + 60, partial: false) == totals)
        precondition(memo.value(for: "file", calendar: calendar, now: now - 1, partial: false) == nil)
        precondition(memo.value(for: "file", calendar: calendar, now: memo.until, partial: false) == nil)
        precondition(memo.value(for: "changed", calendar: calendar, now: now, partial: false) == nil)
        precondition(memo.value(for: "file", calendar: calendar, now: now, partial: true) == nil)
        precondition(memo.value(for: "file", calendar: calendar, now: now, partial: false, stats: 2) == nil)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        precondition(memo.value(for: "file", calendar: calendar, now: now, partial: false) == nil)
        let future = TokenTotalsMemo(
            key: "file", calendar: calendar, now: now, nextSample: now + 1, partial: false, totals: totals)
        precondition(future.value(for: "file", calendar: calendar, now: now + 0.5, partial: false) == totals)
        precondition(future.value(for: "file", calendar: calendar, now: now + 1, partial: false) == nil)
    }

    private static func readers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let codexFile = root.appendingPathComponent("sessions/history.jsonl")
        let claudeFile = root.appendingPathComponent("projects/history.jsonl")
        for file in [codexFile, claudeFile] {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = ISO8601DateFormatter().date(from: "2026-11-18T23:59:58Z")!
        let codex = TokenHistory(home: root, calendar: calendar)
        let claude = ClaudeTokenHistory(home: root, calendar: calendar)
        func write(_ counts: [Int]) throws {
            let stamps = ["2026-11-18T23:59:50Z", "2026-11-18T23:59:59Z", "2026-11-18T23:59:58Z"]
            let codexRows = counts.enumerated().map { index, count in
                #"{"timestamp":"\#(stamps[index])","type":"token_usage_record","payload":{"thread_id":"t","response_id":"\#(index)","usage":{"total_tokens":\#(count)}}}"#
            }
            let claudeRows = counts.enumerated().map { index, count in
                #"{"timestamp":"\#(stamps[index])","type":"assistant","message":{"id":"\#(index)","model":"test","stop_reason":"end_turn","usage":{"input_tokens":0,"output_tokens":\#(count)}}}"#
            }
            try (codexRows.joined(separator: "\n") + "\n").write(to: codexFile, atomically: false, encoding: .utf8)
            try (claudeRows.joined(separator: "\n") + "\n").write(to: claudeFile, atomically: false, encoding: .utf8)
        }
        func expect(_ date: Date, all: Int64, today: Int64, yesterday: Int64 = 0) throws {
            let current = [try codex.read(now: date), try claude.read(now: date)]
            let fresh = [
                try TokenHistory(home: root, calendar: calendar).read(now: date),
                try ClaudeTokenHistory(home: root, calendar: calendar).read(now: date),
            ]
            precondition(current == fresh, "A reused summary differs from an independent full scan.")
            for totals in current {
                precondition(totals.allTime == all && totals.today == today && totals.yesterday == yesterday)
            }
        }
        try write([3, 7])
        try expect(now, all: 3, today: 3)
        try expect(now + 0.5, all: 3, today: 3)
        try expect(now + 1, all: 10, today: 10)
        try expect(now + 2, all: 10, today: 0, yesterday: 10)
        try expect(now, all: 3, today: 3)
        try write([3, 9])
        try expect(now + 1, all: 12, today: 12)
        try write([3, 9, 11])
        try expect(now, all: 14, today: 14)
        try write([2])
        try expect(now, all: 2, today: 2)
        try FileManager.default.removeItem(at: codexFile)
        try FileManager.default.removeItem(at: claudeFile)
        try expect(now, all: 0, today: 0)
    }

    private static func indexTransactions() throws {
        enum Abort: Error { case expected }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("history.sqlite")
        let first = try ClaudeHistoryIndex(url: url)
        let second = try ClaudeHistoryIndex(url: url)
        let now = Date()
        func append(_ index: ClaudeHistoryIndex, id: String, count: Int64) throws {
            try index.append(key: "file", id: id, date: now, count: count, finished: true, usd: 0)
        }
        func read() throws -> Int64 {
            try first.totals(now: now, calendar: .current, partial: false, stats: nil).allTime
        }
        try first.transaction {
            try first.include("file")
            try append(first, id: "one", count: 3)
        }
        func expect(_ expected: Int64, _ message: String = "Unexpected index total") throws {
            let actual = try read()
            precondition(actual == expected, message)
        }
        try expect(3)
        try second.transaction { try append(second, id: "two", count: 7) }
        try expect(10, "Another connection's commit must invalidate the summary.")
        do {
            try first.transaction {
                try append(first, id: "rolled-back", count: 100)
                try expect(110)
                throw Abort.expected
            }
        } catch Abort.expected {}
        try expect(10, "A rolled-back summary must never be reused.")
        try first.resetVisible()
        try expect(0)
        try first.include("file")
        try expect(10)

        try first.append(key: "other", id: "three", date: now, count: 20, finished: true, usd: 0)
        do {
            try first.transaction {
                try first.include("other")
                try expect(30)
                throw Abort.expected
            }
        } catch Abort.expected {}
        try expect(10)
        try first.include("other")
        try expect(30, "A transaction rollback must restore the visible files used as the summary key.")

        try first.transaction {
            do {
                try first.withFileSavepoint {
                    try first.resetVisible()
                    try first.include("other")
                    try expect(20)
                    throw Abort.expected
                }
            } catch Abort.expected {}
            try expect(30)
            try first.resetVisible()
            try first.include("other")
            try expect(20, "A savepoint rollback must restore the visible files used as the summary key.")
        }
    }
}
