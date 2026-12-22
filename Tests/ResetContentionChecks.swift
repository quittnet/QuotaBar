import Foundation

@main
struct ResetContentionChecks {
    @MainActor static func main() throws {
        let files = FileManager.default
        let args = CommandLine.arguments
        if args.count == 4 && args[1] == "--confirm" {
            let directory = URL(fileURLWithPath: args[2])
            let display = fixture()
            let store = UsageResets(file: directory.appendingPathComponent("pending"))
            try waitUntil("verified fixture balance") {
                store.received(display.reading!, generation: store.readGeneration())
                return store.canPrepare(display)
            }
            store.prepare(display)
            precondition(store.phase == .confirming)
            try Data().write(to: directory.appendingPathComponent("ready-" + args[3]))
            try waitUntil("start signal") { files.fileExists(atPath: directory.appendingPathComponent("go").path) }
            if let attempt = store.begin(display) {
                try Data(attempt.key.uuidString.utf8).write(to: directory.appendingPathComponent("winner-" + args[3]))
                // Exit before receiving an outcome, just as an interrupted app would.
            }
            return
        }

        if args.count == 4 && args[1] == "--interrupt" {
            try interrupt(in: URL(fileURLWithPath: args[2]), at: args[3])
        }

        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        try checkInterruptions(in: root.appendingPathComponent("interrupted"))
        for round in 0..<8 {
            let directory = root.appendingPathComponent(String(round))
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            var workers: [Process] = []
            defer { for worker in workers where worker.isRunning { worker.terminate() } }
            for index in 0..<12 {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: args[0])
                process.arguments = ["--confirm", directory.path, String(index)]
                try process.run()
                workers.append(process)
            }
            try waitUntil("all confirmations to open") {
                try files.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("ready-") }.count
                    == workers.count
            }
            try Data().write(to: directory.appendingPathComponent("go"))
            try waitUntil("workers to exit") { workers.allSatisfy { !$0.isRunning } }
            precondition(workers.allSatisfy { $0.terminationStatus == 0 })
            let winners = try files.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("winner-") }
            precondition(winners.count == 1, "Expected exactly one accepted confirmation in round \(round)")
            let key = try String(contentsOf: directory.appendingPathComponent(winners[0]), encoding: .utf8)
            let recovered = UsageResets(file: directory.appendingPathComponent("pending"))
            let display = fixture()
            precondition(recovered.phase == .uncertain)
            recovered.prepare(display)
            precondition(recovered.begin(display)?.key.uuidString == key, "Relaunch changed the pending reset identity")
            recovered.finish(.reset, reading: display.reading)
            precondition(!recovered.canPrepare(display), "Successful claim allowed the same balance to be spent again")
        }
        print(
            "Reset contention passed: 8 races with 12 processes, one accepted confirmation and one recovered key per race."
        )
    }

    /// Quits at one point of a named reset, as a crash would. The second word says whether the request names its user.
    @MainActor private static func interrupt(in directory: URL, at point: String) throws -> Never {
        let display = try named(point == "begun-owned" ? "first" : nil)
        let store = UsageResets(file: directory.appendingPathComponent(point))
        store.received(display.reading!, generation: store.readGeneration())
        store.prepare(display)
        precondition(store.begin(display) != nil)
        let submission = store.submission!
        if point.hasPrefix("begun") { kill(getpid(), SIGKILL) }
        let claim = QuotaSource.claimReset(
            idempotencyKey: submission.attempt.key, creditID: submission.attempt.creditID,
            accountFingerprint: submission.attempt.accountFingerprint,
            userFingerprint: submission.attempt.userFingerprint, isRetry: submission.isRetry,
            save: {
                try submission.save()
                if point == "saved" { kill(getpid(), SIGKILL) }
            },
            executable: directory.appendingPathComponent(point == "refused" ? "names-user" : "names-nobody"),
            timeout: .seconds(10))
        precondition(point == "refused" && claim.result == .accountUnconfirmed, "\(point): \(claim.result)")
        kill(getpid(), SIGKILL)
        fatalError()
    }

    @MainActor private static func checkInterruptions(in directory: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, user) in [("names-user", #","userId":"first""#), ("names-nobody", "")] {
            let server = directory.appendingPathComponent(name)
            let script = """
                #!/bin/sh
                while read -r line; do case $line in
                *'"initialize"'*) echo '{"id":1,"result":{}}';;
                *rateLimits/read*) echo '{"id":2,"result":\(limits)}';;
                *account/read*) echo '{"id":3,"result":{"account":{"type":"chatgpt"}\(user)}}';;
                *consume*) touch "$0-sent"; exit;;
                esac; done
                """
            try Data(script.utf8).write(to: server)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: server.path)
        }
        // The first two never reached the point where a reset could be sent.
        for (point, kept, others) in [
            ("begun-unowned", false, true), ("refused", false, true), ("saved", true, true),
            ("begun-owned", true, false),
        ] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = ["--interrupt", directory.path, point]
            try process.run()
            process.waitUntilExit()
            precondition(process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL, point)
            for user in ["second", "first"] {
                let display = try named(user)
                let store = UsageResets(file: directory.appendingPathComponent(point))
                store.received(display.reading!, generation: store.readGeneration())
                precondition(store.isRetry == kept, "\(point) left the wrong record for \(user)")
                precondition(store.canPrepare(display) == (others || user == "first"), "\(point) for \(user)")
            }
        }
        let left = try files.contentsOfDirectory(atPath: directory.path)
        precondition(!left.contains { $0.hasSuffix("-sent") })
        print("Quitting before a reset was allowed left nothing for someone else to retry.")
    }

    private static let limits =
        #"{"accountId":"shared","rateLimits":{"primary":{"usedPercent":70}},"rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"A","resetType":"codexRateLimits","status":"available"}]}}"#

    private static func named(_ user: String?) throws -> QuotaDisplay {
        let now = Date()
        var reading = try JSONDecoder().decode(RateLimitsResponse.self, from: Data(limits.utf8)).reading(fetchedAt: now)
        reading.usageUserFingerprint = user
        return QuotaDisplay(reading: reading, now: now, failed: false, refreshing: false)
    }

    static func waitUntil(_ label: String, _ ready: () throws -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        while try !ready() {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                throw NSError(
                    domain: "ResetContentionChecks", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for " + label])
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    static func fixture() -> QuotaDisplay {
        let now = Date()
        let reading = QuotaReading(
            fetchedAt: now, windows: [.init(minutes: 10080, remaining: 50, resetsAt: nil)],
            resetCredits: .init(availableCount: 2), resetCountOnlyFingerprint: "fixture-account")
        return QuotaDisplay(reading: reading, now: now, failed: false, refreshing: false)
    }
}
