#!/bin/bash
# inject.sh — inject Chess44Tweak.dylib into YOUR OWN decrypted copy of the
# Chess.com 4.10.44 IPA, producing a locally-modified IPA for personal use.
#
# Usage:
#   ./Tweak/inject.sh <decrypted.ipa> <Chess44Tweak.dylib> [output.ipa]
#
# Requirements: macOS tools `unzip`, `zip`, `PlistBuddy` (built-in), and
# `optool` (https://github.com/alexzielenski/optool — build from source or
# use a prebuilt binary; `brew install optool` if your tap provides it).
#
# The output IPA is UNSIGNED and must be signed with your own certificate
# (AltStore / Sideloadly / TrollStore / Xcode personal team) before install.
# Do not redistribute the output IPA: it contains Chess.com's binary.
# Online engine use is for private consensual matches only (see Tweak/README.md).

set -euo pipefail

IPA_IN="${1:?usage: inject.sh <decrypted.ipa> <Chess44Tweak.dylib> [output.ipa]}"
DYLIB="${2:?usage: inject.sh <decrypted.ipa> <Chess44Tweak.dylib> [output.ipa]}"
IPA_OUT="${3:-Chess44-Mod.ipa}"

command -v optool >/dev/null || {
  echo "error: optool not found. Install it first:" >&2
  echo "  git clone https://github.com/alexzielenski/optool && cd optool && make" >&2
  echo "  (or: brew install optool, if available in your tap)" >&2
  exit 1
}
[ -f "$IPA_IN" ] || { echo "error: IPA not found: $IPA_IN" >&2; exit 1; }
[ -f "$DYLIB" ] || { echo "error: dylib not found: $DYLIB" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "== unpacking $IPA_IN"
unzip -q "$IPA_IN" -d "$WORK"

APP_DIR="$(find "$WORK/Payload" -maxdepth 1 -name '*.app' | head -1)"
[ -n "$APP_DIR" ] || { echo "error: no .app found in IPA Payload/" >&2; exit 1; }
EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP_DIR/Info.plist")"
echo "== app: $APP_DIR (executable: $EXEC_NAME)"

mkdir -p "$APP_DIR/Frameworks"
cp "$DYLIB" "$APP_DIR/Frameworks/Chess44Tweak.dylib"

echo "== adding load command @executable_path/Frameworks/Chess44Tweak.dylib"
optool install -p "@executable_path/Frameworks/Chess44Tweak.dylib" -t "$APP_DIR/$EXEC_NAME"

echo "== packing $IPA_OUT"
(cd "$WORK" && zip -qr "$OLDPWD/$IPA_OUT" Payload)

cat <<EOF
Done: $IPA_OUT (unsigned)

Next steps:
  1. Sign and install with your personal certificate (AltStore / Sideloadly /
     TrollStore). A stock, unmodified install from the App Store cannot be
     used — this only works on your own decrypted, re-signed copy.
  2. Open Chess.com, start an OFFLINE game (Play vs Computer, Pass & Play,
     or Analysis), tap the green "AI" button, enable AI, pick a side.
  3. Online live/daily contexts are supported only for private consensual matches.

Do not redistribute $IPA_OUT or the decrypted IPA it was made from.
EOF
