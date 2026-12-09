#!/bin/zsh
# Builds a Release Foreman.app with foreman-mcp embedded in Contents/Helpers, installs it in /Applications, and
# installs (or updates) the `foreman` Claude Code plugin from this repo's local marketplace.
#
#   scripts/install.sh            build + install app + plugin
#   scripts/install.sh --no-plugin
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
INSTALL_PLUGIN=1
[[ "${1:-}" == "--no-plugin" ]] && INSTALL_PLUGIN=0

DERIVED="$ROOT/.build/xcode-release"
SCRATCH="$ROOT/Packages/ForemanKit/.build/release-install"
DEST="/Applications/Foreman.app"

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
codesign --force --sign - --identifier com.stephenmelsom.foreman.mcp "$STAGE/Foreman.app/Contents/Helpers/foreman-mcp"
codesign --force --sign - --entitlements App/Foreman.entitlements "$STAGE/Foreman.app"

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
