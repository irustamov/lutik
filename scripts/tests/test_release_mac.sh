#!/bin/bash
# Tests for scripts/release-mac.sh and scripts/verify-dmg.sh.
# Sourced by run.sh. Tests run in definition order; the first one performs the
# suite's only real archive and later tests reuse dist/ and build/.

DMG="$REPO_ROOT/dist/Lutik.dmg"
BUILT_APP="$REPO_ROOT/build/Lutik.xcarchive/Products/Applications/Lutik.app"

# Attach DMG read-only, echo mountpoint via global MNT; caller must call detach_dmg.
attach_dmg() {
  MNT="$(mktemp -d)"
  diskutil image attach --nobrowse --readOnly --mountPoint "$MNT" "$DMG" >/dev/null
}
detach_dmg() {
  diskutil eject "$MNT" >/dev/null 2>&1 || diskutil eject force "$MNT" >/dev/null 2>&1 || true
  rmdir "$MNT" 2>/dev/null || true
}

test_scripts_help() {
  local s
  local s out
  for s in release-mac.sh verify-dmg.sh; do
    out="$("$REPO_ROOT/scripts/$s" --help)"
    grep -qi usage <<<"$out"
  done
}

test_adhoc_dmg_builds() {
  # The suite's only real archive: version and build number are asserted on it too.
  local build_no short bundle
  "$REPO_ROOT/scripts/release-mac.sh" --version 1.2.3 --sign adhoc >/dev/null
  [ -f "$DMG" ]
  [ -f "$DMG.sha256" ]
  ( cd "$REPO_ROOT/dist" && shasum -a 256 -c Lutik.dmg.sha256 )
  build_no="$(git -C "$REPO_ROOT" rev-list --count HEAD)"
  attach_dmg
  short="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$MNT/Lutik.app/Contents/Info.plist")"
  bundle="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$MNT/Lutik.app/Contents/Info.plist")"
  detach_dmg
  [ "$short" = "1.2.3" ]
  [ "$bundle" = "$build_no" ]
}

test_dmg_layout() {
  attach_dmg
  trap detach_dmg EXIT
  [ -d "$MNT/Lutik.app" ]
  [ -L "$MNT/Applications" ]
  [ "$(readlink "$MNT/Applications")" = "/Applications" ]
  [ "$(diskutil info "$MNT" | awk -F': *' '/Volume Name/ {print $2}')" = "Lutik 1.2.3" ]
}

test_app_flag_repackages() {
  # --app packages an already built app without archiving.
  local tmp rc=0
  tmp="$(mktemp -d)"
  cp -R "$BUILT_APP" "$tmp/Lutik.app"
  "$REPO_ROOT/scripts/release-mac.sh" --version 0.0.1 --sign adhoc --app "$tmp/Lutik.app" \
    | tail -n 1 | grep -q 'dist/Lutik.dmg$' || rc=1
  unregister_tree "$tmp/Lutik.app"
  rm -rf "$tmp"
  [ "$rc" -eq 0 ]
  ( cd "$REPO_ROOT/dist" && shasum -a 256 -c Lutik.dmg.sha256 )
}

test_verify_dmg_adhoc() {
  "$REPO_ROOT/scripts/verify-dmg.sh" "$DMG" --adhoc
}

test_verify_dmg_rejects_corrupt() {
  local tmp
  tmp="$(mktemp -d)"
  head -c 4096 /dev/urandom > "$tmp/bad.dmg"
  if "$REPO_ROOT/scripts/verify-dmg.sh" "$tmp/bad.dmg" --adhoc >/dev/null 2>&1; then
    rm -rf "$tmp"; return 1
  fi
  rm -rf "$tmp"
}

# ---- notarization / credentials / versions (fakes only, never Apple) ----
FAKES="$REPO_ROOT/scripts/tests/fakes"

# Run release-mac.sh against the fakes on a copy of the prebuilt app.
# Args: status [extra release-mac.sh args...]. Sets FAKE_LOG_FILE, ERR_FILE, FAKE_TMP, RC.
run_fake_release() {
  local status="$1" tmp key
  shift
  tmp="$(mktemp -d)"
  key="$tmp/AuthKey_FAKEKEY.p8"
  : > "$key"
  cp -R "$BUILT_APP" "$tmp/Lutik.app"
  FAKE_LOG_FILE="$tmp/fake.log"; ERR_FILE="$tmp/err.txt"
  : > "$FAKE_LOG_FILE"
  RC=0
  FAKE_NOTARY_STATUS="$status" FAKE_LOG="$FAKE_LOG_FILE" \
    NOTARYTOOL="$FAKES/notarytool" STAPLER="$FAKES/stapler" \
    ASC_KEY_ID=FAKEKEY ASC_ISSUER_ID=fake-issuer ASC_KEY_PATH="$key" \
    "$REPO_ROOT/scripts/release-mac.sh" --version 0.0.1 --sign adhoc --notarize \
    --app "$tmp/Lutik.app" "$@" >/dev/null 2>"$ERR_FILE" || RC=$?
  unregister_tree "$tmp/Lutik.app"
  rm -rf "$tmp/Lutik.app"
  FAKE_TMP="$tmp"
}

test_missing_credentials_fails_fast() {
  local start rc=0 err
  err="$(mktemp)"
  start=$SECONDS
  env -u ASC_KEY_ID -u ASC_ISSUER_ID -u ASC_KEY_PATH \
    "$REPO_ROOT/scripts/release-mac.sh" --version 0.0.1 --sign developer-id >/dev/null 2>"$err" || rc=$?
  [ "$rc" -ne 0 ]
  [ $((SECONDS - start)) -lt 5 ]
  grep -q ASC_KEY_ID "$err"
  rm -f "$err"
}

test_missing_key_file_fails_fast() {
  local rc=0 err
  err="$(mktemp)"
  ASC_KEY_ID=FAKEKEY ASC_ISSUER_ID=fake-issuer ASC_KEY_PATH=/nonexistent/AuthKey.p8 \
    "$REPO_ROOT/scripts/release-mac.sh" --version 0.0.1 --sign developer-id >/dev/null 2>"$err" || rc=$?
  [ "$rc" -ne 0 ]
  grep -qi 'key file' "$err"
  rm -f "$err"
}

test_bad_app_keeps_previous_dmg() {
  # Input validation must happen before outputs are cleaned.
  local before rc=0
  [ -f "$DMG" ]
  before="$(shasum -a 256 "$DMG")"
  "$REPO_ROOT/scripts/release-mac.sh" --version 0.0.1 --app /nonexistent/Lutik.app >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ]
  [ "$(shasum -a 256 "$DMG")" = "$before" ]
}

test_notarize_invalid_fails() {
  run_fake_release Invalid
  [ "$RC" -ne 0 ]
  grep -q 'FAKE NOTARY LOG' "$ERR_FILE"
  [ ! -e "$DMG" ]
  [ ! -e "$DMG.sha256" ]
  rm -rf "$FAKE_TMP"
}

test_notarize_accepted_staples_twice() {
  run_fake_release Accepted
  [ "$RC" -eq 0 ]
  [ "$(grep -c '^notarytool submit ' "$FAKE_LOG_FILE")" -eq 2 ]
  [ "$(grep -c '^stapler staple ' "$FAKE_LOG_FILE")" -eq 2 ]
  grep '^notarytool submit ' "$FAKE_LOG_FILE" | sed -n 1p | grep -q '\.zip '
  grep '^notarytool submit ' "$FAKE_LOG_FILE" | sed -n 2p | grep -q 'Lutik\.dmg '
  grep -q -- '--wait' "$FAKE_LOG_FILE"
  grep -q -- '--timeout 60m' "$FAKE_LOG_FILE"
  [ -f "$DMG" ]
  rm -rf "$FAKE_TMP"
}

test_rerun_overwrites() {
  run_fake_release Accepted
  [ "$RC" -eq 0 ]
  rm -rf "$FAKE_TMP"
  run_fake_release Accepted
  [ "$RC" -eq 0 ]
  rm -rf "$FAKE_TMP"
}

test_notarize_invalid_nonzero_exit_prints_log() {
  # submit --wait may exit non-zero for Invalid; the log must still be fetched.
  FAKE_NOTARY_EXIT_NONZERO=1 run_fake_release Invalid
  [ "$RC" -ne 0 ]
  grep -q 'FAKE NOTARY LOG' "$ERR_FILE"
  grep -q '^notarytool log fake-submission-id' "$FAKE_LOG_FILE"
  rm -rf "$FAKE_TMP"
}

test_notarize_dmg_invalid_removes_partial_dmg() {
  # The zip is accepted; only the DMG is Invalid. The built DMG must be cleaned up.
  FAKE_NOTARY_FAIL_ON=dmg run_fake_release Accepted
  [ "$RC" -ne 0 ]
  [ "$(grep -c '^notarytool submit ' "$FAKE_LOG_FILE")" -eq 2 ]
  grep -q 'FAKE NOTARY LOG' "$ERR_FILE"
  [ ! -e "$DMG" ]
  [ ! -e "$DMG.sha256" ]
  rm -rf "$FAKE_TMP"
}

test_developer_id_no_identity_fails_fast() {
  local tmp rc=0 start
  tmp="$(mktemp -d)"; : > "$tmp/key.p8"
  start=$SECONDS
  FAKE_SECURITY_IDENTITY=none SECURITY="$FAKES/security" \
    ASC_KEY_ID=FAKEKEY ASC_ISSUER_ID=fake-issuer ASC_KEY_PATH="$tmp/key.p8" \
    "$REPO_ROOT/scripts/release-mac.sh" --version 0.0.1 --sign developer-id >/dev/null 2>"$tmp/err" || rc=$?
  [ "$rc" -ne 0 ]
  [ $((SECONDS - start)) -lt 5 ]
  grep -q 'Developer ID Application' "$tmp/err"
  rm -rf "$tmp"
}

test_export_plist_manual_signing() {
  local plist="$REPO_ROOT/scripts/export/DeveloperID.plist" v
  plutil -lint "$plist" >/dev/null
  for v in "method:developer-id" "teamID:Q42GSJXJKF" "signingStyle:manual" \
           "signingCertificate:Developer ID Application" "destination:export"; do
    [ "$(/usr/libexec/PlistBuddy -c "Print :${v%%:*}" "$plist")" = "${v#*:}" ]
  done
}

# A throwaway copy of release-mac.sh (+ lib/, export/) under $1/repo plus a fake diskutil ($1/diskutil, logs
# argv, writes the DMG for `image create from`): fake runs then write dist/ and build/ under $1/repo, never the
# real dist/Lutik.dmg or build/ (release-mac.sh rm -rf's build/ before archiving).
rm_fake_repo() {
  local tmp="$1"
  mkdir -p "$tmp/repo/scripts" "$tmp/bin"
  cp -R "$REPO_ROOT/scripts/release-mac.sh" "$REPO_ROOT/scripts/lib" "$REPO_ROOT/scripts/export" "$tmp/repo/scripts/"
  # Fake xcodegen first in PATH: the real xcodegen never runs from the shared external volume (lsregister hangs).
  ln -s "$FAKES/xcodegen" "$tmp/bin/xcodegen"
  cat > "$tmp/diskutil" <<'FAKE'
#!/bin/bash
printf 'diskutil %s\n' "$*" >> "$FAKE_LOG"
[ "$1 $2 $3" = "image create from" ] || exit 2
for a in "$@"; do d="$a"; done
echo fake > "$d"
FAKE
  chmod +x "$tmp/diskutil"
}

test_developer_id_uses_manual_signing() {
  # Fake xcodebuild/codesign/notarytool/diskutil: nothing real is signed or sent; dist/ and build/ are a temp copy's.
  local tmp log
  tmp="$(mktemp -d)"; : > "$tmp/key.p8"; log="$tmp/fake.log"; : > "$log"
  rm_fake_repo "$tmp"
  PATH="$tmp/bin:$PATH" FAKE_LOG="$log" XCODEBUILD="$FAKES/xcodebuild" CODESIGN="$FAKES/codesign" \
    DISKUTIL="$tmp/diskutil" SECURITY="$FAKES/security" NOTARYTOOL="$FAKES/notarytool" STAPLER="$FAKES/stapler" \
    ASC_KEY_ID=FAKEKEY ASC_ISSUER_ID=fake-issuer ASC_KEY_PATH="$tmp/key.p8" BUILD_NUMBER=1 \
    "$tmp/repo/scripts/release-mac.sh" --version 0.0.1 --sign developer-id >/dev/null 2>"$tmp/err"
  [ -f "$tmp/repo/dist/Lutik.dmg" ]
  grep -q "^diskutil image create from .* $tmp/repo/dist/Lutik.dmg\$" "$log"
  # The DMG ships the Sparkle build (KernirMacDirect); the App Store keeps KernirMac.
  grep '^xcodebuild archive' "$log" | grep -Eq -- '-scheme KernirMacDirect( |$)'
  grep '^xcodebuild archive' "$log" | grep -q 'CODE_SIGN_STYLE=Manual'
  grep '^xcodebuild archive' "$log" | grep -q 'CODE_SIGN_IDENTITY=Developer ID Application'
  grep '^xcodebuild archive' "$log" | grep -q 'DEVELOPMENT_TEAM=Q42GSJXJKF'
  grep -q '^xcodebuild -exportArchive' "$log"
  if grep '^xcodebuild' "$log" | grep -q -- '-allowProvisioningUpdates'; then
    echo "unexpected -allowProvisioningUpdates in xcodebuild argv" >&2; return 1
  fi
  if grep '^xcodebuild' "$log" | grep -q -- '-authenticationKey'; then
    echo "unexpected -authenticationKey in xcodebuild argv" >&2; return 1
  fi
  # DMG is signed with the resolved SHA-1 and a timestamp.
  grep '^codesign' "$log" | grep -q -- '--sign 0123456789ABCDEF0123456789ABCDEF01234567 --timestamp'
  [ "$(grep -c '^stapler staple ' "$log")" -eq 2 ]
  rm -rf "$tmp"
}

test_release_mac_archives_direct_scheme() {
  # Both signing modes archive KernirMacDirect (the Sparkle build), never KernirMac. All tools are fakes;
  # dist/ and build/ are a temp copy's (rm_fake_repo), never the real ones.
  local tmp rc=0 mode
  tmp="$(mktemp -d)"; : > "$tmp/key.p8"
  rm_fake_repo "$tmp"
  for mode in adhoc developer-id; do
    : > "$tmp/$mode.log"
    PATH="$tmp/bin:$PATH" FAKE_LOG="$tmp/$mode.log" XCODEBUILD="$FAKES/xcodebuild" CODESIGN="$FAKES/codesign" \
      DISKUTIL="$tmp/diskutil" SECURITY="$FAKES/security" NOTARYTOOL="$FAKES/notarytool" STAPLER="$FAKES/stapler" \
      ASC_KEY_ID=FAKEKEY ASC_ISSUER_ID=fake-issuer ASC_KEY_PATH="$tmp/key.p8" BUILD_NUMBER=1 \
      "$tmp/repo/scripts/release-mac.sh" --version 0.0.1 --sign "$mode" --no-notarize >/dev/null 2>"$tmp/err" || rc=$?
    [ "$rc" -eq 0 ] || break
  done
  if [ "$rc" -ne 0 ]; then cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; fi
  for mode in adhoc developer-id; do
    [ "$(grep -c '^xcodebuild archive' "$tmp/$mode.log")" -eq 1 ] || { echo "$mode: archive count" >&2; rm -rf "$tmp"; return 1; }
    grep '^xcodebuild archive' "$tmp/$mode.log" | grep -Eq -- '-scheme KernirMacDirect( |$)' \
      || { echo "$mode: not KernirMacDirect: $(grep '^xcodebuild archive' "$tmp/$mode.log")" >&2; rm -rf "$tmp"; return 1; }
  done
  rm -rf "$tmp"
}

test_release_mac_adhoc_archive_has_no_hardened_runtime() {
  # An ad hoc app with the hardened runtime dies at launch: library validation refuses the embedded
  # Sparkle.framework ("different Team IDs"; ad hoc code has no Team ID). Ad hoc archives turn the runtime off;
  # Developer ID archives keep the project's ENABLE_HARDENED_RUNTIME=YES (notarization needs it). Fakes only.
  local tmp rc=0 mode
  tmp="$(mktemp -d)"; : > "$tmp/key.p8"
  rm_fake_repo "$tmp"
  for mode in adhoc developer-id; do
    : > "$tmp/$mode.log"
    PATH="$tmp/bin:$PATH" FAKE_LOG="$tmp/$mode.log" XCODEBUILD="$FAKES/xcodebuild" CODESIGN="$FAKES/codesign" \
      DISKUTIL="$tmp/diskutil" SECURITY="$FAKES/security" NOTARYTOOL="$FAKES/notarytool" STAPLER="$FAKES/stapler" \
      ASC_KEY_ID=FAKEKEY ASC_ISSUER_ID=fake-issuer ASC_KEY_PATH="$tmp/key.p8" BUILD_NUMBER=1 \
      "$tmp/repo/scripts/release-mac.sh" --version 0.0.1 --sign "$mode" --no-notarize >/dev/null 2>"$tmp/err" || rc=$?
    [ "$rc" -eq 0 ] || break
  done
  if [ "$rc" -ne 0 ]; then cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; fi
  grep '^xcodebuild archive' "$tmp/adhoc.log" | grep -Eq -- '(^| )ENABLE_HARDENED_RUNTIME=NO( |$)' \
    || { echo "adhoc archive keeps the hardened runtime: $(grep '^xcodebuild archive' "$tmp/adhoc.log")" >&2; rm -rf "$tmp"; return 1; }
  if grep '^xcodebuild' "$tmp/developer-id.log" | grep -q 'ENABLE_HARDENED_RUNTIME'; then
    echo "developer-id overrides ENABLE_HARDENED_RUNTIME" >&2; rm -rf "$tmp"; return 1
  fi
  rm -rf "$tmp"
}

test_common_defines_direct_scheme_and_sparkle_key() {
  (
    # shellcheck source=/dev/null
    . "$REPO_ROOT/scripts/lib/common.sh"
    [ "$SCHEME_MAC" = KernirMac ]
    [ "$SCHEME_MAC_DIRECT" = KernirMacDirect ]
    [ "$SPARKLE_PUBLIC_ED_KEY" = "vJdp70QBs9JbG4bPANYanyh3X9YebmH7KoFcovzTvZE=" ]
    [ "$SPARKLE_FEED_URL" = "https://lutik.io/appcast.xml" ]
  )
  # The committed Direct Info.plist carries the same key (one owner key, two places that must agree).
  [ "$(plutil -extract SUPublicEDKey raw -o - "$REPO_ROOT/App/macOSDirect/Info.plist")" = "vJdp70QBs9JbG4bPANYanyh3X9YebmH7KoFcovzTvZE=" ]
}

# verify-dmg's Developer ID check against fakes. Real `codesign -dv` prints no Authority= lines (only -dvv
# and up do); the fake codesign mimics that, so a regression to plain -dv fails here.
# The fixture is a valid KernirMacDirect app: Sparkle.framework with both XPC services, the SU* keys and the
# mach-lookup entitlements. VD_MUTATE (a bash snippet, eval'd with $APP, $ENTS and $TMP set) breaks one thing.
run_fake_verify_dmg() {
  local tmp="$1" ; shift
  local APP="$tmp/mnt/Lutik.app" ENTS="$tmp/ents.plist" TMP="$tmp" sp
  mkdir -p "$APP/Contents/PlugIns/Ext.appex/Contents"
  for p in "$APP" "$APP/Contents/PlugIns/Ext.appex"; do
    /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string 1.0" "$p/Contents/Info.plist" >/dev/null
  done
  plutil -insert CFBundleIdentifier -string com.kernir.app "$APP/Contents/Info.plist"
  plutil -insert SUPublicEDKey -string "vJdp70QBs9JbG4bPANYanyh3X9YebmH7KoFcovzTvZE=" "$APP/Contents/Info.plist"
  plutil -insert SUFeedURL -string "https://lutik.io/appcast.xml" "$APP/Contents/Info.plist"
  plutil -insert SUEnableSystemProfiling -bool false "$APP/Contents/Info.plist"
  plutil -insert SUAutomaticallyUpdate -bool false "$APP/Contents/Info.plist"
  plutil -insert SUAllowsAutomaticUpdates -bool false "$APP/Contents/Info.plist"
  plutil -insert SUScheduledCheckInterval -integer 86400 "$APP/Contents/Info.plist"
  plutil -insert SUEnableAutomaticChecks -bool true "$APP/Contents/Info.plist"
  plutil -insert SUEnableInstallerLauncherService -bool true "$APP/Contents/Info.plist"
  plutil -insert SUEnableDownloaderService -bool true "$APP/Contents/Info.plist"
  sp="$APP/Contents/Frameworks/Sparkle.framework"
  mkdir -p "$sp/Versions/B/XPCServices/Downloader.xpc/Contents" "$sp/Versions/B/XPCServices/Installer.xpc/Contents"
  mkdir -p "$sp/Versions/B/Updater.app/Contents"
  : > "$sp/Versions/B/Autoupdate"
  ln -s B "$sp/Versions/Current"
  ln -s Versions/Current/XPCServices "$sp/XPCServices"
  cat > "$ENTS" <<'PL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.app-sandbox</key><true/>
<key>com.apple.security.files.user-selected.read-write</key><true/>
<key>com.apple.security.temporary-exception.mach-lookup.global-name</key>
<array><string>com.kernir.app-spks</string><string>com.kernir.app-spki</string></array>
</dict></plist>
PL
  eval "${VD_MUTATE:-}"
  : > "$tmp/fake.dmg"
  # verify stays on hdiutil (diskutil image has no checksum verify); attach/eject go through diskutil image.
  cat > "$tmp/hdiutil" <<'FAKE'
#!/bin/bash
printf 'hdiutil %s\n' "$*" >> "${FAKE_LOG:-/dev/null}"
exit 0
FAKE
  cat > "$tmp/diskutil" <<'FAKE'
#!/bin/bash
printf 'diskutil %s\n' "$*" >> "${FAKE_LOG:-/dev/null}"
if [ "$1" = image ] && [ "$2" = attach ]; then
  shift 2
  while [ "$#" -gt 1 ]; do [ "$1" = --mountPoint ] && mp="$2"; shift; done
  cp -R "$FAKE_MNT_SRC/." "$mp/"
fi
exit 0
FAKE
  printf '#!/bin/bash\nexit 0\n' > "$tmp/spctl"
  cat > "$tmp/lsregister" <<'FAKE'
#!/bin/bash
printf 'lsregister %s\n' "$*" >> "${FAKE_LOG:-/dev/null}"
FAKE
  chmod +x "$tmp/hdiutil" "$tmp/diskutil" "$tmp/spctl" "$tmp/lsregister"
  local adhoc=""
  case " $* " in *" --adhoc "*) adhoc=1 ;; esac
  FAKE_CODESIGN_ADHOC="$adhoc" FAKE_MNT_SRC="$tmp/mnt" HDIUTIL="$tmp/hdiutil" DISKUTIL="$tmp/diskutil" SPCTL="$tmp/spctl" STAPLER="$FAKES/stapler" \
    LSREGISTER="$tmp/lsregister" \
    CODESIGN="$FAKES/codesign" FAKE_LOG="$tmp/fake.log" FAKE_CODESIGN_ENTITLEMENTS="$ENTS" \
    "$REPO_ROOT/scripts/verify-dmg.sh" "$tmp/fake.dmg" "$@" >/dev/null 2>"$tmp/err"
}

test_verify_dmg_sparkle_checks_pass() {
  local tmp rc=0 x
  tmp="$(mktemp -d)"
  run_fake_verify_dmg "$tmp" --adhoc || rc=$?
  if [ "$rc" -ne 0 ]; then cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; fi
  for x in "Sparkle.framework" "Downloader.xpc" "Installer.xpc" "no com.apple.security.network" "mach-lookup" \
           "SUPublicEDKey" "SUFeedURL" "SUEnableSystemProfiling" "SUAutomaticallyUpdate" "SUAllowsAutomaticUpdates" "SUScheduledCheckInterval" \
           "SUEnableAutomaticChecks" "SUEnableInstallerLauncherService" "SUEnableDownloaderService" "CFBundleIdentifier"; do
    grep '^\[verify-dmg.sh\] ok: ' "$tmp/err" | grep -qF "$x" || { echo "no ok line for $x" >&2; cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; }
  done
  # The framework and both XPC services are verified one by one with --strict and without --deep.
  for x in "Sparkle.framework" "Downloader.xpc" "Installer.xpc"; do
    grep -E "^codesign --verify --strict [^ ]*/$x\$" "$tmp/fake.log" >/dev/null \
      || { echo "no strict verify of $x" >&2; cat "$tmp/fake.log" >&2; rm -rf "$tmp"; return 1; }
  done
  if grep '^codesign --verify' "$tmp/fake.log" | grep -E 'Sparkle|\.xpc' | grep -q -- '--deep'; then
    echo "Sparkle parts verified with --deep" >&2; rm -rf "$tmp"; return 1
  fi
  rm -rf "$tmp"
}

# Each case: "label|expected FAIL text|VD_MUTATE snippet|FAKE_CODESIGN_VERIFY_FAIL suffix". Every one must fail verify-dmg.
vd_expect_violations() {
  local c label want mut vfail tmp rc bad=0
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    IFS='|' read -r label want mut vfail <<<"$c"
    tmp="$(mktemp -d)"; rc=0
    VD_MUTATE="$mut" FAKE_CODESIGN_VERIFY_FAIL="$vfail" run_fake_verify_dmg "$tmp" --adhoc || rc=$?
    if [ "$rc" -eq 0 ]; then
      echo "$label: verify-dmg passed" >&2; bad=1
    elif ! grep '^\[verify-dmg.sh\] FAIL: ' "$tmp/err" | grep -qF -- "$want"; then
      echo "$label: no FAIL line with '$want'" >&2; cat "$tmp/err" >&2; bad=1
    fi
    rm -rf "$tmp"
  done
  [ "$bad" -eq 0 ]
}

test_verify_dmg_rejects_sparkle_bundle_violations() {
  vd_expect_violations <<'CASES'
no framework|Sparkle.framework|rm -rf "$APP/Contents/Frameworks/Sparkle.framework"|
no Downloader|Downloader.xpc|rm -rf "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc"|
no Installer|Installer.xpc|rm -rf "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc"|
framework signature|Sparkle.framework||/Sparkle.framework
Downloader signature|Downloader.xpc||/Downloader.xpc
Installer signature|Installer.xpc||/Installer.xpc
CASES
}

test_verify_dmg_rejects_entitlement_violations() {
  local ml='com\.apple\.security\.temporary-exception\.mach-lookup\.global-name'
  vd_expect_violations <<CASES
network.client|com.apple.security.network.client|plutil -insert 'com\.apple\.security\.network\.client' -bool true "\$ENTS"|
network.server|com.apple.security.network.server|plutil -insert 'com\.apple\.security\.network\.server' -bool true "\$ENTS"|
no mach-lookup|mach-lookup|plutil -remove '$ml' "\$ENTS"|
extra mach-lookup|mach-lookup|plutil -insert '$ml.2' -string com.apple.other "\$ENTS"|
one mach-lookup|mach-lookup|plutil -remove '$ml.1' "\$ENTS"|
other bundle id|mach-lookup|plutil -replace '$ml' -json '["com.other.app-spks","com.other.app-spki"]' "\$ENTS"|
mach-lookup string|mach-lookup|plutil -replace '$ml' -string com.kernir.app-spks "\$ENTS"|
CASES
}

test_verify_dmg_rejects_sparkle_plist_violations() {
  local info='"$APP/Contents/Info.plist"'
  vd_expect_violations <<CASES
other key|SUPublicEDKey|plutil -replace SUPublicEDKey -string AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA= $info|
no key|SUPublicEDKey|plutil -remove SUPublicEDKey $info|
other feed|SUFeedURL|plutil -replace SUFeedURL -string https://example.com/appcast.xml $info|
http feed|SUFeedURL|plutil -replace SUFeedURL -string http://lutik.io/appcast.xml $info|
profiling on|SUEnableSystemProfiling|plutil -replace SUEnableSystemProfiling -bool true $info|
profiling missing|SUEnableSystemProfiling|plutil -remove SUEnableSystemProfiling $info|
auto update on|SUAutomaticallyUpdate|plutil -replace SUAutomaticallyUpdate -bool true $info|
auto update string|SUAutomaticallyUpdate|plutil -replace SUAutomaticallyUpdate -string NO $info|
auto install allowed|SUAllowsAutomaticUpdates|plutil -replace SUAllowsAutomaticUpdates -bool true $info|
auto install missing|SUAllowsAutomaticUpdates|plutil -remove SUAllowsAutomaticUpdates $info|
auto install string|SUAllowsAutomaticUpdates|plutil -replace SUAllowsAutomaticUpdates -string NO $info|
interval hourly|SUScheduledCheckInterval|plutil -replace SUScheduledCheckInterval -integer 3600 $info|
interval string|SUScheduledCheckInterval|plutil -replace SUScheduledCheckInterval -string 86400 $info|
installer service off|SUEnableInstallerLauncherService|plutil -replace SUEnableInstallerLauncherService -bool false $info|
installer service missing|SUEnableInstallerLauncherService|plutil -remove SUEnableInstallerLauncherService $info|
installer service string|SUEnableInstallerLauncherService|plutil -replace SUEnableInstallerLauncherService -string YES $info|
downloader service off|SUEnableDownloaderService|plutil -replace SUEnableDownloaderService -bool false $info|
downloader service missing|SUEnableDownloaderService|plutil -remove SUEnableDownloaderService $info|
downloader service string|SUEnableDownloaderService|plutil -replace SUEnableDownloaderService -string YES $info|
auto checks off|SUEnableAutomaticChecks|plutil -replace SUEnableAutomaticChecks -bool false $info|
auto checks missing|SUEnableAutomaticChecks|plutil -remove SUEnableAutomaticChecks $info|
auto checks integer|SUEnableAutomaticChecks|plutil -replace SUEnableAutomaticChecks -integer 1 $info|
CASES
}

test_verify_dmg_rejects_other_bundle_id() {
  # The -spks/-spki names derive from CFBundleIdentifier, so a wrong id with matching names must still fail.
  local ml='com\.apple\.security\.temporary-exception\.mach-lookup\.global-name'
  local info='"$APP/Contents/Info.plist"'
  vd_expect_violations <<CASES
other bundle id|CFBundleIdentifier|plutil -replace CFBundleIdentifier -string com.other.app $info; plutil -replace '$ml' -json '["com.other.app-spks","com.other.app-spki"]' "\$ENTS"|
no bundle id|CFBundleIdentifier|plutil -remove CFBundleIdentifier $info|
CASES
}

test_verify_dmg_uses_diskutil_image_attach_and_eject() {
  # attach/detach go through diskutil image + eject; only the checksum verify stays on hdiutil.
  local tmp rc=0 mnt
  tmp="$(mktemp -d)"
  run_fake_verify_dmg "$tmp" || rc=$?
  if [ "$rc" -ne 0 ]; then cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; fi
  grep -q '^hdiutil verify ' "$tmp/fake.log"
  grep -Eq '^diskutil image attach --readOnly --nobrowse --mountPoint [^ ]+ .*fake\.dmg$' "$tmp/fake.log"
  mnt="$(sed -n 's/^diskutil image attach --readOnly --nobrowse --mountPoint \([^ ]*\) .*/\1/p' "$tmp/fake.log" | head -n 1)"
  grep -q "^diskutil eject $mnt\$" "$tmp/fake.log"
  if grep -Eq '^hdiutil (attach|detach)' "$tmp/fake.log"; then rm -rf "$tmp"; return 1; fi
  # The mounted app and Sparkle's nested Updater.app leave Launch Services before the eject.
  grep -E "lsregister -u $mnt/Lutik.app\$|lsregister -u $mnt/Lutik.app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app\$|diskutil eject $mnt\$" "$tmp/fake.log" \
    | sed "s|$mnt|MNT|" > "$tmp/order"
  grep -qx 'lsregister -u MNT/Lutik.app' "$tmp/order" || { cat "$tmp/fake.log" >&2; rm -rf "$tmp"; return 1; }
  grep -qx 'lsregister -u MNT/Lutik.app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app' "$tmp/order" \
    || { cat "$tmp/fake.log" >&2; rm -rf "$tmp"; return 1; }
  [ "$(tail -n 1 "$tmp/order")" = "diskutil eject MNT" ] || { cat "$tmp/fake.log" >&2; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

test_release_mac_creates_dmg_with_diskutil_image() {
  # Fake diskutil records argv and writes the destination file; dist/ is a temp copy's (rm_fake_repo), never the real one.
  local tmp rc=0
  tmp="$(mktemp -d)"
  rm_fake_repo "$tmp"
  mkdir -p "$tmp/Lutik.app/Contents"
  PATH="$tmp/bin:$PATH" FAKE_LOG="$tmp/fake.log" DISKUTIL="$tmp/diskutil" CODESIGN="$FAKES/codesign" \
    "$tmp/repo/scripts/release-mac.sh" --version 9.8.7 --sign adhoc --app "$tmp/Lutik.app" >/dev/null 2>"$tmp/err" || rc=$?
  if [ "$rc" -ne 0 ]; then cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; fi
  [ -f "$tmp/repo/dist/Lutik.dmg" ] || { echo "no DMG in the temp repo" >&2; rm -rf "$tmp"; return 1; }
  grep -Eq "^diskutil image create from --format UDZO --volname Lutik 9\\.8\\.7 [^ ]+ $tmp/repo/dist/Lutik\\.dmg\$" "$tmp/fake.log" \
    || { cat "$tmp/fake.log" >&2; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

test_verify_dmg_adhoc_rejects_hardened_runtime() {
  # --adhoc: an app signed ad hoc with the hardened runtime cannot load Sparkle.framework (library validation),
  # so verify-dmg fails it without launching anything. The fake prints ad hoc flags (0x2(adhoc)) by default.
  local tmp rc=0
  tmp="$(mktemp -d)"
  FAKE_CODESIGN_FLAGS='0x10002(adhoc,runtime)' FAKE_CODESIGN_FLAGS_SUFFIX=/Lutik.app run_fake_verify_dmg "$tmp" --adhoc || rc=$?
  if [ "$rc" -eq 0 ]; then echo "verify-dmg passed an ad hoc app with the hardened runtime" >&2; rm -rf "$tmp"; return 1; fi
  grep '^\[verify-dmg.sh\] FAIL: ' "$tmp/err" | grep -qi 'hardened runtime' \
    || { echo "no hardened runtime FAIL line" >&2; cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; }
  grep -E '^codesign -dv+ [^ ]*/Lutik\.app$' "$tmp/fake.log" >/dev/null \
    || { echo "app flags not read" >&2; cat "$tmp/fake.log" >&2; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  # Without the runtime flag the ad hoc app passes, and says so.
  tmp="$(mktemp -d)"; rc=0
  run_fake_verify_dmg "$tmp" --adhoc || rc=$?
  if [ "$rc" -ne 0 ]; then cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; fi
  grep '^\[verify-dmg.sh\] ok: ' "$tmp/err" | grep -qi 'no hardened runtime' \
    || { echo "no ok line for the ad hoc runtime check" >&2; cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

test_verify_dmg_developer_id_reads_authority() {
  local tmp rc=0
  tmp="$(mktemp -d)"
  run_fake_verify_dmg "$tmp" || rc=$?
  if [ "$rc" -ne 0 ]; then cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; fi
  grep -q 'ok: Developer ID authority' "$tmp/err"
  # Authority lines are only available from -dvv up.
  grep '^codesign -dv' "$tmp/fake.log" | grep -q -- '-dvv'
  rm -rf "$tmp"
}

test_verify_dmg_sparkle_components_developer_id() {
  # Without --adhoc, Sparkle.framework and both XPC services each need a Developer ID authority ($TEAM_ID),
  # the hardened runtime and a secure timestamp (codesign -dvv per bundle).
  local tmp rc=0 x part bad
  tmp="$(mktemp -d)"
  run_fake_verify_dmg "$tmp" || rc=$?
  if [ "$rc" -ne 0 ]; then cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; fi
  for x in "Sparkle.framework" "Downloader.xpc" "Installer.xpc" "Autoupdate" "Updater.app"; do
    grep -E "^codesign -dvv [^ ]*/$x\$" "$tmp/fake.log" >/dev/null \
      || { echo "no codesign -dvv of $x" >&2; cat "$tmp/fake.log" >&2; rm -rf "$tmp"; return 1; }
    grep '^\[verify-dmg.sh\] ok: ' "$tmp/err" | grep -F "$x" | grep -qF 'Developer ID' \
      || { echo "no Developer ID ok line for $x" >&2; cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; }
  done
  rm -rf "$tmp"
  for part in /Sparkle.framework /Downloader.xpc /Installer.xpc /Autoupdate /Updater.app; do
    for bad in authority runtime timestamp; do
      tmp="$(mktemp -d)"; rc=0
      FAKE_CODESIGN_BAD_SUFFIX="$part" FAKE_CODESIGN_BAD="$bad" run_fake_verify_dmg "$tmp" || rc=$?
      if [ "$rc" -eq 0 ]; then echo "$part $bad: verify-dmg passed" >&2; rm -rf "$tmp"; return 1; fi
      grep '^\[verify-dmg.sh\] FAIL: ' "$tmp/err" | grep -F "${part#/}" | grep -qi "$bad" \
        || { echo "$part $bad: no FAIL line" >&2; cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; }
      rm -rf "$tmp"
    done
  done
  # A missing Autoupdate or Updater.app fails.
  for part in Autoupdate Updater.app; do
    tmp="$(mktemp -d)"; rc=0
    VD_MUTATE="rm -rf \"\$APP/Contents/Frameworks/Sparkle.framework/Versions/B/$part\"" run_fake_verify_dmg "$tmp" || rc=$?
    if [ "$rc" -eq 0 ]; then echo "$part missing: verify-dmg passed" >&2; rm -rf "$tmp"; return 1; fi
    grep '^\[verify-dmg.sh\] FAIL: ' "$tmp/err" | grep -F "$part" | grep -q missing \
      || { echo "$part missing: no FAIL line" >&2; cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; }
    rm -rf "$tmp"
  done
  # --adhoc skips the Developer ID checks.
  tmp="$(mktemp -d)"; rc=0
  FAKE_CODESIGN_BAD_SUFFIX=/Installer.xpc FAKE_CODESIGN_BAD=authority run_fake_verify_dmg "$tmp" --adhoc || rc=$?
  if [ "$rc" -ne 0 ]; then cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; fi
  rm -rf "$tmp"
}

test_verify_dmg_rejects_wrong_authority() {
  local tmp rc=0
  tmp="$(mktemp -d)"
  FAKE_CODESIGN_AUTHORITY="Apple Development: Someone (ABCDE12345)" run_fake_verify_dmg "$tmp" || rc=$?
  [ "$rc" -ne 0 ] || { rm -rf "$tmp"; return 1; }
  grep -q 'not signed by Developer ID Application' "$tmp/err" || { cat "$tmp/err" >&2; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

test_fake_codesign_authority_needs_dvv() {
  [ -z "$("$FAKES/codesign" -dv /x 2>&1 | grep '^Authority=' || true)" ]
  [ -z "$("$FAKES/codesign" -d -v /x 2>&1 | grep '^Authority=' || true)" ]
  # Capture first: grep -q exits at the first match, and a later echo of the fake
  # then dies of SIGPIPE, failing the pipeline under pipefail (seen on a test machine).
  local out
  out="$("$FAKES/codesign" -dvv /x 2>&1)"
  grep -q '^Authority=Developer ID Application' <<<"$out"
  out="$("$FAKES/codesign" --verbose=2 -d /x 2>&1)"
  grep -q '^Authority=' <<<"$out"
}

# Unregister every .app/.appex under the given paths (nested Sparkle Updater.app too) with the release helper.
unregister_tree() {
  # shellcheck source=/dev/null
  ( . "$REPO_ROOT/scripts/lib/common.sh"; unregister_apps_under "$@" )
}

# Count registered Launch Services paths under build/ or dist/ in a dump file.
count_registered() {
  grep -c -E "path:[[:space:]]+($REPO_ROOT/(build|dist))(/|[[:space:]])" "$1" || true
}

test_registered_pattern_matches() {
  # Guard against a vacuous pattern: it must match a known registered path line.
  local f; f="$(mktemp)"
  printf 'path:                       %s/build/Lutik.xcarchive/Products/Applications/Lutik.app (0xe8cc)\n' "$REPO_ROOT" > "$f"
  [ "$(count_registered "$f")" -eq 1 ]
  printf 'path:                       /elsewhere/Lutik.app (0x1)\n' > "$f"
  [ "$(count_registered "$f")" -eq 0 ]
  rm -f "$f"
}

test_unregister_apps_under_covers_both_app_names() {
  # scripts/lib/common.sh unregisters every .app under the given dirs: $APP_NAME.app (Lutik), $PROJECT_NAME.app
  # (Kernir, the pre-rename file name, still in old build folders) and any other name; missing dirs are ignored.
  local tmp log
  tmp="$(mktemp -d)"; log="$tmp/log"
  mkdir -p "$tmp/build/a/Lutik.app" "$tmp/build/b/c/Kernir.app" "$tmp/build/Other.app" "$tmp/dist/Lutik.app" \
    "$tmp/outside/Lutik.app"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$log" > "$tmp/lsregister"
  chmod +x "$tmp/lsregister"
  (
    # shellcheck source=/dev/null
    . "$REPO_ROOT/scripts/lib/common.sh"
    LSREGISTER="$tmp/lsregister"
    unregister_apps_under "$tmp/build" "$tmp/dist" "$tmp/missing"
  )
  grep -qxF -- "-u $tmp/build/a/Lutik.app" "$log"
  grep -qxF -- "-u $tmp/build/b/c/Kernir.app" "$log"
  grep -qxF -- "-u $tmp/build/Other.app" "$log"
  grep -qxF -- "-u $tmp/dist/Lutik.app" "$log"
  [ "$(wc -l < "$log" | tr -d ' ')" -eq 4 ]
  rm -rf "$tmp"
}

test_unregister_apps_under_covers_nested_bundles() {
  # Launch Services registers nested bundles on their own (a test run found Sparkle's Updater.app from a
  # KernirMacDirect archive still registered), so every .app and .appex inside an app is unregistered too,
  # a given root that is itself a bundle included; plain files named *.app and a failing lsregister are tolerated.
  local tmp log app
  tmp="$(mktemp -d)"; log="$tmp/log"
  app="$tmp/build/Archive/Applications/Lutik.app"
  mkdir -p "$app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app/Contents" \
    "$app/Contents/PlugIns/KernirQuickLook.appex/Contents" "$tmp/stage/Lutik.app/Contents/PlugIns/Thumb.appex"
  : > "$tmp/build/notabundle.app"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s"\nexit 1\n' "$log" > "$tmp/lsregister"
  chmod +x "$tmp/lsregister"
  (
    # shellcheck source=/dev/null
    . "$REPO_ROOT/scripts/lib/common.sh"
    LSREGISTER="$tmp/lsregister"
    unregister_apps_under "$tmp/build" "$tmp/stage/Lutik.app"
  )
  grep -qxF -- "-u $app" "$log"
  grep -qxF -- "-u $app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app" "$log"
  grep -qxF -- "-u $app/Contents/PlugIns/KernirQuickLook.appex" "$log"
  grep -qxF -- "-u $tmp/stage/Lutik.app" "$log"
  grep -qxF -- "-u $tmp/stage/Lutik.app/Contents/PlugIns/Thumb.appex" "$log"
  [ "$(wc -l < "$log" | tr -d ' ')" -eq 5 ]
  rm -rf "$tmp"
}

test_no_registered_leftovers() {
  # Assert first (scripts must have unregistered everything), then clean up.
  local dump n
  dump="$(mktemp)"
  "$LSREGISTER" -dump > "$dump"
  [ -s "$dump" ]
  n="$(count_registered "$dump")"
  rm -f "$dump"
  [ "$n" -eq 0 ]
  unregister_tree "$REPO_ROOT/build"
  rm -rf "$REPO_ROOT/build"
  [ -z "$(find "$REPO_ROOT/build" -name 'Lutik.app' 2>/dev/null)" ]
}
