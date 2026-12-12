#!/usr/bin/env bash
set -euo pipefail

# Switch Lichen from Personal Team to a paid Apple Developer Program team:
# - Sets DEVELOPMENT_TEAM in project.yml
# - Enables App Group + Data Protection Keychain entitlements for Release & Debug
# - Regenerates Lichen.xcodeproj via xcodegen
# - Builds & installs signed Release ~/Applications/Lichen.app
# - Optionally installs onto connected iPhone (`--iphone`) or archives for TestFlight (`--testflight`)
#
# Usage:
#   ./scripts/enable-paid-team.sh <TEAM_ID> [--iphone] [--testflight]

if [[ $# -lt 1 ]]; then
	echo "usage: $0 <TEAM_ID> [--iphone] [--testflight]" >&2
	exit 2
fi

TEAM_ID="$1"
shift
INSTALL_IPHONE=false
UPLOAD_TESTFLIGHT=false
for arg in "$@"; do
	case "$arg" in
		--iphone) INSTALL_IPHONE=true ;;
		--testflight) UPLOAD_TESTFLIGHT=true ;;
		*) echo "unknown option: $arg" >&2; exit 2 ;;
	esac
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APPLE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$APPLE_DIR"

python3 - "$TEAM_ID" <<'PY'
import re, sys
from pathlib import Path

team_id = sys.argv[1]
path = Path("project.yml")
text = path.read_text()

# 1. Update DEVELOPMENT_TEAM
text = re.sub(r"DEVELOPMENT_TEAM:\s*[A-Z0-9]+", f"DEVELOPMENT_TEAM: {team_id}", text, count=1)

# 2. Enable Release + Debug CODE_SIGN_ENTITLEMENTS on Lichen and LichenShareExtension
if "CODE_SIGN_ENTITLEMENTS: Entitlements/Lichen.entitlements" not in text.replace("# CODE_SIGN_ENTITLEMENTS:", ""):
    text = text.replace(
        "        # Paid Apple Developer entitlements (enabled via scripts/enable-paid-team.sh once Team ID is active):\n"
        "        # CODE_SIGN_ENTITLEMENTS: Entitlements/Lichen.entitlements",
        "        CODE_SIGN_ENTITLEMENTS: Entitlements/Lichen.entitlements",
    )

# Ensure Debug overrides on Lichen and LichenShareExtension point to Lichen-Debug.entitlements,
# and LichenShareExtension base has CODE_SIGN_ENTITLEMENTS: Entitlements/Lichen.entitlements.
text = text.replace(
    "        Debug:\n          PRODUCT_BUNDLE_IDENTIFIER: com.keatonelvins.lichen.debug\n",
    "        Debug:\n          PRODUCT_BUNDLE_IDENTIFIER: com.keatonelvins.lichen.debug\n          CODE_SIGN_ENTITLEMENTS: Entitlements/Lichen-Debug.entitlements\n",
)
if "CODE_SIGN_ENTITLEMENTS: Entitlements/Lichen-Debug.entitlements\n    scheme:" not in text and "PRODUCT_BUNDLE_IDENTIFIER: com.keatonelvins.lichen.debug\n          CODE_SIGN_ENTITLEMENTS:" not in text:
    pass

# Share Extension base + Debug
share_marker = "        SKIP_INSTALL: YES\n"
if "PRODUCT_BUNDLE_IDENTIFIER: com.keatonelvins.lichen.share" in text and "CODE_SIGN_ENTITLEMENTS: Entitlements/Lichen.entitlements\n        SKIP_INSTALL: YES" not in text:
    text = text.replace(
        share_marker,
        "        CODE_SIGN_ENTITLEMENTS: Entitlements/Lichen.entitlements\n" + share_marker,
        1,
    )

text = text.replace(
    "        Debug:\n          PRODUCT_BUNDLE_IDENTIFIER: com.keatonelvins.lichen.debug.share\n",
    "        Debug:\n          PRODUCT_BUNDLE_IDENTIFIER: com.keatonelvins.lichen.debug.share\n          CODE_SIGN_ENTITLEMENTS: Entitlements/Lichen-Debug.entitlements\n",
)

# Deduplicate if run twice
text = re.sub(
    r"(CODE_SIGN_ENTITLEMENTS: Entitlements/Lichen-Debug\.entitlements\n)(\s*CODE_SIGN_ENTITLEMENTS: Entitlements/Lichen-Debug\.entitlements\n)+",
    r"\1",
    text,
)

path.write_text(text)
print(f"Updated project.yml for paid team {team_id}")
PY

# Update ExportOptions-TestFlight.plist with teamID
/usr/libexec/PlistBuddy -c "Delete :teamID" ExportOptions-TestFlight.plist 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :teamID string $TEAM_ID" ExportOptions-TestFlight.plist

# Resolve the app Xcode actually built for this project (not whichever stale
# DerivedData/Lichen-* folder sorts first).
built_app() {
	xcodebuild -project Lichen.xcodeproj -scheme Lichen -configuration Release -destination "$1" -showBuildSettings 2>/dev/null \
		| awk -F" = " "/^ *BUILT_PRODUCTS_DIR = / { print \$2 \"/Lichen.app\"; exit }"
}

echo "=== Regenerating Lichen.xcodeproj ==="
xcodegen generate
rm -rf ~/Library/Developer/Xcode/DerivedData/Lichen-*/Build/Products/*/{LichenShared,LichenCore}.swiftmodule

echo "=== Building & installing signed Release macOS Lichen.app ==="
osascript -e 'tell application "Lichen" to quit' 2>/dev/null || true
sleep 0.5
xcodebuild \
	-project Lichen.xcodeproj \
	-scheme Lichen \
	-configuration Release \
	-destination 'platform=macOS' \
	-allowProvisioningUpdates \
	-quiet \
	build

RELEASE_APP=$(built_app "platform=macOS")
mkdir -p ~/Applications
rm -rf ~/Applications/Lichen.app
cp -R "$RELEASE_APP" ~/Applications/Lichen.app
echo "Installed ~/Applications/Lichen.app"
codesign -d --entitlements - ~/Applications/Lichen.app 2>&1 | grep -A 4 "application-groups" || true

if $INSTALL_IPHONE; then
	echo "=== Building & installing onto connected iPhone ==="
	DEVICE_ID=$(xcrun devicectl list devices 2>/dev/null | awk '/iPhone/ && /connected/ && /physical/ { print $3; exit }')
	if [[ -z "$DEVICE_ID" ]]; then
		echo "No connected physical iPhone found. Wake/unlock your iPhone on Wi-Fi or connect via USB and re-run with --iphone." >&2
		exit 1
	fi
	xcodebuild \
		-project Lichen.xcodeproj \
		-scheme Lichen \
		-configuration Release \
		-destination "platform=iOS,id=$DEVICE_ID" \
		-allowProvisioningUpdates \
		-quiet \
		build
	IOS_APP=$(built_app "platform=iOS,id=$DEVICE_ID")
	xcrun devicectl device install app --device "$DEVICE_ID" "$IOS_APP"
	echo "Installed Lichen.app on iPhone ($DEVICE_ID)"
fi

if $UPLOAD_TESTFLIGHT; then
	echo "=== Archiving iOS build for TestFlight ==="
	ARCHIVE_PATH="/tmp/Lichen-iOS.xcarchive"
	rm -rf "$ARCHIVE_PATH"
	xcodebuild archive \
		-project Lichen.xcodeproj \
		-scheme Lichen \
		-configuration Release \
		-destination 'generic/platform=iOS' \
		-archivePath "$ARCHIVE_PATH" \
		-allowProvisioningUpdates \
		-quiet
	xcodebuild -exportArchive \
		-archivePath "$ARCHIVE_PATH" \
		-exportOptionsPlist ExportOptions-TestFlight.plist \
		-exportPath /tmp/Lichen-TestFlight-Export \
		-allowProvisioningUpdates
	echo "Uploaded iOS build to App Store Connect / TestFlight!"
fi
