# ClaudeHUD

A transparent, borderless, always-on-top widget for macOS that shows what
[Claude Code](https://claude.com/claude-code) is doing in real time — a native
Swift port of [Simple-Claude-Widget](https://github.com/Ni-Cobra/Simple-Claude-Widget)
(Windows/Tauri):

- **Two arc gauges** — green = 5-hour session limit, blue = 7-day weekly
  limit, each shifting hue as it fills. They sweep up from empty when the
  widget appears, settle with a slight overshoot when a value rises, drain
  back without bouncing when a window resets, and breathe once past 90 %.
  Nothing animates in between.
- **Session trackers** — one card per Claude Code session: title, model,
  effort, and current activity (thinking / waiting / bash / editing with
  +/− diff counts / approval needed). The whole widget **rings and shakes**
  while Claude waits for a permission approval; any click acknowledges it.
- Floats above all windows on every Space without stealing focus. Unlike the
  original's side-by-side layout, the gauges sit on top with the tracker list
  scrolling below them — a narrow column made for parking at the screen edge.
  The whole widget is click-through — gauges and cards are pure display, so
  clicks land on whatever is underneath. Hover to reveal the control bar
  (drag grip, scale, opacity, ring volume, close), the only part that catches
  clicks. Any click anywhere silences a ringing permission alarm. The
  position and all settings persist across launches.

## How it works

```
Claude Code                                ClaudeHUD.app
  ├─ hooks ───────► claudehud-emitter hook       │ polls every 0.6s
  └─ statusline ──► claudehud-emitter statusline │
        │                                        ▼
        └─► ~/.claude/monitor/{limits.json, sessions/*.json}
```

The app embeds `claudehud-emitter`, a small CLI that is wired into Claude
Code's hooks and statusline. Hooks (`SessionStart`, `UserPromptSubmit`,
`PreToolUse`, `PostToolUse`, `PermissionRequest`, `Notification`,
`PreCompact`, `PostCompact`, `Stop`, `SessionEnd`) update a per-session state file; the
statusline command persists rate-limit percentages. No sockets, no servers —
plain files, same architecture as the original.

The statusline never runs under the VS Code extension or the Claude desktop
app, so the app also fetches rate limits from Anthropic's own usage
endpoint. For that it needs a sign-in of its own: choose **Sign In for Rate
Limits…** in the menu bar item, approve ClaudeHUD in the browser, and paste
the code it shows. This is the same OAuth flow Claude Code uses, but it asks
only for the `user:profile` scope — enough to read usage, not to run Claude.
The token pair is kept in `~/Library/Application Support/ClaudeHUD/oauth.json`
(owner-only) and refreshed automatically, so it is a one-time step.

(Earlier versions borrowed Claude Code's token from the login keychain. That
token stops being refreshed once Claude Code runs inside the desktop app,
which handles sign-in itself, and reading it meant a keychain prompt after
every rebuild.)

The token is never logged or sent anywhere but Anthropic. The endpoints are
undocumented and may change or break on Anthropic's side.

## Install

Requires Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```sh
xcodegen generate
xcodebuild -scheme ClaudeHUD -configuration Release build
```

The project uses ad-hoc signing ("Sign to Run Locally"), so no Apple
Developer account is needed to build and run it locally. Set your own
`DEVELOPMENT_TEAM` in `project.yml` if you want a signed/notarized build.

Move `ClaudeHUD.app` to `/Applications`, launch it, then click
**Install Claude Code Hooks…** in the menu bar item (the gauge icon). It
backs up `~/.claude/settings.json`, merges in the hook + statusline wiring
(your own hooks and a custom statusline are left untouched), and is safe to
re-run — do so after moving the app. Restart Claude Code sessions so the
hooks load.

Enable **Start at Login** from the same menu to have the HUD come back
after a restart.

## Notes & caveats

- Rate limits refresh on Claude Code activity (hooks), on a 5-minute
  heartbeat while the widget is visible, and on wake from sleep — the gauges
  stay current even when no session is running.
- Session cards hide after 6 h of inactivity and dim after 10 min; state
  files are pruned after 24 h. Subagent tool calls are ignored so a card
  reflects the main agent.
- A busy session whose transcript ends with "[Request interrupted by user]"
  is shown as interrupted — no hook fires on user interrupts, so the widget
  tails the transcript to detect them.
- The app is not sandboxed: it reads `~/.claude/monitor`. Everything runs
  locally apart from the usage fetch.
- A window whose reset time has passed shows as empty until the next fetch.
- `CLAUDE_MONITOR_DIR` overrides the monitor directory the widget reads.

## License

[MIT](LICENSE). Based on
[Simple-Claude-Widget](https://github.com/Ni-Cobra/Simple-Claude-Widget)
(MIT © Ni-Cobra) — the emitter logic, state model, and widget design are
ported from it.
