#!/bin/bash
set -eu
cd "$(dirname "$0")"
app="小小工具.app"
bundle="$app/Contents"
mkdir -p "$bundle/MacOS" "$bundle/Resources"
cp Info.plist "$bundle/Info.plist"
cp Resources/SkullTemplate.pdf "$bundle/Resources/"
icon_info=$(mktemp -t xiaoxiao-tools-icon-info)
trap 'rm -f "$icon_info"' EXIT
xcrun actool --compile "$PWD/$bundle/Resources" --platform macosx --target-device mac \
    --minimum-deployment-target 14.0 --app-icon AppIcon --output-format human-readable-text \
    --output-partial-info-plist "$icon_info" "$PWD/Resources/AppIcon.icon"
xcrun swiftc -swift-version 5 -O -target arm64-apple-macos14.0 \
    -module-cache-path "${TMPDIR:-/tmp}/wifiswitch-module-cache" \
    Profile.swift Network.swift Editor.swift ClipboardText.swift ClipboardHistory.swift ClipboardShortcut.swift ClipboardPanel.swift ClipboardMenu.swift main.swift -o "$bundle/MacOS/小小工具"
/usr/bin/codesign --force --sign - --timestamp=none "$app"
/usr/bin/codesign --verify --strict "$app"
