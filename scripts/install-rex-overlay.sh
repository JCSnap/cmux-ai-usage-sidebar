#!/usr/bin/env bash
# Builds the Rex AI usage sidebar overlay and installs it as a LaunchAgent.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
bin_dir="$HOME/.local/bin"
label="dev.jcsnap.rex-usage-overlay"
plist="$HOME/Library/LaunchAgents/$label.plist"
log_dir="$HOME/Library/Logs/ai-usage"

cd "$root"

echo "==> Building release binary (rex-usage-overlay)"
swift build -c release --product rex-usage-overlay

echo "==> Installing to $bin_dir/rex-usage-overlay"
mkdir -p "$bin_dir" "$log_dir"
rm -f "$bin_dir/rex-usage-overlay"
install -m 755 "$root/.build/release/rex-usage-overlay" "$bin_dir/rex-usage-overlay"

echo "==> Writing $plist"
mkdir -p "$(dirname "$plist")"
cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$label</string>
    <key>ProgramArguments</key>
    <array>
        <string>$bin_dir/rex-usage-overlay</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>$log_dir/rex-usage-overlay.log</string>
    <key>StandardErrorPath</key>
    <string>$log_dir/rex-usage-overlay.log</string>
</dict>
</plist>
PLIST

echo "==> Starting LaunchAgent $label"
# Bootout before bootstrap so launchd refreshes the cached ad-hoc cdhash (LWCR).
launchctl bootout "gui/$UID/$label" 2>/dev/null || true
launchctl bootstrap "gui/$UID" "$plist"
launchctl kickstart -k "gui/$UID/$label"

echo "==> Done. rex-usage-overlay is running."
echo "    Logs: $log_dir/rex-usage-overlay.log"
