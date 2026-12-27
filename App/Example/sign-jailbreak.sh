#!/bin/sh
# Optional: add the RunningBoard background-execution entitlement to an already
# built USBPlayer.app. Without this, the app falls back to the audio keep-alive.
set -eu

if [ "$#" -ne 1 ]; then
    echo "usage: $0 /path/to/USBPlayer.app" >&2
    exit 2
fi

APP="$1"
HERE="$(cd "$(dirname "$0")" && pwd)"
ADDED_ENTITLEMENT="$HERE/Jailbreak.entitlements"

if ! command -v ldid >/dev/null 2>&1; then
    echo "ldid not found. Install ldid (Procursus/Homebrew) first." >&2
    exit 1
fi
if [ ! -f "$APP/Info.plist" ]; then
    echo "Not an app bundle: $APP" >&2
    exit 1
fi

EXECUTABLE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist")"
TMP_ENTITLEMENTS="$(mktemp "${TMPDIR:-/tmp}/vcamusb-entitlements.XXXXXX")"
trap 'rm -f "$TMP_ENTITLEMENTS"' 0

# Keep the entitlements already in the binary and add ours. A fresh build without
# existing entitlements starts from the provided file.
if ldid -e "$APP/$EXECUTABLE" > "$TMP_ENTITLEMENTS" 2>/dev/null && [ -s "$TMP_ENTITLEMENTS" ]; then
    /usr/libexec/PlistBuddy -c 'Delete :com.apple.multitasking.unlimitedassertions' "$TMP_ENTITLEMENTS" >/dev/null 2>&1 || true
else
    cp "$ADDED_ENTITLEMENT" "$TMP_ENTITLEMENTS"
fi
/usr/libexec/PlistBuddy -c 'Add :com.apple.multitasking.unlimitedassertions bool true' "$TMP_ENTITLEMENTS"

ldid -S"$TMP_ENTITLEMENTS" "$APP/$EXECUTABLE"
echo "Signed $APP/$EXECUTABLE (kept existing entitlements, added com.apple.multitasking.unlimitedassertions)"
echo "Install the app with a jailbreak installer that preserves ad-hoc signatures/entitlements."
