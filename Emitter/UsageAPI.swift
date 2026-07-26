import Foundation
import Security

// Everything both usage callers need: `claudehud-emitter usage` and the app's
// UsageFetcher hit the same undocumented OAuth endpoint and write the same
// limits.json, and only differ in how they get at the token. The app owns the
// live path — it caches the token across refreshes so the keychain is touched
// about once per launch — while the subcommand stays a standalone refresh you
// can run from a shell.
//
// The endpoint is the one community usage monitors use; it may change or break
// on Anthropic's side. The token is never copied, logged, or sent elsewhere.

private let usageEndpoint = "https://api.anthropic.com/api/oauth/usage"
private let usageMaxAgeMs = 60_000

/// True while the last OAuth fetch is recent enough to reuse. Keyed on our own
/// stamp rather than `updated_at`: the statusline bumps that but cannot refresh
/// the weekly Fable window, which only this endpoint reports.
func usageIsFresh() -> Bool {
    guard let limits = readJSONObject(Monitor.limitsFile) else { return false }
    return nowMs() - (limits["oauth_updated_at"] as? Int ?? 0) < usageMaxAgeMs
}

/// Claude Code keeps its OAuth token in the login keychain on macOS rather than
/// in ~/.claude/.credentials.json — read the keychain first, fall back to the
/// file.
///
/// `prompted` reports that macOS put an approval dialog in front of the user.
/// No API says so, but a read macOS lets through returns in milliseconds, so a
/// slow call means someone had to answer for it. It stays a heuristic, not a
/// fact — an answer given quickly enough is indistinguishable from no dialog at
/// all, so a fast read is no proof the prompt didn't appear. The app uses it to
/// stop touching the keychain unattended; the emitter, which a person ran by
/// hand, ignores it.
func claudeCredentials() -> (credentials: [String: Any]?, prompted: Bool) {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "Claude Code-credentials",
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    let started = Date()
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    let prompted = status == errSecUserCanceled || Date().timeIntervalSince(started) > 2

    if status == errSecSuccess,
       let data = item as? Data,
       let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    {
        return (obj, prompted)
    }
    let file = Monitor.claudeDir.appendingPathComponent(".credentials.json")
    return (readJSONObject(file), prompted)
}

/// The access token and its expiry (0 when the credentials don't state one),
/// or nil when there is no usable token.
func oauthToken(from credentials: [String: Any]) -> (token: String, expiresAt: Double)? {
    let oauth = credentials["claudeAiOauth"] as? [String: Any] ?? credentials
    guard let token = oauth["accessToken"] as? String else { return nil }
    let expiresAt = oauth["expiresAt"] as? Double ?? 0
    if expiresAt != 0, expiresAt < Double(nowMs()) { return nil }
    return (token, expiresAt)
}

/// The parsed usage response, an empty dictionary on 401 (the token is no
/// longer valid), or nil on any other failure — a caller holding a cached token
/// must not throw it away just because the network hiccuped.
func fetchUsage(token: String) -> [String: Any]? {
    guard let url = URL(string: usageEndpoint) else { return nil }
    var request = URLRequest(url: url, timeoutInterval: 5)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")

    var result: [String: Any]?
    let done = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: request) { data, response, _ in
        defer { done.signal() }
        guard let http = response as? HTTPURLResponse else { return }
        if http.statusCode == 401 {
            result = [:]
            return
        }
        guard (200..<300).contains(http.statusCode),
              let data, let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }
        result = obj
    }.resume()
    done.wait()
    return result
}

/// The limits.json contents for a usage response, or nil when it carries
/// neither window — there'd be nothing worth overwriting the file with.
func limitsPayload(from data: [String: Any]) -> [String: Any]? {
    let fiveHour = convertWindow(data["five_hour"])
    let sevenDay = convertWindow(data["seven_day"])
    if fiveHour is NSNull, sevenDay is NSNull { return nil }

    // The weekly Fable limit only appears in the limits[] array, as a
    // model-scoped weekly window.
    let fable = (data["limits"] as? [[String: Any]] ?? []).first { limit in
        guard limit["kind"] as? String == "weekly_scoped" else { return false }
        let scope = (limit["scope"] as? [String: Any])?["model"] as? [String: Any]
        let model = scope?["display_name"] as? String
        return model?.range(of: "fable", options: .caseInsensitive) != nil
    }

    var out: [String: Any] = [
        "five_hour": fiveHour,
        "seven_day": sevenDay,
        "seven_day_fable": NSNull(),
        "source": "oauth",
        "updated_at": nowMs(),
        // the statusline refreshes updated_at without Fable data, so the
        // freshness check needs its own stamp to know when a fetch is due
        "oauth_updated_at": nowMs(),
    ]
    if let fable, let pct = fable["percent"] as? Double {
        out["seven_day_fable"] = [
            "used_percentage": pct,
            "resets_at": epochSeconds(fable["resets_at"]),
        ]
    }
    return out
}

/// Persist a payload from `limitsPayload(from:)`, serialised against the hook
/// processes that write the same directory.
func writeLimits(_ payload: [String: Any]) {
    withMonitorLock { atomicWriteJSON(payload, to: Monitor.limitsFile) }
}

private func convertWindow(_ value: Any?) -> Any {
    guard let w = value as? [String: Any], let used = w["utilization"] as? Double else {
        return NSNull()
    }
    return ["used_percentage": used, "resets_at": epochSeconds(w["resets_at"])]
}

private func epochSeconds(_ value: Any?) -> Any {
    guard let s = value as? String else { return NSNull() }
    let iso = ISO8601DateFormatter()
    if let d = iso.date(from: s) { return Int(d.timeIntervalSince1970.rounded()) }
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = iso.date(from: s) { return Int(d.timeIntervalSince1970.rounded()) }
    return NSNull()
}
