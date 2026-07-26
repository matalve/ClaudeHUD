import Foundation

// Keeps limits.json fresh from inside the app, so the flasks stay current
// without Claude Code activity. The fetch itself lives in UsageAPI.swift,
// shared with `claudehud-emitter usage`; what's here is the part only a
// long-lived process can do — read the keychain token ONCE and cache it.
//
// The token is keychain-only on macOS, and macOS prompts for every read it
// isn't willing to let through — a prompt that comes back after a rebuild even
// when the app is re-signed with the same stable identity, so there is no
// "approve once" to reach for. Asking seldom is the whole strategy: the old
// design spawned an emitter process per refresh and every fresh process re-read
// the keychain, so each wake-from-sleep prompted. Caching brings it down to
// about one read per launch, and the back-off below stops an unattended
// refresh from ever being what puts the dialog on screen.
final class UsageFetcher {
    static let shared = UsageFetcher()

    private let queue = DispatchQueue(label: "se.matalve.ClaudeHUD.usage")
    private var cachedToken: String?
    private var cachedTokenExpiry: Double = 0 // epoch ms; 0 = unknown
    // Set when a keychain read visibly prompted the user (or was cancelled).
    // Automatic refreshes then stop touching the keychain for this session, so
    // the recurring prompt can't land on every wake-from-sleep.
    private var keychainPromptsUser = false

    // Refresh limits.json if the last OAuth fetch is stale, reading the
    // keychain only when the cached token has run out — and never again once a
    // read has prompted, for the rest of this launch.
    func refresh() {
        queue.async { [weak self] in
            guard let self else { return }
            self.fetchIfStale(allowKeychain: !self.keychainPromptsUser)
        }
    }

    // User picked "Refresh Rate Limits" in the menu: they're present and asked
    // for it, so a keychain prompt is fine here — and approving it clears the
    // back-off so automatic refreshes resume.
    func refreshManually() {
        queue.async { [weak self] in
            guard let self else { return }
            self.keychainPromptsUser = false
            self.fetchIfStale(allowKeychain: true, force: true)
        }
    }

    private func fetchIfStale(allowKeychain: Bool, force: Bool = false) {
        if !force, usageIsFresh() { return }
        guard let token = token(allowKeychain: allowKeychain) else { return }
        guard let data = fetchUsage(token: token) else { return }
        if data.isEmpty {
            // 401/expired — drop the cache; a manual refresh can re-read
            cachedToken = nil
            return
        }
        guard let payload = limitsPayload(from: data) else { return }
        writeLimits(payload)
    }

    // Cached token; falls back to one keychain read when permitted.
    private func token(allowKeychain: Bool) -> String? {
        if let t = cachedToken, cachedTokenExpiry == 0 || cachedTokenExpiry > Double(nowMs()) {
            return t
        }
        guard allowKeychain else { return nil }
        let (credentials, prompted) = claudeCredentials()
        if prompted { keychainPromptsUser = true }
        guard let credentials, let oauth = oauthToken(from: credentials) else { return nil }
        cachedToken = oauth.token
        cachedTokenExpiry = oauth.expiresAt
        return oauth.token
    }
}
