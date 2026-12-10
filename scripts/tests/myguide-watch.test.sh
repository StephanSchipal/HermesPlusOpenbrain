#!/bin/sh
# myguide-watch.sh: reports a red tile once it is confirmed (two readings in a
# row) and not yet reported, with get_health's line for each red tile; says once
# when the pulse could not be read five times in a row and once when it can be
# read again; silent otherwise; the token never in curl's arguments; exit 0
# always. Spec 2026-12-08-myguide-on-openbrain-design.md §3, §6, §10.
# The detail cases need jq (the Hermes container has it); without jq they are
# skipped and the last line says so. Full run on Debian 13 like Hermes:
#   docker run --rm -v "<repo>:/w:ro" -w /w debian:trixie-slim sh -c \
#     'apt-get update -qq && apt-get install -y -qq jq >/dev/null && sh scripts/tests/myguide-watch.test.sh'
set -eu
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
STUB="$TMP"
export STUB
mkdir -p "$TMP/bin" "$TMP/secrets"
REAL_MV=$(command -v mv)

# stub curl: records its arguments (every call in curl.args, the pulse calls
# also in pcurl.args, the MCP calls in hcurl.args) and, only when `-K -` is
# among them, its stdin (else an empty file); answers the MCP URL from
# hbody/hcode, anything else from body/code, then the HTTP code after a newline
# (what `-w '\n%{http_code}'` does); while curl.fail (pulse) or hcurl.fail (MCP)
# exists it prints the same answer, then exits with the code written in it, 28
# (a timeout) when the file is empty: only the exit status tells the script
# that the call failed
cat > "$TMP/bin/curl" <<'STUBEOF'
#!/bin/sh
p=
case "$*" in *mcp.example*) p=h ;; esac
printf '%s\n' "$*" >> "$STUB/curl.args"
if [ -n "$p" ]; then printf '%s\n' "$*" >> "$STUB/hcurl.args"
else printf '%s\n' "$*" >> "$STUB/pcurl.args"; fi
k=
prev=
for a in "$@"; do
  [ "$prev" = -K ] && [ "$a" = - ] && k=1
  prev=$a
done
if [ -n "$k" ]; then cat > "$STUB/${p}curl.stdin"
else : > "$STUB/${p}curl.stdin"; cat > /dev/null; fi
cat "$STUB/${p}body"
printf '\n%s' "$(cat "$STUB/${p}code")"
if [ -f "$STUB/${p}curl.fail" ]; then
  rc=$(cat "$STUB/${p}curl.fail")
  exit "${rc:-28}"
fi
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
export MYGUIDE_MCP_URL=https://mcp.example/mcp
export MYGUIDE_WATCH_TOKEN_FILE="$TMP/secrets/token"
export MYGUIDE_WATCH_STATE_DIR="$TMP/state"
export MYGUIDE_HEALTH_URL=https://health.example/
export MYGUIDE_WATCH_TZ=UTC
T0=1796911380   # 10.12.2026 14:03 UTC
export MYGUIDE_WATCH_NOW=$T0
# get_health answers 500 until a test sets it: the warnings come without detail lines
printf 500 > "$TMP/hcode"
: > "$TMP/hbody"
WATCH="bash $(pwd)/scripts/myguide-watch.sh"
NL='
'
STATE="$TMP/state/state"

fail() { echo "FAIL: $*"; exit 1; }
# poll CODE BODY: one run with that answer; OUT = its stdout. An empty BODY is an
# empty body. Every run: exit 0 and nothing on stderr (Hermes captures it).
poll() {
  printf '%s' "$1" > "$TMP/code"
  if [ -z "$2" ]; then : > "$TMP/body"
  elif [ -n "${RAW:-}" ]; then printf '%s' "$2" > "$TMP/body"
  else printf '%s\n' "$2" > "$TMP/body"; fi
  set +e
  OUT=$($WATCH 2>"$TMP/err")
  RC=$?
  set -e
  [ "$RC" -eq 0 ] || fail "exit code $RC for '$2'"
  [ ! -s "$TMP/err" ] || fail "stderr for '$2': $(cat "$TMP/err")"
}
silent() { poll "$1" "$2"; [ -z "$OUT" ] || fail "expected silence for '$2', got: $OUT"; }
warns() { poll "$2" "$3"; [ "$OUT" = "$1" ] || fail "expected '$1' for '$3', got: $OUT"; }
# calls: the number of pulse calls so far
calls() { if [ -f "$TMP/pcurl.args" ]; then wc -l < "$TMP/pcurl.args" | tr -d ' '; else echo 0; fi; }
hcalls() { if [ -f "$TMP/hcurl.args" ]; then wc -l < "$TMP/hcurl.args" | tr -d ' '; else echo 0; fi; }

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

# each count may have up to 6 digits
rm -rf "$TMP/state"
C6='999999,999999,999999 9a8b7c6d red=overpass yellow=feedback grey=search'
silent 200 "$C6"
warns "MyGuide 🔴 rot: overpass (999999 rot, 999999 gelb, 999999 grau)${NL}https://health.example/" 200 "$C6"

# anything but one good line with HTTP 200 is no reading: silent, last= and
# reported= unchanged (failed() drops the failure count after each run, so none
# of these reaches the "nicht erreichbar" message; §10 tests that below)
keep() { grep -E '^(last|reported)=' "$STATE"; }
failed() {
  silent "$1" "$2"
  keep > "$TMP/state.keep"
  "$REAL_MV" "$TMP/state.keep" "$STATE"
}
keep > "$TMP/state.before"
failed 401 ''
failed 401 "$R2"
failed 502 'error unreachable'
failed 502 "$R2"
failed 200 ''
failed 200 "$R2${NL}$R2"
failed 200 '2,3 4e5f6a7b red=embed,overpass'
failed 200 '2,3,0 4e5f6a7b red=Embed,overpass'
failed 200 '2,3,0 4E5F6A7B red=embed,overpass'
failed 200 '1234567,3,0 0a1b2c3d red=embed yellow=feedback,openrouter,testing'
failed 200 '1,1234567,0 0a1b2c3d red=embed yellow=feedback,openrouter,testing'
failed 200 '1,3,1234567 0a1b2c3d red=embed yellow=feedback,openrouter,testing'
touch "$TMP/curl.fail"
failed 200 "$R2"
rm -f "$TMP/curl.fail"
keep | cmp -s - "$TMP/state.before" || fail "a failed reading changed last= or reported="

# the token: never an argument, only in curl's stdin config; never --compressed
grep -q -- "$TOKEN" "$TMP/curl.args" && fail "token in curl's arguments"
grep -qx "header = \"Authorization: Bearer $TOKEN\"" "$TMP/curl.stdin" || fail "token config line not exact"
# every pulse call, from its own file (an MCP call must not hide a pulse call's missing flag)
[ -s "$TMP/pcurl.args" ] || fail "no pulse call recorded"
grep -qv -- '^-q ' "$TMP/pcurl.args" && fail "a pulse call's first argument is not -q"
grep -qv -- '--proto =https' "$TMP/pcurl.args" && fail "a pulse call without --proto =https"
grep -qv -- '-K -' "$TMP/pcurl.args" && fail "a pulse call without -K -"
grep -qv -- '--max-time 10 ' "$TMP/pcurl.args" && fail "a pulse call without --max-time 10"
grep -qv -- '--max-filesize 8192 ' "$TMP/pcurl.args" && fail "a pulse call without --max-filesize 8192"
grep -qv -- 'https://pulse.example/pulse' "$TMP/pcurl.args" && fail "a pulse call without the pulse URL"
grep -q -- '--compressed' "$TMP/curl.args" && fail "--compressed used"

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

# an unusable state dir: silent, exit 0, no stderr
OUT=$(MYGUIDE_WATCH_STATE_DIR="$TMP/secrets/token/x" $WATCH 2>"$TMP/err") || fail "exit code for an unusable state dir"
[ -z "$OUT" ] || fail "output for an unusable state dir: $OUT"
[ ! -s "$TMP/err" ] || fail "stderr for an unusable state dir: $(cat "$TMP/err")"

# a state that is a directory: reading it fails without stderr, and it is never
# filled (mv -fT refuses to move the temp file into it); no state.tmp is left
MYGUIDE_WATCH_STATE_DIR="$TMP/dirstate"
mkdir -p "$TMP/dirstate/state"
silent 200 "$R1"
[ -z "$(ls -A "$TMP/dirstate/state")" ] || fail "the directory named state was filled: $(ls -A "$TMP/dirstate/state")"
[ -z "$(find "$TMP/dirstate" -name 'state.tmp.*')" ] || fail "state.tmp left in the state dir"
MYGUIDE_WATCH_STATE_DIR="$TMP/state"
rm -rf "$TMP/dirstate"

# no stderr when writing the state fails: a state dir whose lock opens but whose
# state.tmp.<pid> is longer than PATH_MAX (4095 on Linux; elsewhere skipped when
# the name is accepted)
LONG="$TMP/long"
while [ $((4086 - ${#LONG})) -gt 250 ]; do LONG="$LONG/$(printf '%0150d' 0 | tr 0 b)"; done
LONG="$LONG/$(printf "%0$((4086 - ${#LONG} - 1))d" 0 | tr 0 b)"
mkdir -p "$LONG"
if ( : > "$LONG/lock" ) 2>/dev/null && ! ( : > "$LONG/state.tmp.1" ) 2>/dev/null; then
  MYGUIDE_WATCH_STATE_DIR="$LONG"
  silent 200 "$R1"
  MYGUIDE_WATCH_STATE_DIR="$TMP/state"
elif [ "$(uname -s)" = Linux ]; then
  fail "the too-long state.tmp name was accepted on Linux"
fi
rm -rf "$TMP/long"

# a body without its trailing newline is still a reading
rm -rf "$TMP/state"
RAW=1 silent 200 "$R1"
RAW=1 warns "$W1" 200 "$R1"

# --- §10.1-10.3: failed readings, "nicht erreichbar", "wieder erreichbar" ---
at() { MYGUIDE_WATCH_NOW=$((T0 + $1 * 60)); }   # minutes after 14:03
downmsg() { printf '%s' "MyGuide ⚠️ nicht erreichbar seit 10.12. 14:03 ($1)${NL}https://health.example/"; }
BACK="MyGuide ✅ wieder erreichbar (nicht erreichbar von 10.12. 14:03 bis 10.12. 14:21)${NL}https://health.example/"

# five failed readings: the fifth sends the message once; the first reading after it says "wieder erreichbar"
rm -rf "$TMP/state"
at 0; silent 200 "$GREEN"
for i in 0 1 2 3; do at "$i"; silent 502 'error unreachable'; done
grep -qx 'fail=4' "$STATE" || fail "fail count after four: $(cat "$STATE")"
grep -qx "since=$T0" "$STATE" || fail "since after four: $(cat "$STATE")"
at 4; warns "$(downmsg 'HTTP 502')" 502 'error unreachable'
grep -qx "down=$((T0 + 240))" "$STATE" || fail "down not stamped: $(cat "$STATE")"
at 5; silent 502 'error unreachable'
at 17; silent 200 ''
at 18; warns "$BACK" 200 "$GREEN"
grep -qx 'fail=0' "$STATE" && grep -qx 'since=' "$STATE" && grep -qx 'down=' "$STATE" \
  || fail "not reset after the back message: $(cat "$STATE")"
at 19; silent 200 "$GREEN"

# each reason (the fifth reading's)
expect_down() {  # WHY CODE BODY: five failed readings from no state, all at 14:03
  rm -rf "$TMP/state"; at 0
  for i in 1 2 3 4; do silent "$2" "$3"; done
  warns "$(downmsg "$1")" "$2" "$3"
}
expect_down 'HTTP 502' 502 "$R1"
expect_down 'HTTP 401' 401 ''
expect_down 'ungültige Antwort' 200 'garbage'
expect_down 'ungültige Antwort' 200 "$R1${NL}$R1"
expect_down 'ungültige Antwort' 200 '1234567,3,0 0a1b2c3d red=overpass yellow=feedback,openrouter,testing'
touch "$TMP/curl.fail"
expect_down 'Zeitüberschreitung' 200 "$R1"
echo 7 > "$TMP/curl.fail"
expect_down 'keine Verbindung' 200 "$R1"
# curl exit 63: the answer exceeded --max-filesize
echo 63 > "$TMP/curl.fail"
expect_down 'ungültige Antwort' 200 "$R1"
rm -f "$TMP/curl.fail"
mv "$TMP/secrets/token" "$TMP/secrets/token.off"
expect_down 'Token fehlt oder ungültig' 200 "$R1"
printf 'mgmcp_short\n' > "$TMP/secrets/token"
expect_down 'Token fehlt oder ungültig' 200 "$R1"
mv "$TMP/secrets/token.off" "$TMP/secrets/token"
rm -rf "$TMP/state"; at 0
for i in 1 2 3 4; do silent 502 x; done
warns "$(downmsg 'HTTP 401')" 401 ''

# fewer than five, then a reading: silent and the count starts again; a failure keeps last= and reported=
rm -rf "$TMP/state"; at 0
silent 200 "$R1"
warns "$W1" 200 "$R1"
for i in 1 2 3 4; do silent 502 x; done
grep -qx 'last=overpass' "$STATE" && grep -qx 'reported=overpass' "$STATE" \
  || fail "a failed reading changed last/reported: $(cat "$STATE")"
silent 200 "$R1"
grep -qx 'fail=0' "$STATE" || fail "count not reset: $(cat "$STATE")"
for i in 1 2 3 4; do silent 502 x; done
warns "$(downmsg 'HTTP 502')" 502 x

# a held lock counts no failure
rm -rf "$TMP/state"; at 0
touch "$TMP/flock.held"
for i in 1 2 3 4 5 6; do silent 502 x; done
rm -f "$TMP/flock.held"
[ ! -f "$STATE" ] || fail "a held lock counted a failure"

# an old two-line state file still works; malformed numbers read as the defaults
rm -rf "$TMP/state"; mkdir -p "$TMP/state"
printf 'last=overpass\nreported=\n' > "$STATE"
warns "$W1" 200 "$R1"
grep -qx 'fail=0' "$STATE" || fail "no fail= line written: $(cat "$STATE")"
printf 'last=\nreported=\nfail=x9\nsince=abc\ndown=1e5\n' > "$STATE"
silent 502 x
grep -qx 'fail=1' "$STATE" && grep -qx "since=$T0" "$STATE" && grep -qx 'down=' "$STATE" \
  || fail "malformed values not read as defaults: $(cat "$STATE")"
# 08 is eight, not an octal error: the ninth failure sends the message
printf 'last=\nreported=\nfail=08\nsince=%s\ndown=\n' "$T0" > "$STATE"
warns "$(downmsg 'HTTP 502')" 502 x
# a fail= of 13 digits reads as the default (more could overflow bash's arithmetic): one failure, silent
printf 'last=\nreported=\nfail=0000000000009\nsince=\ndown=\n' > "$STATE"
silent 502 x
grep -qx 'fail=1' "$STATE" && grep -qx "since=$T0" "$STATE" \
  || fail "a 13-digit fail= not read as the default: $(cat "$STATE")"
# an empty since= with down= set reads as down: the back message names down's time
printf 'last=\nreported=\nfail=7\nsince=\ndown=%s\n' "$((T0 + 120))" > "$STATE"
at 18
warns "MyGuide ✅ wieder erreichbar (nicht erreichbar von 10.12. 14:05 bis 10.12. 14:21)${NL}https://health.example/" 200 "$GREEN"
# last= and reported= that are not comma lists of keys read as empty (a "*" is never globbed)
printf 'last=overpass,*\nreported=\nfail=0\nsince=\ndown=\n' > "$STATE"
silent 200 "$R1"
warns "$W1" 200 "$R1"
printf 'last=overpass\nreported=overpass,*\nfail=0\nsince=\ndown=\n' > "$STATE"
warns "$W1" 200 "$R1"

# a failed state write sends nothing; the message comes with the next run (down and back)
rm -rf "$TMP/state"; at 0
for i in 1 2 3 4; do silent 502 x; done
touch "$TMP/mv.fail"
silent 502 x
rm -f "$TMP/mv.fail"
grep -qx 'fail=4' "$STATE" || fail "state written although mv failed: $(cat "$STATE")"
warns "$(downmsg 'HTTP 502')" 502 x
at 18
touch "$TMP/mv.fail"
silent 200 "$GREEN"
rm -f "$TMP/mv.fail"
warns "$BACK" 200 "$GREEN"

# the back message and a red warning in one run: back first, one empty line between
rm -rf "$TMP/state"; at 0
silent 200 "$R1"
for i in 1 2 3 4; do silent 502 x; done
warns "$(downmsg 'HTTP 502')" 502 x
at 18
warns "$BACK${NL}${NL}$W1" 200 "$R1"

# --- §10.4: the tiles' details (need jq) ---
JQ=
if command -v jq >/dev/null 2>&1; then
  JQ=1
  health_answer() {  # TILES: get_health's answer with that tiles list, HTTP 200
    jq -cn --arg text "{\"tiles\":$1}" \
      '{jsonrpc:"2.0",id:1,result:{content:[{type:"text",text:$text}],isError:false}}' > "$TMP/hbody"
    printf 200 > "$TMP/hcode"
  }
  TILES='[{"key":"overpass","label":"Overpass","state":"error","value":"Daten alt","extra":"Stand\n01.12.","detail":null},{"key":"feedback","label":"Feedback","state":"warn","value":"3 offen","detail":"0 unbewertet"},{"key":"embed","label":"Suche","state":"error","value":"nicht erreichbar","extra":"","detail":"kein Container"}]'
  D_OVERPASS='• Overpass: Daten alt · Stand 01.12.'

  # one line per red key, in the pulse's order (embed before overpass), not the tiles' order
  health_answer "$TILES"
  rm -rf "$TMP/state"; at 0
  silent 200 "$R2"
  warns "MyGuide 🔴 rot: embed, overpass (2 rot, 3 gelb)${NL}• Suche: nicht erreichbar – kein Container${NL}${D_OVERPASS}${NL}https://health.example/" 200 "$R2"

  # a key without a tile gets no line; a missing label is the key; a long line is cut to 199 + "…"
  # ("• overpass: x – " is 16 characters, so 183 a and the "…" make 200)
  long=$(printf '%0300d' 0 | tr 0 a)
  health_answer "[{\"key\":\"overpass\",\"state\":\"error\",\"value\":\"x\",\"detail\":\"$long\"}]"
  rm -rf "$TMP/state"
  silent 200 "$R2"
  warns "MyGuide 🔴 rot: embed, overpass (2 rot, 3 gelb)${NL}• overpass: x – $(printf '%0183d' 0 | tr 0 a)…${NL}https://health.example/" 200 "$R2"

  # control characters become spaces, runs of spaces one
  health_answer '[{"key":"overpass","label":"Over\tpass","state":"error","value":"1\u0007 2","detail":"a\t\tb  c"}]'
  rm -rf "$TMP/state"
  silent 200 "$R1"
  warns "MyGuide 🔴 rot: overpass (1 rot, 3 gelb)${NL}• Over pass: 1 2 – a b c${NL}https://health.example/" 200 "$R1"

  # no value, an empty one or one of spaces only: no ": "
  for v in '' ',"value":""' ',"value":"  "'; do
    health_answer "[{\"key\":\"overpass\",\"label\":\"Overpass\",\"state\":\"error\"$v,\"detail\":\"kein Container\"}]"
    rm -rf "$TMP/state"
    silent 200 "$R1"
    warns "MyGuide 🔴 rot: overpass (1 rot, 3 gelb)${NL}• Overpass – kein Container${NL}https://health.example/" 200 "$R1"
  done

  # each part is trimmed
  health_answer '[{"key":"overpass","label":" \tOverpass ","state":"error","value":" Daten alt  "}]'
  rm -rf "$TMP/state"
  silent 200 "$R1"
  warns "MyGuide 🔴 rot: overpass (1 rot, 3 gelb)${NL}• Overpass: Daten alt${NL}https://health.example/" 200 "$R1"

  # line and paragraph separators, zero-width and direction marks become spaces too
  # (U+2028, U+2029, both ends of U+200B-200F, U+202A-202E and U+2066-2069)
  health_answer '[{"key":"overpass","label":"Overpass","state":"error","value":"v","detail":"a\u2028b\u2029c\u200bd\u200fe\u202af\u202eg\u2066h\u2069i \u200b j"}]'
  rm -rf "$TMP/state"
  silent 200 "$R1"
  warns "MyGuide 🔴 rot: overpass (1 rot, 3 gelb)${NL}• Overpass: v – a b c d e f g h i j${NL}https://health.example/" 200 "$R1"

  # only the first JSON document of the answer counts: each line once
  health_answer "$TILES"
  cat "$TMP/hbody" "$TMP/hbody" > "$TMP/hbody.two"
  "$REAL_MV" "$TMP/hbody.two" "$TMP/hbody"
  rm -rf "$TMP/state"
  silent 200 "$R2"
  warns "MyGuide 🔴 rot: embed, overpass (2 rot, 3 gelb)${NL}• Suche: nicht erreichbar – kein Container${NL}${D_OVERPASS}${NL}https://health.example/" 200 "$R2"

  # get_health fails in any way: the warning without detail lines
  no_details() { rm -rf "$TMP/state"; silent 200 "$R1"; warns "$W1" 200 "$R1"; }
  health_answer "$TILES"; printf 500 > "$TMP/hcode"; no_details
  health_answer "$TILES"; touch "$TMP/hcurl.fail"; no_details; rm -f "$TMP/hcurl.fail"
  jq -cn --arg text "{\"tiles\":$TILES}" \
    '{jsonrpc:"2.0",id:1,result:{content:[{type:"text",text:$text}],isError:true}}' > "$TMP/hbody"
  no_details
  printf '%s' '{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"Unknown tool"}}' > "$TMP/hbody"; no_details
  printf '%s' '{"jsonrpc"' > "$TMP/hbody"; no_details
  jq -cn '{jsonrpc:"2.0",id:1,result:{content:[{type:"text",text:"oops"}],isError:false}}' > "$TMP/hbody"; no_details
  jq -cn '{jsonrpc:"2.0",id:1,result:{content:[{type:"text",text:"{}"}],isError:false}}' > "$TMP/hbody"; no_details

  # get_health only when a red warning is due: not on a silent run, a down or a back message
  health_answer "$TILES"
  rm -rf "$TMP/state"; at 0
  n=$(hcalls)
  silent 200 "$R1"
  silent 200 "$GREEN"
  for i in 1 2 3 4; do silent 502 x; done
  warns "$(downmsg 'HTTP 502')" 502 x
  at 18; warns "$BACK" 200 "$GREEN"
  [ "$(hcalls)" = "$n" ] || fail "get_health called without a red warning"
  silent 200 "$R1"
  warns "MyGuide 🔴 rot: overpass (1 rot, 3 gelb)${NL}${D_OVERPASS}${NL}https://health.example/" 200 "$R1"
  [ "$(hcalls)" = "$((n + 1))" ] || fail "get_health not called exactly once for a red warning"

  # the MCP call: the token only in stdin, the curl rules, the exact body and headers
  grep -q -- "$TOKEN" "$TMP/hcurl.args" && fail "token in the MCP call's arguments"
  grep -qx "header = \"Authorization: Bearer $TOKEN\"" "$TMP/hcurl.stdin" || fail "MCP token config line not exact"
  case $(tail -1 "$TMP/hcurl.args") in "-q "*) ;; *) fail "the MCP call's first argument is not -q" ;; esac
  tail -1 "$TMP/hcurl.args" > "$TMP/hcall"
  grep -q -- '--proto =https' "$TMP/hcall" || fail "MCP call without --proto =https"
  grep -q -- '-K -' "$TMP/hcall" || fail "MCP call without -K -"
  grep -q -- '--max-time 15' "$TMP/hcall" || fail "MCP call without --max-time 15"
  grep -q -- '--max-filesize 1000000 ' "$TMP/hcall" || fail "MCP call without --max-filesize 1000000"
  grep -qF -- 'Content-Type: application/json' "$TMP/hcall" || fail "MCP call without Content-Type"
  grep -qF -- 'Accept: application/json, text/event-stream' "$TMP/hcall" || fail "MCP call without Accept"
  grep -qF -- '--data {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_health","arguments":{}}}' \
    "$TMP/hcall" || fail "MCP call body not exact"
  grep -q -- 'https://mcp.example/mcp' "$TMP/hcall" || fail "MCP URL not requested"
  grep -q -- '--compressed' "$TMP/hcurl.args" && fail "--compressed used for MCP"
fi

[ -z "$(find "$TMP/state" -name 'state.tmp.*')" ] || fail "state.tmp left under the state dir"

if [ -n "$JQ" ]; then echo "PASS: myguide-watch"; else echo "PASS: myguide-watch (details skipped: no jq)"; fi
