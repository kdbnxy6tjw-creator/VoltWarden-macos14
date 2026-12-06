#!/bin/bash
set -euo pipefail

# Outputs are explicit and must not already exist; the installed app is never used as a template.
if [[ $# -ne 2 ]]; then
    echo 'Usage: SIGN_IDENTITY="Apple Development: …" bash scripts/package-app.sh /tmp/VoltWardenBuild /absolute/output/VoltWarden.app' >&2
    exit 2
fi
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$1"
APP_PATH="$2"
: "${SIGN_IDENTITY:?Set a valid Apple Development or Developer ID Application signing identity}"
[[ "$BUILD_DIR" = /* && "$APP_PATH" = /* && "$APP_PATH" = *.app && ! -e "$APP_PATH" ]] || {
    echo 'Use absolute paths and a new .app output path.' >&2; exit 2;
}
# Build for the host architecture. The v1.6 binary release was arm64-only,
# but the source and the SMC charging keys also work on Intel Macs running
# macOS 14.8.x, so do not refuse to package on x86_64.
echo "Building VoltWarden for $(uname -m), deployment target 14.8"
cd "$PROJECT_DIR"
# VW_BUILD_FALLBACK: retry across Xcode 26.x toolchains / Swift settings
LOG_DIR="${TMPDIR:-/tmp}/VWBuildLogs"; mkdir -p "$LOG_DIR"
cp Package.swift "$LOG_DIR/Package.swift.orig"
XCODES=( /Applications/Xcode_26*.app )
if [[ ! -d "${XCODES[0]}" ]]; then XCODES=("$(xcode-select -p | sed 's|/Contents/Developer$||')"); fi
N=0; OK=0; CFG=release; MODE_USED=baseline; XCODE_USED=""
for XCODE_APP in "${XCODES[@]}"; do
  export DEVELOPER_DIR="$XCODE_APP/Contents/Developer"
  for MODE in baseline no-default-isolation debug; do
    N=$((N+1))
    cp "$LOG_DIR/Package.swift.orig" Package.swift
    CFG=release
    if [[ "$MODE" = "no-default-isolation" ]]; then
      /usr/bin/python3 -c "from pathlib import Path; p=Path('Package.swift'); p.write_text(p.read_text().replace('.defaultIsolation(MainActor.self),',''))"
    fi
    if [[ "$MODE" = "debug" ]]; then CFG=debug; fi
    rm -rf "$BUILD_DIR"
    ALOG="$LOG_DIR/a${N}.log"
    echo "=== attempt $N: $(basename "$XCODE_APP") / $MODE / $CFG ==="
    if swift build -c "$CFG" --scratch-path "$BUILD_DIR" -Xswiftc -Onone -v > "$ALOG" 2>&1; then
      echo "=== attempt $N SUCCEEDED ==="
      OK=1; MODE_USED="$MODE"; XCODE_USED="$XCODE_APP"
      break
    fi
    echo "=== attempt $N FAILED; compiler crash context ==="
    grep -E '^\[[0-9]+/[0-9]+\]|error: |Stack dump|fatalError|swift-frontend' "$ALOG" | tail -25 || true
    echo "--- last Swift files handed to swiftc ---"
    grep -oE '[^ ]+\.swift' "$ALOG" | tail -10 || true
  done
  if [[ "$OK" = 1 ]]; then break; fi
done
if [[ "$OK" != 1 ]]; then echo "All $N attempts failed"; exit 1; fi
if [[ -n "${GITHUB_ENV:-}" ]]; then echo "DEVELOPER_DIR=$DEVELOPER_DIR" >> "$GITHUB_ENV"; fi
echo "Built with $(basename "$XCODE_USED"), mode $MODE_USED, config $CFG"
BIN_DIR="$(swift build -c "$CFG" --scratch-path "$BUILD_DIR" --show-bin-path)"
mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources" \
    "$APP_PATH/Contents/XPCServices/helper.xpc/Contents/MacOS" \
    "$APP_PATH/Contents/Library/LaunchDaemons"
cp Packaging/App-Info.plist "$APP_PATH/Contents/Info.plist"
cp Packaging/Reader-Info.plist "$APP_PATH/Contents/XPCServices/helper.xpc/Contents/Info.plist"
cp "$BIN_DIR/stasis-custom" "$APP_PATH/Contents/MacOS/stasis"
cp "$BIN_DIR/stasis-reader-helper" "$APP_PATH/Contents/XPCServices/helper.xpc/Contents/MacOS/helper"
cp "$BIN_DIR/stasis-charging-helper" "$APP_PATH/Contents/Library/LaunchDaemons/charging-helper"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
LINKED_SDK="$(xcrun vtool -show-build "$APP_PATH/Contents/MacOS/stasis" | awk '$1 == "sdk" { print $2; exit }')"
[[ "$LINKED_SDK" = "$SDK_VERSION" ]] || {
    echo "Incorrect linked SDK: $LINKED_SDK; expected $SDK_VERSION. Refusing to package legacy UI." >&2
    exit 1
}
cp ChargingHelper/com.srimanachanta.stasis.charging-helper.native.plist "$APP_PATH/Contents/Library/LaunchDaemons/"
ditto "$BIN_DIR/StasisCustom_Defaults.bundle" "$APP_PATH/Contents/Resources/StasisCustom_Defaults.bundle"
xcrun xcstringstool compile Stasis/L10n/Localizable.xcstrings --output-directory "$APP_PATH/Contents/Resources"
ICON_BUILD_DIR="$BUILD_DIR/IconAssets"
mkdir -p "$ICON_BUILD_DIR"
xcrun actool --compile "$ICON_BUILD_DIR" --platform macosx \
    --minimum-deployment-target 14.8 --app-icon AppIcon \
    --output-partial-info-plist "$BUILD_DIR/IconInfo.plist" \
    Packaging/AppIcon.icon > "$BUILD_DIR/IconCompilation.plist"
[[ -s "$ICON_BUILD_DIR/Assets.car" && -s "$ICON_BUILD_DIR/AppIcon.icns" ]] || {
    echo 'Icon Composer asset compilation did not produce the expected files.' >&2
    exit 1
}
cp "$ICON_BUILD_DIR/Assets.car" "$ICON_BUILD_DIR/AppIcon.icns" "$APP_PATH/Contents/Resources/"
cp LICENSE "$APP_PATH/Contents/Resources/LICENSE"
cp Vendor/SMCKit/LICENSE "$APP_PATH/Contents/Resources/SMCKit-LICENSE"
cp Vendor/Defaults/LICENSE "$APP_PATH/Contents/Resources/Defaults-LICENSE"

# Ad-hoc ("-") builds are for CI/UI verification only. Hardened runtime and
# a secure timestamp require a real signing identity; the privileged helper
# rejects connections when its own code has no Team ID (see ChargingHelper/main.swift).
if [[ "$SIGN_IDENTITY" = "-" ]]; then
    SIGN_FLAGS=(--force --sign -)
    echo "WARNING: ad-hoc signature. Self-use build only: client verification is relaxed; run scripts/install-adhoc-helper.sh once. Never distribute." >&2
else
    SIGN_FLAGS=(--force --options runtime --sign "$SIGN_IDENTITY")
    if [[ "$SIGN_IDENTITY" = "Developer ID Application:"* ]]; then
        SIGN_FLAGS+=(--timestamp)
    else
        SIGN_FLAGS+=(--timestamp=none)
    fi
fi
# Sign inside out so the outer resource seal includes each helper's signature.
# Finder/iCloud metadata on freshly generated bundles is not allowed by codesign.
# Only strip these two metadata keys from the new output, not security quarantine.
xattr -dr com.apple.FinderInfo "$APP_PATH" 2>/dev/null || true
xattr -dr com.apple.ResourceFork "$APP_PATH" 2>/dev/null || true
codesign "${SIGN_FLAGS[@]}" --identifier com.srimanachanta.stasis.helper "$APP_PATH/Contents/XPCServices/helper.xpc"
codesign "${SIGN_FLAGS[@]}" --identifier com.srimanachanta.stasis.charging-helper.native "$APP_PATH/Contents/Library/LaunchDaemons/charging-helper"
codesign "${SIGN_FLAGS[@]}" --identifier com.srimanachanta.stasis "$APP_PATH"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
echo "Built: $APP_PATH"
