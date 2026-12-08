#!/bin/sh
# myguide-watch.sh: reports a red tile once it is confirmed (two readings in a
# row) and not yet reported; silent otherwise; the token never in curl's
# arguments; exit 0 always. Spec 2026-12-08-myguide-on-openbrain-design.md §3, §6.
set -eu
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
STUB="$TMP"
export STUB
mkdir -p "$TMP/bin" "$TMP/secrets"
REAL_MV=$(command -v mv)

# stub curl: records its arguments and stdin, prints the canned body, then the
# HTTP code after a newline (what `-w '\n%{http_code}'` does); fails like a timeout on request
cat > "$TMP/bin/curl" <<'STUBEOF'
#!/bin/sh
printf '%s\n' "$*" >> "$STUB/curl.args"
cat > "$STUB/curl.stdin"
[ -f "$STUB/curl.fail" ] && exit 28
cat "$STUB/body"
printf '\n%s' "$(cat "$STUB/code")"
STUBEOF
# stub flock: records its arguments; "held" while $STUB/flock.held exists
cat > "$TMP/bin/flock" <<'STUBEOF'
#!/bin/sh
printf '%s\n' "$*" >> "$STUB/flock.args"
[ -f "$STUB/flock.held" ] && exit 1
exit 0
STUBEOF
# stub mv: fails while $STUB/mv.fail exists, else the real one
cat > "$TMP/bin/mv" <<STUBEOF
#!/bin/sh
[ -f "\$STUB/mv.fail" ] && exit 1
exec "$REAL_MV" "\$@"
STUBEOF
chmod +x "$TMP/bin/curl" "$TMP/bin/flock" "$TMP/bin/mv"

TOKEN="mgmcp_$(printf '%064d' 0 | tr 0 a)"
printf '%s\n' "$TOKEN" > "$TMP/secrets/token"
PATH="$TMP/bin:$PATH"
export PATH
export MYGUIDE_PULSE_URL=https://pulse.example/pulse
export MYGUIDE_WATCH_TOKEN_FILE="$TMP/secrets/token"
export MYGUIDE_WATCH_STATE_DIR="$TMP/state"
export MYGUIDE_HEALTH_URL=https://health.example/
WATCH="bash $(pwd)/scripts/myguide-watch.sh"
NL='
'
STATE="$TMP/state/state"

fail() { echo "FAIL: $*"; exit 1; }
# poll CODE BODY: one run with that answer; OUT = its stdout. An empty BODY is an empty body.
poll() {
  printf '%s' "$1" > "$TMP/code"
  if [ -z "$2" ]; then : > "$TMP/body"
  elif [ -n "${RAW:-}" ]; then printf '%s' "$2" > "$TMP/body"
  else printf '%s\n' "$2" > "$TMP/body"; fi
  set +e
  OUT=$($WATCH)
  RC=$?
  set -e
  [ "$RC" -eq 0 ] || fail "exit code $RC for '$2'"
}
silent() { poll "$1" "$2"; [ -z "$OUT" ] || fail "expected silence for '$2', got: $OUT"; }
warns() { poll "$2" "$3"; [ "$OUT" = "$1" ] || fail "expected '$1' for '$3', got: $OUT"; }
calls() { if [ -f "$TMP/curl.args" ]; then wc -l < "$TMP/curl.args" | tr -d ' '; else echo 0; fi; }

GREEN='0,3,0 66fba163 yellow=feedback,openrouter,testing'
R1='1,3,0 0a1b2c3d red=overpass yellow=feedback,openrouter,testing'
R2='2,3,0 4e5f6a7b red=embed,overpass yellow=feedback,openrouter,testing'
W1="MyGuide 🔴 rot: overpass (1 rot, 3 gelb)${NL}https://health.example/"
W2="MyGuide 🔴 rot: embed, overpass (2 rot, 3 gelb)${NL}https://health.example/"

# confirm, then report once
silent 200 "$R1"
warns "$W1" 200 "$R1"
silent 200 "$R1"

# a second red tile: a new warning naming both
silent 200 "$R2"
warns "$W2" 200 "$R2"

# one tile goes back: silent, `reported` shrinks; it turns red again: reported again
silent 200 "$R1"
silent 200 "$R1"
grep -qx 'reported=overpass' "$STATE" || fail "reported did not shrink: $(cat "$STATE")"
silent 200 "$R2"
warns "$W2" 200 "$R2"

# nothing red on two readings: reset; the next red is reported again
silent 200 "$GREEN"
silent 200 "$GREEN"
grep -qx 'reported=' "$STATE" || fail "no reset: $(cat "$STATE")"
silent 200 "$R1"
warns "$W1" 200 "$R1"

# a flap after a report (green once, then red twice) stays silent
silent 200 "$GREEN"
silent 200 "$R1"
silent 200 "$R1"

# a tile that flaps beside one that stays red: the steady one is reported once
rm -rf "$TMP/state"
A='1,3,0 1a2b3c4d red=overpass yellow=feedback,openrouter,testing'
B='2,3,0 5e6f7a8b red=overpass,probe:myguide-web yellow=feedback,openrouter,testing'
silent 200 "$A"
warns "MyGuide 🔴 rot: overpass, probe:myguide-web (2 rot, 3 gelb)${NL}https://health.example/" 200 "$B"
silent 200 "$A"
silent 200 "$B"
silent 200 "$A"
silent 200 "$B"

# grey tiles are counted only when there are some
rm -rf "$TMP/state"
G='1,0,2 8c9d0e1f red=overpass grey=probe:myguide-web,search'
silent 200 "$G"
warns "MyGuide 🔴 rot: overpass (1 rot, 0 gelb, 2 grau)${NL}https://health.example/" 200 "$G"

# anything but one good line with HTTP 200 is no reading: silent, state unchanged
cp "$STATE" "$TMP/state.before"
silent 401 ''
silent 401 "$R2"
silent 502 'error unreachable'
silent 502 "$R2"
silent 200 ''
silent 200 "$R2${NL}$R2"
silent 200 '2,3 4e5f6a7b red=embed,overpass'
silent 200 '2,3,0 4e5f6a7b red=Embed,overpass'
silent 200 '2,3,0 4E5F6A7B red=embed,overpass'
touch "$TMP/curl.fail"
silent 200 "$R2"
rm -f "$TMP/curl.fail"
cmp -s "$STATE" "$TMP/state.before" || fail "a failed reading changed the state"

# the token: never an argument, only in curl's stdin config; never --compressed
grep -q -- "$TOKEN" "$TMP/curl.args" && fail "token in curl's arguments"
grep -qx "header = \"Authorization: Bearer $TOKEN\"" "$TMP/curl.stdin" || fail "token config line not exact"
case $(head -1 "$TMP/curl.args") in "-q "*) ;; *) fail "curl's first argument is not -q" ;; esac
grep -q -- '--proto =https' "$TMP/curl.args" || fail "no --proto =https"
grep -q -- '-K -' "$TMP/curl.args" || fail "no -K -"
grep -q -- '--compressed' "$TMP/curl.args" && fail "--compressed used"
grep -q -- '--max-time 10' "$TMP/curl.args" || fail "no --max-time 10"
grep -q -- 'https://pulse.example/pulse' "$TMP/curl.args" || fail "pulse URL not requested"

# no or a malformed token: silent, curl not called
n=$(calls)
mv "$TMP/secrets/token" "$TMP/secrets/token.off"
silent 200 "$R2"
printf 'mgmcp_short\n' > "$TMP/secrets/token"
silent 200 "$R2"
[ "$(calls)" = "$n" ] || fail "curl called without a valid token"
mv "$TMP/secrets/token.off" "$TMP/secrets/token"

# a token file with CRLF, or without a trailing newline, still works
for fmt in '%s\r\n' '%s'; do
  n=$(calls)
  rm -f "$TMP/curl.stdin"
  printf "$fmt" "$TOKEN" > "$TMP/secrets/token"
  silent 200 "$R1"
  [ "$(calls)" = "$((n + 1))" ] || fail "curl not called with token format '$fmt'"
  grep -qx "header = \"Authorization: Bearer $TOKEN\"" "$TMP/curl.stdin" || fail "config line not exact for token format '$fmt'"
done
printf '%s\n' "$TOKEN" > "$TMP/secrets/token"
n=$(calls)

# a held lock: silent, curl not called
touch "$TMP/flock.held"
silent 200 "$R2"
[ "$(calls)" = "$n" ] || fail "curl called while the lock was held"
rm -f "$TMP/flock.held"

grep -qx -- '-n 9' "$TMP/flock.args" || fail "flock not called with -n 9"

# state first: a failed state write means no message, no leftovers
rm -rf "$TMP/state"
silent 200 "$R1"
touch "$TMP/mv.fail"
silent 200 "$R1"
rm -f "$TMP/mv.fail"
ls "$TMP/state" | grep -q '^state\.tmp\.' && fail "state.tmp left behind after a failed mv"
warns "$W1" 200 "$R1"

# an unusable state dir: silent, exit 0
OUT=$(MYGUIDE_WATCH_STATE_DIR="$TMP/secrets/token/x" $WATCH) || fail "exit code for an unusable state dir"
[ -z "$OUT" ] || fail "output for an unusable state dir: $OUT"

# a body without its trailing newline is still a reading
rm -rf "$TMP/state"
RAW=1 silent 200 "$R1"
RAW=1 warns "$W1" 200 "$R1"

[ -z "$(find "$TMP/state" -name 'state.tmp.*')" ] || fail "state.tmp left under the state dir"

echo "PASS: myguide-watch"
