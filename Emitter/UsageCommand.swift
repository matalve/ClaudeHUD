import Foundation

// Port of emitter/usage.js — a one-shot refresh of limits.json from the OAuth
// usage endpoint. Hooks don't spawn this: the app's UsageFetcher owns the live
// path. This remains the way to refresh the gauges from a shell, using the
// token the app's "Sign In for Rate Limits…" stored. The shared plumbing lives
// in UsageAPI.swift.

func runUsage() {
    if usageIsFresh() { return }
    if !refreshLimits() {
        FileHandle.standardError.write(
            Data("claudehud: not signed in — use Sign In for Rate Limits… in the menu bar\n".utf8)
        )
        exit(1)
    }
}
