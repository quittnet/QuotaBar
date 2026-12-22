import Foundation

@main
enum CoreChecks {
    static func main() throws {
        if CommandLine.arguments.dropFirst().first == "app-server" {
            precondition(
                CommandLine.arguments.dropFirst().elementsEqual([
                    "app-server", "--listen", "stdio://", "-c", "features.plugins=false",
                ]), "Quota reads and resets must not start a plugin marketplace sync.")
            try mockAppServer()
            return
        }
        if CommandLine.arguments.contains("--live") {
            let reading = try QuotaSource.read()
            if let usage = reading.accountUsage {
                print(
                    "Codex account tokens available. Reported dates: \(usage.periods.flatMap(\.days).compactMap(\.tokens).count)"
                )
            } else {
                print("Codex account tokens unavailable.")
            }
            for window in reading.windows {
                let activeReset = window.resetsAt.map { $0 > reading.fetchedAt } ?? false
                print(
                    "\(window.minutes.map(String.init) ?? "unknown") min: \(window.remaining)% left, future reset: \(activeReset)"
                )
            }
            return
        }

        let fetchedAt = Date(timeIntervalSince1970: 1_800_000_000)
        func read(_ json: String) throws -> QuotaReading {
            let response = try JSONDecoder().decode(RateLimitsResponse.self, from: Data(json.utf8))
            return try response.reading(fetchedAt: fetchedAt)
        }

        let weeklyOnly = try read(
            """
            {
                "rateLimits": {
                    "primary":{"usedPercent":36,"windowDurationMins":10080,"resetsAt":1800100000},
                    "secondary":null
                }
            }
            """)
        precondition(weeklyOnly.fetchedAt == fetchedAt)
        precondition(weeklyOnly.resetCredits == nil && weeklyOnly.resetAccountFingerprint == nil)
        precondition(
            weeklyOnly.windows == [
                QuotaWindow(minutes: 10080, remaining: 64, resetsAt: Date(timeIntervalSince1970: 1_800_100_000))
            ])

        let twoWindows = try read(
            """
            {
                "rateLimits": {"primary":{"usedPercent":100,"windowDurationMins":10080}},
                "rateLimitsByLimitId": {
                    "codex": {
                        "primary":{"usedPercent":27.5,"windowDurationMins":10080},
                        "secondary":{"usedPercent":110,"windowDurationMins":300,"resetsAt":null}
                    },
                    "alternate": {"primary":{"usedPercent":0,"windowDurationMins":10080}}
                }
            }
            """)
        precondition(
            twoWindows.windows == [
                QuotaWindow(minutes: 300, used: 110, resetsAt: nil),
                QuotaWindow(minutes: 10080, remaining: 72.5, resetsAt: nil),
            ])
        precondition(twoWindows.windows.first?.remaining == 0)

        let unknownDuration = try read(#"{"rateLimits":{"primary":{"usedPercent":15}}}"#)
        precondition(unknownDuration.windows == [QuotaWindow(minutes: nil, remaining: 85, resetsAt: nil)])

        let duplicate = try read(
            """
            {
                "rateLimits": {
                    "primary":{"usedPercent":95,"windowDurationMins":300},
                    "secondary":{"usedPercent":60,"windowDurationMins":300}
                }
            }
            """)
        precondition(duplicate.windows.map(\.remaining) == [5, 40])
        let divergent = try read(
            """
            {"rateLimits":{"primary":{"usedPercent":1,"windowDurationMins":300,"resetsAt":1700000000},
            "secondary":{"usedPercent":98,"windowDurationMins":300,"resetsAt":1800000600}}}
            """)
        precondition(divergent.windows.map(\.remaining) == [2])
        let mixed = """
            {"rateLimits":{"primary":{"usedPercent":100,"windowDurationMins":300,"resetsAt":1800000000},
            "secondary":{"usedPercent":35,"windowDurationMins":10080}}}
            """
        let currentWeek = try read(mixed)
        precondition(currentWeek.windows.map(\.remaining) == [65])
        let restricted = try read(
            #"{"ordinaryUsageAllowed":false,"rateLimits":{"primary":{"usedPercent":100,"resetsAt":1800000000}}}"#)
        precondition(restricted.ordinaryUsageAllowed == false && restricted.windows.isEmpty)
        func unavailable(_ json: String) throws {
            do {
                _ = try read(json)
                preconditionFailure("Malformed or ambiguous Codex windows should be unavailable")
            } catch QuotaError.quotaUnavailable {}
        }
        try unavailable(
            """
            {"rateLimits":{"primary":{"usedPercent":100}},
             "rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":30},"secondary":{"usedPercent":null}},
             "alternate":{"primary":{"usedPercent":"unknown"}}}}
            """)
        for map in ["{}", "null"] {
            let legacy = try read(
                #"{"rateLimitsByLimitId":\#(map),"rateLimits":{"primary":{"usedPercent":37,"windowDurationMins":300}}}"#
            )
            precondition(legacy.windows == [QuotaWindow(minutes: 300, used: 37, resetsAt: nil)])
        }
        for map in [#""bad""#, "[]", #"{"alternate":{}}"#, #"{"codex":null}"#] {
            try unavailable(#"{"rateLimitsByLimitId":\#(map),"rateLimits":{"primary":{"usedPercent":1}}}"#)
        }
        try unavailable(#"{"rateLimitsByLimitId":{},"rateLimits":{"limitId":"alternate","primary":{"usedPercent":1}}}"#)
        let expiredWithBalance = try read(
            """
            {"rateLimits":{"primary":{"usedPercent":100,"resetsAt":1800000000}},
             "rateLimitResetCredits":{"availableCount":2}}
            """)
        precondition(expiredWithBalance.windows.first?.resetsAt == fetchedAt)
        precondition(expiredWithBalance.resetCredits?.availableCount == 2)
        for invalid in [
            #"{"usedPercent":-0.1}"#, #"{"usedPercent":1,"resetsAt":1800000000000}"#,
            #"{"usedPercent":1,"resetsAt":0}"#, #"{"usedPercent":1,"windowDurationMins":-1}"#,
            #"{"usedPercent":1e70}"#, #"{"usedPercent":false}"#,
        ] {
            try unavailable(
                """
                {"rateLimits":{"primary":{"usedPercent":2},"secondary":\(invalid)}}
                """)
        }
        for restriction in [
            #""spendControlReached":true"#,
            #""rateLimitReachedType":"rate_limit_reached""#,
            #""rateLimitReachedType":"workspace_owner_credits_depleted""#,
            #""rateLimitReachedType":"workspace_member_credits_depleted""#,
            #""rateLimitReachedType":"workspace_owner_usage_limit_reached""#,
            #""rateLimitReachedType":"workspace_member_usage_limit_reached""#,
        ] {
            let blocked = try read(
                """
                {"ordinaryUsageAllowed":true,"rateLimits":{"primary":{"usedPercent":20},\(restriction)}}
                """)
            precondition(blocked.ordinaryUsageAllowed == false && blocked.windows.first?.remaining == 80)
        }
        for flag in [#""spendControlReached":true"#, #""rateLimitReachedType":{"kind":"new"}"#] {
            let snapshot = #"{"primary":{"usedPercent":null},\#(flag)}"#
            for legacy in ["", #","rateLimits":{"limitId":"codex","primary":{"usedPercent":2}}"#] {
                let report = try read(
                    #"{"ordinaryUsageAllowed":true,"rateLimitsByLimitId":{"codex":\#(snapshot)}\#(legacy)}"#)
                precondition(report.ordinaryUsageAllowed == false && report.windows.isEmpty)
            }
        }
        let partialRestriction = try read(
            #"{"ordinaryUsageAllowed":"unknown","rateLimits":{"spendControlReached":"unknown","rateLimitReachedType":"blocked","primary":{"usedPercent":41}}}"#
        )
        precondition(
            partialRestriction.ordinaryUsageAllowed == false && partialRestriction.windows.map(\.remaining) == [59])
        let otherBucket = try read(
            """
            {"ordinaryUsageAllowed":true,"rateLimitsByLimitId":{"codex":{
                "limitId":"other","rateLimitReachedType":"blocked","primary":{"usedPercent":null}}},
                "rateLimits":{"limitId":"codex","primary":{"usedPercent":2}}}
            """)
        precondition(otherBucket.ordinaryUsageAllowed == true && otherBucket.windows.map(\.remaining) == [98])
        let futureRestriction = try read(
            """
            {
                "ordinaryUsageAllowed":true,
                "rateLimitsByLimitId":{"codex":{
                    "primary":{"usedPercent":97,"windowDurationMins":300},
                    "secondary":{"usedPercent":85,"windowDurationMins":10080},
                    "rateLimitReachedType":"future_plan_limit"
                }},
                "rateLimits":{"limitId":"codex","primary":{"usedPercent":2,"windowDurationMins":300}}
            }
            """)
        precondition(futureRestriction.ordinaryUsageAllowed == false)
        precondition(futureRestriction.windows.map(\.remaining) == [3, 15])
        let futureRestrictionWithoutWindows = try read(
            """
            {"rateLimitsByLimitId":{"codex":{"rateLimitReachedType":"future_plan_limit"}},
             "rateLimits":{"limitId":"codex","primary":{"usedPercent":2}}}
            """)
        precondition(futureRestrictionWithoutWindows.ordinaryUsageAllowed == false)
        precondition(futureRestrictionWithoutWindows.windows.isEmpty)
        let futureLegacyRestriction = try read(
            """
            {"ordinaryUsageAllowed":true,"rateLimitsByLimitId":{"codex":null},
             "rateLimits":{"limitId":"codex","primary":{"usedPercent":97},"rateLimitReachedType":"future_plan_limit"}}
            """)
        precondition(futureLegacyRestriction.ordinaryUsageAllowed == false)
        precondition(futureLegacyRestriction.windows.map(\.remaining) == [3])
        let blocked = try read(#"{"ordinaryUsageAllowed":false,"rateLimits":{}}"#)
        let allowed = try read(#"{"ordinaryUsageAllowed":true,"rateLimits":{"primary":{"usedPercent":2}}}"#)
        let nullReason = try read(
            """
            {"ordinaryUsageAllowed":true,"rateLimits":{"primary":{"usedPercent":2},"rateLimitReachedType":null}}
            """)
        precondition(blocked.ordinaryUsageAllowed == false && blocked.windows.isEmpty)
        precondition(allowed.ordinaryUsageAllowed == true && weeklyOnly.ordinaryUsageAllowed == nil)
        precondition(nullReason.ordinaryUsageAllowed == true && nullReason.windows == allowed.windows)
        for reason in ["false", "true", "3", "{}", "[]"] {
            let selected = """
                {"primary":{"usedPercent":97},"rateLimitReachedType":\(reason)}
                """
            let report = try read(
                """
                {"ordinaryUsageAllowed":true,"rateLimitsByLimitId":{"codex":\(selected)},
                 "rateLimits":{"limitId":"codex","primary":{"usedPercent":22}}}
                """)
            precondition(report.ordinaryUsageAllowed == false && report.windows.map(\.remaining) == [3])
            let selectedOnly = try read(
                """
                {"ordinaryUsageAllowed":true,"rateLimitsByLimitId":{"codex":\(selected)}}
                """)
            precondition(selectedOnly.ordinaryUsageAllowed == false && selectedOnly.windows == report.windows)
            let legacy = try read(
                """
                {"ordinaryUsageAllowed":true,"rateLimits":\(selected)}
                """)
            precondition(legacy.ordinaryUsageAllowed == false && legacy.windows == report.windows)
        }
        print("Codex non-string reasons: selected windows and restriction preserved with and without a legacy bucket.")
        for bucket in [#""invalid""#, #"{"primary":{"usedPercent":"invalid"}}"#] {
            let fallback = try read(
                """
                {"rateLimitsByLimitId":{"codex":\(bucket)},"rateLimits":{"limitId":"codex","primary":{"usedPercent":22}}}
                """)
            precondition(fallback.windows.map(\.remaining) == [78])
            for identity in ["null", #""alternate""#] {
                do {
                    _ = try read(
                        """
                        {"rateLimitsByLimitId":{"codex":\(bucket)},"rateLimits":{"limitId":\(identity),"primary":{"usedPercent":22}}}
                        """)
                    preconditionFailure("An ambiguous legacy bucket cannot stand in for a malformed Codex bucket")
                } catch QuotaError.quotaUnavailable {}
            }
        }

        do {
            _ = try read(
                """
                {"rateLimits":{"secondary":{"usedPercent":-1,"windowDurationMins":300}}}
                """)
            preconditionFailure("Missing or invalid windows should report quota unavailable")
        } catch QuotaError.quotaUnavailable {}

        do {
            _ = try read(
                """
                {"rateLimits":{"limitId":"alternate","primary":{"usedPercent":0,"windowDurationMins":300}}}
                """)
            preconditionFailure("An alternate model bucket should not replace the Codex quota")
        } catch QuotaError.quotaUnavailable {}

        let countOnly = try read(
            """
            {
                "accountId":"fixture-account",
                "rateLimits":{"primary":{"usedPercent":50,"windowDurationMins":300}},
                "rateLimitResetCredits":{"availableCount":3,"credits":null}
            }
            """)
        precondition(countOnly.resetAccountFingerprint?.count == 64)
        precondition(countOnly.resetCredits?.canClaim(at: fetchedAt) == true)
        precondition(countOnly.resetCredits?.nextExpiration(at: fetchedAt) == nil)
        precondition(countOnly.resetCredits?.preferredCreditID(at: fetchedAt) == nil)

        let detailed = try read(
            """
            {
                "accountId":"fixture-account",
                "rateLimits":{"primary":{"usedPercent":50,"windowDurationMins":300}},
                "rateLimitResetCredits": {
                    "availableCount":4,
                    "credits":[
                        {"id":"late","resetType":"codexRateLimits","status":"available","expiresAt":1800100000},
                        {"id":"no date","resetType":"codexRateLimits","status":"available","expiresAt":null},
                        {"id":"soon","resetType":"codexRateLimits","status":"available","expiresAt":1800000600},
                        {"id":"soon","resetType":"codexRateLimits","status":"available","expiresAt":1800000600},
                        {"id":"spent","resetType":"codexRateLimits","status":"redeemed","expiresAt":1800000001},
                        {"id":"other","resetType":"unknown","status":"available","expiresAt":1800000002}
                    ]
                }
            }
            """)
        let firstExpiration = fetchedAt.addingTimeInterval(600)
        let lastExpiration = fetchedAt.addingTimeInterval(100_000)
        precondition(detailed.resetAccountFingerprint == countOnly.resetAccountFingerprint)
        precondition(detailed.resetCredits?.availableCount(at: fetchedAt) == 4)
        precondition(detailed.resetCredits?.nextExpiration(at: fetchedAt) == firstExpiration)
        precondition(detailed.resetCredits?.preferredCreditID(at: fetchedAt) == "soon")
        precondition(detailed.resetCredits?.availableCount(at: firstExpiration) == 3)
        precondition(detailed.resetCredits?.nextExpiration(at: firstExpiration) == lastExpiration)
        precondition(detailed.resetCredits?.preferredCreditID(at: firstExpiration) == "late")
        precondition(detailed.resetCredits?.availableCount(at: lastExpiration) == 2)
        precondition(detailed.resetCredits?.preferredCreditID(at: lastExpiration) == "no date")
        precondition(detailed.resetCredits?.nextExpiration(at: lastExpiration) == nil)

        let expires = try read(
            """
            {
                "rateLimits":{"primary":{"usedPercent":50,"windowDurationMins":300}},
                "rateLimitResetCredits": {
                    "availableCount":1,
                    "credits":[{"id":"one","resetType":"codexRateLimits","status":"available","expiresAt":1800000600}]
                }
            }
            """)
        precondition(expires.resetCredits?.canClaim(at: fetchedAt) == true)
        precondition(expires.resetCredits?.availableCount(at: firstExpiration) == 0)
        precondition(expires.resetCredits?.canClaim(at: firstExpiration) == false)
        precondition(expires.resetCredits?.preferredCreditID(at: firstExpiration) == nil)

        let mixedDetails = try read(
            """
            {"rateLimits":{"primary":{"usedPercent":50}},
             "rateLimitResetCredits":{"availableCount":2,"credits":[
               {"id":"target","resetType":"codexRateLimits","status":"available","expiresAt":null},
               {"resetType":"unknown","status":"available"}
             ]}}
            """)
        precondition(mixedDetails.resetCredits?.preferredCreditID(at: fetchedAt) == "target")

        let zero = try read(
            #"{"rateLimits":{"primary":{"usedPercent":10}},"rateLimitResetCredits":{"availableCount":0,"credits":[]}}"#)
        precondition(zero.resetCredits?.availableCount == 0 && zero.resetCredits?.canClaim(at: fetchedAt) == false)
        let invalidCredits = try read(
            #"{"rateLimits":{"primary":{"usedPercent":10}},"rateLimitResetCredits":{"availableCount":"bad"}}"#)
        precondition(invalidCredits.resetCredits == nil && invalidCredits.windows.count == 1)

        func summary(_ count: Int, details: String) throws -> QuotaResetCredits? {
            try read(
                """
                {"rateLimits":{"primary":{"usedPercent":20}},
                 "rateLimitResetCredits":{"availableCount":\(count),"credits":\(details)}}
                """
            ).resetCredits
        }
        let availableRow = #"{"id":"A","resetType":"codexRateLimits","status":"available"}"#
        let spentRow = #"{"id":"A","resetType":"codexRateLimits","status":"redeemed"}"#
        let impossibleExpiry =
            #"{"id":"B","resetType":"codexRateLimits","status":"available","expiresAt":1800000000000}"#
        for (count, details) in [
            (-1, "null"), (0, "[\(availableRow)]"), (2, "[\(availableRow),\(spentRow)]"),
            (1, #""unreadable""#), (1, "[\(impossibleExpiry)]"),
        ] {
            let invalid = try summary(count, details: details)
            precondition(invalid == nil)
        }
        for details in ["[]", "[{}]", "[\(spentRow)]"] {
            let nonspecific = try summary(2, details: details)
            precondition(nonspecific?.availableCount == 2 && nonspecific?.canClaim(at: fetchedAt) == false)
        }

        try checkAccountUsage()
        try checkClaims()
        print("Quota data checks passed")
    }

    private static func checkAccountUsage() throws {
        func decode(_ json: String) throws -> CodexAccountUsage {
            try JSONDecoder().decode(CodexAccountUsage.self, from: Data(json.utf8))
        }
        let summary = try decode(#"{"summary":{"lifetimeTokens":14000000000},"dailyUsageBuckets":null}"#)
        precondition(summary.lifetimeTokens == 14_000_000_000 && summary.periods.isEmpty)
        precondition(summary.periodIndex(containing: nil) == nil)
        precondition(summary.peakDate == nil)
        let streakOnly = try decode(#"{"summary":{"currentStreakDays":0,"longestStreakDays":16}}"#)
        precondition(
            streakOnly.periods.isEmpty && streakOnly.currentStreakDays == 0 && streakOnly.longestStreakDays == 16)
        let rows = (1...31).reversed().map { index in
            let date = String(format: "2026-03-%02d", index)
            return #"{"startDate":"\#(date)","tokens":\#(index)}"#
        }
        let profile = try decode(
            #"{"summary":{"peakDailyTokens":31,"currentStreakDays":7,"longestStreakDays":50},"dailyUsageBuckets":[\#(rows.joined(separator: ","))]}"#
        )
        precondition(profile.lifetimeTokens == nil && profile.peakDailyTokens == 31)
        precondition(profile.currentStreakDays == 7 && profile.longestStreakDays == 50)
        precondition(profile.periods.count == 2 && profile.periods[1].days.last?.tokens == 1)
        let oldest = profile.periods[1]
        precondition(oldest.month.reported == 1 && oldest.month.days == 30 && oldest.month.tokens == 1)
        precondition(oldest.week.reported == 1 && oldest.week.days == 7 && oldest.week.tokens == 1)
        precondition(profile.periods.flatMap(\.days).compactMap(\.tokens).sorted() == (1...31).map(Int64.init))
        precondition(profile.periods[0].days.count == 30 && profile.periods[0].days.first?.tokens == 2)
        precondition(
            profile.peakDate == profile.periods[0].days.last?.date && profile.periods[0].days.last?.tokens == 31)
        let newest = profile.periods[0]
        precondition(newest.week.reported == 7 && newest.week.tokens == 196)
        precondition(newest.month.reported == 30 && newest.month.tokens == 495)
        precondition(profile.periodIndex(containing: nil) == 0)
        precondition(profile.periodIndex(containing: oldest.end) == 1)
        let sparse = try decode(
            """
            {"summary":{"peakDailyTokens":45},"dailyUsageBuckets":[
              {"startDate":"2024-02-29","tokens":0},{"startDate":"2024-03-02","tokens":4}]}
            """)
        precondition(sparse.peakDate == nil)
        precondition(sparse.periods[0].week.reported == 2 && sparse.periods[0].week.tokens == 4)
        precondition(sparse.periods[0].month.reported == 2 && sparse.periods[0].month.tokens == 4)
        precondition(sparse.periods[0].days.suffix(3).map(\.tokens) == [0, nil, 4])
        let overflow = try decode(
            #"{"summary":{},"dailyUsageBuckets":[\#(rows.joined(separator: ",")),{"startDate":"2026-04-01","tokens":9223372036854775807}]}"#
        )
        precondition(overflow.periods[0].week.tokens == nil && overflow.periods[0].month.tokens == nil)
        precondition(overflow.periods[1].end != oldest.end && overflow.periodIndex(containing: oldest.end) == 1)
        for invalid in [
            #"{"summary":{},"dailyUsageBuckets":[]}"#, #"{"summary":{"lifetimeTokens":-1}}"#,
            #"{"summary":{"lifetimeTokens":9223372036854775808}}"#,
            #"{"summary":{},"dailyUsageBuckets":[{"startDate":"2026-02-29","tokens":1}]}"#,
            #"{"summary":{},"dailyUsageBuckets":[{"startDate":"2026-01-01","tokens":-2}]}"#,
            #"{"summary":{},"dailyUsageBuckets":[\#(rows[0]),\#(rows[0])]}"#,
        ] {
            let result = try? decode(invalid)
            precondition(result == nil, "Invalid account profile accepted")
        }
        print("Account summaries, exact date ranges, gaps, overflow and malformed profiles passed.")
    }

    private static func checkClaims() throws {
        let fixtureDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: fixtureDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixtureDirectory) }
        let log = fixtureDirectory.appendingPathComponent("requests.jsonl")
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        let key = UUID(uuidString: "205365B8-5110-4FF4-9301-54612CC1D002")!
        let originalCredit = "opaque\"credit\\record"

        func withMock<Result>(_ scenario: String, _ run: () throws -> Result) throws -> (Result, [[String: Any]]) {
            try Data().write(to: log)
            setenv("QUOTABAR_MOCK_SCENARIO", scenario, 1)
            setenv("QUOTABAR_MOCK_LOG", log.path, 1)
            defer {
                unsetenv("QUOTABAR_MOCK_SCENARIO")
                unsetenv("QUOTABAR_MOCK_LOG")
            }
            let result = try run()
            let requests = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
                try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
            }
            return (result, requests)
        }

        func read(_ scenario: String, expectsUserRead: Bool, includeCountOnlyIdentity: Bool = false) throws
            -> QuotaReading
        {
            let (reading, requests) = try withMock(scenario) {
                try QuotaSource.read(includeCountOnlyIdentity: includeCountOnlyIdentity, executable: executable)
            }
            let methods = requests.compactMap { $0["method"] as? String }
            let expected =
                ["initialize", "initialized", "account/rateLimits/read"] + (expectsUserRead ? ["account/read"] : [])
                + (scenario == "quotaFinalEOF" ? [] : ["account/usage/read"])
                // A report is matched to its user again once it arrives.
                + (scenario.hasSuffix("AtUsage") || reading.accountUsage != nil
                    ? ["account/read"] : [])
            precondition(methods == expected, "\(scenario): \(methods)")
            return reading
        }

        // A failed quota request still says who is signed in whenever Codex can confirm it.
        let signedIn = try read("default", expectsUserRead: true)
        for (scenario, expected, sameWorkspace, sameUser) in [
            ("quotaSignedOut", .signInRequired, nil, nil), ("quotaApiKey", .subscriptionRequired(.apiKey), nil, nil),
            ("quotaBedrock", .subscriptionRequired(.amazonBedrock), nil, nil),
            ("quotaGCP", .subscriptionRequired(.gcp), nil, nil), ("quotaFutureAccount", .requestFailed, nil, nil),
            ("quotaMissingIdentityField", .requestFailed, nil, nil), ("quotaRejected", .requestFailed, nil, true),
            ("quotaOtherUser", .requestFailed, nil, false), ("quotaUnknownIdentity", .requestFailed, nil, nil),
            ("quotaStall", .timedOut, nil, nil), ("quotaDropped", .transportFailed, nil, nil),
            ("quotaMalformed", .invalidResponse, nil, true), ("quotaUnreadable", .invalidResponse, true, true),
            ("quotaUnreadableOtherAccount", .invalidResponse, false, true),
            ("quotaPartialEOF", .transportFailed, nil, nil),
            ("quotaUnrelatedEOF", .transportFailed, nil, nil), ("emptySignedOut", .signInRequired, nil, nil),
            ("emptyOtherAccount", .quotaUnavailable, false, false), ("emptyUnknownUser", .quotaUnavailable, true, nil),
            ("emptyNoWorkspace", .quotaUnavailable, nil, true),
            // The limits were readable, but the account behind them is no longer signed in.
            ("signedOutAfterLimits", .signInRequired, nil, nil), ("signedOutBadUser", .signInRequired, nil, nil),
            ("signedOutNoWorkspace", .signInRequired, nil, nil),
            ("apiKeyAfterLimits", .subscriptionRequired(.apiKey), nil, nil),
            ("quotaOtherUserBadFlag", .requestFailed, nil, false),
            // A model provider beside a ChatGPT login can't explain a failure that has nothing to do with the login.
            ("bedrockServiceDown", .requestFailed, nil, nil), ("gcpServiceDown", .requestFailed, nil, nil),
            ("bedrockEmptyLimits", .quotaUnavailable, true, nil),
            // Someone signed out or switched accounts while the token report was loading.
            ("signedOutAtUsage", .signInRequired, nil, nil),
            ("apiKeyAtUsage", .subscriptionRequired(.apiKey), nil, nil),
            ("bedrockAtUsage", .subscriptionRequired(.amazonBedrock), nil, nil),
            ("lateLookupSignedOut", .signInRequired, nil, nil), ("lateLookupOtherUser", .requestFailed, nil, false),
            ("lateLookupWasSignedOut", .requestFailed, nil, false), ("lateLookupNoReport", .signInRequired, nil, nil),
            ("unnamedSignedOut", .signInRequired, nil, nil),
            ("signedOutAfterUsage", .signInRequired, nil, nil),
            ("otherUserAfterUsage", .requestFailed, nil, false),
        ] as [(String, QuotaError, Bool?, Bool?)] {
            let (failure, requests) = try withMock(scenario) { () -> (QuotaError, CodexReadFailure?)? in
                do {
                    _ = try QuotaSource.read(
                        executable: executable, timeout: .seconds(scenario.hasPrefix("lateLookup") ? 6 : 2))
                    return nil
                } catch let error as CodexReadFailure {
                    return (error.error, error)
                } catch let error as QuotaError {
                    return (error, nil)
                }
            }
            precondition(failure?.0 == expected, "Unexpected failure for " + scenario)
            let confirmed = failure?.1
            precondition((confirmed != nil) == (sameWorkspace != nil || sameUser != nil), scenario)
            precondition(
                confirmed?.workspace.map { $0 == signedIn.resetAccountFingerprint } == sameWorkspace
                    && confirmed?.user.map { $0 == signedIn.usageUserFingerprint } == sameUser, scenario)
            precondition(confirmed == nil || confirmed?.errorDescription == expected.errorDescription)
            precondition(!requests.contains { ($0["method"] as? String)?.contains("consume") == true })
        }

        let finalReading = try read("quotaFinalEOF", expectsUserRead: false)
        precondition(finalReading.windows.map(\.used) == [37])
        let countOnly = try read("default", expectsUserRead: true)
        precondition(countOnly.accountUsage?.lifetimeTokens == 12_345_678_901)
        precondition(countOnly.accountUsage?.latestDay?.tokens == 123)
        for scenario in ["usageUnsupported", "usageInvalid", "usageDropped", "usageStall"] {
            let start = DispatchTime.now()
            let reading = try read(scenario, expectsUserRead: true)
            precondition(reading.accountUsage == nil && reading.windows.map(\.used) == [50])
            precondition(reading.resetCountOnlyFingerprint == countOnly.resetCountOnlyFingerprint)
            precondition(reading.resetCredits?.availableCount == 3)
            precondition(DispatchTime.now() < start + .seconds(4), "Optional usage must have a short timeout")
        }
        let otherUser = try read("otherUser", expectsUserRead: true)
        let noUser = try read("missingUser", expectsUserRead: true)
        let failedUserLookup = try read("userLookupFailed", expectsUserRead: true)
        let noWorkspace = try read("missingAccount", expectsUserRead: true)
        let detailed = try read("detailed", expectsUserRead: true)
        let detailedWithPending = try read("detailed", expectsUserRead: true, includeCountOnlyIdentity: true)
        let zeroWithPending = try read("zero", expectsUserRead: true, includeCountOnlyIdentity: true)
        let workspace = countOnly.resetAccountFingerprint!
        let user = countOnly.resetCountOnlyFingerprint!
        precondition(user != workspace && user.count == 64)
        precondition(otherUser.resetAccountFingerprint == workspace)
        precondition(otherUser.resetCountOnlyFingerprint != nil && otherUser.resetCountOnlyFingerprint != user)
        precondition(noUser.resetCredits?.availableCount == 3 && noUser.resetCountOnlyFingerprint == nil)
        precondition(failedUserLookup.windows.count == 1 && failedUserLookup.resetCountOnlyFingerprint == nil)
        precondition(noWorkspace.resetCountOnlyFingerprint == nil)
        precondition(detailed.resetAccountFingerprint == workspace && detailed.resetCountOnlyFingerprint == nil)
        // Every refresh names the user behind the token report, without changing which readings carry a reset identity.
        let usageUser = countOnly.usageUserFingerprint!
        precondition(usageUser.count == 64 && usageUser != user && usageUser != workspace)
        precondition([detailed, detailedWithPending].allSatisfy { $0.usageUserFingerprint == usageUser })
        precondition(otherUser.usageUserFingerprint != nil && otherUser.usageUserFingerprint != usageUser)
        precondition([noUser, failedUserLookup].allSatisfy { $0.usageUserFingerprint == nil })
        precondition(noWorkspace.usageUserFingerprint == usageUser)
        // One unreadable identity field can't hide the rest, and a model provider isn't a sign-out.
        let badFlag = try read("otherUserBadFlag", expectsUserRead: true)
        precondition(badFlag.usageUserFingerprint == otherUser.usageUserFingerprint)
        for scenario in ["bedrockAfterLimits", "gcpAfterLimits", "signedOutUnproven"] {
            let reading = try read(scenario, expectsUserRead: true)
            precondition(reading.windows.count == 1 && reading.usageUserFingerprint == nil, scenario)
        }
        // A user named only after the report can't claim it, but still shows who is signed in now.
        for (scenario, user) in [("unnamedThenOtherUser", otherUser), ("lateLookupMalformed", countOnly)] {
            let reading = try read(scenario, expectsUserRead: true)
            precondition(reading.accountUsage != nil && reading.resetCountOnlyFingerprint == nil, scenario)
            precondition(
                reading.usageUserFingerprint == nil && reading.lastNamedUser == user.usageUserFingerprint, scenario)
        }
        precondition(countOnly.userNamedAfterward == nil && countOnly.lastNamedUser == usageUser)
        // A slow first answer that names the same user is as good as a prompt one.
        let late = try read("lateLookupSameUser", expectsUserRead: true)
        precondition(late.accountUsage != nil && late.usageUserFingerprint == usageUser)
        precondition(late.resetCountOnlyFingerprint == user)
        // A report that can't be matched to its user again is left out. The limits still belong to this account.
        for scenario in ["sameUserAtUsage", "lookupFailedAtUsage", "lookupFailedAfterUsage"] {
            let (reading, _) = try withMock(scenario) { try QuotaSource.read(executable: executable) }
            precondition(
                reading.accountUsage == nil && reading.windows.count == 1 && reading.usageUserFingerprint == usageUser,
                scenario)
        }
        precondition(detailedWithPending.resetCountOnlyFingerprint == user)
        precondition(
            zeroWithPending.resetCredits?.availableCount == 0 && zeroWithPending.resetCountOnlyFingerprint == user)

        for scenario in [
            "blockedZero", "blockedNamed", "blockedMissingUser", "blockedLookupFailed", "blockedNoWorkspace",
        ] {
            let reading = try read(scenario, expectsUserRead: true)
            precondition(reading.ordinaryUsageAllowed == false)
            let expectedIdentity = ["blockedZero", "blockedNamed"].contains(scenario) ? user : nil
            precondition(reading.resetCountOnlyFingerprint == expectedIdentity)
        }

        let workspaceOnly = CodexAccount(workspace: workspace)
        let signedInAccount = CodexAccount(workspace: workspace, user: usageUser)
        func claim(
            _ scenario: String,
            expected: QuotaResetClaimResult,
            creditID: String? = nil,
            identity: String? = nil,
            by requester: String? = nil,
            isRetry: Bool = true,
            saveFails: Bool = false,
            confirms: CodexAccount? = nil,
            sends: Bool = true
        ) throws {
            var saves = 0
            let (outcome, requests) = try withMock(scenario) {
                QuotaSource.claimReset(
                    idempotencyKey: key,
                    creditID: creditID,
                    accountFingerprint: identity,
                    userFingerprint: requester,
                    isRetry: isRetry,
                    save: {
                        saves += 1
                        if saveFails { throw CocoaError(.fileWriteOutOfSpace) }
                    },
                    executable: executable,
                    timeout: ["stall", "ignoresTermination"].contains(scenario) ? .milliseconds(750) : .seconds(5)
                )
            }
            let result = outcome.result
            precondition(result == expected, "Expected \(expected) for \(scenario), got \(result)")
            // Whatever Codex confirmed must come back, or the app can't tell whose limits it is showing.
            let account = confirms ?? (sends ? signedInAccount : nil)
            precondition(account == nil || outcome.account == account, "\(scenario): \(outcome.account)")
            precondition(!requests.contains { $0["method"] as? String == "account/usage/read" })
            if scenario == "ignoresTermination" {
                let childPID = requests.compactMap { $0["mockPID"] as? Int32 }.first!
                precondition(kill(childPID, 0) == -1 && errno == ESRCH, "Timed-out mock server still alive")
            }
            if identity?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                precondition(requests.isEmpty)
            }
            let claims = requests.filter { $0["method"] as? String == "account/rateLimitResetCredit/consume" }
            precondition(claims.count == (sends ? 1 : 0))
            // A refused request must leave no record. One that is sent must have a record first.
            precondition(saves == (sends || saveFails ? 1 : 0), "\(scenario) saved \(saves) times")
            if identity != nil, scenario != "initFail" {
                let reads = requests.filter { $0["method"] as? String == "account/rateLimits/read" }
                precondition(reads.count == 1)
                let params = reads[0]["params"] as? [String: Any]
                precondition(params?["excludeResetCreditDetails"] as? Bool == true)
            }
            let userReads = requests.filter { $0["method"] as? String == "account/read" }
            let named = identity?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            precondition(userReads.count == (named && scenario != "initFail" ? 1 : 0), scenario)
            if let params = claims.first?["params"] as? [String: Any] {
                precondition(params["idempotencyKey"] as? String == key.uuidString.lowercased())
                precondition(params["creditId"] as? String == creditID)
            } else {
                precondition(!sends)
            }
        }

        try claim("initFail", expected: .accountUnconfirmed, creditID: originalCredit, sends: false)
        try claim("initFail", expected: .accountUnconfirmed, creditID: originalCredit, identity: " ", sends: false)
        try claim("reset", expected: .accountUnconfirmed, sends: false)
        try claim("reset", expected: .reset, creditID: originalCredit, identity: workspace)
        try claim("reset", expected: .reset, creditID: originalCredit, identity: workspace, by: usageUser)
        try claim("alreadyRedeemed", expected: .reset, creditID: originalCredit, identity: workspace)
        try claim("alreadyRedeemed", expected: .reset, identity: user, by: usageUser)
        try claim("alreadyRedeemed", expected: .reset, identity: user)
        try claim("nothingToReset", expected: .nothingToReset, identity: user)
        try claim("noCredit", expected: .noCredit, creditID: originalCredit, identity: workspace)
        try claim("reset", expected: .accountChanged, identity: workspace, sends: false)

        let elsewhere = try read("mismatchedAccount", expectsUserRead: true).resetAccountFingerprint
        let otherUsageUser = otherUser.usageUserFingerprint
        precondition(elsewhere != nil && elsewhere != workspace)
        for (creditID, owner, requester, isRetry) in [
            (originalCredit, workspace, nil, true), (originalCredit, workspace, usageUser, false),
            (originalCredit, workspace, usageUser, true), (nil, user, usageUser, false), (nil, user, usageUser, true),
        ] as [(String?, String, String?, Bool)] {
            func refuse(_ scenario: String, _ expected: QuotaResetClaimResult, _ confirms: CodexAccount) throws {
                try claim(
                    scenario, expected: expected, creditID: creditID, identity: owner, by: requester,
                    isRetry: isRetry, confirms: confirms, sends: false)
            }
            let needsUser = requester != nil
            try refuse("missingAccount", .accountUnconfirmed, .init(user: usageUser))
            try refuse("mismatchedAccount", .accountChanged, .init(workspace: elsewhere, user: usageUser))
            try refuse(
                "otherWorkspaceLookupFailed", creditID == nil ? .accountUnconfirmed : .accountChanged,
                .init(workspace: elsewhere))
            // Limits that can't be read still name the account, and a rejected request can still name the user.
            try refuse("quotaUnreadable", .failedBeforeSending, signedInAccount)
            try refuse("quotaUnreadableOtherAccount", .accountChanged, .init(workspace: elsewhere, user: usageUser))
            try refuse("quotaMalformed", .accountUnconfirmed, .init(user: usageUser))
            try refuse("quotaRejected", .failedBeforeSending, .init(user: usageUser))
            try refuse("quotaOtherUser", .failedBeforeSending, .init(user: otherUsageUser))
            try refuse("quotaOtherUserBadFlag", .failedBeforeSending, .init(user: otherUsageUser))
            try refuse("quotaSignedOut", .failedBeforeSending, .init(ended: .signInRequired))
            try refuse("quotaApiKey", .failedBeforeSending, .init(ended: .subscriptionRequired(.apiKey)))
            try refuse("quotaBedrock", .failedBeforeSending, .init(ended: .subscriptionRequired(.amazonBedrock)))
            try refuse("quotaGCP", .failedBeforeSending, .init(ended: .subscriptionRequired(.gcp)))
            for scenario in ["bedrockServiceDown", "gcpServiceDown"] {
                try refuse(scenario, .failedBeforeSending, .init())
            }
            // A refresh rejects these limits, so a reset must not go ahead on them.
            try refuse("emptyLimits", .failedBeforeSending, signedInAccount)
            try refuse("emptyWindows", .failedBeforeSending, signedInAccount)
            try refuse(
                "bedrockEmptyLimits", needsUser ? .accountUnconfirmed : .failedBeforeSending, workspaceOnly)
            for scenario in ["signedOutAfterLimits", "signedOutBadUser"] {
                try refuse(scenario, .accountChanged, .init(workspace: workspace, ended: .signInRequired))
            }
            try refuse("signedOutNoWorkspace", .accountChanged, .init(ended: .signInRequired))
            try refuse(
                "apiKeyAfterLimits", .accountChanged,
                .init(workspace: workspace, ended: .subscriptionRequired(.apiKey)))
            guard needsUser else { continue }
            for scenario in ["otherUser", "otherUserBadFlag"] {
                try refuse(scenario, .accountChanged, .init(workspace: workspace, user: otherUsageUser))
            }
            // Codex didn't say who is signed in. That stops the reset without proving a change.
            for scenario in ["signedOut", "missingUser", "userLookupFailed", "signedOutUnproven"] {
                try refuse(scenario, .accountUnconfirmed, workspaceOnly)
            }
        }
        // A new request that doesn't say who asked is held back while Codex could still name them.
        for (scenario, confirms) in [
            ("reset", signedInAccount), ("userLookupFailed", workspaceOnly), ("numericUser", workspaceOnly),
            ("blankUser", workspaceOnly),
        ] {
            try claim(
                scenario, expected: .accountUnconfirmed, creditID: originalCredit, identity: workspace, isRetry: false,
                confirms: confirms, sends: false)
        }
        // Older versions of Codex never name the user, and neither does Codex with another model provider.
        for scenario in ["missingUser", "noUserField", "bedrockAfterLimits"] {
            try claim(
                scenario, expected: .unknown, creditID: originalCredit, identity: workspace, isRetry: false,
                confirms: workspaceOnly)
        }
        for scenario in ["missingUser", "reset"] {
            try claim(
                scenario, expected: .notSaved, creditID: originalCredit, identity: workspace, saveFails: true,
                sends: false)
        }
        // A request saved before QuotaBar recorded the user can still be checked in its own workspace.
        for scenario in ["missingUser", "userLookupFailed", "bedrockAfterLimits"] {
            try claim(
                scenario, expected: .unknown, creditID: originalCredit, identity: workspace, confirms: workspaceOnly)
        }
        // Its sign-in answer can be slow, and still names whoever is there now.
        for (scenario, expected) in [("lateLookupReset", .reset), ("lateLookupResetDropped", .unknown)]
            as [(String, QuotaResetClaimResult)]
        {
            try claim(
                scenario, expected: expected, creditID: originalCredit, identity: workspace,
                confirms: .init(workspace: workspace, user: otherUsageUser))
        }
        try claim("methodNotFound", expected: .unavailable, creditID: originalCredit, identity: workspace)
        try claim("unsupported", expected: .unavailable, creditID: originalCredit, identity: workspace)
        try claim(
            "initFail", expected: .failedBeforeSending, creditID: originalCredit, identity: workspace, sends: false)
        try claim("drop", expected: .unknown, creditID: originalCredit, identity: workspace)
        try claim("stall", expected: .unknown, creditID: originalCredit, identity: workspace)
        try claim("ignoresTermination", expected: .unknown, creditID: originalCredit, identity: workspace)
        try claim("serverError", expected: .unknown, creditID: originalCredit, identity: workspace)
        try claim("futureOutcome", expected: .unknown, creditID: originalCredit, identity: workspace)
    }

    private static func mockAppServer() throws {
        let environment = ProcessInfo.processInfo.environment
        let scenario = environment["QUOTABAR_MOCK_SCENARIO"]!
        let log = try FileHandle(forWritingTo: URL(fileURLWithPath: environment["QUOTABAR_MOCK_LOG"]!))
        defer { try? log.close() }

        func reply(_ json: String) throws {
            try FileHandle.standardOutput.write(contentsOf: Data((json + "\n").utf8))
        }

        // Who is signed in once the token report has been requested.
        let later = [
            "signedOutAtUsage": "quotaSignedOut", "apiKeyAtUsage": "quotaApiKey", "bedrockAtUsage": "quotaBedrock",
            "signedOutAfterUsage": "quotaSignedOut", "otherUserAfterUsage": "otherUser",
            "lookupFailedAtUsage": "userLookupFailed", "lateLookupSignedOut": "quotaSignedOut",
            "lateLookupOtherUser": "otherUser", "lateLookupWasSignedOut": "otherUser",
            "unnamedSignedOut": "quotaSignedOut", "unnamedThenOtherUser": "otherUser",
            "lookupFailedAfterUsage": "userLookupFailed",
        ]
        var signIn = scenario.hasPrefix("unnamed") ? "userLookupFailed" : scenario
        var lookups: [Int] = []
        while let line = readLine() {
            let data = Data(line.utf8)
            try log.write(contentsOf: Data((line + "\n").utf8))
            let request = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            switch request["method"] as? String {
            case "initialize":
                let params = request["params"] as? [String: Any]
                let info = params?["clientInfo"] as? [String: String]
                let version =
                    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
                precondition(info?["version"] == version)
                if scenario == "initFail" { return }
                try reply(#"{"id":1,"result":{}}"#)
            case "initialized":
                try reply(#"{"method":"account/rateLimits/updated","params":{}}"#)
            case "account/rateLimits/read":
                let params = request["params"] as? [String: Any]
                switch scenario {
                case "quotaApiKey", "quotaBedrock", "quotaGCP":
                    try reply(
                        #"{"id":2,"error":{"code":-32600,"message":"chatgpt authentication required to read rate limits"}}"#
                    )
                case "bedrockServiceDown", "gcpServiceDown":
                    try reply(
                        #"{"id":2,"error":{"code":-32603,"message":"failed to fetch codex rate limits: unavailable"}}"#
                    )
                case "quotaSignedOut", "quotaFutureAccount",
                    "quotaRejected", "quotaOtherUser", "quotaUnknownIdentity", "quotaMissingIdentityField",
                    "quotaOtherUserBadFlag":
                    try reply(#"{"id":2,"error":{"code":-32603,"message":"Provider request failed"}}"#)
                case "quotaFinalEOF", "quotaPartialEOF", "quotaUnrelatedEOF":
                    let final: String
                    switch scenario {
                    case "quotaPartialEOF": final = #"{"id":2,"result":{"rateLimits":"#
                    case "quotaUnrelatedEOF": final = #"{"id":99,"result":{}}"#
                    default: final = #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":37}}}}"#
                    }
                    try FileHandle.standardOutput.write(contentsOf: Data(final.utf8))
                    return
                case "quotaDropped": return
                case "quotaStall": break
                case "quotaMalformed": try reply(#"{"id":2,"result":"bad"}"#)
                case "quotaUnreadable", "quotaUnreadableOtherAccount":
                    let account = scenario == "quotaUnreadable" ? "fixture-account" : "different-account"
                    try reply(
                        #"{"id":2,"result":{"ordinaryUsageAllowed":"bad","rateLimits":{"primary":{"usedPercent":50}},"accountId":"\#(account)"}}"#
                    )
                case "emptyWindows":
                    try reply(
                        #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":"bad"}},"accountId":"fixture-account"}}"#
                    )
                case "emptySignedOut", "emptyUnknownUser", "emptyLimits", "bedrockEmptyLimits":
                    try reply(#"{"id":2,"result":{"rateLimits":{},"accountId":"fixture-account"}}"#)
                case "emptyOtherAccount":
                    try reply(#"{"id":2,"result":{"rateLimits":{},"accountId":"different-account"}}"#)
                case "emptyNoWorkspace":
                    try reply(#"{"id":2,"result":{"rateLimits":{},"accountId":null}}"#)
                case "blockedZero", "blockedMissingUser", "blockedLookupFailed":
                    try reply(
                        #"{"id":2,"result":{"ordinaryUsageAllowed":false,"rateLimits":{},"accountId":"fixture-account","rateLimitResetCredits":{"availableCount":0,"credits":[]}}}"#
                    )
                case "blockedNamed":
                    try reply(
                        #"{"id":2,"result":{"ordinaryUsageAllowed":true,"rateLimitsByLimitId":{"codex":{"spendControlReached":true,"primary":{"usedPercent":2}}},"accountId":"fixture-account","rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"known","resetType":"codexRateLimits","status":"available"}]}}}"#
                    )
                case "blockedNoWorkspace":
                    try reply(#"{"id":2,"result":{"ordinaryUsageAllowed":false,"rateLimits":{},"accountId":null}}"#)
                case "mismatchedAccount", "otherWorkspaceLookupFailed":
                    try reply(
                        #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":50}},"accountId":"different-account"}}"#
                    )
                case "missingAccount", "signedOutNoWorkspace":
                    try reply(
                        #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":50}},"accountId":null,"rateLimitResetCredits":{"availableCount":3,"credits":null}}}"#
                    )
                case "detailed":
                    try reply(
                        #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":50}},"accountId":"fixture-account","rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"known","resetType":"codexRateLimits","status":"available","expiresAt":null}]}}}"#
                    )
                case "zero":
                    try reply(
                        #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":50}},"accountId":"fixture-account","rateLimitResetCredits":{"availableCount":0,"credits":[]}}}"#
                    )
                default:
                    let count = params?["excludeResetCreditDetails"] as? Bool == true ? 0 : 3
                    try reply(
                        #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":50}},"accountId":"fixture-account","rateLimitResetCredits":{"availableCount":\#(count),"credits":null}}}"#
                    )
                }
            case "account/usage/read":
                precondition(request["id"] as? Int == 5 && (request["params"] as? [String: Any])?.isEmpty == true)
                signIn = later[scenario] ?? scenario
                switch scenario {
                case "lateLookupNoReport":
                    // The first lookup is answered while the report is loading, and then the report fails.
                    try reply(#"{"id":\#(lookups[0]),"result":{"requiresOpenaiAuth":true,"account":null}}"#)
                    try reply(#"{"id":5,"error":{"code":-32603,"message":"Unavailable"}}"#)
                case "usageUnsupported": try reply(#"{"id":5,"error":{"code":-32601}}"#)
                case "usageInvalid": try reply(#"{"id":5,"result":{"summary":{"lifetimeTokens":-2}}}"#)
                case "usageDropped": return
                case "usageStall": break
                case "apiKeyAtUsage":
                    try reply(
                        #"{"id":5,"error":{"code":-32600,"message":"chatgpt authentication required to read token usage"}}"#
                    )
                case _ where scenario.hasSuffix("AtUsage") || scenario == "lateLookupSignedOut":
                    try reply(
                        #"{"id":5,"error":{"code":-32600,"message":"codex account authentication required to read token usage"}}"#
                    )
                default:
                    try reply(
                        #"{"id":5,"result":{"summary":{"lifetimeTokens":12345678901},"dailyUsageBuckets":[{"startDate":"2026-08-15","tokens":123}]}}"#
                    )
                }
            case "account/read":
                precondition((request["params"] as? [String: Any])?.isEmpty == true)
                let id = request["id"] as! Int
                if scenario.hasPrefix("lateLookup") {
                    // The first lookup is answered only after the second one was sent.
                    lookups.append(id)
                    guard lookups.count == 2 else { break }
                    precondition(lookups[0] != lookups[1], "Two lookups share an ID")
                    switch scenario {
                    case "lateLookupWasSignedOut":
                        try reply(#"{"id":\#(lookups[0]),"result":{"requiresOpenaiAuth":true,"account":null}}"#)
                    case "lateLookupMalformed":
                        // A reply can't both fail and succeed, however late it is.
                        try reply(
                            #"{"id":\#(lookups[0]),"error":{"code":-32603,"message":"Unavailable"},"result":{"requiresOpenaiAuth":true,"account":null}}"#
                        )
                    default:
                        try reply(
                            #"{"id":\#(lookups[0]),"result":{"account":{"type":"chatgpt"},"userId":"fixture-user"}}"#)
                    }
                }
                switch signIn {
                case "signedOutBadUser":
                    try reply(#"{"id":\#(id),"result":{"requiresOpenaiAuth":true,"account":null,"userId":7}}"#)
                case "signedOutUnproven":
                    try reply(#"{"id":\#(id),"result":{"requiresOpenaiAuth":"bad","account":null}}"#)
                case "otherUserBadFlag", "quotaOtherUserBadFlag":
                    try reply(
                        #"{"id":\#(id),"result":{"requiresOpenaiAuth":"bad","account":{"type":"chatgpt"},"userId":"other-user"}}"#
                    )
                case "quotaSignedOut", "emptySignedOut", "signedOutAfterLimits", "signedOutNoWorkspace":
                    try reply(#"{"id":\#(id),"result":{"requiresOpenaiAuth":true,"account":null}}"#)
                case "quotaMissingIdentityField":
                    try reply(#"{"id":\#(id),"result":{"requiresOpenaiAuth":true}}"#)
                case "quotaApiKey", "apiKeyAfterLimits":
                    try reply(#"{"id":\#(id),"result":{"account":{"type":"apiKey"}}}"#)
                case "quotaBedrock", "bedrockAfterLimits", "bedrockServiceDown", "bedrockEmptyLimits":
                    try reply(
                        #"{"id":\#(id),"result":{"account":{"type":"amazonBedrock","usesCodexManagedCredentials":false}}}"#
                    )
                case "quotaGCP", "gcpAfterLimits", "gcpServiceDown":
                    try reply(#"{"id":\#(id),"result":{"account":{"type":"gcp"}}}"#)
                case "quotaFutureAccount":
                    try reply(#"{"id":\#(id),"result":{"account":{"type":"futureAccount"}}}"#)
                case "quotaUnknownIdentity", "emptyUnknownUser":
                    try reply(#"{"id":\#(id),"error":{"code":-32603,"message":"Account unavailable"}}"#)
                case "otherUser", "quotaOtherUser", "emptyOtherAccount":
                    try reply(#"{"id":\#(id),"result":{"account":{"type":"chatgpt"},"userId":"other-user"}}"#)
                case "signedOut":
                    try reply(#"{"id":\#(id),"result":{"account":null,"userId":"fixture-user"}}"#)
                case "missingUser", "blockedMissingUser":
                    try reply(#"{"id":\#(id),"result":{"account":{"type":"chatgpt"},"userId":null}}"#)
                case "noUserField": try reply(#"{"id":\#(id),"result":{"account":{"type":"chatgpt"}}}"#)
                case "numericUser": try reply(#"{"id":\#(id),"result":{"account":{"type":"chatgpt"},"userId":7}}"#)
                case "blankUser": try reply(#"{"id":\#(id),"result":{"account":{"type":"chatgpt"},"userId":" "}}"#)
                case "userLookupFailed", "blockedLookupFailed", "otherWorkspaceLookupFailed":
                    try reply(#"{"id":\#(id),"error":{"code":-32603,"message":"Unavailable"}}"#)
                default:
                    try reply(#"{"id":\#(id),"result":{"account":{"type":"chatgpt"},"userId":"fixture-user"}}"#)
                }
            case "account/rateLimitResetCredit/consume":
                switch scenario {
                case "lateLookupReset", "lateLookupResetDropped":
                    try reply(#"{"id":\#(lookups[0]),"result":{"account":{"type":"chatgpt"},"userId":"other-user"}}"#)
                    if scenario == "lateLookupResetDropped" { return }
                    try reply(#"{"id":4,"result":{"outcome":"reset"}}"#)
                case "drop": return
                case "stall": break
                case "ignoresTermination":
                    signal(SIGTERM, SIG_IGN)
                    alarm(10)
                    try log.write(contentsOf: Data("{\"mockPID\":\(getpid())}\n".utf8))
                    while true { pause() }
                case "methodNotFound":
                    try reply(#"{"id":4,"error":{"code":-32601,"message":"Method not found"}}"#)
                case "unsupported":
                    try reply(
                        #"{"id":4,"error":{"code":-32600,"message":"Invalid request: unknown variant `account/rateLimitResetCredit/consume`, expected `initialize`"}}"#
                    )
                case "serverError":
                    try reply(#"{"id":4,"error":{"code":-32603,"message":"rate limit reset consume timed out"}}"#)
                default:
                    try reply(#"{"id":9,"result":{"outcome":"reset"}}"#)
                    try reply(#"{"id":4,"result":{"outcome":"\#(scenario)"}}"#)
                }
            default:
                preconditionFailure("Unexpected mock request")
            }
        }
    }
}
