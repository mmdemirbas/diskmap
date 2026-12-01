#!/bin/bash
# Builds a versioned, signed Disk Map release in build/: the .app, a DMG and
# the DMG's SHA-256. Publishes nothing: no tag, no upload, no GitHub release.
#
# Run through `./ctl release`. Without --identity everything is ad-hoc signed
# and says loudly that it is not for distribution; with a Developer ID
# Application identity and --notary-profile it is notarized and stapled too.
set -euo pipefail
cd "$(dirname "$0")/.."

BOLD=$'\033[1m'; RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RESET=$'\033[0m'
[ -t 1 ] || { BOLD=""; RED=""; GREEN=""; YELLOW=""; RESET=""; }
step() { printf '\n%s==> %s%s\n' "$BOLD" "$1" "$RESET"; }
ok()   { printf '    %s✓%s %s\n' "$GREEN" "$RESET" "$1"; }
warn() { printf '    %s!%s %s\n' "$YELLOW" "$RESET" "$1"; }
fail() { printf '\n%s✗ %s%s\n' "$RED" "$1" "$RESET" >&2; exit 1; }
indent() { sed 's/^/    /'; }

usage() {
cat <<'EOF'
Build a versioned Disk Map release into build/: DiskMap.app, a DMG and its
SHA-256. Nothing is published, tagged or uploaded.

USAGE
    ./ctl release [--identity <name>] [--notary-profile <profile>]
                  [--support-email <address>] [--allow-dirty]

OPTIONS
    --identity <name|SHA-1>    codesign identity: its quoted name or its hash,
                               as `security find-identity -p codesigning` lists
                               them. For a release others can open:
                               "Developer ID Application: Name (TEAMID)".
                               Omitted: ad-hoc, marked not for distribution.
    --notary-profile <name>    keychain profile made by `xcrun notarytool
                               store-credentials`. Given: the app and the DMG
                               are notarized and stapled. Needs a Developer ID
                               Application identity.
    --support-email <address>  written to the app's Info.plist as DMSupportEmail,
                               read by the in-app report window. Omitted: no key.
    --allow-dirty              build from a tree with uncommitted changes. The
                               build number names a commit; a dirty tree is not
                               that commit, so this is refused by default.

VERSION
    The VERSION file (X.Y.Z) and the commit count; Scripts/version.sh prints
    both. Raise VERSION in a commit before a release.

OUTPUT
    build/DiskMap.app
    build/DiskMap-<version>.dmg
    build/DiskMap-<version>.dmg.sha256   check with: cd build && shasum -c <file>
EOF
}

IDENTITY=""
NOTARY_PROFILE=""
SUPPORT_EMAIL=""
ALLOW_DIRTY=0
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --identity|--notary-profile|--support-email)
            [ $# -ge 2 ] && [ -n "$2" ] || { echo "$1 needs a value (see --help)" >&2; exit 2; }
            case "$1" in
                --identity) IDENTITY="$2" ;;
                --notary-profile) NOTARY_PROFILE="$2" ;;
                --support-email) SUPPORT_EMAIL="$2" ;;
            esac
            shift 2 ;;
        --allow-dirty) ALLOW_DIRTY=1; shift ;;
        *) echo "Unknown argument: $1 (see --help)" >&2; exit 2 ;;
    esac
done

# Apple notarizes only Developer ID signatures; anything else would upload,
# wait, and come back Invalid. A hash is looked up to the name it stands for.
IDENTITY_NAME="$IDENTITY"
if [[ "$IDENTITY" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    IDENTITY_NAME="$(security find-identity -p codesigning 2>/dev/null \
        | grep -iE "^ *[0-9]+\) $IDENTITY " | head -1 | sed -E 's/^[^"]*"(.*)".*$/\1/')"
fi
DEVELOPER_ID=0
[[ "$IDENTITY_NAME" == "Developer ID Application:"* ]] && DEVELOPER_ID=1
if [ -n "$NOTARY_PROFILE" ] && [ "$DEVELOPER_ID" -eq 0 ]; then
    echo "--notary-profile needs --identity \"Developer ID Application: …\"." >&2
    exit 2
fi

if [ "$ALLOW_DIRTY" -eq 0 ] && [ -n "$(git status --porcelain 2>/dev/null)" ]; then
    fail "Uncommitted changes. Commit them, or pass --allow-dirty for a build that is not that commit."
fi

read -r VERSION BUILD < <(Scripts/version.sh)
APP="build/DiskMap.app"
DMG="build/DiskMap-$VERSION.dmg"
SUM="$DMG.sha256"
SIGN_ID="${IDENTITY:--}"
# A file from an earlier run must not pass for this one if this run stops early.
rm -f "$DMG" "$SUM"

notarize() {  # <file> <label>
    local out="build/notary-$2.json" status id
    xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait \
        --output-format json > "$out" || true
    status="$(plutil -extract status raw -o - "$out" 2>/dev/null || echo "no answer")"
    id="$(plutil -extract id raw -o - "$out" 2>/dev/null || echo "?")"
    if [ "$status" != "Accepted" ]; then
        cat "$out" >&2 || true
        fail "Notarization of $1: $status. Details: xcrun notarytool log $id --keychain-profile $NOTARY_PROFILE"
    fi
    ok "notarized ($id)"
}

step "Disk Map $VERSION ($BUILD), signed with: $SIGN_ID"
BUILD_ARGS=("$SIGN_ID" --release)
[ -n "$SUPPORT_EMAIL" ] && BUILD_ARGS+=(--support-email "$SUPPORT_EMAIL")
Scripts/build-app.sh "${BUILD_ARGS[@]}" 2>&1 | indent \
    || fail "The app build failed."

step "Verifying the app's signature"
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | indent \
    || fail "codesign --verify rejected $APP."
codesign -dvv "$APP" 2>&1 | grep -E '^(Identifier|Authority|Timestamp|TeamIdentifier|CodeDirectory)' | indent || true

if [ -n "$NOTARY_PROFILE" ]; then
    step "Notarizing the app"
    ZIP="build/DiskMap-$VERSION-notarize.zip"
    ditto -c -k --keepParent "$APP" "$ZIP"
    notarize "$ZIP" app
    rm -f "$ZIP"
    xcrun stapler staple "$APP" 2>&1 | indent \
        || fail "Stapling the app failed."
fi

step "Gatekeeper on the app (spctl)"
# Before notarization this rejects every build, Developer ID included; it
# only has to pass once the app is notarized.
if spctl -a -vv --type execute "$APP" 2>&1 | indent; then
    ok "accepted"
elif [ -n "$NOTARY_PROFILE" ]; then
    fail "Gatekeeper rejects the notarized app."
else
    warn "rejected, as expected without Developer ID signing and notarization"
fi

step "Building the DMG"
STAGE="build/dmg-root"
rm -rf "$STAGE"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/DiskMap.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Disk Map $VERSION" -srcfolder "$STAGE" -fs HFS+ \
    -format UDZO -ov "$DMG" 2>&1 | indent \
    || fail "hdiutil create failed."
rm -rf "$STAGE"

DMG_SIGN=(--force --sign "$SIGN_ID")
[ "$SIGN_ID" != "-" ] && DMG_SIGN+=(--timestamp)
codesign "${DMG_SIGN[@]}" "$DMG" 2>&1 | indent \
    || fail "Signing the DMG failed."
codesign --verify --strict --verbose=2 "$DMG" 2>&1 | indent \
    || fail "codesign --verify rejected $DMG."

if [ -n "$NOTARY_PROFILE" ]; then
    step "Notarizing the DMG"
    notarize "$DMG" dmg
    xcrun stapler staple "$DMG" 2>&1 | indent \
        || fail "Stapling the DMG failed."
fi

step "Checking the DMG"
hdiutil verify "$DMG" 2>&1 | tail -1 | indent \
    || fail "hdiutil verify failed."
if spctl -a -vv -t open --context context:primary-signature "$DMG" 2>&1 | indent; then
    ok "Gatekeeper accepts the DMG"
elif [ -n "$NOTARY_PROFILE" ]; then
    fail "Gatekeeper rejects the notarized DMG."
else
    warn "Gatekeeper rejects the DMG, as expected without Developer ID and notarization"
fi

(cd build && shasum -a 256 "$(basename "$DMG")" > "$(basename "$SUM")")
ok "sha256 $(cut -d' ' -f1 "$SUM")"

step "Release artifacts"
printf '    %s\n    %s\n    %s\n' "$PWD/$APP" "$PWD/$DMG" "$PWD/$SUM"

if [ "$DEVELOPER_ID" -eq 0 ] || [ -z "$NOTARY_PROFILE" ]; then
    printf '\n%s%s%s\n' "$RED$BOLD" "!!! NOT FOR DISTRIBUTION !!!" "$RESET"
    if [ -z "$IDENTITY" ]; then
        echo "    Ad-hoc signed: once downloaded, Gatekeeper refuses to open it on any Mac."
    elif [ "$DEVELOPER_ID" -eq 0 ]; then
        echo "    Signed with '$IDENTITY', which is not a Developer ID Application"
        echo "    certificate: Gatekeeper refuses it on other Macs."
    else
        echo "    Developer ID signed but not notarized: Gatekeeper refuses it on other"
        echo "    Macs. Pass --notary-profile <profile> to notarize and staple."
    fi
fi
