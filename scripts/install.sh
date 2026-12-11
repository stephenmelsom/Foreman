#!/bin/zsh
# Builds a Release Foreman.app with foreman-mcp embedded in Contents/Helpers, installs it in /Applications, and
# installs (or updates) the `foreman` Claude Code plugin from this repo's local marketplace.
#
#   scripts/install.sh            build + install app + plugin
#   scripts/install.sh --no-plugin
#
# Signing: macOS keys privacy grants (Screen Recording, Accessibility, Automation, …) to the app's signature, and every
# session Foreman starts runs under Foreman, so an ad-hoc signature, which changes with every build, resets those grants
# for every project on each install. The app is therefore signed with a stable identity: $FOREMAN_SIGN_IDENTITY if set
# (`-` forces ad-hoc), else the self-signed "Melsom Local Code Signing" when the keychain has it, else ad-hoc.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
INSTALL_PLUGIN=1
[[ "${1:-}" == "--no-plugin" ]] && INSTALL_PLUGIN=0

DERIVED="$ROOT/.build/xcode-release"
SCRATCH="$ROOT/Packages/ForemanKit/.build/release-install"
DEST="/Applications/Foreman.app"

LOCAL_IDENTITY="Melsom Local Code Signing"
if [[ -n "${FOREMAN_SIGN_IDENTITY:-}" ]]; then
    IDENTITY="$FOREMAN_SIGN_IDENTITY"
elif security find-identity -p codesigning 2>/dev/null | grep -qF "\"$LOCAL_IDENTITY\""; then
    IDENTITY="$LOCAL_IDENTITY"
else
    IDENTITY="-"
fi

echo "==> Generating Xcode project"
xcodegen generate --quiet

echo "==> Building Foreman.app (Release)"
xcodebuild -project Foreman.xcodeproj -scheme Foreman -configuration Release -destination 'platform=macOS' \
    -derivedDataPath "$DERIVED" -quiet build

echo "==> Building foreman-mcp (release)"
swift build --package-path Packages/ForemanKit -c release --product foreman-mcp --scratch-path "$SCRATCH"
MCP_BIN="$(swift build --package-path Packages/ForemanKit -c release --product foreman-mcp --scratch-path "$SCRATCH" --show-bin-path)/foreman-mcp"

STAGE="$ROOT/.build/install-stage"
rm -rf "$STAGE" && mkdir -p "$STAGE"
ditto "$DERIVED/Build/Products/Release/Foreman.app" "$STAGE/Foreman.app"
mkdir -p "$STAGE/Foreman.app/Contents/Helpers"
cp "$MCP_BIN" "$STAGE/Foreman.app/Contents/Helpers/foreman-mcp"
if [[ "$IDENTITY" == "-" ]]; then
    echo "==> Signing ad-hoc (privacy grants won't survive the next install; see the top of this script)"
else
    echo "==> Signing with \"$IDENTITY\""
fi
codesign --force --sign "$IDENTITY" --identifier com.stephenmelsom.foreman.mcp "$STAGE/Foreman.app/Contents/Helpers/foreman-mcp"
codesign --force --sign "$IDENTITY" --entitlements App/Foreman.entitlements "$STAGE/Foreman.app"
codesign --verify --deep --strict "$STAGE/Foreman.app"

if pgrep -xq Foreman; then
    echo "==> Quitting the running Foreman"
    osascript -e 'tell application id "com.stephenmelsom.foreman" to quit' || true
    for _ in {1..20}; do pgrep -xq Foreman || break; sleep 0.25; done
fi

echo "==> Installing to $DEST"
rm -rf "$DEST"
ditto "$STAGE/Foreman.app" "$DEST"

if (( INSTALL_PLUGIN )); then
    echo "==> Installing the foreman Claude Code plugin"
    if ! claude plugin marketplace list 2>/dev/null | grep -q "foreman"; then
        claude plugin marketplace add "$ROOT"
    else
        claude plugin marketplace update foreman
    fi
    if claude plugin list 2>/dev/null | grep -q "foreman@foreman"; then
        claude plugin update foreman@foreman
    else
        claude plugin install foreman@foreman
    fi
fi

echo "==> Done. Open Foreman from /Applications. Restart running Claude Code sessions to load the plugin."
