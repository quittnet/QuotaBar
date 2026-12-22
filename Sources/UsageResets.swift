import Darwin
import Foundation

struct ResetAttempt: Codable, Equatable, Sendable {
    let key: UUID
    let creditID: String?
    let accountFingerprint: String?
    let startingCount: Int?
    /// Who asked for the reset. Two people can share the workspace that a named credit belongs to.
    /// Nil when Codex couldn't name the user, and for requests saved by QuotaBar 1.9.9 and earlier.
    var userFingerprint: String?

    /// A count-only reset is bound to its user through the account fingerprint.
    fileprivate var saysWhoAsked: Bool { creditID == nil || userFingerprint != nil }

    fileprivate var hasBoundOwner: Bool {
        accountFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    fileprivate func matchesOwner(in reading: QuotaReading) -> Bool {
        guard let currentOwner = reading.resetOwner(for: creditID) else { return false }
        return currentOwner == accountFingerprint
            && (userFingerprint == nil || userFingerprint == reading.usageUserFingerprint)
    }
}

extension ResetAttempt {
    private enum CodingKeys: String, CodingKey {
        case key, creditID, accountFingerprint, startingCount, userFingerprint, workspaceFingerprint
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        key = try values.decode(UUID.self, forKey: .key)
        creditID = try values.decodeIfPresent(String.self, forKey: .creditID)
        accountFingerprint =
            try values.decodeIfPresent(String.self, forKey: .workspaceFingerprint)
            ?? values.decodeIfPresent(String.self, forKey: .accountFingerprint)
        startingCount = try values.decodeIfPresent(Int.self, forKey: .startingCount)
        userFingerprint = try values.decodeIfPresent(String.self, forKey: .userFingerprint)
    }

    /// QuotaBar 1.9.9 and earlier compare only the account. When a named credit's request says who asked, they must
    /// see an account that never matches, or an older copy would let anyone in the workspace retry it.
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(key, forKey: .key)
        try values.encodeIfPresent(creditID, forKey: .creditID)
        try values.encodeIfPresent(startingCount, forKey: .startingCount)
        try values.encodeIfPresent(userFingerprint, forKey: .userFingerprint)
        if creditID != nil, let accountFingerprint, let userFingerprint {
            try values.encode(accountFingerprint, forKey: .workspaceFingerprint)
            try values.encode("user:" + userFingerprint, forKey: .accountFingerprint)
        } else {
            try values.encodeIfPresent(accountFingerprint, forKey: .accountFingerprint)
        }
    }
}

/// A confirmed reset on its way to Codex.
struct ResetSubmission: Sendable {
    let attempt: ResetAttempt
    let isRetry: Bool
    /// Call once the account check allows the request, right before sending it.
    let save: @Sendable () throws -> Void
}

extension QuotaReading {
    func resetOwner(for creditID: String?) -> String? {
        let owner = creditID == nil ? resetCountOnlyFingerprint : resetAccountFingerprint
        guard let owner, !owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return owner
    }
}

private struct CompletedReset: Codable, Equatable {
    let account: String?
    let count: Int
    let credit: String?
    let time: Date

    // Legacy receipts have neither UUID. Keep one reconciled generation per owner so other
    // instances can distinguish a subsequent grant from a balance displayed before the spend.
    let requestKey: UUID?
    var reconciledGeneration: UUID?

    func confirms(_ attempt: ResetAttempt) -> Bool {
        requestKey == attempt.key && account == attempt.accountFingerprint && credit == attempt.creditID
            && (attempt.startingCount == nil || count == attempt.startingCount)
    }

    func isOtherAccount(_ reading: QuotaReading) -> Bool {
        guard let account, let owner = reading.resetOwner(for: credit) else { return false }
        return owner != account
    }

    func awaitsBalance(from reading: QuotaReading) -> Bool {
        if reconciledGeneration != nil || isOtherAccount(reading) { return false }
        guard reading.fetchedAt >= time else { return true }
        if account != nil && reading.resetOwner(for: credit) == nil { return true }
        guard let credits = reading.resetCredits else { return true }
        if let credit, let available = credits.reportedAvailability(of: credit) { return available }
        return credits.availableCount == count
    }
}

@MainActor
final class UsageResets {
    enum Phase { case ready, confirming, submitting, uncertain, busy, storageUnavailable }

    fileprivate struct Fence: Codable, Equatable {
        let generation: UUID
        let time: Date
    }

    fileprivate struct FileStamp: Equatable {
        let inode: ino_t
        let device: dev_t
        let size: off_t
        let seconds: Int
        let nanos: Int

        init?(_ url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw CocoaError(.fileReadNoPermission)
            }
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
                throw RecoveryFailure("The reset record must be an owned, regular file with one link.")
            }
            inode = info.st_ino
            device = info.st_dev
            size = info.st_size
            seconds = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }
    }

    fileprivate enum RecoveryTarget: Equatable {
        case pending, invalidPending
        case receipt(CompletedReset)
        case invalidReceipts, invalidFence
    }

    struct Recovery {
        fileprivate let target: RecoveryTarget
        fileprivate let pending: FileStamp?
        fileprivate let completed: FileStamp?
        fileprivate let fence: FileStamp?

        var message: String {
            let detail: String
            switch target {
            case .invalidFence:
                detail =
                    "QuotaBar will archive and replace the damaged or future-dated recovery record. Your pending requests and receipts are preserved."
            case .pending: detail = "QuotaBar will archive the pending request and stop retrying it."
            case .invalidPending:
                detail = "QuotaBar cannot identify the damaged pending request. It will archive the original file."
            case .receipt(let receipt):
                detail =
                    receipt.account == nil
                    ? "QuotaBar will archive the selected legacy receipt, which has no saved account identity."
                    : "QuotaBar will archive this account’s saved reset receipt."
            case .invalidReceipts:
                detail = "QuotaBar will archive the damaged balance record and retain every readable receipt."
            }
            return
                "Continue only after you have verified the earlier request’s final outcome and remaining balance in Codex for every account that may be affected. If the outcome is still unknown, keep the record. "
                + detail
                + " Recovery changes local records only. Another reset requires a fresh account and balance check."
        }
    }

    private struct RecoveryFailure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private enum RecordFailure: LocalizedError, Equatable {
        case busy, storage, lock, directory
        case damaged(String)

        init(_ error: Error) {
            if let failure = error as? Self {
                self = failure
            } else if error is DecodingError {
                self = .unreadableRecord
            } else {
                self = .storage
            }
        }

        static let unreadableRecord = Self.damaged(
            "QuotaBar couldn’t read the saved reset records. Review the saved reset before continuing.")

        var errorDescription: String? {
            switch self {
            case .busy: return "Another QuotaBar window is using a reset. Refresh limits when it finishes."
            case .storage:
                return
                    "QuotaBar can’t access its local reset records. Check free space and read/write access in ~/Library/Application Support/app.quotabar.QuotaBar, then refresh limits."
            case .lock:
                return
                    "QuotaBar can’t open its reset lock. Check that pending-reset.json.lock in ~/Library/Application Support/app.quotabar.QuotaBar is a regular file owned and writable by you, then refresh limits."
            case .directory:
                return
                    "Check that ~/Library/Application Support/app.quotabar.QuotaBar is a folder owned by you with write access restricted to your user, then refresh limits."
            case .damaged(let message): return message
            }
        }
    }

    private var canReviewDamagedRecord = false
    private var needsWriteCheck = false
    private var accessGeneration: UInt64 = 0

    private func blockResets(_ failure: RecordFailure) {
        verifiedBalance = nil
        selection = nil
        if failure != .busy { accessGeneration &+= 1 }
        phase = failure == .busy ? .busy : .storageUnavailable
        if case .damaged = failure { canReviewDamagedRecord = true } else { canReviewDamagedRecord = false }
        notice = failure.errorDescription
    }

    private var fenceFile: URL { file.appendingPathExtension("recovery") }
    private var recoveryFence: Fence?
    private var confirmationFence: Fence?

    struct ReadGeneration: Equatable {
        fileprivate let id: UUID?
        fileprivate let historyID: UUID?
        fileprivate var valid: Bool { historyID != nil }
        fileprivate let access: UInt64
        fileprivate let busy: Bool
        fileprivate let receipts: [CompletedReset]
    }

    // Capture generations before the provider read. Its response can arrive after a spend,
    // reconciliation, or manual recovery in another instance, even across clock adjustments.
    func readGeneration() -> ReadGeneration {
        do {
            let directory = file.deletingLastPathComponent()
            let fd = try openLock(createDirectoryIfMissing: true)
            defer { close(fd) }
            try Self.lockExclusively(fd)
            let fence = try Self.read(Fence.self, at: fenceFile)
            if let fence, fence.time > Date() { throw Self.futureFence }
            let history = try Self.read(ReceiptHistory.self, at: completedFile)
            let historyID = history?.id ?? UUID()
            let receipts = history?.receipts ?? []
            if history?.id == nil || needsWriteCheck {
                // Publish participation before starting the provider read. A legacy writer
                // uses this same lock and cannot mistake the upgraded envelope for no receipt.
                try Self.syncDirectory(directory.deletingLastPathComponent())
                // A failed write must also succeed locally before this refresh can verify a balance.
                try writeCompletions(receipts, historyID: historyID)
                needsWriteCheck = false
            }
            return ReadGeneration(
                id: fence?.generation, historyID: historyID, access: accessGeneration, busy: false, receipts: receipts)
        } catch {
            let failure = RecordFailure(error)
            if phase != .submitting, failure != .busy { blockResets(failure) }
            return ReadGeneration(
                id: nil, historyID: nil, access: accessGeneration, busy: failure == .busy, receipts: [])
        }
    }

    private struct VerifiedBalance: Equatable {
        let date: Date
        let account: String?
        let individual: String?
        let count: Int?
        let receipts: [CompletedReset]

        init(_ reading: QuotaReading, receipts: [CompletedReset]) {
            self.receipts = receipts.filter { !$0.isOtherAccount(reading) }
            date = reading.fetchedAt
            account = reading.resetAccountFingerprint
            individual = reading.resetCountOnlyFingerprint
            count = reading.resetCredits?.availableCount
        }
    }

    private var verifiedBalance: VerifiedBalance?
    private var verifiedHistoryID: UUID?
    private var confirmationHistoryID: UUID?
    private var knownReceipts: [CompletedReset] = []
    private var confirmationReceipts: [CompletedReset] = []

    private func currentBalance(_ reading: QuotaReading, receipts: [CompletedReset]) -> Bool {
        let balance = VerifiedBalance(reading, receipts: receipts)
        return balance == verifiedBalance
    }

    private func afterRecovery(_ reading: QuotaReading) -> Bool {
        guard let recoveryFence else { return true }
        return recoveryFence.time <= Date() && reading.fetchedAt > recoveryFence.time
            && verifiedBalance == VerifiedBalance(reading, receipts: knownReceipts)
    }

    struct BalancePoll {
        private let window: Range<Date>
        private let scheduled: Date

        fileprivate init?(receiptTime: Date, now: Date) {
            let window = receiptTime..<receiptTime.addingTimeInterval(60)
            let scheduled = now.addingTimeInterval(15)
            guard window.contains(now), window.contains(scheduled) else { return nil }
            self.window = window
            self.scheduled = scheduled
        }

        func fireDate(at now: Date) -> Date? {
            window.contains(now) ? scheduled : nil
        }
    }

    private(set) var phase: Phase = .ready
    // Each confirmation is distinct, including a second review of the same pending request.
    private(set) var confirmationGeneration: UInt64 = 0
    private static let futureFence = RecordFailure.damaged(
        "The recovery record is dated in the future. Check the system clock and review the record.")
    private static let retryNotice = "The last reset is unconfirmed. Retry the same request to check it."
    private static let differentAccountNotice = "Return to the original Codex account to check the pending reset."
    private var actionNotice: String?
    private var balanceNoticeOwner: (attempt: ResetAttempt, verifyOnNextRead: Bool)?
    private var pendingAccountNotice: String?
    private(set) var notice: String? {
        get { phase == .uncertain ? pendingAccountNotice ?? actionNotice : actionNotice }
        set {
            actionNotice = newValue
            balanceNoticeOwner = nil
            pendingAccountNotice = nil
        }
    }
    private func setBalanceNotice(_ message: String, for attempt: ResetAttempt) {
        notice = message
        balanceNoticeOwner = (attempt, true)
    }

    func clearUnverifiedBalanceNotice(for reading: QuotaReading?) {
        guard let balanceNoticeOwner, reading.map(balanceNoticeOwner.attempt.matchesOwner(in:)) != true else { return }
        notice = nil
    }

    private let file: URL
    private var lockFD: Int32 = -1
    private var pending: ResetAttempt?
    private var selection: ResetAttempt?
    private(set) var retryingSubmission = false
    /// A request that doesn't say who asked is saved only when the account check allows it. If QuotaBar quits before
    /// then, nothing was sent, and nothing is left for someone else in the workspace to retry.
    private var savesBeforeSending = false

    var submission: ResetSubmission? {
        guard phase == .submitting, let pending else { return nil }
        let unsaved = savesBeforeSending ? file : nil
        return ResetSubmission(attempt: pending, isRetry: retryingSubmission) {
            if let unsaved { try Self.writePrivate(try JSONEncoder().encode(pending), to: unsaved) }
        }
    }
    private var completedFile: URL { file.appendingPathExtension("completed") }
    private var completedBalance: CompletedReset?
    private var hasCountOnlyReceipt: Bool {
        knownReceipts.contains { $0.credit == nil && $0.reconciledGeneration == nil }
    }
    var awaitingUpdatedBalance: Bool { completedBalance != nil }
    var needsCountOnlyIdentityRefresh: Bool {
        (pending.map { $0.creditID == nil } ?? false) || hasCountOnlyReceipt
            || (balanceNoticeOwner.map { $0.verifyOnNextRead && $0.attempt.creditID == nil } ?? false)
    }

    func nextBalancePoll(for reading: QuotaReading, at now: Date) -> BalancePoll? {
        guard phase == .ready, let completedBalance, let account = completedBalance.account,
            reading.resetOwner(for: completedBalance.credit) == account,
            completedBalance.awaitsBalance(from: reading)
        else { return nil }
        return BalancePoll(receiptTime: completedBalance.time, now: now)
    }

    init(file: URL) {
        self.file = file
        restore()
    }

    private func restore(holdingLock: Bool = false) {
        do {
            let latest = try Self.read(Fence.self, at: fenceFile)
            if latest != recoveryFence { verifiedBalance = nil }
            recoveryFence = latest
            if let latest, latest.time > Date() {
                throw Self.futureFence
            }
            let receipts = try readCompletions()
            knownReceipts = receipts
            if let saved = try Self.read(ResetAttempt.self, at: file) {
                if let confirmed = receipts.first(where: { $0.confirms(saved) }) {
                    completedBalance = confirmed.reconciledGeneration == nil ? confirmed : nil
                    pending = nil
                    verifiedBalance = nil
                    // Finish an interrupted unlink without sending the confirmed request a second time.
                    // Recheck both files under the same lock used to publish the receipt.
                    if !holdingLock {
                        try withRecoveryLock { restore(holdingLock: true) }
                        return
                    }
                    let directory = file.deletingLastPathComponent()
                    do {
                        try Self.syncDirectory(directory)
                        try FileManager.default.removeItem(at: file)
                        try Self.syncDirectory(directory)
                    } catch {
                        needsWriteCheck = true
                        throw RecordFailure.storage
                    }
                } else {
                    if pending != saved || phase != .uncertain {
                        notice =
                            saved.hasBoundOwner
                            ? Self.retryNotice
                            : "The pending reset has no saved account identity. QuotaBar can’t safely retry it."
                    }
                    pending = saved
                    completedBalance = nil
                    phase = .uncertain
                    return
                }
            }
            completedBalance = receipts.first { $0.reconciledGeneration == nil }
            pending = nil
            phase = .ready
            notice = nil
        } catch {
            blockResets(RecordFailure(error))
        }
    }

    convenience init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.init(file: base.appendingPathComponent("app.quotabar.QuotaBar/pending-reset.json"))
    }

    private static let maximumRecordBytes = 1024 * 1024

    private static func recordDirectoryExists(_ directory: URL) throws -> Bool {
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw RecordFailure.directory
        }
        return true
    }

    private static func read<Value: Decodable>(_ type: Value.Type, at file: URL) throws -> Value? {
        guard try recordDirectoryExists(file.deletingLastPathComponent()) else { return nil }
        do {
            guard let data = try PrivateFile.read(file, maximumBytes: maximumRecordBytes) else { return nil }
            return try JSONDecoder().decode(type, from: data)
        } catch let error as CocoaError where error.code == .fileReadUnknown {
            if let stamp = try FileStamp(file), stamp.size > maximumRecordBytes { throw RecordFailure.unreadableRecord }
            throw RecordFailure.storage
        }
    }

    private func openLock(createDirectoryIfMissing: Bool = false) throws -> Int32 {
        let directory = file.deletingLastPathComponent()
        if try !Self.recordDirectoryExists(directory) {
            guard createDirectoryIfMissing else { throw CocoaError(.fileNoSuchFile) }
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard try Self.recordDirectoryExists(directory) else { throw CocoaError(.fileNoSuchFile) }
        }
        let lockPath = file.appendingPathExtension("lock").path
        let descriptor = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw RecordFailure.lock }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(),
            info.st_nlink == 1
        else {
            close(descriptor)
            throw RecordFailure.lock
        }
        return descriptor
    }

    private static func lockExclusively(_ fd: Int32) throws {
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            if code == EWOULDBLOCK { throw RecordFailure.busy }
            throw RecordFailure.lock
        }
    }

    // Older app versions delete a verified receipt. Use a distinct root object so they
    // cannot silently erase an upgraded store's generation or dispatch against it.
    private struct ReceiptHistory: Codable {
        let receipts: [CompletedReset]
        let id: UUID?
        private enum CodingKeys: String, CodingKey { case receipts, id }

        init(_ receipts: [CompletedReset], id: UUID = UUID()) {
            self.id = id
            self.receipts = receipts
        }

        init(from decoder: Decoder) throws {
            if let object = try? decoder.container(keyedBy: CodingKeys.self) {
                if object.contains(.receipts) {
                    id = try object.decodeIfPresent(UUID.self, forKey: .id)
                    receipts = try object.decode([CompletedReset].self, forKey: .receipts)
                } else {
                    id = nil
                    receipts = [try CompletedReset(from: decoder)]
                }
            } else {
                id = nil
                receipts = try [CompletedReset](from: decoder)
            }
        }
    }

    private func readCompletions() throws -> [CompletedReset] {
        try Self.read(ReceiptHistory.self, at: completedFile)?.receipts ?? []
    }

    private func writeCompletions(_ receipts: [CompletedReset], historyID: UUID) throws {
        try Self.writePrivate(try JSONEncoder().encode(ReceiptHistory(receipts, id: historyID)), to: completedFile)
    }

    private func releaseLock() {
        if lockFD >= 0 {
            close(lockFD)
            lockFD = -1
        }
    }

    var isRetry: Bool { pending != nil }

    func canPrepare(_ display: QuotaDisplay) -> Bool {
        guard phase == .ready || phase == .uncertain, let reading = display.reading,
            !display.stale, !display.refreshing, afterRecovery(reading),
            (try? Self.recordDirectoryExists(file.deletingLastPathComponent())) == true
        else { return false }
        if let pending {
            return pending.matchesOwner(in: reading)
        }
        guard completedBalance == nil, currentBalance(reading, receipts: knownReceipts),
            let credits = reading.resetCredits,
            credits.canClaim(at: display.now)
        else { return false }
        return reading.resetOwner(for: credits.preferredCreditID(at: display.now)) != nil
    }

    func prepare(_ display: QuotaDisplay) {
        guard canPrepare(display), let reading = display.reading else { return }
        let target = reading.resetCredits?.preferredCreditID(at: display.now)
        selection =
            pending
            ?? ResetAttempt(
                key: UUID(), creditID: target, accountFingerprint: reading.resetOwner(for: target),
                startingCount: reading.resetCredits?.availableCount, userFingerprint: reading.usageUserFingerprint)
        confirmationFence = recoveryFence
        confirmationHistoryID = verifiedHistoryID
        confirmationReceipts = knownReceipts.filter { !$0.isOtherAccount(reading) }
        confirmationGeneration &+= 1
        phase = .confirming
        notice = nil
    }

    func cancel() {
        guard phase == .confirming else { return }
        selection = nil
        phase = pending == nil ? .ready : .uncertain
        if pending != nil { notice = "The last reset is still unconfirmed." }
    }

    func cancelInvalidConfirmation(_ display: QuotaDisplay) {
        guard phase == .confirming, let attempt = selection else { return }
        guard let reading = display.reading, !display.stale, !display.refreshing,
            attempt.matchesOwner(in: reading)
        else {
            cancel()
            notice = "Refresh the account limits, then check the reset again."
            return
        }
        if pending == nil {
            guard let credits = reading.resetCredits, credits.availableCount == attempt.startingCount,
                credits.canClaim(at: display.now),
                credits.preferredCreditID(at: display.now) == attempt.creditID
            else {
                cancel()
                notice = "Your available resets changed. Review the updated balance."
                return
            }
        }
    }

    // Persist the operation ID before dispatch so a relaunch cannot turn a retry into a new spend.
    func begin(_ display: QuotaDisplay) -> ResetAttempt? {
        cancelInvalidConfirmation(display)
        guard phase == .confirming, let attempt = selection, let reading = display.reading else { return nil }
        do {
            let fd = try openLock(createDirectoryIfMissing: true)
            lockFD = fd
            try Self.lockExclusively(fd)
            // A newly created application-support folder also needs its name published.
            try Self.syncDirectory(file.deletingLastPathComponent().deletingLastPathComponent())
            let currentFence = try Self.read(Fence.self, at: fenceFile)
            guard currentFence == confirmationFence, afterRecovery(reading) else {
                releaseLock()
                cancel()
                restore()
                if phase != .storageUnavailable && phase != .busy {
                    notice =
                        "A reset record was recovered. Refresh the account and balance, then review a new confirmation."
                }
                return nil
            }
            let saved = try Self.read(ResetAttempt.self, at: file)
            let history = try Self.read(ReceiptHistory.self, at: completedFile)
            if let previous = saved ?? pending, history?.receipts.contains(where: { $0.confirms(previous) }) == true {
                verifiedBalance = nil
                cancel()
                restore(holdingLock: true)
                releaseLock()
                return nil
            }
            guard saved == pending else {
                pending = saved
                cancel()
                notice =
                    saved == nil
                    ? "The last request finished. Review the current balance."
                    : "A pending request was found. Retry that reset to check it."
                releaseLock()
                return nil
            }
            if saved == nil {
                // Another instance may have completed its reset after our confirmation opened.
                knownReceipts = history?.receipts ?? []
                let relevant = knownReceipts.filter { !$0.isOtherAccount(reading) }
                completedBalance = relevant.first { $0.reconciledGeneration == nil }
                guard let historyID = history?.id, historyID == confirmationHistoryID, historyID == verifiedHistoryID,
                    completedBalance == nil, relevant == confirmationReceipts,
                    currentBalance(reading, receipts: knownReceipts)
                else {
                    verifiedBalance = nil
                    cancel()
                    notice = "A reset was applied. Refresh the balance before using another."
                    releaseLock()
                    return nil
                }
                savesBeforeSending = !attempt.saysWhoAsked
                if !savesBeforeSending { try Self.writePrivate(try JSONEncoder().encode(attempt), to: file) }
            } else {
                savesBeforeSending = false
                // A prior attempt may have published its name but failed to sync the directory.
                try Self.syncDirectory(file.deletingLastPathComponent())
            }
        } catch {
            releaseLock()
            cancel()
            let failure = RecordFailure(error)
            if failure == .storage { needsWriteCheck = true }
            if failure == .busy, phase == .uncertain {
                notice = failure.errorDescription
            } else {
                blockResets(failure)
            }
            return nil
        }
        retryingSubmission = pending != nil
        pending = attempt
        phase = .submitting
        notice = nil
        return attempt
    }

    func finish(_ outcome: QuotaResetClaimResult, reading: QuotaReading?) {
        guard phase == .submitting, let attempt = pending else { return }
        defer { releaseLock() }
        selection = nil
        switch outcome {
        case .unknown:
            phase = .uncertain
            notice = "Codex hasn’t confirmed the reset. Retry the same request to check it."
            return
        case .failedBeforeSending, .notSaved, .accountChanged, .accountUnconfirmed, .unavailable:
            // An earlier attempt with this same key may still need reconciliation.
            switch outcome {
            case .accountChanged:
                notice =
                    retryingSubmission
                    ? Self.retryNotice
                    : "The signed-in account changed. Check the current balance before using a reset."
                if retryingSubmission { pendingAccountNotice = Self.differentAccountNotice }
            case .accountUnconfirmed:
                notice =
                    retryingSubmission
                    ? Self.retryNotice
                    : "Codex didn’t confirm your account, so no reset was sent. Refresh, then try again."
            case .unavailable: notice = "This Codex client does not support resets. Update Codex to retry."
            default: notice = "Couldn’t reach Codex. Try again."
            }
            if retryingSubmission {
                phase = .uncertain
                return
            }
        case .reset:
            completedBalance = CompletedReset(
                account: attempt.accountFingerprint,
                count: attempt.startingCount ?? reading?.resetCredits?.availableCount ?? 0,
                credit: attempt.creditID, time: Date(), requestKey: attempt.key)
            setBalanceNotice("Reset applied.", for: attempt)
        case .nothingToReset:
            setBalanceNotice("No current limit is eligible. This request spent no reset.", for: attempt)
        case .noCredit:
            setBalanceNotice(
                attempt.creditID == nil ? "Codex reported no available resets." : "That reset is no longer available.",
                for: attempt)
        }
        clearUnverifiedBalanceNotice(for: reading)
        do {
            guard try Self.recordDirectoryExists(file.deletingLastPathComponent()) else {
                throw CocoaError(.fileNoSuchFile)
            }
            if outcome == .reset, let completedBalance {
                let history = try Self.read(ReceiptHistory.self, at: completedFile)
                var receipts = (history?.receipts ?? []).filter { $0.account != completedBalance.account }
                receipts.append(completedBalance)
                try writeCompletions(receipts, historyID: history?.id ?? UUID())
                knownReceipts = receipts
            }
            do {
                try FileManager.default.removeItem(at: file)
            } catch CocoaError.fileNoSuchFile where savesBeforeSending {
                // The request was refused before it was saved.
            }
            try Self.syncDirectory(file.deletingLastPathComponent())
            pending = nil
            phase = .ready
            if outcome == .notSaved { throw RecordFailure.storage }
        } catch {
            let failure = RecordFailure(error)
            if failure == .storage { needsWriteCheck = true }
            blockResets(failure)
        }
    }

    func canReviewRecovery(_ display: QuotaDisplay) -> Bool {
        if phase == .ready || phase == .uncertain, let recoveryFence, recoveryFence.time > Date() { return true }
        switch phase {
        case .storageUnavailable: return canReviewDamagedRecord
        case .uncertain:
            guard let pending, pending.hasBoundOwner else { return true }
            return !display.stale && !display.refreshing && (display.reading.map(pending.matchesOwner) ?? false)
        case .ready:
            guard !display.stale, !display.refreshing, let receipt = completedBalance, let reading = display.reading
            else { return false }
            return receipt.account == nil || receipt.account == reading.resetOwner(for: receipt.credit)
        case .submitting, .confirming, .busy: return false
        }
    }

    func reviewRecovery(_ display: QuotaDisplay) throws -> Recovery {
        try withRecoveryLock { try inspectRecovery(display) }
    }

    private func inspectRecovery(_ display: QuotaDisplay) throws -> Recovery {
        let pendingStamp = try FileStamp(file)
        let completedStamp = try FileStamp(completedFile)
        let fenceStamp = try FileStamp(fenceFile)
        let target: RecoveryTarget
        if fenceStamp != nil, (try? Self.read(Fence.self, at: fenceFile)).map({ $0.time <= Date() }) != true {
            target = .invalidFence
        } else if pendingStamp != nil {
            if let attempt = try? Self.read(ResetAttempt.self, at: file) {
                if attempt.hasBoundOwner,
                    display.reading.map(attempt.matchesOwner) != true || display.stale || display.refreshing
                {
                    throw RecoveryFailure("Refresh the original Codex account before reviewing this pending request.")
                }
                target = .pending
            } else {
                target = .invalidPending
            }
        } else if let completedStamp {
            if let receipts = try? readCompletions() {
                guard let reading = display.reading, !display.stale, !display.refreshing,
                    let receipt = receipts.first(where: {
                        ($0.account == nil || $0.account == reading.resetOwner(for: $0.credit))
                            && $0.awaitsBalance(from: reading)
                    })
                else { throw RecoveryFailure("Refresh the original Codex account to review its saved receipt.") }
                target = .receipt(receipt)
            } else {
                // A large opaque receipt collection could contain many unrelated accounts.
                // Never discard them merely because normal decoding reached its size bound.
                guard completedStamp.size <= Self.maximumRecoveryBytes else {
                    throw RecoveryFailure("The reset receipt file is too large to safely separate account records.")
                }
                target = .invalidReceipts
            }
        } else {
            throw RecoveryFailure("The reset records have already changed. Refresh the balance.")
        }
        return Recovery(target: target, pending: pendingStamp, completed: completedStamp, fence: fenceStamp)
    }

    private static let maximumRecoveryBytes = 8 * 1024 * 1024

    private func withRecoveryLock<T>(_ body: () throws -> T) throws -> T {
        guard phase != .submitting, lockFD < 0 else { throw RecoveryFailure("A reset is still in progress.") }
        let fd = try openLock()
        defer { close(fd) }
        try Self.lockExclusively(fd)
        return try body()
    }

    // Never dispatch or replay a provider request here. Persist the fence BEFORE clearing any record:
    // a crash at any later point still rejects prior balances and confirmations in every instance.
    @discardableResult
    func recover(_ review: Recovery, display: QuotaDisplay) throws -> URL {
        try withRecoveryLock {
            let latest = try inspectRecovery(display)
            guard latest.target == review.target, latest.pending == review.pending,
                latest.completed == review.completed,
                latest.fence == review.fence
            else {
                throw RecoveryFailure("The reset record changed. Review it again before recovering.")
            }
            let archive = file.deletingLastPathComponent().appendingPathComponent("reset-recovery-" + UUID().uuidString)
            let source: URL
            let retained: Data?
            switch review.target {
            case .invalidFence:
                source = fenceFile
                retained = nil
            case .pending, .invalidPending:
                source = file
                retained = nil
            case .receipt(let selected):
                source = completedFile
                var receipts = try readCompletions()
                guard let index = receipts.firstIndex(of: selected) else {
                    throw RecoveryFailure("The saved receipt changed.")
                }
                receipts.remove(at: index)
                retained = receipts.isEmpty ? nil : try JSONEncoder().encode(ReceiptHistory(receipts))
            case .invalidReceipts:
                source = completedFile
                retained = try retainedReadableReceipts()
            }
            guard mkdir(archive.path, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            let saved = archive.appendingPathComponent(source.lastPathComponent)
            let fence = Fence(generation: UUID(), time: Date())
            do {
                let encoded = try JSONEncoder().encode(fence)
                try Self.syncDirectory(archive.deletingLastPathComponent())
                if review.target == .invalidFence {
                    // Stage the new fence in the private archive. One swap publishes it and
                    // archives the exact previous inode, including oversized or unreadable bytes.
                    try Self.writePrivate(encoded, to: saved)
                    var exchanged = false
                    defer { if !exchanged { _ = unlink(saved.path) } }
                    guard try FileStamp(source) == review.fence,
                        fchmodat(AT_FDCWD, source.path, 0o600, AT_SYMLINK_NOFOLLOW) == 0,
                        renamex_np(source.path, saved.path, UInt32(RENAME_SWAP)) == 0
                    else { throw CocoaError(.fileWriteUnknown) }
                    exchanged = true
                    try Self.syncDirectory(archive)
                    try Self.syncDirectory(source.deletingLastPathComponent())
                } else {
                    if retained != nil {
                        guard let original = try Self.recoveryBytes(at: source) else {
                            throw CocoaError(.fileReadUnknown)
                        }
                        try Self.writePrivate(original, to: saved)
                    }
                    try Self.writePrivate(encoded, to: fenceFile)
                    if let retained {
                        try Self.writePrivate(retained, to: source)
                    } else {
                        guard fchmodat(AT_FDCWD, source.path, 0o600, AT_SYMLINK_NOFOLLOW) == 0,
                            renamex_np(source.path, saved.path, UInt32(RENAME_EXCL)) == 0
                        else { throw CocoaError(.fileWriteUnknown) }
                        try Self.syncDirectory(archive)
                        try Self.syncDirectory(source.deletingLastPathComponent())
                    }
                }
                recoveryFence = fence
                verifiedBalance = nil
            } catch {
                _ = rmdir(archive.path)
                throw error
            }
            selection = nil
            confirmationFence = nil
            retryingSubmission = false
            restore(holdingLock: true)
            notice = "Reset record archived. Refresh the account and balance before using a reset."
            return archive
        }
    }

    private func retainedReadableReceipts() throws -> Data? {
        // Decode rows independently so one legacy or damaged entry cannot discard a different account's receipt.
        guard let data = try Self.recoveryBytes(at: completedFile) else { throw CocoaError(.fileReadUnknown) }
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let historyRows = (object as? [String: Any])?["receipts"] as? [Any]
        let rows = historyRows ?? (object as? [Any]) ?? [object]
        var retained: [Any] = []
        for row in rows where JSONSerialization.isValidJSONObject(row) {
            let bytes = try JSONSerialization.data(withJSONObject: row)
            if (try? JSONDecoder().decode(CompletedReset.self, from: bytes)) != nil { retained.append(row) }
        }
        // A damaged envelope UUID can be the only bad field. Replacing it during
        // explicit recovery preserves all receipts and invalidates prior reads.
        let header = object as? [String: Any]
        let damagedID =
            historyRows != nil && header?["id"] != nil
            && (header?["id"] as? String).flatMap(UUID.init(uuidString:)) == nil
        guard retained.count != rows.count || rows.isEmpty || (damagedID && data.count <= Self.maximumRecordBytes)
        else {
            throw RecoveryFailure(
                "The saved receipt collection could not be safely reduced. Check its size and format.")
        }
        guard !retained.isEmpty else { return nil }
        return try JSONSerialization.data(withJSONObject: ["id": UUID().uuidString, "receipts": retained])
    }

    private static func recoveryBytes(at url: URL) throws -> Data? {
        guard let stamp = try FileStamp(url) else { return nil }
        if stamp.size == 0 { return Data() }
        return try PrivateFile.read(url, maximumBytes: maximumRecoveryBytes)
    }

    private nonisolated static func syncDirectory(_ directory: URL) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    private nonisolated static func writePrivate(_ bytes: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".reset-write-" + UUID().uuidString)
        let fd = open(temporary.path, O_WRONLY | O_EXCL | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { _ = unlink(temporary.path) }
        try handle.write(contentsOf: bytes)
        guard fsync(fd) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try handle.close()
        guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try syncDirectory(url.deletingLastPathComponent())
    }

    func received(_ reading: QuotaReading, generation: ReadGeneration) {
        clearUnverifiedBalanceNotice(for: reading)
        balanceNoticeOwner?.verifyOnNextRead = false
        guard phase != .submitting else { return }
        // A refresh started before a local failure cannot establish that access has been restored.
        guard generation.access == accessGeneration,
            generation.valid || (generation.busy && phase != .storageUnavailable)
        else { return }
        if phase == .uncertain || phase == .storageUnavailable || phase == .busy || generation.busy {
            restore()
            if generation.busy && phase == .ready && completedBalance == nil { blockResets(.busy) }
        }
        verifiedBalance = nil
        do {
            // Another instance can leave a request pending without changing the receipt history.
            if phase == .ready || phase == .confirming, try Self.read(ResetAttempt.self, at: file) != pending {
                cancel()
                restore()
            }
            let latest = try Self.read(Fence.self, at: fenceFile)
            if latest != recoveryFence {
                cancel()
                restore()
            }
            if phase == .uncertain, let pending, pending.hasBoundOwner {
                // The reading identifies the active account even when another window holds the reset lock.
                // Keep the request's own outcome for the owner's return.
                if let owner = reading.resetOwner(for: pending.creditID),
                    owner != pending.accountFingerprint || pending.userFingerprint == nil
                        || reading.usageUserFingerprint != nil
                {
                    pendingAccountNotice = pending.matchesOwner(in: reading) ? nil : Self.differentAccountNotice
                } else {
                    pendingAccountNotice = "Refresh limits so Codex can verify the account for the pending reset."
                }
            }
            if let recoveryFence {
                guard generation.valid, generation.id == recoveryFence.generation,
                    recoveryFence.time <= Date(), reading.fetchedAt > recoveryFence.time,
                    reading.resetCredits != nil
                else { return }
            } else if !generation.valid || generation.id != nil {
                return
            }
        } catch {
            blockResets(RecordFailure(error))
            return
        }
        guard phase == .ready || phase == .confirming || phase == .uncertain else { return }
        func update(_ receipts: [CompletedReset]) -> [CompletedReset] {
            knownReceipts = receipts
            let relevant = receipts.filter { !$0.isOtherAccount(reading) }
            if phase != .uncertain {
                if completedBalance?.isOtherAccount(reading) == true { notice = nil }
                completedBalance = relevant.first { $0.reconciledGeneration == nil }
            }
            return relevant
        }
        do {
            let history = try Self.read(ReceiptHistory.self, at: completedFile)
            let relevant = update(history?.receipts ?? [])
            guard let historyID = history?.id, historyID == generation.historyID else { return }
            let startedWith = generation.receipts.filter { !$0.isOtherAccount(reading) }
            guard relevant == startedWith else { return }
            func canReconcile(_ receipt: CompletedReset) -> Bool {
                receipt.reconciledGeneration == nil && !receipt.isOtherAccount(reading)
                    && !receipt.awaitsBalance(from: reading)
            }
            if phase != .uncertain, relevant.contains(where: canReconcile) {
                let fd = try openLock()
                defer { close(fd) }
                try Self.lockExclusively(fd)
                guard try Self.read(Fence.self, at: fenceFile) == recoveryFence else { return }
                guard let latestHistory = try Self.read(ReceiptHistory.self, at: completedFile),
                    latestHistory.id == historyID, update(latestHistory.receipts) == startedWith
                else { return }
                var latest = latestHistory.receipts
                for index in latest.indices where canReconcile(latest[index]) {
                    latest[index].reconciledGeneration = UUID()
                }
                try writeCompletions(latest, historyID: historyID)
                _ = update(latest)
            }
            verifiedHistoryID = historyID
            verifiedBalance = VerifiedBalance(reading, receipts: knownReceipts)
        } catch {
            blockResets(RecordFailure(error))
        }
    }
}
