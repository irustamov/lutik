#!/bin/bash
# shellcheck disable=SC2064  # traps expand each test's temp dir now, on purpose
# Tests for scripts/release-appcast.sh (public issue #9: one signed Sparkle appcast <item>).
# Sourced by run.sh. Fakes only: sign_update via SPARKLE_BIN, diskutil via DISKUTIL; no real mounts, no key.

AC_SCRIPT="$REPO_ROOT/scripts/release-appcast.sh"
AC_FAKES="$REPO_ROOT/scripts/tests/fakes"

# Set up $1 (a fresh temp dir): fake.dmg (some bytes), notes.txt, sparkle/sign_update (the shared fake) and a
# fake diskutil whose mounted Lutik.app is 1.2.3 build 42 (the script always reads the app; override with
# ac_fake_diskutil "$d" <version> <build>).
ac_setup() {
  local d="$1"
  mkdir -p "$d/sparkle"
  head -c 12345 /dev/zero > "$d/fake.dmg"
  printf 'Fixes a crash when opening large archives.\nFaster previews.\n' > "$d/notes.txt"
  cp "$AC_FAKES/sign_update" "$d/sparkle/sign_update"
  chmod +x "$d/sparkle/sign_update"
  ac_fake_diskutil "$d" 1.2.3 42
}

# Run the script with the fakes; stdout -> $d/out, stderr -> $d/err; AC_RC holds the exit code.
ac_run() {
  local d="$1"; shift
  AC_RC=0
  cat > "$d/lsregister" <<'FAKE'
#!/bin/bash
printf 'lsregister %s\n' "$*" >> "${FAKE_LOG:-/dev/null}"
FAKE
  chmod +x "$d/lsregister"
  SPARKLE_BIN="$d/sparkle" FAKE_LOG="$d/fake.log" TMPDIR="$d" LSREGISTER="$d/lsregister" \
    DISKUTIL="$d/diskutil" FAKE_MNT_SRC="$d/src" \
    bash "$AC_SCRIPT" "$@" >"$d/out" 2>"$d/err" || AC_RC=$?
}

test_release_appcast_help() {
  local out
  # Capture first (no pipe into grep -q: SIGPIPE under pipefail).
  out="$("$AC_SCRIPT" --help)"
  grep -qi usage <<<"$out"
}

test_release_appcast_item_fields() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --version 1.2.3 --build 42
  [ "$AC_RC" -eq 0 ] || { cat "$d/err" >&2; return 1; }
  grep -qxF -- "sign_update --account lutik $d/fake.dmg" "$d/fake.log"
  grep -q '<item>' "$d/out"
  grep -q '</item>' "$d/out"
  grep -qF '<title>Lutik 1.2.3</title>' "$d/out"
  grep -Eq '<pubDate>(Mon|Tue|Wed|Thu|Fri|Sat|Sun), [0-9]{2} (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) [0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2} \+0000</pubDate>' "$d/out"
  grep -qF '<sparkle:version>42</sparkle:version>' "$d/out"
  grep -qF '<sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>' "$d/out"
  grep -qF '<sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>' "$d/out"
  grep -qF '<description sparkle:format="plain-text"><![CDATA[Fixes a crash when opening large archives.' "$d/out"
  grep -qF 'Faster previews.]]></description>' "$d/out"
  grep -qF 'length="12345"' "$d/out"
  grep -qF 'type="application/octet-stream"' "$d/out"
  grep -qF 'sparkle:edSignature="ZmFrZVNpZ25hdHVyZUZvclRlc3RzT25seQ+/AB=="' "$d/out"
  # The reminder goes to stderr, never into the item.
  grep -q 'v1.2.3' "$d/err"
  grep -qi 'appcast.xml' "$d/err"
  if grep -qi 'publish' "$d/out"; then echo "reminder leaked to stdout" >&2; return 1; fi
}

test_release_appcast_version_specific_url() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"; ac_fake_diskutil "$d" 0.2.0 7
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --version 0.2.0 --build 7
  [ "$AC_RC" -eq 0 ] || { cat "$d/err" >&2; return 1; }
  grep -qF 'url="https://github.com/irustamov/lutik/releases/download/v0.2.0/Lutik.dmg"' "$d/out"
  if grep -q 'releases/latest' "$d/out"; then echo "releases/latest in the item" >&2; return 1; fi
}

test_release_appcast_length_mismatch_fails() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"
  FAKE_SIGN_LENGTH=999 ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --version 1.2.3 --build 42
  [ "$AC_RC" -ne 0 ] || { echo "length mismatch accepted" >&2; return 1; }
  grep -qi 'length' "$d/err"
  if grep -q '<item>' "$d/out"; then echo "item printed despite mismatch" >&2; return 1; fi
}

test_release_appcast_sign_update_failure_fails() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"
  FAKE_SIGN_FAIL=1 ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --version 1.2.3 --build 42
  [ "$AC_RC" -ne 0 ]
  if grep -q '<item>' "$d/out"; then echo "item printed despite sign_update failure" >&2; return 1; fi
  # A missing sign_update fails too.
  rm "$d/sparkle/sign_update"
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --version 1.2.3 --build 42
  [ "$AC_RC" -ne 0 ]
  grep -q 'sign_update' "$d/err"
}

test_release_appcast_missing_inputs_fail() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"
  ac_run "$d" --dmg "$d/fake.dmg" --version 1.2.3 --build 42
  [ "$AC_RC" -ne 0 ] || { echo "missing --notes accepted" >&2; return 1; }
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/nope.txt" --version 1.2.3 --build 42
  [ "$AC_RC" -ne 0 ] || { echo "missing notes file accepted" >&2; return 1; }
  : > "$d/empty.txt"
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/empty.txt" --version 1.2.3 --build 42
  [ "$AC_RC" -ne 0 ] || { echo "empty notes accepted" >&2; return 1; }
  ac_run "$d" --dmg "$d/nope.dmg" --notes "$d/notes.txt" --version 1.2.3 --build 42
  [ "$AC_RC" -ne 0 ] || { echo "missing DMG accepted" >&2; return 1; }
  grep -q 'nope.dmg' "$d/err"
  # sign_update never ran for any of these.
  [ ! -s "$d/fake.log" ]
}

test_release_appcast_default_tag_url_unchanged() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"; ac_fake_diskutil "$d" 0.2.0 7
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt"
  [ "$AC_RC" -eq 0 ] || { cat "$d/err" >&2; return 1; }
  grep -qF 'url="https://github.com/irustamov/lutik/releases/download/v0.2.0/Lutik.dmg"' "$d/out"
}

test_release_appcast_tag_option_sets_url() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"; ac_fake_diskutil "$d" 0.2.0 3500
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --tag v0.2.0-build3500
  [ "$AC_RC" -eq 0 ] || { cat "$d/err" >&2; return 1; }
  grep -qF 'url="https://github.com/irustamov/lutik/releases/download/v0.2.0-build3500/Lutik.dmg"' "$d/out"
  grep -qF '<title>Lutik 0.2.0</title>' "$d/out"
  grep -q 'v0.2.0-build3500' "$d/err"
}

test_release_appcast_tag_of_other_version_fails() {
  local d t; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"; ac_fake_diskutil "$d" 0.2.0 3500
  # v0.1.0-build1: another version; v0.2.01 and v0.2.0x: prefix of the version string only.
  for t in v0.1.0-build1 v0.2.01 v0.2.0x v0.2.1 0.2.0-build1; do
    ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --tag "$t"
    [ "$AC_RC" -eq 1 ] || { echo "tag '$t': rc $AC_RC, expected 1 (accepted or another failure)" >&2; return 1; }
    if grep -q '<item>' "$d/out"; then echo "item printed for tag '$t'" >&2; return 1; fi
  done
  grep -q -- '--tag' "$d/err"
  if [ -e "$d/fake.log" ] && grep -q '^sign_update' "$d/fake.log"; then echo "signed despite a bad tag" >&2; return 1; fi
}

test_release_appcast_explicit_default_tag_gives_default_url() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"; ac_fake_diskutil "$d" 0.2.0 7
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --tag v0.2.0
  [ "$AC_RC" -eq 0 ] || { cat "$d/err" >&2; return 1; }
  grep -qF 'url="https://github.com/irustamov/lutik/releases/download/v0.2.0/Lutik.dmg"' "$d/out"
}

test_release_appcast_tag_without_value_fails() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"; ac_fake_diskutil "$d" 0.2.0 3500
  # --tag is the last argument: no value (need_arg).
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --tag
  [ "$AC_RC" -eq 1 ] || { echo "rc $AC_RC, expected 1" >&2; return 1; }
  grep -q -- '--tag needs a value' "$d/err"
  if grep -q '<item>' "$d/out"; then echo "item printed for --tag without a value" >&2; return 1; fi
  if [ -e "$d/fake.log" ] && grep -q '^sign_update' "$d/fake.log"; then echo "signed despite --tag without a value" >&2; return 1; fi
}

test_release_appcast_invalid_tag_name_fails() {
  local d t; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"; ac_fake_diskutil "$d" 0.2.0 3500
  for t in '' 'v0.2.0 build3500' 'v0.2.0-build/3500' 'v0.2.0-' 'v0.2.0-a..b' 'v0.2.0-a.' 'v0.2.0-a.lock' 'v0.2.0-b?x' 'v0.2.0-b~1' 'v0.2.0-b"x' 'v0.2.0-b%2F'; do
    ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --tag "$t"
    [ "$AC_RC" -eq 1 ] || { echo "tag '$t': rc $AC_RC, expected 1 (accepted or another failure)" >&2; return 1; }
    if grep -q '<item>' "$d/out"; then echo "item printed for tag '$t'" >&2; return 1; fi
  done
  if [ -e "$d/fake.log" ] && grep -q '^sign_update' "$d/fake.log"; then echo "signed despite a bad tag" >&2; return 1; fi
}

test_release_appcast_bad_version_or_build_fail() {
  local d v b; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"
  for v in 1.2 1.2.3.4 v1.2.3 1.2.3-beta 0.0.0-dev '1.2.3 ' 'a.b.c' ''; do
    ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --version "$v" --build 42
    [ "$AC_RC" -ne 0 ] || { echo "bad version accepted: '$v'" >&2; return 1; }
  done
  for b in 1.2 abc -1 '4 2' ''; do
    ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --version 1.2.3 --build "$b"
    [ "$AC_RC" -ne 0 ] || { echo "bad build accepted: '$b'" >&2; return 1; }
  done
  [ ! -s "$d/fake.log" ]
}

test_release_appcast_cdata_end_in_notes_is_safe() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"
  printf 'Arrays like a[b[0]]> now work & <tags> stay text.\nAgain: ]]>]]>\n' > "$d/notes.txt"
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --version 1.2.3 --build 42
  [ "$AC_RC" -eq 0 ] || { cat "$d/err" >&2; return 1; }
  { printf '<?xml version="1.0" encoding="utf-8"?>\n<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>t</title>\n'
    cat "$d/out"; printf '</channel></rss>\n'; } > "$d/feed.xml"
  xmllint --noout "$d/feed.xml"
  # The parsed description text equals the notes exactly.
  local desc notes
  desc="$(xmllint --xpath 'string(/rss/channel/item/description)' "$d/feed.xml")"
  notes="$(cat "$d/notes.txt")"
  [ "$desc" = "$notes" ] || { printf 'description differs:\n%s\n' "$desc" >&2; return 1; }
}

test_release_appcast_item_is_valid_xml() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --version 1.2.3 --build 42
  [ "$AC_RC" -eq 0 ] || { cat "$d/err" >&2; return 1; }
  { printf '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>'
    cat "$d/out"; printf '</channel></rss>\n'; } > "$d/feed.xml"
  xmllint --noout "$d/feed.xml"
  [ "$(xmllint --xpath 'count(/rss/channel/item)' "$d/feed.xml")" = 1 ]
}

# The DMG-read path with a fake diskutil: attach (read-only, nobrowse) fills the mountpoint with a Lutik.app
# whose Info.plist carries the versions; the mountpoint is ejected on success and on failure.
ac_fake_diskutil() {
  local d="$1"
  rm -rf "$d/src"
  mkdir -p "$d/src/Lutik.app/Contents"
  /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string ${2:-3.4.5}" \
    -c "Add :CFBundleVersion string ${3:-77}" "$d/src/Lutik.app/Contents/Info.plist" >/dev/null
  cat > "$d/diskutil" <<'FAKE'
#!/bin/bash
printf 'diskutil %s\n' "$*" >> "${FAKE_LOG:-/dev/null}"
if [ "$1" = image ] && [ "$2" = attach ]; then
  shift 2
  while [ "$#" -gt 1 ]; do [ "$1" = --mountPoint ] && mp="$2"; shift; done
  cp -R "$FAKE_MNT_SRC/." "$mp/"
fi
exit 0
FAKE
  chmod +x "$d/diskutil"
}

test_release_appcast_reads_versions_from_dmg() {
  local d mp; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"; ac_fake_diskutil "$d"
  DISKUTIL="$d/diskutil" FAKE_MNT_SRC="$d/src" ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt"
  [ "$AC_RC" -eq 0 ] || { cat "$d/err" >&2; return 1; }
  grep -qF '<sparkle:shortVersionString>3.4.5</sparkle:shortVersionString>' "$d/out"
  grep -qF '<sparkle:version>77</sparkle:version>' "$d/out"
  grep -qF 'releases/download/v3.4.5/Lutik.dmg' "$d/out"
  mp="$(sed -n 's/^diskutil image attach .*--mountPoint \([^ ]*\) .*/\1/p' "$d/fake.log")"
  [ -n "$mp" ]
  grep -qE "^diskutil image attach .*--readOnly" "$d/fake.log"
  grep -qE "^diskutil image attach .*--nobrowse" "$d/fake.log"
  grep -qE "^diskutil image attach .* $d/fake.dmg\$" "$d/fake.log"
  grep -qxF "diskutil eject $mp" "$d/fake.log"
  # The mounted app leaves Launch Services before the eject.
  [ "$(grep -nxF "lsregister -u $mp/Lutik.app" "$d/fake.log" | cut -d: -f1)" -lt \
    "$(grep -nxF "diskutil eject $mp" "$d/fake.log" | cut -d: -f1)" ] 2>/dev/null || { cat "$d/fake.log" >&2; return 1; }
}

test_release_appcast_dmg_bad_version_ejects_and_fails() {
  local d mp; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"; ac_fake_diskutil "$d" 0.0.0-dev 77
  DISKUTIL="$d/diskutil" FAKE_MNT_SRC="$d/src" ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt"
  [ "$AC_RC" -ne 0 ] || { echo "dev version from DMG accepted" >&2; return 1; }
  mp="$(sed -n 's/^diskutil image attach .*--mountPoint \([^ ]*\) .*/\1/p' "$d/fake.log")"
  grep -qxF "diskutil eject $mp" "$d/fake.log"
  if grep -q '^sign_update' "$d/fake.log"; then echo "signed despite a bad version" >&2; return 1; fi
}

test_release_appcast_reads_versions_from_app() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"; ac_fake_diskutil "$d" 5.6.7 88
  # --app: no mount at all. The DISKUTIL fake logs any call, so a mount would show in fake.log.
  DISKUTIL="$d/diskutil" FAKE_MNT_SRC="$d/src" ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --app "$d/src/Lutik.app"
  [ "$AC_RC" -eq 0 ] || { cat "$d/err" >&2; return 1; }
  grep -qF '<sparkle:shortVersionString>5.6.7</sparkle:shortVersionString>' "$d/out"
  grep -qF '<sparkle:version>88</sparkle:version>' "$d/out"
  [ -s "$d/fake.log" ]
  if grep -q '^diskutil' "$d/fake.log"; then echo "--app mounted the DMG" >&2; return 1; fi
}

# --version/--build given together with --app must equal the app's CFBundleShortVersionString/CFBundleVersion.
test_release_appcast_app_version_mismatch_fails() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"; ac_fake_diskutil "$d" 5.6.7 88
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --app "$d/src/Lutik.app" --version 5.6.8 --build 88
  [ "$AC_RC" -ne 0 ] || { echo "--version != app accepted" >&2; return 1; }
  grep -q 'CFBundleShortVersionString' "$d/err" || { cat "$d/err" >&2; return 1; }
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --app "$d/src/Lutik.app" --version 5.6.7 --build 89
  [ "$AC_RC" -ne 0 ] || { echo "--build != app accepted" >&2; return 1; }
  grep -q 'CFBundleVersion' "$d/err" || { cat "$d/err" >&2; return 1; }
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --app "$d/src/Lutik.app" --version 5.6.8
  [ "$AC_RC" -ne 0 ] || { echo "--version != app (build from app) accepted" >&2; return 1; }
  if [ -e "$d/fake.log" ] && grep -q '^sign_update' "$d/fake.log"; then echo "signed despite a mismatch" >&2; return 1; fi
  # Matching values pass.
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --app "$d/src/Lutik.app" --version 5.6.7 --build 88
  [ "$AC_RC" -eq 0 ] || { cat "$d/err" >&2; return 1; }
  grep -qF '<sparkle:version>88</sparkle:version>' "$d/out"
}

# A version given on the command line is checked against the mounted app when the DMG is mounted anyway.
test_release_appcast_dmg_version_mismatch_fails() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"; ac_fake_diskutil "$d" 3.4.5 77
  DISKUTIL="$d/diskutil" FAKE_MNT_SRC="$d/src" ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --version 3.4.6
  [ "$AC_RC" -ne 0 ] || { echo "--version != DMG app accepted" >&2; return 1; }
  grep -q 'CFBundleShortVersionString' "$d/err"
  if grep -q '^sign_update' "$d/fake.log"; then echo "signed despite a mismatch" >&2; return 1; fi
}

# --version and --build both given, no --app: the DMG is still mounted and both are compared with the app.
test_release_appcast_dmg_build_mismatch_fails() {
  local d mp; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"; ac_fake_diskutil "$d" 3.4.5 77
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --version 3.4.5 --build 78
  [ "$AC_RC" -ne 0 ] || { echo "--build != DMG app accepted" >&2; return 1; }
  grep -q 'CFBundleVersion' "$d/err" || { cat "$d/err" >&2; return 1; }
  mp="$(sed -n 's/^diskutil image attach .*--mountPoint \([^ ]*\) .*/\1/p' "$d/fake.log")"
  [ -n "$mp" ] || { echo "DMG not mounted" >&2; return 1; }
  grep -qxF "diskutil eject $mp" "$d/fake.log"
  if grep -q '^sign_update' "$d/fake.log"; then echo "signed despite a mismatch" >&2; return 1; fi
  if grep -q '<item>' "$d/out"; then echo "item printed despite a mismatch" >&2; return 1; fi
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --version 3.4.6 --build 77
  [ "$AC_RC" -ne 0 ] || { echo "--version != DMG app accepted" >&2; return 1; }
  # Matching values pass (and the DMG was mounted for the check).
  : > "$d/fake.log"
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --version 3.4.5 --build 77
  [ "$AC_RC" -eq 0 ] || { cat "$d/err" >&2; return 1; }
  grep -qE '^diskutil image attach ' "$d/fake.log"
}

# Notes with XML-illegal control characters or invalid UTF-8 are refused up front (Sparkle would fail to parse
# the feed); nothing is signed and no item is printed.
test_release_appcast_rejects_bad_notes_bytes() {
  local d n; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"
  for n in '\033[1m bold' 'form\014feed' 'nul\000byte' 'bell\007' 'vt\013tab' 'us\037sep'; do
    printf "Fix $n done\n" > "$d/bad.txt"
    ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/bad.txt" --version 1.2.3 --build 42
    [ "$AC_RC" -ne 0 ] || { echo "control character accepted: $n" >&2; return 1; }
    grep -qi 'control character' "$d/err" || { cat "$d/err" >&2; return 1; }
    if grep -q '<item>' "$d/out"; then echo "item printed: $n" >&2; return 1; fi
  done
  for n in 'caf\351' '\303(' '\355\240\200'; do
    printf "Fix $n done\n" > "$d/bad.txt"
    ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/bad.txt" --version 1.2.3 --build 42
    [ "$AC_RC" -ne 0 ] || { echo "invalid UTF-8 accepted: $n" >&2; return 1; }
    grep -q 'UTF-8' "$d/err" || { cat "$d/err" >&2; return 1; }
    if grep -q '<item>' "$d/out"; then echo "item printed: $n" >&2; return 1; fi
  done
  [ ! -s "$d/fake.log" ] || { echo "signed bad notes" >&2; return 1; }
  # Tab, newline, CR and non-ASCII UTF-8 stay allowed.
  printf 'Tabs\there,\r\nCaf\303\251 \342\234\223\n' > "$d/ok.txt"
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/ok.txt" --version 1.2.3 --build 42
  [ "$AC_RC" -eq 0 ] || { cat "$d/err" >&2; return 1; }
}

# Backstop: the item is wrapped in a minimal rss/channel feed and checked with xmllint before it is printed.
test_release_appcast_xmllint_backstop() {
  local d; d="$(mktemp -d)"; trap "rm -rf '$d'" EXIT
  ac_setup "$d"
  mkdir -p "$d/bin"
  cat > "$d/bin/xmllint" <<'FAKE'
#!/bin/bash
printf 'xmllint %s\n' "$*" >> "$FAKE_LOG"
cat > "$FAKE_XML_COPY"
exit "${FAKE_XMLLINT_RC:-0}"
FAKE
  chmod +x "$d/bin/xmllint"
  PATH="$d/bin:$PATH" FAKE_XML_COPY="$d/seen.xml" FAKE_XMLLINT_RC=1 \
    ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/notes.txt" --version 1.2.3 --build 42
  [ "$AC_RC" -ne 0 ] || { echo "xmllint failure ignored" >&2; return 1; }
  grep -qi 'xml' "$d/err"
  [ ! -s "$d/out" ] || { echo "item printed despite xmllint failure" >&2; return 1; }
  grep -q '^xmllint .*--noout' "$d/fake.log"
  # What xmllint saw: an rss/channel feed around the item (real xmllint parses it).
  /usr/bin/xmllint --noout "$d/seen.xml"
  [ "$(/usr/bin/xmllint --xpath 'count(/rss/channel/item)' "$d/seen.xml")" = 1 ]
  # A U+FFFF (valid UTF-8, not an XML character) passes the byte checks and is caught by the real xmllint.
  printf 'Fix \357\277\277 done\n' > "$d/bad.txt"
  ac_run "$d" --dmg "$d/fake.dmg" --notes "$d/bad.txt" --version 1.2.3 --build 42
  [ "$AC_RC" -ne 0 ] || { echo "U+FFFF accepted" >&2; return 1; }
  grep -qi 'xml' "$d/err"
  if grep -q '<item>' "$d/out"; then echo "item printed despite invalid XML" >&2; return 1; fi
}
