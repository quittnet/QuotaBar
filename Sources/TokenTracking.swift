import Foundation

actor LocalTokenReader {
    private lazy var codex = TokenHistory()
    private var claude: (profile: ClaudeProfile.ReadIdentity, history: ClaudeTokenHistory)?

    func codexTotals(now: Date) throws -> TokenTotals {
        try codex.read(now: now)
    }

    func claudeTotals(now: Date, profile: URL) -> (Result<TokenTotals, Error>, ClaudeProfile.Observation) {
        let (result, observation) = ClaudeProfile.observe(at: profile) { identity in
            if let claude, claude.profile == identity { return try claude.history.read(now: now) }
            let history = ClaudeTokenHistory(profile: identity.directory)
            claude = (identity, history)
            return try history.read(now: now)
        }
        if observation.identity == nil { claude = nil }
        return (result, observation)
    }
}
