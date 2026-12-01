import Darwin
import Foundation

enum ClaudeUsageClient {
    enum Failure: LocalizedError {
        case notInstalled, unsupported, accountUnavailable, unavailable, timedOut, invalidResponse

        var errorDescription: String? {
            switch self {
            case .notInstalled:
                return "Choose your installed Claude Code CLI, or follow the guide to install it "
                    + "and sign in with your Claude subscription."
            case .unsupported:
                return "Update Claude Code to enable automatic subscription limit checks."
            case .accountUnavailable:
                return "Claude Code didn’t report subscription limits. Check the signed-in account and plan."
            case .unavailable:
                return "Claude couldn’t return your current limits. Refresh to try again."
            case .timedOut:
                return "The Claude usage check timed out. QuotaBar will try again."
            case .invalidResponse:
                return "QuotaBar couldn’t read Claude’s usage report. Check /usage in Claude Code."
            }
        }
    }

    static func read(
        executable: URL? = nil, timeout: TimeInterval = 15, defaults: UserDefaults = .standard
    ) throws -> QuotaReading {
        let paths = ProviderCLIPaths()
        guard let executable = executable ?? executableURL(paths: paths, defaults: defaults) else {
            throw Failure.notInstalled
        }
        var environment = try paths.childEnvironment(for: executable, named: "claude", defaults: defaults)
        let input = Pipe()
        let output = Pipe()
        let diagnostics = Pipe()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "quotabar-usage-" + UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        environment["CLAUDE_CONFIG_DIR"] = ClaudeProfile.childConfigurationDirectory(defaults: defaults)
        let arguments = [
            "-p", "--safe-mode", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--no-session-persistence", "--strict-mcp-config", "--tools", "", "--setting-sources", "",
            "--settings", "{\"disableAllHooks\":true}",
        ]
        let process: ProviderProcess
        do {
            process = try ProviderProcess(
                executable: executable, arguments: arguments, environment: environment, directory: directory,
                input: input, output: output, diagnostics: diagnostics)
        } catch { throw Failure.unavailable }
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        defer {
            try? writer.close()
            process.finish(graceMilliseconds: 100)
            try? reader.close()
            try? diagnostics.fileHandleForReading.close()
        }
        for descriptor in [
            writer.fileDescriptor, reader.fileDescriptor, diagnostics.fileHandleForReading.fileDescriptor,
        ] {
            let flags = fcntl(descriptor, F_GETFL)
            guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else { throw Failure.unavailable }
        }
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) >= 0 else { throw Failure.unavailable }
        var transport = Transport(
            reader: reader, writer: writer, diagnostics: diagnostics.fileHandleForReading,
            deadline: ProcessInfo.processInfo.systemUptime + max(0, timeout))
        // Control requests do not enter the conversation or trigger a model response.
        do {
            _ = try transport.request(id: "initialize", request: ["subtype": "initialize"])
        } catch Failure.unavailable {
            if transport.rejectedSafeMode() { throw Failure.unsupported }
            throw Failure.unavailable
        }
        let data = try transport.request(id: "usage", request: ["subtype": "get_usage", "skip_behaviors": true])
        return try parse(data, now: Date())
    }

    static func parse(_ data: Data, now: Date) throws -> QuotaReading {
        let report: Report
        do { report = try JSONDecoder().decode(Report.self, from: data) } catch { throw Failure.invalidResponse }
        guard report.rateLimitsAvailable else { throw Failure.accountUnavailable }
        guard let limits = report.rateLimits else { throw Failure.unavailable }
        var windows: [QuotaWindow] = []
        for (minutes, window) in [(300, limits.fiveHour), (10_080, limits.sevenDay)] {
            guard let window else { continue }
            guard let used = window.utilization, used.isFinite, (0...100).contains(used) else {
                throw Failure.invalidResponse
            }
            let reset = try window.resetsAt.map { timestamp in
                guard let date = isoDate(timestamp) else { throw Failure.invalidResponse }
                return date
            }
            if let reset, reset <= now { continue }
            windows.append(QuotaWindow(minutes: minutes, used: used, resetsAt: reset))
        }
        guard !windows.isEmpty else { throw Failure.unavailable }
        return QuotaReading(fetchedAt: now, windows: windows)
    }

    private static func isoDate(_ timestamp: String) -> Date? {
        // Foundation can normalize impossible dates and accept valid prefixes of malformed strings.
        let pattern =
            #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?(?:[Zz]|[+-](?:[01][0-9]|2[0-3])(?::?[0-5][0-9])?)\z"#
        guard timestamp.range(of: pattern, options: .regularExpression) != nil else { return nil }
        let day = timestamp.prefix(10).split(separator: "-")
        let components = DateComponents(year: Int(day[0]), month: Int(day[1]), day: Int(day[2]))
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone.gmt
        guard components.isValidDate(in: calendar) else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: timestamp) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: timestamp)
    }

    private struct Report: Decodable {
        let rateLimitsAvailable: Bool
        let rateLimits: Limits?
        enum CodingKeys: String, CodingKey {
            case rateLimitsAvailable = "rate_limits_available"
            case rateLimits = "rate_limits"
        }
    }

    private struct Limits: Decodable {
        let fiveHour: Window?
        let sevenDay: Window?
        enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour"
            case sevenDay = "seven_day"
        }
    }

    private struct Window: Decodable {
        let utilization: Double?
        let resetsAt: String?
        enum CodingKeys: String, CodingKey {
            case utilization
            case resetsAt = "resets_at"
        }
    }

    private static func executableURL(paths: ProviderCLIPaths, defaults: UserDefaults) -> URL? {
        let candidates = [
            URL(fileURLWithPath: "/opt/homebrew/bin/claude"), URL(fileURLWithPath: "/usr/local/bin/claude"),
            paths.home.appendingPathComponent(".local/bin/claude"),
            URL(fileURLWithPath: "/Applications/Claude.app/Contents/Resources/claude"),
        ]
        return paths.executable(named: "claude", preferred: candidates, defaults: defaults)
    }

    private struct Transport {
        let reader: FileHandle
        let writer: FileHandle
        let diagnostics: FileHandle
        let deadline: TimeInterval
        private var buffer = Data()
        private var diagnosticsOpen = true
        private var diagnosticPrefix = Data()
        private var receivedBytes = 0
        private let maximumBytes = 2 * 1024 * 1024

        init(reader: FileHandle, writer: FileHandle, diagnostics: FileHandle, deadline: TimeInterval) {
            self.reader = reader
            self.writer = writer
            self.diagnostics = diagnostics
            self.deadline = deadline
        }

        mutating func request(id: String, request: [String: Any]) throws -> Data {
            var data = try JSONSerialization.data(withJSONObject: [
                "type": "control_request", "request_id": id, "request": request,
            ])
            data.append(0x0A)
            try wait(writer.fileDescriptor, for: Int16(POLLOUT))
            do { try writer.write(contentsOf: data) } catch { throw Failure.unavailable }
            while true {
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                        throw Failure.invalidResponse
                    }
                    guard message["type"] as? String == "control_response",
                        let response = message["response"] as? [String: Any],
                        response["request_id"] as? String == id
                    else { continue }
                    if response["subtype"] as? String == "error" {
                        let error = (response["error"] as? String ?? "").lowercased()
                        if error.contains("unknown control")
                            || (error.contains("get_usage")
                                && (error.contains("not supported") || error.contains("unknown")
                                    || error.contains("unsupported")))
                        {
                            throw Failure.unsupported
                        }
                        throw Failure.unavailable
                    }
                    guard response["subtype"] as? String == "success" else { throw Failure.invalidResponse }
                    return try JSONSerialization.data(withJSONObject: response["response"] as? [String: Any] ?? [:])
                }
                try wait(reader.fileDescriptor, for: Int16(POLLIN))
                var bytes = [UInt8](repeating: 0, count: 64 * 1024)
                let count = Darwin.read(reader.fileDescriptor, &bytes, bytes.count)
                if count < 0, errno == EINTR || errno == EAGAIN { continue }
                if count == 0, !buffer.isEmpty {
                    // A CLI can exit immediately after its last JSON object.
                    buffer.append(0x0A)
                    continue
                }
                guard count > 0 else { throw Failure.unavailable }
                let chunk = Data(bytes.prefix(count))
                receivedBytes += chunk.count
                guard receivedBytes <= maximumBytes else { throw Failure.invalidResponse }
                buffer.append(chunk)
            }
        }

        mutating func rejectedSafeMode() -> Bool {
            // The child may have exited before the first write. Pick up any diagnostic already in the pipe.
            drainDiagnostics()
            return String(decoding: diagnosticPrefix, as: UTF8.self).split(whereSeparator: \.isNewline).contains {
                $0.trimmingCharacters(in: .whitespaces) == "error: unknown option '--safe-mode'"
            }
        }

        private mutating func drainDiagnostics() {
            guard diagnosticsOpen else { return }
            var bytes = [UInt8](repeating: 0, count: 8192)
            var count: Int
            repeat {
                count = Darwin.read(diagnostics.fileDescriptor, &bytes, bytes.count)
            } while count < 0 && errno == EINTR
            if count > 0 {
                diagnosticPrefix.append(contentsOf: bytes.prefix(min(count, 4096 - diagnosticPrefix.count)))
            } else if count == 0 || errno != EAGAIN {
                diagnosticsOpen = false
            }
        }

        private mutating func wait(_ descriptor: Int32, for event: Int16) throws {
            while true {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw Failure.timedOut }
                var descriptors = [
                    pollfd(fd: descriptor, events: event, revents: 0),
                    pollfd(fd: diagnosticsOpen ? diagnostics.fileDescriptor : -1, events: Int16(POLLIN), revents: 0),
                ]
                let result = poll(&descriptors, 2, Int32(min(remaining * 1000, 1000).rounded(.up)))
                if result < 0 {
                    if errno == EINTR { continue }
                    throw Failure.unavailable
                }
                if descriptors[1].revents != 0 { drainDiagnostics() }
                if descriptors[0].revents != 0 {
                    guard descriptors[0].revents & (event | Int16(POLLHUP)) != 0 else { throw Failure.unavailable }
                    return
                }
            }
        }
    }
}
