import CryptoKit
import Darwin
import Foundation

struct QuotaWindow: Sendable, Equatable {
    let minutes: Int?
    let used: Double
    let resetsAt: Date?
    var remaining: Double { max(0, 100 - used) }
}

extension QuotaWindow {
    init(minutes: Int?, remaining: Double, resetsAt: Date?) {
        self.init(minutes: minutes, used: 100 - remaining, resetsAt: resetsAt)
    }
}

struct QuotaReading: Sendable {
    let fetchedAt: Date
    let windows: [QuotaWindow]
    let resetCredits: QuotaResetCredits?
    let ordinaryUsageAllowed: Bool?
    let resetAccountFingerprint: String?
    let resetCountOnlyFingerprint: String?
    var accountUsage: CodexAccountUsage?
    /// The signed-in user at this reading. Unlike the reset identity, it is requested on every refresh.
    var usageUserFingerprint: String?
    /// Set when Codex named someone only after the limits and the report had arrived. That can prove an account
    /// change, but it doesn't say whose limits or report these are.
    var userNamedAfterward: String?
    /// The last user Codex named while this was read.
    var lastNamedUser: String? { usageUserFingerprint ?? userNamedAfterward }

    init(
        fetchedAt: Date,
        windows: [QuotaWindow],
        resetCredits: QuotaResetCredits? = nil,
        resetAccountFingerprint: String? = nil,
        resetCountOnlyFingerprint: String? = nil,
        ordinaryUsageAllowed: Bool? = nil
    ) {
        self.fetchedAt = fetchedAt
        self.windows = windows
        self.resetCredits = resetCredits
        self.ordinaryUsageAllowed = ordinaryUsageAllowed
        self.resetAccountFingerprint = resetAccountFingerprint
        self.resetCountOnlyFingerprint = resetCountOnlyFingerprint
    }

    /// The token report is optional and can time out. Keep the last one for the same user, so the history
    /// doesn't drop to this Mac's smaller totals until the next refresh.
    func keepingAccountUsage(from previous: QuotaReading?) -> QuotaReading {
        // Two people can share a workspace. Without a confirmed user on both readings, the report may be someone else's.
        guard accountUsage == nil, let previous, resetAccountFingerprint != nil, usageUserFingerprint != nil,
            hasSameUsageOwner(as: previous)
        else { return self }
        var reading = self
        reading.accountUsage = previous.accountUsage
        return reading
    }

    func hasSameUsageOwner(as other: QuotaReading) -> Bool {
        resetAccountFingerprint == other.resetAccountFingerprint && usageUserFingerprint == other.usageUserFingerprint
    }

    /// What can stay on screen once Codex confirms the workspace, the user or both.
    func kept(for account: CodexAccount) -> QuotaReading? {
        guard account.ended == nil else { return nil }
        func changed(_ now: String?, from before: String?) -> Bool { now != nil && before != nil && now != before }
        if changed(account.workspace, from: resetAccountFingerprint) || changed(account.user, from: lastNamedUser) {
            return nil
        }
        var reading = self
        // Without a user on the last reading, its history could belong to someone else.
        if account.workspace != nil && resetAccountFingerprint == nil
            || account.user != nil && usageUserFingerprint == nil
        {
            reading.accountUsage = nil
        }
        return reading
    }
}

/// Who Codex says is signed in. A nil value was not confirmed, which never proves a change.
struct CodexAccount: Sendable, Equatable {
    var workspace: String?
    var user: String?
    /// Codex confirmed that the subscription account is no longer signed in.
    var ended: QuotaError?
}

struct QuotaResetCredits: Sendable {
    let availableCount: Int
    private let backendSelectsCredit: Bool
    private let credits: [Credit]
    private let redeemedIDs: Set<String>

    fileprivate struct Credit: Sendable {
        let id: String
        let expiresAt: Date?
    }

    init(availableCount: Int) {
        self.init(availableCount: availableCount, credits: [], redeemedIDs: [], backendSelectsCredit: true)
    }

    fileprivate init(availableCount: Int, credits: [Credit], redeemedIDs: Set<String>, backendSelectsCredit: Bool) {
        self.backendSelectsCredit = backendSelectsCredit
        self.redeemedIDs = redeemedIDs
        self.availableCount = max(0, availableCount)
        self.credits = credits.sorted { left, right in
            guard let leftExpiration = left.expiresAt else { return false }
            return right.expiresAt.map { leftExpiration < $0 } ?? true
        }
    }

    func availableCount(at date: Date) -> Int {
        // Codex may omit or cap the detail list. Only known expirations reduce the reported count.
        let expired = credits.lazy.filter { $0.expiresAt.map { $0 <= date } ?? false }.count
        return max(0, availableCount - expired)
    }

    func canClaim(at date: Date) -> Bool {
        availableCount(at: date) > 0 && (backendSelectsCredit || preferredCredit(at: date) != nil)
    }

    func nextExpiration(at date: Date) -> Date? {
        preferredCredit(at: date)?.expiresAt
    }

    func preferredCreditID(at date: Date) -> String? {
        preferredCredit(at: date)?.id
    }

    func reportedAvailability(of id: String) -> Bool? {
        if credits.contains(where: { $0.id == id }) { return true }
        if redeemedIDs.contains(id) { return false }
        // Only a complete set of unique, available detail rows can establish absence.
        return credits.count == availableCount ? false : nil
    }

    private func preferredCredit(at date: Date) -> Credit? {
        guard availableCount(at: date) > 0 else { return nil }
        return credits.first { $0.expiresAt.map { $0 > date } ?? true }
    }
}

enum QuotaResetClaimResult: Sendable, Equatable {
    case reset, nothingToReset, noCredit, accountChanged, accountUnconfirmed, unavailable, unknown
    case failedBeforeSending, notSaved
}

/// The result of a reset, with whatever Codex confirmed about the account before it finished or failed.
struct QuotaResetClaim: Sendable {
    let result: QuotaResetClaimResult
    var account = CodexAccount()
}

enum QuotaSource: Sendable {
    static func read(
        includeCountOnlyIdentity: Bool = false, executable: URL? = nil, timeout: DispatchTimeInterval = .seconds(15)
    ) throws -> QuotaReading {
        let fetchedAt = Date()
        do {
            return try withTransport(executable: executable, timeout: timeout) { transport in
                try transport.send(#"{"id":2,"method":"account/rateLimits/read"}"#)
                let reply: RateLimitsReply
                do {
                    reply = try transport.receive(id: 2)
                } catch let error as RPCError {
                    throw transport.quotaReadFailure(.requestFailed, loginMissing: error.chatGPTLoginMissing)
                } catch QuotaError.invalidResponse {
                    throw transport.quotaReadFailure(.invalidResponse)
                }
                let workspace = reply.workspace
                guard let response = reply.limits else {
                    throw transport.quotaReadFailure(.invalidResponse, workspace: workspace)
                }
                guard response.hasReading else {
                    throw transport.quotaReadFailure(.quotaUnavailable, workspace: workspace)
                }
                let credits = response.quotaResetCredits
                let mayOfferCountOnly =
                    credits?.canClaim(at: fetchedAt) == true && credits?.preferredCreditID(at: fetchedAt) == nil
                // Token history belongs to one user, so confirm who is signed in on every refresh.
                var identity = try? transport.readIdentity()
                // The account can end between the two replies. These limits then belong to nobody signed in.
                if let ended = CodexAccount(identity: identity).ended { throw ended }
                // Optional on older CLIs. A failed profile lookup must not discard limits or reset information.
                var usage: CodexAccountUsage?
                var loginMissing = false
                do {
                    try transport.send(#"{"id":5,"method":"account/usage/read","params":{}}"#)
                    usage = try transport.receive(id: 5, timeout: .seconds(2))
                } catch {
                    loginMissing = (error as? RPCError)?.chatGPTLoginMissing == true
                }
                // The report doesn't say whose it is, and someone can sign out or switch accounts while it loads.
                var after = CodexAccount()
                if loginMissing || usage != nil {
                    after = CodexAccount(identity: try? transport.readIdentity(id: 6), loginMissing: loginMissing)
                }
                // A slow answer to the first lookup still says who was signed in before the report.
                identity = identity ?? transport.lateIdentity
                let before = CodexAccount(identity: identity)
                if let ended = after.ended { throw ended }
                if let user = after.user, before.ended != nil || (before.user != nil && before.user != user) {
                    throw CodexReadFailure(error: .requestFailed, workspace: nil, user: user)
                }
                if let ended = before.ended { throw ended }
                if before.user != nil, before.user != after.user { usage = nil }
                let needsResetIdentity =
                    includeCountOnlyIdentity || mayOfferCountOnly || response.ordinaryUsageAllowed == false
                var reading = try response.reading(
                    fetchedAt: fetchedAt,
                    resetCountOnlyFingerprint: needsResetIdentity
                        ? workspace.flatMap { identity?.countOnlyFingerprint(workspace: $0) } : nil)
                reading.usageUserFingerprint = before.user
                if before.user == nil { reading.userNamedAfterward = after.user }
                reading.accountUsage = usage
                return reading
            }
        } catch is RPCError {
            throw QuotaError.requestFailed
        }
    }

    static func claimReset(
        idempotencyKey: UUID,
        creditID: String?,
        accountFingerprint: String?,
        userFingerprint: String? = nil,
        isRetry: Bool = false,
        save: () throws -> Void,
        executable: URL? = nil,
        timeout: DispatchTimeInterval = .seconds(20)
    ) -> QuotaResetClaim {
        guard let accountFingerprint, !accountFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return QuotaResetClaim(result: .accountUnconfirmed) }
        var account = CodexAccount()
        var mayHaveSentClaim = false
        do {
            let result = try withTransport(executable: executable, timeout: timeout) {
                transport -> QuotaResetClaimResult in
                try transport.send(
                    #"{"id":2,"method":"account/rateLimits/read","params":{"excludeResetCreditDetails":true}}"#
                )
                let reply: RateLimitsReply
                do {
                    reply = try transport.receive(id: 2)
                } catch let error where error is RPCError || error as? QuotaError == .invalidResponse {
                    account = CodexAccount(
                        identity: try? transport.readIdentity(),
                        loginMissing: (error as? RPCError)?.chatGPTLoginMissing == true)
                    throw error
                }
                let identity = try? transport.readIdentity()
                account = CodexAccount(workspace: reply.workspace, identity: identity)
                guard account.ended == nil else { return .accountChanged }
                if let userFingerprint, let user = account.user, user != userFingerprint { return .accountChanged }
                guard let workspace = reply.workspace else { return .accountUnconfirmed }
                if creditID != nil, workspace != accountFingerprint { return .accountChanged }
                if creditID == nil || userFingerprint != nil {
                    guard account.user != nil else { return .accountUnconfirmed }
                } else if !isRetry, identity?.leavesUserOut != true {
                    // The request doesn't say who asked, and Codex could. Sending it would let anyone else in the
                    // workspace retry it. The next refresh names the user, and the reset can then be confirmed again.
                    return .accountUnconfirmed
                }
                if creditID == nil, identity?.countOnlyFingerprint(workspace: workspace) != accountFingerprint {
                    return .accountChanged
                }
                // A refresh wouldn't accept these limits, so they can't support a reset either.
                guard reply.limits?.hasReading == true else { return .failedBeforeSending }

                let request = ResetClaimRequest(
                    params: .init(
                        idempotencyKey: idempotencyKey.uuidString.lowercased(),
                        creditId: creditID
                    ))
                let payload = try JSONEncoder().encode(request)
                do { try save() } catch { return .notSaved }
                // A transport failure after attempting to write can leave the outcome unknown.
                mayHaveSentClaim = true
                // A slow answer about who is signed in can arrive with the outcome, whatever that is.
                defer {
                    if identity == nil, let late = transport.lateIdentity {
                        account = CodexAccount(workspace: workspace, identity: late)
                    }
                }
                try transport.send(payload)
                let response: ResetClaimResponse = try transport.receive(id: request.id)
                return response.result
            }
            return QuotaResetClaim(result: result, account: account)
        } catch let error as RPCError where mayHaveSentClaim && error.resetMethodUnavailable {
            return QuotaResetClaim(result: .unavailable, account: account)
        } catch {
            return QuotaResetClaim(result: mayHaveSentClaim ? .unknown : .failedBeforeSending, account: account)
        }
    }

    private static func withTransport<Result>(
        executable: URL?,
        timeout: DispatchTimeInterval,
        _ run: (inout CodexTransport) throws -> Result
    ) throws -> Result {
        let paths = ProviderCLIPaths()
        guard let executable = executable ?? paths.executable(named: "codex", preferred: preferredCLIs(in: paths.home))
        else { throw QuotaError.codexNotFound }

        let environment = try paths.childEnvironment(for: executable, named: "codex")
        let input = Pipe()
        let output = Pipe()
        let process: ProviderProcess
        do {
            // This short-lived server only reads account data or submits a confirmed reset.
            // Suppress plugin marketplace sync for this invocation, leaving the user's Codex settings alone.
            process = try ProviderProcess(
                executable: executable,
                arguments: ["app-server", "--listen", "stdio://", "-c", "features.plugins=false"],
                environment: environment,
                directory: FileManager.default.homeDirectoryForCurrentUser,
                input: input, output: output)
        } catch { throw QuotaError.launchFailed }
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        defer {
            try? writer.close()
            process.finish(graceMilliseconds: 250)
            try? reader.close()
        }

        // A stopped or unresponsive server must neither signal the menu app nor block a write.
        let writerFlags = fcntl(writer.fileDescriptor, F_GETFL)
        guard writerFlags != -1,
            fcntl(writer.fileDescriptor, F_SETFL, writerFlags | O_NONBLOCK) != -1,
            fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1
        else {
            throw QuotaError.transportFailed
        }

        var transport = CodexTransport(reader: reader, writer: writer, timeout: timeout)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
        let initialize: [String: Any] = [
            "id": 1, "method": "initialize",
            "params": [
                "clientInfo": ["name": "quotabar", "title": "QuotaBar", "version": version],
                "capabilities": ["explicitGatewayOauth": true],
            ],
        ]
        try transport.send(try JSONSerialization.data(withJSONObject: initialize))
        let _: InitializeResponse = try transport.receive(id: 1)
        try transport.send(#"{"method":"initialized"}"#)
        return try run(&transport)
    }

    static func preferredCLIs(in home: URL) -> [URL] {
        [
            URL(fileURLWithPath: "/opt/homebrew/bin/codex"),
            URL(fileURLWithPath: "/usr/local/bin/codex"),
            URL(
                fileURLWithPath:
                    "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"),
            home.appendingPathComponent(".local/bin/codex"),
            URL(fileURLWithPath: "/Applications/Codex.app/Contents/Resources/codex"),
        ]
    }
}

struct ProviderCLIPaths {
    struct MissingNode: LocalizedError {
        let provider: String

        var errorDescription: String? {
            let cli = provider == "codex" ? "Codex" : "Claude Code"
            return "The selected \(cli) CLI requires Node.js. Install Node.js for this CLI, then click Refresh."
        }
    }

    private static let systemPath = "/usr/bin:/bin:/usr/sbin:/sbin"
    let home: URL
    private let environment: [String: String]
    private let pathDirectories: [URL]
    private let systemNodeDirectories: [URL]

    init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        systemNodeDirectories: [URL] = [
            URL(fileURLWithPath: "/opt/homebrew/bin"), URL(fileURLWithPath: "/usr/local/bin"),
        ]
    ) {
        self.home = home
        self.environment = environment
        self.systemNodeDirectories = systemNodeDirectories
        let entries = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }
        pathDirectories = (entries.isEmpty ? Self.systemPath.split(separator: ":") : entries)
            .map { URL(fileURLWithPath: String($0), isDirectory: true) }
    }

    func executable(named name: String, preferred: [URL], defaults: UserDefaults = .standard) -> URL? {
        if ProviderExecutable.hasSelection(name, defaults: defaults) {
            return ProviderExecutable.selected(name, defaults: defaults)
        }
        return automaticExecutable(named: name, preferred: preferred)
    }

    func automaticExecutable(named name: String, preferred: [URL]) -> URL? {
        func firstVerifiedTarget(in candidates: some Sequence<URL>) -> URL? {
            for alias in candidates {
                let target = alias.resolvingSymlinksInPath()
                if ProviderExecutable.vendorSigned(target, name: name) { return target }
            }
            return nil
        }
        func signed(in directories: [URL]) -> URL? {
            firstVerifiedTarget(in: directories.lazy.map { $0.appendingPathComponent(name, isDirectory: false) })
        }
        return firstVerifiedTarget(in: preferred)
            ?? signed(in: pathDirectories) ?? signed(in: localDirectories) ?? signed(in: nvmDirectories)
    }

    func childEnvironment(for executable: URL, named name: String, defaults: UserDefaults = .standard) throws
        -> [String: String]
    {
        var result = environment
        var directories = pathDirectories.map(\.path)
        if let shebang = Self.shebang(executable) {
            let sibling = executable.deletingLastPathComponent()
            let selectedBin = ProviderExecutable.installationDirectory(for: executable, name: name, defaults: defaults)
            let interpreter = Self.nodeInterpreter(shebang)
            if let interpreter, interpreter.hasPrefix("/"),
                !Self.isExecutable(URL(fileURLWithPath: String(interpreter)))
            {
                throw MissingNode(provider: name)
            }
            if let nodeDirectory = Self.nodeDirectory(in: [selectedBin, sibling].compactMap { $0 }) {
                // npm shims should use the runtime from the selected installation when it has one.
                directories.removeAll { $0 == nodeDirectory }
                directories.insert(nodeDirectory, at: 0)
            } else if Self.nodeDirectory(in: pathDirectories) == nil {
                if let nodeDirectory = Self.nodeDirectory(in: systemNodeDirectories + localDirectories)
                    ?? Self.nodeDirectory(in: nvmDirectories)
                {
                    directories.append(nodeDirectory)
                } else if interpreter == "node" {
                    throw MissingNode(provider: name)
                }
            }
        }
        result["PATH"] = directories.joined(separator: ":")
        return result
    }

    private static func nodeInterpreter(_ shebang: [Substring]) -> Substring? {
        var words = shebang[...]
        if words.first == "/usr/bin/env" {
            words = words.dropFirst()
            if words.first == "-S" { words = words.dropFirst() }
            if words.first == "node" { return words.first }
        }
        guard let path = words.first, path.hasPrefix("/"), path.hasSuffix("/node") else { return nil }
        return path
    }

    private var localDirectories: [URL] {
        [".local/bin", ".npm-global/bin"].map { home.appendingPathComponent($0, isDirectory: true) }
    }

    private var nvmDirectories: [URL] {
        let root: URL
        if let configured = environment["NVM_DIR"], configured.hasPrefix("/") {
            root = URL(fileURLWithPath: configured, isDirectory: true)
        } else {
            root = home.appendingPathComponent(".nvm", isDirectory: true)
        }
        let versions = root.appendingPathComponent("versions/node", isDirectory: true)
        let installed = (try? FileManager.default.contentsOfDirectory(atPath: versions.path)) ?? []
        return installed.filter { version in
            guard version.hasPrefix("v") else { return false }
            let components = version.dropFirst().split(separator: ".", omittingEmptySubsequences: false)
            return components.count == 3 && components.allSatisfy { UInt($0) != nil }
        }.sorted { $0.compare($1, options: .numeric) == .orderedDescending }.map {
            versions.appendingPathComponent($0, isDirectory: true).appendingPathComponent("bin", isDirectory: true)
        }
    }

    private static func nodeDirectory(in directories: [URL]) -> String? {
        // A colon would split a directory into multiple child PATH entries.
        directories.first {
            !$0.path.contains(":") && isExecutable($0.appendingPathComponent("node", isDirectory: false))
        }?.path
    }

    private static func shebang(_ executable: URL) -> [Substring]? {
        // npm places symlinks in bin. Inspect the first line without running the target or reading the whole file.
        var info = stat()
        guard stat(executable.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let descriptor = open(executable.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        guard count >= 2, buffer[0] == 0x23, buffer[1] == 0x21 else { return nil }
        let line = buffer[2..<count].prefix { $0 != 0x0A }
        return String(decoding: line, as: UTF8.self).split(whereSeparator: \.isWhitespace)
    }

    private static func isExecutable(_ file: URL) -> Bool {
        var info = stat()
        return stat(file.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && access(file.path, X_OK) == 0
    }
}

enum QuotaError: LocalizedError, Equatable {
    enum NonSubscriptionAccount: String {
        case apiKey, amazonBedrock, gcp

        var name: String {
            switch self {
            case .apiKey: "an API key"
            case .amazonBedrock: "Amazon Bedrock"
            case .gcp: "Google Cloud"
            }
        }
    }

    case codexNotFound, launchFailed, transportFailed, timedOut, invalidResponse, requestFailed, quotaUnavailable

    case signInRequired
    case subscriptionRequired(NonSubscriptionAccount)

    var errorDescription: String? {
        switch self {
        case .signInRequired:
            "Sign in to Codex with ChatGPT, then click Refresh."
        case .subscriptionRequired(let account):
            "Codex is using \(account.name). Sign in with ChatGPT to see subscription limits."
        case .codexNotFound:
            "Choose your installed Codex CLI, or follow the guide to install it and sign in with ChatGPT."
        case .launchFailed:
            "The Codex app server could not start."
        case .transportFailed:
            "The Codex app server connection closed."
        case .timedOut:
            "The Codex quota request timed out."
        case .invalidResponse:
            "Codex returned an unreadable quota response."
        case .requestFailed:
            "Codex could not retrieve the account quota."
        case .quotaUnavailable:
            "Codex reported no rate-limit windows for this account."
        }
    }
}

/// A failed refresh during which Codex still confirmed who is signed in. A nil value is unknown, not signed out.
struct CodexReadFailure: LocalizedError {
    let error: QuotaError
    let workspace: String?
    let user: String?

    var errorDescription: String? { error.errorDescription }
}

private struct InitializeResponse: Decodable {}

private struct ReplyHeader: Decodable {
    let id: Int
    let method: String?
}

private struct Reply<Result: Decodable>: Decodable {
    let result: Result?
    let error: RPCError?
}

private struct RPCError: Decodable, Error {
    let code: Int
    let message: String?

    /// Codex refused the request because it has no ChatGPT login. Any other failure says nothing about the login.
    var chatGPTLoginMissing: Bool {
        code == -32600
            && ["rate limits", "token usage"].contains {
                message?.hasSuffix("authentication required to read " + $0) == true
            }
    }

    var resetMethodUnavailable: Bool {
        // Older app servers report an unknown request variant as Invalid Request.
        code == -32601
            || (code == -32600
                && message?.hasPrefix("Invalid request: unknown variant `account/rateLimitResetCredit/consume`") == true)
    }
}

private struct ResetClaimRequest: Encodable {
    let id = 4
    let method = "account/rateLimitResetCredit/consume"
    let params: Params

    struct Params: Encodable {
        let idempotencyKey: String
        let creditId: String?
    }
}

private struct ResetClaimResponse: Decodable {
    let outcome: String

    var result: QuotaResetClaimResult {
        switch outcome {
        case "reset", "alreadyRedeemed": .reset
        case "nothingToReset": .nothingToReset
        case "noCredit": .noCredit
        default: .unknown
        }
    }
}

private struct AccountIdentityResponse: Decodable {
    struct Account: Decodable { let type: String }
    let account: Account?
    let requiresOpenaiAuth: Bool?
    let userId: String?
    /// Older versions of Codex leave the user out, and so does Codex with another provider. A user that can't be read
    /// is different, because Codex knew who it was.
    let leavesUserOut: Bool

    private enum CodingKeys: String, CodingKey { case account, requiresOpenaiAuth, userId }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        account = try values.decode(Account?.self, forKey: .account)
        // One unreadable field must not hide what the others confirm.
        requiresOpenaiAuth = try? values.decodeIfPresent(Bool.self, forKey: .requiresOpenaiAuth)
        userId = try? values.decodeIfPresent(String.self, forKey: .userId)
        leavesUserOut = try !values.contains(.userId) || values.decodeNil(forKey: .userId)
    }

    /// Codex reports no account when the user signed out or has to sign in again.
    var missingSubscription: QuotaError? {
        if account == nil, requiresOpenaiAuth == true { return .signInRequired }
        return account.flatMap { QuotaError.NonSubscriptionAccount(rawValue: $0.type) }.map {
            .subscriptionRequired($0)
        }
    }

    private var user: String? {
        guard account?.type == "chatgpt", let userId,
            !userId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return userId
    }

    /// Names the user alone, so a failed quota request that reports no workspace can still show a change.
    var userFingerprint: String? { user.map { fingerprint("QuotaBar usage user v1\u{0}\($0)") } }

    func countOnlyFingerprint(workspace: String) -> String? {
        user.map { fingerprint("QuotaBar count-only reset v1\u{0}\(workspace)\u{0}\($0)") }
    }
}

extension CodexAccount {
    fileprivate init(
        workspace: String? = nil, identity: AccountIdentityResponse?, loginMissing: Bool = false
    ) {
        self.init(workspace: workspace, user: identity?.userFingerprint, ended: identity?.missingSubscription)
        // Bedrock and Google Cloud are model providers. Codex reads limits from a ChatGPT login beside them, so
        // only a request refused for having no login shows that the subscription is gone.
        if !loginMissing, case .subscriptionRequired(let provider)? = ended, provider != .apiKey { ended = nil }
    }
}

private func fingerprint(_ input: String) -> String {
    SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
}

/// Reads the workspace on its own, so limits that can't be read still show which account sent them.
private struct RateLimitsReply: Decodable {
    let workspace: String?
    let limits: RateLimitsResponse?

    init(from decoder: Decoder) {
        workspace = RateLimitsResponse.accountFingerprint(from: decoder)
        limits = try? RateLimitsResponse(from: decoder)
    }
}

struct RateLimitsResponse: Decodable {
    private let windows: [QuotaWindow]
    let ordinaryUsageAllowed: Bool?
    let resetAccountFingerprint: String?
    let quotaResetCredits: QuotaResetCredits?

    private enum CodingKeys: String, CodingKey {
        case rateLimits, rateLimitsByLimitId, rateLimitResetCredits, accountId, ordinaryUsageAllowed
    }

    private struct BucketKey: CodingKey {
        static let codex = Self(stringValue: "codex")
        let stringValue: String
        var intValue: Int? { nil }

        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let buckets = try? values.nestedContainer(keyedBy: BucketKey.self, forKey: .rateLimitsByLimitId)
        let main = try? buckets?.decode(Snapshot.self, forKey: .codex)
        let selected: Snapshot?
        if let main, main.limitId == nil || main.limitId == "codex" {
            selected = main
        } else {
            let legacy = try? values.decode(Snapshot.self, forKey: .rateLimits)
            // A malformed or nonempty map cannot establish that an unidentified legacy bucket belongs to Codex.
            let noBuckets =
                !values.contains(.rateLimitsByLimitId) || (try? values.decodeNil(forKey: .rateLimitsByLimitId)) == true
                || buckets?.allKeys.isEmpty == true
            let compatible = legacy?.limitId == "codex" || (legacy?.limitId == nil && noBuckets)
            selected = compatible ? legacy : nil
        }
        windows = selected?.windows ?? []
        ordinaryUsageAllowed =
            selected?.hasExplicitRestriction == true
            ? false : try values.decodeIfPresent(Bool.self, forKey: .ordinaryUsageAllowed)
        let credits = try? values.decode(ResetCreditsSummary.self, forKey: .rateLimitResetCredits)
        quotaResetCredits = credits?.quotaResetCredits
        resetAccountFingerprint = Self.accountFingerprint(from: decoder)
    }

    fileprivate static func accountFingerprint(from decoder: Decoder) -> String? {
        guard let values = try? decoder.container(keyedBy: CodingKeys.self),
            let accountId = try? values.decode(String.self, forKey: .accountId),
            !accountId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return fingerprint(accountId)
    }

    struct Snapshot: Decodable {
        let limitId: String?
        let hasExplicitRestriction: Bool
        let windows: [QuotaWindow]

        private enum CodingKeys: String, CodingKey {
            case limitId, primary, secondary, spendControlReached, rateLimitReachedType
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            limitId = try values.decodeIfPresent(String.self, forKey: .limitId)
            // A non-null reason signals a restriction even if the server changes its representation.
            let hasReason =
                try values.contains(.rateLimitReachedType) && !values.decodeNil(forKey: .rateLimitReachedType)
            hasExplicitRestriction =
                try hasReason || values.decodeIfPresent(Bool.self, forKey: .spendControlReached) == true
            do {
                let primary = try values.decodeIfPresent(Window.self, forKey: .primary)?.quotaWindow()
                let secondary = try values.decodeIfPresent(Window.self, forKey: .secondary)?.quotaWindow()
                let reported = primary == secondary ? [primary] : [primary, secondary]
                windows = reported.compactMap { $0 }.sorted { ($0.minutes ?? Int.max) < ($1.minutes ?? Int.max) }
            } catch  where hasExplicitRestriction {
                // Unreadable percentages cannot override an explicit restriction on this bucket.
                windows = []
            }
        }
    }

    struct Window: Decodable {
        let usedPercent: Double
        let windowDurationMins: Int?
        let resetsAt: Int64?

        func quotaWindow() throws -> QuotaWindow {
            guard usedPercent.isFinite, usedPercent >= 0, usedPercent <= Double(Int32.max),
                windowDurationMins.map({ $0 > 0 }) ?? true,
                resetsAt.map({ $0 > 0 && Double($0) < Date.distantFuture.timeIntervalSince1970 }) ?? true
            else {
                throw QuotaError.invalidResponse
            }
            let reset = resetsAt.map { Date(timeIntervalSince1970: Double($0)) }
            return QuotaWindow(minutes: windowDurationMins, used: usedPercent, resetsAt: reset)
        }
    }

    private struct ResetCreditsSummary: Decodable {
        let availableCount: Int
        let credits: [Credit]
        let countOnly: Bool

        private enum CodingKeys: String, CodingKey { case availableCount, credits }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            availableCount = try values.decode(Int.self, forKey: .availableCount)
            guard availableCount >= 0 else { throw QuotaError.invalidResponse }
            countOnly = try !values.contains(.credits) || values.decodeNil(forKey: .credits)
            var details: [Credit] = []
            if !countOnly {
                var rows = try values.nestedUnkeyedContainer(forKey: .credits)
                while !rows.isAtEnd {
                    let row = try rows.superDecoder()
                    if let credit = try? Credit(from: row) { details.append(credit) }
                }
            }
            credits = details
        }

        struct Credit: Decodable, Equatable {
            let id: String
            let resetType: String
            let status: String
            let expiresAt: Int64?
        }

        var quotaResetCredits: QuotaResetCredits? {
            var seen: [String: Credit] = [:]
            var availableCredits: [QuotaResetCredits.Credit] = []
            var redeemedIDs: Set<String> = []
            for credit in credits {
                guard !credit.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                if let previous = seen.updateValue(credit, forKey: credit.id) {
                    guard previous == credit else { return nil }
                    continue
                }
                guard credit.resetType == "codexRateLimits" else { continue }
                if credit.status == "redeemed" { redeemedIDs.insert(credit.id) }
                guard credit.status == "available" else { continue }
                let expiration = credit.expiresAt.map { Date(timeIntervalSince1970: Double($0)) }
                guard expiration.map({ $0.timeIntervalSince1970 > 0 && $0 < .distantFuture }) ?? true else {
                    return nil
                }
                availableCredits.append(.init(id: credit.id, expiresAt: expiration))
            }
            guard availableCredits.count <= availableCount else { return nil }
            return QuotaResetCredits(
                availableCount: availableCount, credits: availableCredits, redeemedIDs: redeemedIDs,
                backendSelectsCredit: countOnly)
        }
    }

    var hasReading: Bool { !windows.isEmpty || ordinaryUsageAllowed == false }

    func reading(fetchedAt: Date, resetCountOnlyFingerprint: String? = nil) throws -> QuotaReading {
        guard hasReading else { throw QuotaError.quotaUnavailable }
        let active = windows.filter { $0.resetsAt.map { $0 > fetchedAt } ?? true }
        // An expired sibling must not hide a current limit or a fresh restriction. If every window
        // expired, retain those deadlines so percentages stay stale while the credit balance can still reconcile.
        let reported = active.isEmpty && ordinaryUsageAllowed != false ? windows : active
        return QuotaReading(
            fetchedAt: fetchedAt,
            windows: reported,
            resetCredits: quotaResetCredits,
            resetAccountFingerprint: resetAccountFingerprint,
            resetCountOnlyFingerprint: resetCountOnlyFingerprint,
            ordinaryUsageAllowed: ordinaryUsageAllowed
        )
    }
}

private struct CodexTransport {
    let reader: FileHandle
    let writer: FileHandle
    private let deadline: DispatchTime
    private var buffer = Data()
    private let decoder = JSONDecoder()
    /// The first identity lookup's answer, when it arrived after QuotaBar stopped waiting for it.
    private(set) var lateIdentity: AccountIdentityResponse?

    init(reader: FileHandle, writer: FileHandle, timeout: DispatchTimeInterval) {
        self.reader = reader
        self.writer = writer
        self.deadline = DispatchTime.now() + timeout
    }

    func send(_ request: String) throws {
        try send(Data(request.utf8))
    }

    func send(_ request: Data) throws {
        var line = request
        line.append(0x0A)
        do {
            try writer.write(contentsOf: line)
        } catch {
            throw QuotaError.transportFailed
        }
    }

    /// Limits can fail while the account is still readable. Say who is signed in, so another person's data can go.
    mutating func quotaReadFailure(
        _ error: QuotaError, workspace: String? = nil, loginMissing: Bool = false
    ) -> any Error {
        // A failed identity check cannot establish that the user signed out or changed.
        let account = CodexAccount(
            workspace: workspace, identity: try? readIdentity(), loginMissing: loginMissing)
        if let ended = account.ended { return ended }
        guard workspace != nil || account.user != nil else { return error }
        return CodexReadFailure(error: error, workspace: workspace, user: account.user)
    }

    /// Each lookup on a connection needs its own ID, or a late reply to one could pass for the next.
    mutating func readIdentity(id: Int = 3) throws -> AccountIdentityResponse {
        try send(#"{"id":\#(id),"method":"account/read","params":{}}"#)
        return try receive(id: id, timeout: .seconds(2))
    }

    mutating func receive<Result: Decodable>(id: Int, timeout: DispatchTimeInterval? = nil) throws -> Result {
        let responseDeadline = timeout.map { min(deadline, DispatchTime.now() + $0) } ?? deadline
        while true {
            let line = try readLine(deadline: responseDeadline)
            guard let header = try? decoder.decode(ReplyHeader.self, from: line), header.method == nil else { continue }
            guard header.id == id else {
                if header.id == 3 {
                    lateIdentity = try? result(from: line)
                }
                continue
            }
            return try result(from: line)
        }
    }

    private func result<Result: Decodable>(from line: Data) throws -> Result {
        guard let reply = try? decoder.decode(Reply<Result>.self, from: line) else { throw QuotaError.invalidResponse }
        if let error = reply.error {
            guard reply.result == nil else { throw QuotaError.invalidResponse }
            throw error
        }
        guard let result = reply.result else { throw QuotaError.invalidResponse }
        return result
    }

    private mutating func readLine(deadline: DispatchTime) throws -> Data {
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { throw QuotaError.timedOut }
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                return line
            }
            guard buffer.count < 1_048_576 else { throw QuotaError.invalidResponse }
            let timeout = (deadline.uptimeNanoseconds - now.uptimeNanoseconds + 999_999) / 1_000_000
            let fd = reader.fileDescriptor
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(timeout))
            if ready == 0 { throw QuotaError.timedOut }
            if ready < 0 {
                if errno == EINTR { continue }
                throw QuotaError.transportFailed
            }
            // Use read(2) so one available chunk returns without waiting to fill a FileHandle buffer.
            var bytes = [UInt8](repeating: 0, count: 8192)
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count < 0, errno == EINTR { continue }
            if count == 0, !buffer.isEmpty {
                // EOF terminates the last record when a CLI exits without a trailing newline.
                let line = buffer
                buffer = Data()
                return line
            }
            guard count > 0 else { throw QuotaError.transportFailed }
            buffer.append(contentsOf: bytes.prefix(count))
        }
    }
}
