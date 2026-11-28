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
if launchctl print "gui/$UID/$label" >/dev/null 2>&1; then
    launchctl kickstart -k "gui/$UID/$label"
else
    launchctl bootstrap "gui/$UID" "$plist"
    launchctl kickstart -k "gui/$UID/$label"
fi

echo "==> Done. rex-usage-overlay is running."
echo "    Logs: $log_dir/rex-usage-overlay.log"
