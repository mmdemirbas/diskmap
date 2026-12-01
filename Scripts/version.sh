#!/bin/bash
# Prints the version and the build number every build stamps into its output.
#
# The version is the VERSION file at the root of the repo, and nothing else:
# a tag is made from it at release time, never the other way round. A file
# rather than `git describe` because a download of the source without history
# (a GitHub zip, a shallow clone) still knows what it is, and because raising
# the version is then a commit that can be read and reviewed.
#
# The build number is the count of commits behind HEAD. It only grows as long
# as history is never rewritten, which pushes here never do. Outside a git
# checkout it is 0, which marks the build as one nobody can trace.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
cat <<'EOF'
Print the version and build number that builds stamp into Disk Map.

USAGE
    Scripts/version.sh                    prints "<version> <build>", e.g. "0.1.0 180"
    Scripts/version.sh --cli-plist <out>  writes the Info.plist the diskmap
                                          command embeds, and prints its path

    The version comes from the VERSION file (X.Y.Z). The build number is the
    number of commits behind HEAD, or 0 outside a git checkout.
EOF
exit 0
fi

VERSION="$(tr -d '[:space:]' < VERSION)"
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "VERSION holds '$VERSION'; it has to be X.Y.Z, three numbers." >&2
    exit 1
fi
if BUILD="$(git rev-list --count HEAD 2>/dev/null)"; then :; else
    echo "Not a git checkout: the build number is 0." >&2
    BUILD=0
fi

if [ "${1:-}" = "--cli-plist" ]; then
    OUT="${2:?--cli-plist needs a path}"
    mkdir -p "$(dirname "$OUT")"
    # A bare executable has no bundle, but Foundation reads an Info.plist
    # linked into its __TEXT,__info_plist section as if it had one. That is
    # how `diskmap --version` reports the same numbers as the app's About.
    cat > "$OUT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.mmdemirbas.diskmap.cli</string>
    <key>CFBundleName</key><string>diskmap</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD</string>
    <key>NSHumanReadableCopyright</key><string>© 2026 Muhammed Demirbaş</string>
</dict>
</plist>
PLIST
    echo "$OUT"
    exit 0
fi

echo "$VERSION $BUILD"
