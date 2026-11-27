#!/bin/sh
# Sign a built ClaudeHUD.app with a stable local identity.
#
# Why: the project builds ad-hoc signed so anyone can compile it without an
# Apple Developer account, and an ad-hoc signature changes on every build, so
# macOS sees a different application after each one. Signing with a stable
# certificate gives the app a designated requirement of
#     identifier "se.matalve.ClaudeHUD" and certificate leaf = H"<cert hash>"
# which contains no cdhash and therefore stays the same across rebuilds.
#
# This used to matter for a keychain prompt; the app no longer reads the
# keychain, so signing now only keeps macOS from treating every rebuild as a
# brand-new application.
#
# A self-signed certificate is enough (no Apple account, no personal details
# in the binary). Create one once:
#
#   Keychain Access > Certificate Assistant > Create a Certificate…
#     Name: ClaudeHUD Dev
#     Identity Type: Self Signed Root
#     Certificate Type: Code Signing
#
# Then:  ./Tools/sign-local.sh /Applications/ClaudeHUD.app
#
# Override the identity with SIGN_IDENTITY if yours is named differently.

set -eu

APP="${1:-/Applications/ClaudeHUD.app}"
IDENTITY="${SIGN_IDENTITY:-ClaudeHUD Dev}"

if [ ! -d "$APP" ]; then
    echo "error: no app bundle at $APP" >&2
    exit 1
fi

if ! security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
    echo "error: no certificate named '$IDENTITY' in your keychain." >&2
    echo "       Create one (see the comments at the top of this script)," >&2
    echo "       or set SIGN_IDENTITY to the name of an existing one." >&2
    exit 1
fi

codesign --force --deep --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"

echo "signed $APP as '$IDENTITY'"
codesign -d -r- "$APP" 2>&1 | grep designated
