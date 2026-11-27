import AppKit
import Foundation

// Keeps limits.json fresh from inside the app, so the gauges stay current
// without Claude Code activity, and owns the one-time sign-in that gives the
// app a token of its own. The fetch and the token handling live in
// UsageAPI.swift, shared with `claudehud-emitter usage`.
@MainActor
final class UsageFetcher: ObservableObject {
    static let shared = UsageFetcher()

    @Published private(set) var signedIn = TokenStore.isSignedIn

    private let queue = DispatchQueue(label: "se.matalve.ClaudeHUD.usage")

    /// Refresh limits.json if the last fetch is stale.
    func refresh(force: Bool = false) {
        queue.async {
            if !force, usageIsFresh() { return }
            let ok = refreshLimits()
            Task { @MainActor in self.signedIn = ok }
        }
    }

    func signIn() {
        let pending = beginSignIn()
        NSWorkspace.shared.open(pending.url)

        let alert = NSAlert()
        alert.messageText = "Sign in for rate limits"
        alert.informativeText = """
            Your browser opened Claude's sign-in page. Approve ClaudeHUD there, \
            then copy the code it shows and paste it here.

            ClaudeHUD only asks to read your profile, which covers usage — it \
            can't run Claude on your behalf.
            """
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "Paste the code"
        alert.accessoryView = field
        alert.addButton(withTitle: "Sign In")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let pasted = field.stringValue
        queue.async {
            let error = completeSignIn(pending, pasted: pasted)
            if error == nil { _ = refreshLimits() }
            Task { @MainActor in
                self.signedIn = TokenStore.isSignedIn
                if let error {
                    let failed = NSAlert()
                    failed.messageText = "Sign-in failed"
                    failed.informativeText = error
                    NSApp.activate(ignoringOtherApps: true)
                    failed.runModal()
                }
            }
        }
    }

    func signOutOfUsage() {
        queue.async {
            signOut()
            Task { @MainActor in self.signedIn = false }
        }
    }
}
