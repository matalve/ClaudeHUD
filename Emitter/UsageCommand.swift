import Foundation

// Port of emitter/usage.js — a one-shot refresh of limits.json from the OAuth
// usage endpoint. Hooks no longer spawn this: the app's UsageFetcher owns the
// live path, because a long-lived process can cache the keychain token instead
// of re-reading it (and re-prompting) on every fetch. This remains the way to
// refresh the flasks from a shell. The shared plumbing lives in UsageAPI.swift.

func runUsage() {
    if usageIsFresh() { return }
    guard let credentials = claudeCredentials().credentials,
          let token = oauthToken(from: credentials)?.token,
          let data = fetchUsage(token: token), !data.isEmpty,
          let payload = limitsPayload(from: data)
    else { return }
    writeLimits(payload)
}
