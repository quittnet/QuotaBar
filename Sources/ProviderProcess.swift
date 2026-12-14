import Darwin
import Foundation

/// Own a separate session and initial process group for each stdio request. Keeping the direct child waitable until
/// teardown reserves its PID, even if a wrapper exits before the worker closes our pipe.
final class ProviderProcess: @unchecked Sendable {
    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var active: [pid_t: ProviderProcess] = [:]
        var stopping = false
    }

    private static let registry = Registry()
    private let pid: pid_t
    private let finishLock = NSLock()
    private var finished = false
    private let monitoring = DispatchQueue(label: "app.quotabar.provider-children", qos: .utility)
    // Accessed only on monitoring. A descendant's audit token makes signaling atomic with PID-reuse validation.
    private var monitoringActive = true
    private var workers: [pid_t: Worker] = [:]
    private var rootEvents: DispatchSourceProcess?
    private var graceWaker: DispatchSemaphore?

    private struct Worker {
        let startSeconds: UInt64
        let startMicroseconds: UInt64
        let token: audit_token_t?
        let events: DispatchSourceProcess

        func matches(_ info: proc_bsdinfo) -> Bool {
            startSeconds == info.pbi_start_tvsec && startMicroseconds == info.pbi_start_tvusec
        }
    }

    static func shutDown() {
        let active = registry.lock.withLock {
            registry.stopping = true
            return Array(registry.active.values)
        }
        DispatchQueue.concurrentPerform(iterations: active.count) { active[$0].finish(graceMilliseconds: 0) }
    }

    init(
        executable: URL, arguments: [String], environment: [String: String], directory: URL, input: Pipe, output: Pipe,
        diagnostics: Pipe? = nil
    ) throws {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        try Self.check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try Self.check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }

        var mask = sigset_t()
        sigemptyset(&mask)
        try Self.check(posix_spawnattr_setsigmask(&attributes, &mask))
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGTERM, SIGPIPE, SIGINT, SIGHUP, SIGQUIT] { sigaddset(&defaults, signal) }
        try Self.check(posix_spawnattr_setsigdefault(&attributes, &defaults))
        let flags =
            POSIX_SPAWN_SETSID | POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        try Self.check(posix_spawnattr_setflags(&attributes, Int16(bitPattern: UInt16(flags))))
        try Self.check(
            posix_spawn_file_actions_adddup2(&actions, input.fileHandleForReading.fileDescriptor, STDIN_FILENO))
        try Self.check(
            posix_spawn_file_actions_adddup2(&actions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO))
        if let diagnostics {
            try Self.check(
                posix_spawn_file_actions_adddup2(
                    &actions, diagnostics.fileHandleForWriting.fileDescriptor, STDERR_FILENO))
        } else {
            try Self.check(posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0))
        }
        if #available(macOS 26.0, *) {
            try Self.check(posix_spawn_file_actions_addchdir(&actions, directory.path))
        } else {
            try Self.check(posix_spawn_file_actions_addchdir_np(&actions, directory.path))
        }
        // Admission, spawn and registration are indivisible with respect to app termination.
        Self.registry.lock.lock()
        defer { Self.registry.lock.unlock() }
        guard !Self.registry.stopping else { throw POSIXError(.ECANCELED) }
        var child = pid_t(0)
        try Self.withStrings([executable.path] + arguments) { argv in
            try Self.withStrings(environment.map { $0.key + "=" + $0.value }) { envp in
                try Self.check(posix_spawn(&child, executable.path, &actions, &attributes, argv, envp))
            }
        }
        pid = child
        Self.registry.active[pid] = self
        // Install fork observation before the provider can create a worker. If OS policy
        // denies observation, retain group cleanup and allow the provider to proceed.
        let registered = DispatchSemaphore(value: 0)
        monitoring.sync { rootEvents = observe(pid, registered: registered) }
        _ = registered.wait(timeout: .now() + .milliseconds(100))
        _ = kill(child, SIGCONT)
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? diagnostics?.fileHandleForWriting.close()
    }

    private static func check(_ code: Int32) throws {
        guard code == 0 else { throw POSIXError(.init(rawValue: code) ?? .EIO) }
    }

    private static func withStrings<T>(
        _ values: [String], body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> T
    ) throws -> T {
        var pointers = values.map { strdup($0) }
        defer { for pointer in pointers { free(pointer) } }
        guard !pointers.contains(where: { $0 == nil }) else { throw POSIXError(.ENOMEM) }
        pointers.append(nil)
        return try pointers.withUnsafeMutableBufferPointer { try body($0.baseAddress!) }
    }

    private enum ChildState { case running, exited, unavailable }

    private func state() -> ChildState {
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) != 0 {
            if errno != EINTR { return .unavailable }
        }
        return info.si_pid == pid ? .exited : .running
    }

    private func waitForExit(milliseconds: Int) -> ChildState {
        let end = DispatchTime.now() + .milliseconds(milliseconds)
        var current = state()
        while current == .running && DispatchTime.now() < end {
            usleep(10_000)
            current = state()
        }
        return current
    }

    private static func info(_ process: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    private static func auditToken(_ process: pid_t) -> audit_token_t? {
        var port = mach_port_name_t()
        guard task_name_for_pid(mach_task_self_, process, &port) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, port) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: token) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? token : nil
    }

    private static func processes(
        _ list: (pid_t, UnsafeMutableRawPointer?, Int32) -> Int32, for parent: pid_t
    ) -> [pid_t] {
        var entries = [pid_t](repeating: 0, count: 16)
        while true {
            let count = entries.withUnsafeMutableBytes { list(parent, $0.baseAddress, Int32($0.count)) }
            guard count > 0 else { return [] }
            if count < entries.count { return Array(entries.prefix(Int(count))) }
            entries.append(contentsOf: repeatElement(0, count: entries.count))
        }
    }

    private func observe(_ process: pid_t, registered: DispatchSemaphore? = nil) -> DispatchSourceProcess {
        let source = DispatchSource.makeProcessSource(
            identifier: process, eventMask: [.fork, .exec, .exit], queue: monitoring)
        let snapshot: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            discoverChildren(of: process)
            graceWaker?.signal()
            graceWaker = nil
        }
        source.setRegistrationHandler {
            registered?.signal()
            snapshot()
        }
        source.setEventHandler(handler: snapshot)
        source.activate()
        return source
    }

    private func discoverChildren(of parent: pid_t) {
        // The root PID is reserved by waitid(WNOWAIT). Every other parent must still have the
        // start time we recorded. Checking on both sides of enumeration excludes PID reuse.
        guard monitoringActive else { return }
        let owner = workers[parent]
        guard parent == pid || owner != nil else { return }
        func ownsParent() -> Bool {
            parent == pid || Self.info(parent).map { owner?.matches($0) == true } == true
        }
        guard ownsParent() else {
            workers.removeValue(forKey: parent)?.events.cancel()
            return
        }
        let children = Self.processes(proc_listchildpids, for: parent)
        for child in children {
            guard let before = Self.info(child), before.pbi_ppid == UInt32(parent) else { continue }
            if workers[child]?.matches(before) == true { continue }
            let token = Self.auditToken(child)
            guard let after = Self.info(child),
                before.pbi_start_tvsec == after.pbi_start_tvsec,
                before.pbi_start_tvusec == after.pbi_start_tvusec,
                ownsParent()
            else { continue }
            workers.removeValue(forKey: child)?.events.cancel()
            workers[child] = Worker(
                startSeconds: before.pbi_start_tvsec, startMicroseconds: before.pbi_start_tvusec,
                token: token, events: observe(child))
            discoverChildren(of: child)
        }
    }

    private func signalWorkers(_ signal: Int32) {
        // One group signal reaches the original group. Only proven descendants that left it
        // need individual signals. Never infer ownership from a name, environment or coalition.
        for (child, worker) in workers {
            guard let info = Self.info(child), worker.matches(info), info.pbi_pgid != UInt32(pid) else { continue }
            if var token = worker.token, proc_signal_with_audittoken(&token, signal) == 0 { continue }
            if let updated = Self.auditToken(child), let after = Self.info(child), worker.matches(after) {
                // exec can change a process's audit-token generation; PID and birth time
                // still identify the observed worker. Signal only the kernel-checked token.
                var current = updated
                _ = proc_signal_with_audittoken(&current, signal)
            }
        }
    }

    private func waitForGrace(until deadline: DispatchTime) {
        let changed = DispatchSemaphore(value: 0)
        while DispatchTime.now() < deadline {
            let hasLiveProcesses = monitoring.sync {
                guard state() == .running || hasLiveWorkers() else { return false }
                graceWaker = changed
                return true
            }
            guard hasLiveProcesses, changed.wait(timeout: deadline) == .success else { return }
        }
    }

    private func hasLiveWorkers() -> Bool {
        for (child, worker) in workers {
            if let info = Self.info(child), worker.matches(info), info.pbi_status != SZOMB { return true }
        }
        return Self.processes(proc_listpgrppids, for: pid).contains { child in
            guard child != pid else { return false }
            // If the kernel lists a group member but does not expose its status, preserve its grace period.
            guard let info = Self.info(child) else { return true }
            return info.pbi_pgid == UInt32(pid) && info.pbi_status != SZOMB
        }
    }

    func finish(graceMilliseconds: Int) {
        finishLock.lock()
        defer { finishLock.unlock() }
        guard !finished else { return }
        finished = true
        defer {
            Self.registry.lock.withLock {
                if Self.registry.active[pid] === self { Self.registry.active.removeValue(forKey: pid) }
            }
        }

        let current = waitForExit(milliseconds: graceMilliseconds)
        guard current != .unavailable else {
            monitoring.sync { stopMonitoring() }
            return
        }
        let graceDeadline = monitoring.sync {
            discoverChildren(of: pid)
            for worker in Array(workers.keys) { discoverChildren(of: worker) }
            _ = kill(-pid, SIGTERM)
            signalWorkers(SIGTERM)
            return DispatchTime.now() + .milliseconds(250)
        }
        // A group leader can exit immediately while its workers are releasing files.
        // Keep fork notifications active during this grace period.
        waitForGrace(until: graceDeadline)
        monitoring.sync {
            discoverChildren(of: pid)
            for worker in Array(workers.keys) { discoverChildren(of: worker) }
            _ = kill(-pid, SIGKILL)
            signalWorkers(SIGKILL)
            if state() == .running { _ = kill(pid, SIGKILL) }
            stopMonitoring()
        }
        if waitForExit(milliseconds: 250) == .running {
            let child = pid
            DispatchQueue.global(qos: .utility).async { Self.reap(child) }
        } else {
            Self.reap(pid)
        }
    }

    private func stopMonitoring() {
        monitoringActive = false
        graceWaker = nil
        rootEvents?.cancel()
        rootEvents = nil
        for worker in workers.values { worker.events.cancel() }
        workers.removeAll()
    }

    private static func reap(_ pid: pid_t) {
        var result: pid_t
        repeat { result = waitpid(pid, nil, 0) } while result < 0 && errno == EINTR
    }
}
