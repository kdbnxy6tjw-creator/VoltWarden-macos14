#!/bin/bash
# Install the privileged charging helper as a plain LaunchDaemon for a
# certificate-free (ad-hoc signed) self-use build. SMAppService registration
# is not reliable without an Apple-issued signing identity; this script bypasses
# it with one sudo invocation. Only use on your own Mac, and never distribute
# an ad-hoc build: the helper accepts any client claiming the app's identifier.
set -euo pipefail

LABEL="com.srimanachanta.stasis.charging-helper.native"
PLIST="/Library/LaunchDaemons/${LABEL}.plist"
APP_PATH="${1:-/Applications/VoltWarden.app}"
ACTION="${2:---install}"

usage() {
    cat >&2 <<'EOF'
Usage:
  sudo bash scripts/install-adhoc-helper.sh /Applications/VoltWarden.app --install
  sudo bash scripts/install-adhoc-helper.sh /Applications/VoltWarden.app --uninstall

Run --install once after copying VoltWarden.app into /Applications.
Before --uninstall, turn off "管理充电" in the app and quit it.
EOF
    exit 2
}

[[ "$ACTION" = "--install" || "$ACTION" = "--uninstall" ]] || usage
[[ "$APP_PATH" = /* ]] || usage
[[ $EUID -eq 0 ]] || { echo "Run this script with sudo." >&2; exit 2; }

if [[ "$ACTION" = "--uninstall" ]]; then
    launchctl bootout "system/${LABEL}" 2>/dev/null || true
    rm -f "$PLIST"
    echo "Removed ${PLIST}. The app will now report the helper as not installed."
    exit 0
fi

HELPER="$APP_PATH/Contents/Library/LaunchDaemons/charging-helper"
[[ -x "$HELPER" ]] || { echo "Helper binary not found or not executable: $HELPER" >&2; exit 2; }

# A ZIP downloaded from GitHub Actions carries com.apple.quarantine. launchd
# would refuse to execute a quarantined ad-hoc binary. Remove it locally only.
xattr -dr com.apple.quarantine "$APP_PATH" 2>/dev/null || true

# BundleProgram in the in-app plist is relative to the app bundle and is only
# meaningful to SMAppService. A standalone LaunchDaemon needs an absolute path.
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LABEL}</string>
    <key>Program</key>
    <string>${HELPER}</string>
    <key>MachServices</key>
    <dict>
        <key>${LABEL}</key>
        <true/>
    </dict>
    <key>RunAtLoad</key>
    <false/>
    <key>KeepAlive</key>
    <false/>
</dict>
</plist>
EOF
chown root:wheel "$PLIST"
chmod 644 "$PLIST"

launchctl bootout "system/${LABEL}" 2>/dev/null || true
launchctl bootstrap system "$PLIST"
launchctl print "system/${LABEL}" >/dev/null

cat <<EOF
Installed ${PLIST}
Helper:   ${HELPER}

Now open VoltWarden.app and enable "管理充电". The app detects this plist and
skips SMAppService registration. Verify the control backend shows SMC BCLM /
SMC 充电门控 and that 75% actually stops charging on your machine.
EOF
