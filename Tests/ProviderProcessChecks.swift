import Darwin
import Foundation

@main
struct ProviderProcessChecks {
    static func main() throws {
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--worker" {
            try worker(mode: CommandLine.arguments[2], record: URL(fileURLWithPath: CommandLine.arguments[3]))
            return
        }
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("provider-children-" + UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let independent = Process()
        independent.executableURL = URL(fileURLWithPath: "/bin/sleep")
        independent.arguments = ["20"]
        try independent.run()
        defer {
            if independent.isRunning { independent.terminate() }
            independent.waitUntilExit()
        }
        for provider in ["codex", "claude"] {
            for scenario in ["wait", "early exit", "invalid reply", "valid reply"] {
                let wrapper = directory.appendingPathComponent(provider)
                let record = directory.appendingPathComponent("pid")
                let quoted = quote(record.path)
                let ending: String
                switch scenario {
                case "wait": ending = "wait"
                case "early exit": ending = "exit 0"
                case "valid reply" where provider == "codex":
                    ending = """
                        read -r initialize
                        echo '{"id":1,"result":{}}'
                        read -r initialized
                        read -r usage
                        echo '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":35,"windowDurationMins":300}}}}'
                        """
                case "valid reply":
                    ending = """
                        read -r initialize
                        echo '{"type":"control_response","response":{"subtype":"success","request_id":"initialize","response":{}}}'
                        read -r usage
                        echo '{"type":"control_response","response":{"subtype":"success","request_id":"usage","response":{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":35}}}}}'
                        """
                default: ending = "printf 'invalid response\\n'; exit 0"
                }
                let source =
                    "#!/bin/sh\ntrap '' TERM\n/bin/sleep 6 &\nprintf '%s' \"$!\" > " + quoted + "\n" + ending + "\n"
                try Data(source.utf8).write(to: wrapper)
                try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
                let started = DispatchTime.now()
                do {
                    let report: QuotaReading
                    if provider == "codex" {
                        report = try QuotaSource.read(executable: wrapper, timeout: .milliseconds(250))
                    } else {
                        report = try ClaudeUsageClient.read(executable: wrapper, timeout: 0.25)
                    }
                    precondition(scenario == "valid reply" && report.windows.first?.used == 35)
                } catch {
                    if scenario == "valid reply" { throw error }
                }
                try assertGone(record)
                precondition(DispatchTime.now() < started + .seconds(3), "Cleanup must stay bounded")
                precondition(independent.isRunning, "Cleanup reached another process group")
                try files.removeItem(at: record)
            }
        }
        for provider in ["codex", "claude"] {
            for mode in ["session", "grace"] {
                let fixture = try fixture(provider: provider, mode: mode, directory: directory)
                let report = try read(provider, executable: fixture.executable)
                precondition(report.windows.first?.used == 35)
                try assertGone(fixture.record)
                if mode == "grace" {
                    precondition(files.fileExists(atPath: fixture.record.appendingPathExtension("cleaned").path))
                }
                precondition(independent.isRunning)
            }
        }
        try checkQuickExit(in: directory)
        try checkShutdown(in: directory)
        precondition(independent.isRunning)
        print(
            "Both provider readers cleaned up same-group and new-session workers. Orderly shutdown drained active reads and refused new launches."
        )
    }

    private static func worker(mode: String, record: URL) throws {
        // Every fixture expires even if an assertion fails before teardown.
        alarm(6)
        if mode == "grace" || mode == "quick exit" {
            var signals = sigset_t()
            sigemptyset(&signals)
            sigaddset(&signals, SIGTERM)
            // Block TERM before publishing readiness; sigwait below handles it synchronously.
            pthread_sigmask(SIG_BLOCK, &signals, nil)
            signal(SIGTERM, SIG_DFL)
            try Data(String(getpid()).utf8).write(to: record)
            var received = Int32(0)
            precondition(sigwait(&signals, &received) == 0 && received == SIGTERM)
            usleep(mode == "quick exit" ? 20_000 : 100_000)
            try Data().write(to: record.appendingPathExtension("cleaned"))
        } else {
            precondition(setsid() == getpid(), "Escaped worker must create a new session")
            signal(SIGTERM, SIG_IGN)
            try Data(String(getpid()).utf8).write(to: record)
            sleep(5)
        }
    }

    private static func quote(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func fixture(provider: String, mode: String, directory: URL) throws -> (executable: URL, record: URL)
    {
        let record = directory.appendingPathComponent(provider + "-" + mode + ".pid")
        let wrapper = directory.appendingPathComponent(provider + "-" + mode)
        let runner = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        var source = """
            #!/bin/sh
            (
                \(quote(runner)) --worker \(quote(mode)) \(quote(record.path)) &
                wait
            ) </dev/null >/dev/null 2>&1 &
            while [ ! -s \(quote(record.path)) ]; do /bin/sleep 0.01; done

            """
        if mode == "shutdown" {
            source += "trap '' TERM\nread -r initialize\nread -r pending\n"
        } else if provider == "codex" {
            source += """
                read -r initialize
                echo '{"id":1,"result":{}}'
                read -r initialized
                read -r usage
                echo '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":35,"windowDurationMins":300}}}}'
                """
        } else {
            source += """
                read -r initialize
                echo '{"type":"control_response","response":{"subtype":"success","request_id":"initialize","response":{}}}'
                read -r usage
                echo '{"type":"control_response","response":{"subtype":"success","request_id":"usage","response":{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":35}}}}}'
                """
        }
        try Data(source.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        return (wrapper, record)
    }

    private static func read(_ provider: String, executable: URL) throws -> QuotaReading {
        if provider == "codex" { return try QuotaSource.read(executable: executable, timeout: .seconds(3)) }
        return try ClaudeUsageClient.read(executable: executable, timeout: 3)
    }

    private static func assertGone(_ record: URL) throws {
        guard let child = pid_t(try String(contentsOf: record, encoding: .utf8)), child > 1 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let deadline = DispatchTime.now() + .milliseconds(500)
        while kill(child, 0) == 0 && DispatchTime.now() < deadline { usleep(10_000) }
        precondition(kill(child, 0) < 0 && errno == ESRCH, "Worker survived: \(record.lastPathComponent)")
    }

    private static func checkQuickExit(in directory: URL) throws {
        let record = directory.appendingPathComponent("quick-exit.pid")
        let runner = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        let process = try ProviderProcess(
            executable: runner, arguments: ["--worker", "quick exit", record.path], environment: [:],
            directory: directory, input: Pipe(), output: Pipe())
        let ready = DispatchTime.now() + .seconds(2)
        while !FileManager.default.fileExists(atPath: record.path) {
            precondition(DispatchTime.now() < ready, "Provider never became ready")
            usleep(1_000)
        }
        let started = DispatchTime.now()
        process.finish(graceMilliseconds: 0)
        precondition(DispatchTime.now() < started + .milliseconds(200), "A lone provider used the full cleanup grace")
        precondition(FileManager.default.fileExists(atPath: record.appendingPathExtension("cleaned").path))
        try assertGone(record)
    }

    private static func checkShutdown(in directory: URL) throws {
        let pending = DispatchGroup()
        var records: [URL] = []
        for provider in ["codex", "claude"] {
            let fixture = try fixture(provider: provider, mode: "shutdown", directory: directory)
            records.append(fixture.record)
            DispatchQueue.global().async(group: pending) {
                do {
                    _ = try read(provider, executable: fixture.executable)
                    preconditionFailure("A stopped provider returned a quota")
                } catch {}
            }
        }
        let deadline = DispatchTime.now() + .seconds(2)
        while !records.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) {
            precondition(DispatchTime.now() < deadline, "Providers never became ready")
            usleep(10_000)
        }
        ProviderProcess.shutDown()
        precondition(pending.wait(timeout: .now() + .seconds(1)) == .success)
        for record in records { try assertGone(record) }
        do {
            _ = try ProviderProcess(
                executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [], environment: [:],
                directory: directory,
                input: Pipe(), output: Pipe())
            preconditionFailure("A new provider started during shutdown")
        } catch let error as POSIXError {
            precondition(error.code == .ECANCELED)
        }
    }
}
