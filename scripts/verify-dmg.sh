#!/bin/bash
# Verify a release DMG: image integrity, signatures, versions, sandbox entitlements.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/lib/common.sh"

usage() {
  cat <<USAGE
Usage: $SCRIPT_NAME <dmg> [--adhoc]

Checks: hdiutil verify, codesign --deep --strict, extension version equals app version,
app-sandbox entitlement on app and extension, and the Sparkle (KernirMacDirect) build:
Contents/Frameworks/Sparkle.framework and its Downloader.xpc/Installer.xpc each pass
codesign --verify --strict (no --deep); the app has no com.apple.security.network.* entitlement;
its CFBundleIdentifier is $BUNDLE_ID and its mach-lookup global-name exception is exactly
[$BUNDLE_ID-spks, $BUNDLE_ID-spki]; Info.plist SUPublicEDKey is the owner key, SUFeedURL
$SPARKLE_FEED_URL, SUEnableSystemProfiling, SUAutomaticallyUpdate and SUAllowsAutomaticUpdates false, SUScheduledCheckInterval 86400,
SUEnableAutomaticChecks, SUEnableInstallerLauncherService and SUEnableDownloaderService true.
With --adhoc the app must not have the hardened runtime (codesign -dv flags): its library validation refuses
the ad hoc signed Sparkle.framework at launch. Without --adhoc also checks the Developer ID authority ($TEAM_ID) of the app, and of Sparkle.framework and
each XPC service together with the hardened runtime and a secure timestamp; Gatekeeper (spctl) on app and
DMG, and stapled tickets.
USAGE
}

DMG=""
ADHOC=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --adhoc) ADHOC=1; shift ;;
    -*) usage >&2; die "unknown option: $1" ;;
    *) [ -z "$DMG" ] || die "multiple DMG paths given"; DMG="$1"; shift ;;
  esac
done
[ -n "$DMG" ] || { usage >&2; die "missing <dmg>"; }
[ -f "$DMG" ] || die "DMG not found: $DMG"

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

FAILED=0
fail() { log "FAIL: $*"; FAILED=1; }
ok() { log "ok: $*"; }

plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null; }

has_sandbox() {
  local out
  out="$($CODESIGN -d --entitlements - "$1" 2>&1 || true)"
  case "$out" in *com.apple.security.app-sandbox*) return 0 ;; *) return 1 ;; esac
}

if $HDIUTIL verify "$DMG" >/dev/null 2>&1; then ok "hdiutil verify"; else fail "hdiutil verify"; exit 1; fi

MNT="$(mktemp -d)"
$DISKUTIL image attach --readOnly --nobrowse --mountPoint "$MNT" "$DMG" >/dev/null || die "cannot mount $DMG"

APP="$MNT/$APP_NAME.app"
[ -d "$APP" ] || die "$APP_NAME.app not found in DMG"

if $CODESIGN --verify --deep --strict "$APP" 2>/dev/null; then ok "codesign --deep --strict"; else fail "codesign --deep --strict"; fi

APP_VER="$(plist_value "$APP" CFBundleShortVersionString || true)"
APPEX_COUNT=0
for appex in "$APP"/Contents/PlugIns/*.appex; do
  [ -d "$appex" ] || continue
  APPEX_COUNT=$((APPEX_COUNT + 1))
  EXT_VER="$(plist_value "$appex" CFBundleShortVersionString || true)"
  if [ -n "$APP_VER" ] && [ "$EXT_VER" = "$APP_VER" ]; then
    ok "$(basename "$appex") version $EXT_VER matches app"
  else
    fail "$(basename "$appex") CFBundleShortVersionString '$EXT_VER' != app '$APP_VER'"
  fi
  if has_sandbox "$appex"; then ok "$(basename "$appex") app-sandbox"; else fail "$(basename "$appex") missing com.apple.security.app-sandbox"; fi
done
[ "$APPEX_COUNT" -gt 0 ] || fail "no .appex in Contents/PlugIns"
if has_sandbox "$APP"; then ok "app app-sandbox"; else fail "app missing com.apple.security.app-sandbox"; fi

# Developer ID signature of one bundle: authority ($TEAM_ID), hardened runtime, secure timestamp (-dvv: the
# Authority= and Timestamp= lines only appear at verbosity 2 and up).
check_developer_id_component() {
  local path="$1" name="$2" info bad=0
  info="$($CODESIGN -dvv "$path" 2>&1 || true)"
  if ! printf '%s\n' "$info" | grep -q "^Authority=Developer ID Application: .*($TEAM_ID)"; then
    fail "$name: authority is not Developer ID Application ($TEAM_ID)"; bad=1
  fi
  if ! printf '%s\n' "$info" | grep -Eq '^CodeDirectory .*flags=[^ ]*runtime'; then
    fail "$name: hardened runtime flag missing"; bad=1
  fi
  if ! printf '%s\n' "$info" | grep -q '^Timestamp='; then
    fail "$name: no secure timestamp (Timestamp=)"; bad=1
  fi
  [ "$bad" -ne 0 ] || ok "$name Developer ID ($TEAM_ID), runtime, timestamp"
}

# ---- Sparkle (GitHub DMG build = KernirMacDirect) ----
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
if [ -d "$SPARKLE" ]; then
  # Sparkle 2.x layout: the framework, its two XPC services, the Autoupdate tool (a Mach-O file) and Updater.app.
  for part in "" /Versions/Current/XPCServices/Downloader.xpc /Versions/Current/XPCServices/Installer.xpc \
      /Versions/Current/Autoupdate /Versions/Current/Updater.app; do
    name="Sparkle.framework$part"
    if [ ! -e "$SPARKLE$part" ]; then fail "$name missing"; continue; fi
    # One bundle at a time, no --deep (Sparkle's sandboxing docs).
    if $CODESIGN --verify --strict "$SPARKLE$part" 2>/dev/null; then ok "codesign --strict $name"; else fail "codesign --strict $name"; fi
    [ "$ADHOC" -eq 1 ] || check_developer_id_component "$SPARKLE$part" "$name"
  done
else
  fail "Contents/Frameworks/Sparkle.framework missing"
fi

ID="$(plist_value "$APP" CFBundleIdentifier || true)"
# The mach-lookup -spks/-spki names derive from this id: it must be the release id, not just self-consistent.
if [ "$ID" = "$BUNDLE_ID" ]; then ok "CFBundleIdentifier $ID"; else fail "CFBundleIdentifier is '${ID:-missing}', expected $BUNDLE_ID"; fi
ENTS="$(mktemp)"
$CODESIGN -d --entitlements - --xml "$APP" >"$ENTS" 2>/dev/null || true
if ! /usr/bin/plutil -lint "$ENTS" >/dev/null 2>&1; then
  fail "cannot read the app's entitlements"
else
  NET="$(/usr/bin/plutil -convert xml1 -o - "$ENTS" | sed -n 's/.*<key>\(com\.apple\.security\.network\.[^<]*\)<\/key>.*/\1/p' | tr '\n' ' ')"
  if [ -z "$NET" ]; then ok "no com.apple.security.network.* on the app"; else fail "app has network entitlements: $NET"; fi
  ML="$(/usr/bin/plutil -extract 'com\.apple\.security\.temporary-exception\.mach-lookup\.global-name' json -o - "$ENTS" 2>/dev/null || true)"
  if [ -n "$ID" ] && { [ "$ML" = "[\"$ID-spks\",\"$ID-spki\"]" ] || [ "$ML" = "[\"$ID-spki\",\"$ID-spks\"]" ]; }; then
    ok "mach-lookup exception is exactly $ID-spks, $ID-spki"
  else
    fail "mach-lookup global-name exception is '${ML:-missing}', expected exactly [${ID:-<bundle id>}-spks, ${ID:-<bundle id>}-spki]"
  fi
fi
rm -f "$ENTS"

# Expect type:value, so a string "NO" or "86400" fails where Sparkle needs a bool or an integer.
plist_typed() {
  local f="$APP/Contents/Info.plist" t
  t="$(/usr/bin/plutil -type "$1" "$f" 2>/dev/null)" || { printf 'missing'; return; }
  printf '%s:%s' "$t" "$(/usr/bin/plutil -extract "$1" raw -o - "$f" 2>/dev/null)"
}
for kv in "SUPublicEDKey|string:$SPARKLE_PUBLIC_ED_KEY" "SUFeedURL|string:$SPARKLE_FEED_URL" \
          "SUEnableSystemProfiling|bool:false" "SUAutomaticallyUpdate|bool:false" "SUAllowsAutomaticUpdates|bool:false" \
          "SUScheduledCheckInterval|integer:86400" \
          "SUEnableAutomaticChecks|bool:true" "SUEnableInstallerLauncherService|bool:true" "SUEnableDownloaderService|bool:true"; do
  key="${kv%%|*}"; want="${kv#*|}"; got="$(plist_typed "$key")"
  if [ "$got" = "$want" ]; then ok "$key $want"; else fail "$key is '$got', expected '$want'"; fi
done

if [ "$ADHOC" -eq 1 ]; then
  # Ad hoc code has no Team ID, so with the hardened runtime dyld's library validation refuses Sparkle.framework
  # ("different Team IDs") and the app dies at launch.
  # Capture first: grep -q on a pipe can SIGPIPE codesign, and pipefail would then hide the match.
  ADHOC_INFO="$($CODESIGN -dv "$APP" 2>&1 || true)"
  if printf '%s\n' "$ADHOC_INFO" | grep -Eq '^CodeDirectory .*flags=[^ ]*runtime'; then
    fail "ad hoc app has the hardened runtime: library validation refuses Sparkle.framework at launch"
  else
    ok "ad hoc app has no hardened runtime"
  fi
fi

if [ "$ADHOC" -eq 0 ]; then
  # -dvv: Authority= lines only appear at verbosity 2 and up; plain -dv prints none.
  SIGN_INFO="$($CODESIGN -dvv "$APP" 2>&1 || true)"
  if printf '%s\n' "$SIGN_INFO" | grep -q "Authority=Developer ID Application: .*($TEAM_ID)"; then
    ok "Developer ID authority"
  else
    fail "app not signed by Developer ID Application ($TEAM_ID)"
  fi
  if $SPCTL -a -vvv -t exec "$APP" >/dev/null 2>&1; then ok "spctl exec"; else fail "spctl -t exec rejected app"; fi
  if $SPCTL -a -t open --context context:primary-signature "$DMG" >/dev/null 2>&1; then ok "spctl open"; else fail "spctl -t open rejected DMG"; fi
  if $STAPLER validate "$APP" >/dev/null 2>&1; then ok "stapler app"; else fail "stapler validate app"; fi
  if $STAPLER validate "$DMG" >/dev/null 2>&1; then ok "stapler dmg"; else fail "stapler validate dmg"; fi
fi

[ "$FAILED" -eq 0 ] || exit 1
log "all checks passed"
