#!/bin/bash
# Print one signed Sparkle appcast <item> for a GitHub DMG release (public issue #9).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/lib/common.sh"

GITHUB_REPO=irustamov/lutik
MIN_SYSTEM_VERSION=14.0   # macOS deployment target (project.yml)
SIGN_UPDATE="${SPARKLE_BIN:-$HOME/lutik-sparkle/bin}/sign_update"

usage() {
  cat <<USAGE
Usage: $SCRIPT_NAME --notes <file> [--dmg <path>] [--version X.Y.Z] [--build N] [--app <$APP_NAME.app>] [--tag NAME]

  --notes FILE      Release notes, plain text, UTF-8 (required; shown by Sparkle as plain text;
                    control characters other than tab, newline and CR are refused)
  --dmg PATH        The release DMG (default: dist/$APP_NAME.dmg)
  --version X.Y.Z   Marketing version (default: CFBundleShortVersionString of the app)
  --build N         Build number (default: CFBundleVersion of the app)
  --app PATH        Read the versions from this $APP_NAME.app instead of the DMG; given
                    --version/--build must equal the app's
  --tag NAME        The GitHub release tag in the enclosure URL (default: vX.Y.Z); must be
                    vX.Y.Z or vX.Y.Z-<suffix> for the app's version, e.g. v0.2.0-build3500
  --help            Show this help

Signs the DMG with Sparkle's sign_update (\${SPARKLE_BIN:-\$HOME/lutik-sparkle/bin}/sign_update
--account lutik; the EdDSA key stays in the Keychain), checks the signed length against the file,
and prints one <item> to stdout after xmllint has parsed it inside a minimal rss feed.
Without --app, the DMG is mounted read-only (nobrowse) to read the app's versions (also when
--version and --build are given: they must equal the app's), and always ejected.
The enclosure URL is version-specific: https://github.com/$GITHUB_REPO/releases/download/<tag>/$APP_NAME.dmg
(<tag> = --tag, default vX.Y.Z; lutik release tags are v<version>-build<N>).
Publish the GitHub release <tag> first, then add the item at the top of the site's appcast.xml
($SPARKLE_FEED_URL).
USAGE
}

DMG="$REPO_ROOT/dist/$APP_NAME.dmg"
NOTES=""
VERSION=""
BUILD=""
APP=""
TAG=""
HAVE_TAG=0
HAVE_VERSION=0
HAVE_BUILD=0
need_arg() { [ "$#" -ge 2 ] || die "$1 needs a value"; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --dmg) need_arg "$@"; DMG="$2"; shift 2 ;;
    --notes) need_arg "$@"; NOTES="$2"; shift 2 ;;
    --version) need_arg "$@"; VERSION="$2"; HAVE_VERSION=1; shift 2 ;;
    --build) need_arg "$@"; BUILD="$2"; HAVE_BUILD=1; shift 2 ;;
    --app) need_arg "$@"; APP="$2"; shift 2 ;;
    --tag) need_arg "$@"; TAG="$2"; HAVE_TAG=1; shift 2 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done

[ -n "$NOTES" ] || { usage >&2; die "missing --notes <file>"; }
[ -f "$NOTES" ] || die "notes file not found: $NOTES"
[ -s "$NOTES" ] || die "notes file is empty: $NOTES"
# XML 1.0 allows no C0 control characters except tab, LF, CR; Sparkle drops a feed that doesn't parse.
LC_ALL=C tr -d '\000-\010\013\014\016-\037' <"$NOTES" | cmp -s - "$NOTES" \
  || die "notes file has control characters (other than tab, newline, CR): $NOTES"
iconv -f UTF-8 -t UTF-8 "$NOTES" >/dev/null 2>&1 || die "notes file is not valid UTF-8: $NOTES"
[ -f "$DMG" ] || die "DMG not found: $DMG"

valid_version() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
valid_build() { [[ "$1" =~ ^[0-9]+$ ]]; }
[ "$HAVE_VERSION" -eq 0 ] || valid_version "$VERSION" || die "bad --version '$VERSION' (expected X.Y.Z)"
[ "$HAVE_BUILD" -eq 0 ] || valid_build "$BUILD" || die "bad --build '$BUILD' (expected digits)"

MNT=""
cleanup() {
  if [ -n "$MNT" ]; then
    # Reading the mounted app can register it (and Sparkle's nested Updater.app) with Launch Services.
    unregister_apps_under "$MNT"
    $DISKUTIL eject "$MNT" >/dev/null 2>&1 || $DISKUTIL eject force "$MNT" >/dev/null 2>&1 || true
    rmdir "$MNT" 2>/dev/null || true
  fi
}
trap cleanup EXIT

app_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null; }

# Always read the app (--app, else the DMG mounted read-only) and compare any given --version/--build with it:
# a wrong --build would make clients be offered the same update forever.
if [ -z "$APP" ]; then
  MNT="$(mktemp -d)"
  $DISKUTIL image attach --readOnly --nobrowse --mountPoint "$MNT" "$DMG" >/dev/null || die "cannot mount $DMG"
  APP="$MNT/$APP_NAME.app"
fi
[ -d "$APP" ] || die "$APP_NAME.app not found: $APP"
APP_VERSION="$(app_value "$APP" CFBundleShortVersionString || true)"
APP_BUILD="$(app_value "$APP" CFBundleVersion || true)"
if [ "$HAVE_VERSION" -eq 0 ]; then
  VERSION="$APP_VERSION"
  valid_version "$VERSION" || die "app CFBundleShortVersionString '$VERSION' is not X.Y.Z"
else
  [ "$VERSION" = "$APP_VERSION" ] || die "--version $VERSION != app CFBundleShortVersionString '$APP_VERSION' ($APP)"
fi
if [ "$HAVE_BUILD" -eq 0 ]; then
  BUILD="$APP_BUILD"
  valid_build "$BUILD" || die "app CFBundleVersion '$BUILD' is not digits"
else
  [ "$BUILD" = "$APP_BUILD" ] || die "--build $BUILD != app CFBundleVersion '$APP_BUILD' ($APP)"
fi
cleanup; MNT=""

# The release tag goes into the enclosure URL: a URL-safe git tag name that belongs to this version.
if [ "$HAVE_TAG" -eq 0 ]; then
  TAG="v$VERSION"
else
  # Pure bash (no git needed): vX.Y.Z, optionally -<suffix> of letters, digits, dot, underscore, hyphen.
  [[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9][A-Za-z0-9._-]*)?$ && "$TAG" != *..* && "$TAG" != *. && "$TAG" != *.lock ]] \
    || die "bad --tag '$TAG' (expected v$VERSION or v$VERSION-<suffix>, e.g. v$VERSION-build<N>)"
  [[ "$TAG" == "v$VERSION" || "$TAG" == "v$VERSION"-* ]] \
    || die "--tag $TAG does not belong to the app's version $VERSION (expected v$VERSION or v$VERSION-<suffix>)"
fi

# ---- sign (sign_update reads the private key from the Keychain itself; never touch it here) ----
[ -x "$SIGN_UPDATE" ] || die "sign_update not found or not executable: $SIGN_UPDATE (set SPARKLE_BIN)"
SIGNED="$("$SIGN_UPDATE" --account lutik "$DMG")" || die "sign_update failed for $DMG"
SIGNATURE="$(printf '%s\n' "$SIGNED" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' | head -n 1)"
LENGTH="$(printf '%s\n' "$SIGNED" | sed -n 's/.* length="\([^"]*\)".*/\1/p' | head -n 1)"
[[ "$SIGNATURE" =~ ^[A-Za-z0-9+/]+=*$ ]] || die "no sparkle:edSignature in the sign_update output"
[[ "$LENGTH" =~ ^[0-9]+$ ]] || die "no length in the sign_update output"
FILE_LENGTH="$(stat -f %z "$DMG")"
[ "$LENGTH" = "$FILE_LENGTH" ] || die "signed length $LENGTH != DMG size $FILE_LENGTH ($DMG)"

# ---- item ----
NOTES_TEXT="$(cat "$NOTES")"
# A literal "]]>" would end the CDATA section: close it after "]]" and reopen before ">".
CDATA_END=']]>'
CDATA_SPLIT=']]]]><![CDATA[>'
NOTES_TEXT="${NOTES_TEXT//"$CDATA_END"/$CDATA_SPLIT}"
PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
URL="https://github.com/$GITHUB_REPO/releases/download/$TAG/$APP_NAME.dmg"

ITEM="$(cat <<ITEM
<item>
  <title>$APP_NAME $VERSION</title>
  <pubDate>$PUB_DATE</pubDate>
  <sparkle:version>$BUILD</sparkle:version>
  <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
  <sparkle:minimumSystemVersion>$MIN_SYSTEM_VERSION</sparkle:minimumSystemVersion>
  <description sparkle:format="plain-text"><![CDATA[$NOTES_TEXT]]></description>
  <enclosure url="$URL" length="$LENGTH" type="application/octet-stream" sparkle:edSignature="$SIGNATURE"/>
</item>
ITEM
)"
# Backstop: parse the item inside a minimal feed; never print an item Sparkle could not parse.
require_cmd xmllint
XML_ERR="$(printf '<?xml version="1.0" encoding="utf-8"?>\n<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>%s</title>\n%s\n</channel></rss>\n' \
  "$APP_NAME" "$ITEM" | xmllint --noout - 2>&1)" || die "the item is not well-formed XML (xmllint): $XML_ERR"
printf '%s\n' "$ITEM"

log "next: publish the GitHub release $TAG (asset $APP_NAME.dmg) first, then add this <item> at the top of the site's appcast.xml ($SPARKLE_FEED_URL)"
