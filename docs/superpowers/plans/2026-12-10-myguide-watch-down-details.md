# myguide-watch round 2 — "nicht erreichbar" and the tiles' details — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** the WhatsApp watcher `myguide-watch` also says once when MyGuide's pulse could not be read five times in a
row ("nicht erreichbar"), once when it is back ("wieder erreichbar"), and each red warning carries `get_health`'s line
for every red tile.

**Architecture:** the same single bash script run by the Hermes no-agent cron job `db617657c164` on the `openbrain`
profile. Its state file gets three more lines (`fail=`, `since=`, `down=`); a red warning makes ONE extra JSON-RPC
call (`tools/call get_health`) to MyGuide's MCP server with the same token and turns the answer into one line per red
tile with `jq`. No model, no new job.

**Tech Stack:** bash 5.2 + curl + jq 1.7 + GNU date (the Hermes container, Debian 13), POSIX sh tests with stub
`curl` / `flock` / `mv`.

**Spec:** `docs/superpowers/specs/2026-12-08-myguide-on-openbrain-design.md` §10 (read §3 and §10 first). Branch
`myguide-watch-down-details` (exists; the spec addendum and this plan are its first commit).

**Ground rules for every task:**
- Tokens never go through Claude or a chat. Never `cat`, `grep` the value of, or diff the profile `.env` or the token
  file in a transcript; check them by name, length and prefix only.
- Never `docker inspect` the Hermes container without a `-f` template that prints no environment.
- Scripts sent as `ssh … bash -s <<'EOF'`: give every `docker exec` inside them `</dev/null` (or its own `-i`
  heredoc).
- `C=hermes-agent-7qpk-hermes-agent-1`; the profile's host path is `/docker/hermes-agent-7qpk/data/profiles/openbrain`
  (= `/opt/data/profiles/openbrain` in the container).
- Merge, push and every VPS change only after Stephan's go.

## File structure

| File | Responsibility |
|---|---|
| `scripts/myguide-watch.sh` (modify: replace whole) | Reading, failure count, down/back messages, confirm-then-report, the `get_health` lines |
| `scripts/tests/myguide-watch.test.sh` (modify: replace whole) | All behaviour with stubs; the detail cases need `jq` |
| spec §10.9 "As built", `CaptureBotDocu.md`, `README.md` (modify, Task 3) | The new messages |
| MyGuide repo `myguide/mcp/README.md`, `CLAUDE.md`, `README.md` (modify, Task 3) | One sentence each |

---

### Task 1: The script and its tests, test first

**Files:**
- Modify (replace whole): `scripts/tests/myguide-watch.test.sh`
- Modify (replace whole): `scripts/myguide-watch.sh`

The laptop's Git Bash has no `jq`: there the detail cases are skipped and the last line says so. The full run is in a
Debian 13 container like Hermes (Docker Desktop):

```bash
MSYS_NO_PATHCONV=1 docker run --rm -v "D:/projects/claude/HermesPlusOpenbrain:/w:ro" -w /w debian:trixie-slim \
  sh -c 'apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq jq >/dev/null 2>&1; jq --version; sh scripts/tests/myguide-watch.test.sh'
```

- [ ] **Step 1: Replace the test file with this content**

```sh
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

# stub curl: records its arguments (every call in curl.args, the MCP calls also
# in hcurl.args) and stdin; answers the MCP URL from hbody/hcode, anything else
# from body/code, then the HTTP code after a newline (what `-w '\n%{http_code}'`
# does); while curl.fail (pulse) or hcurl.fail (MCP) exists it exits with the
# code written in it, 28 (a timeout) when the file is empty
cat > "$TMP/bin/curl" <<'STUBEOF'
#!/bin/sh
p=
case "$*" in *mcp.example*) p=h ;; esac
printf '%s\n' "$*" >> "$STUB/curl.args"
[ -n "$p" ] && printf '%s\n' "$*" >> "$STUB/hcurl.args"
cat > "$STUB/${p}curl.stdin"
if [ -f "$STUB/${p}curl.fail" ]; then
  rc=$(cat "$STUB/${p}curl.fail")
  exit "${rc:-28}"
fi
cat "$STUB/${p}body"
printf '\n%s' "$(cat "$STUB/${p}code")"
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
touch "$TMP/curl.fail"
failed 200 "$R2"
rm -f "$TMP/curl.fail"
keep | cmp -s - "$TMP/state.before" || fail "a failed reading changed last= or reported="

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
touch "$TMP/curl.fail"
expect_down 'Zeitüberschreitung' 200 "$R1"
echo 7 > "$TMP/curl.fail"
expect_down 'keine Verbindung' 200 "$R1"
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
  grep -qF -- 'Content-Type: application/json' "$TMP/hcall" || fail "MCP call without Content-Type"
  grep -qF -- 'Accept: application/json, text/event-stream' "$TMP/hcall" || fail "MCP call without Accept"
  grep -qF -- '--data {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_health","arguments":{}}}' \
    "$TMP/hcall" || fail "MCP call body not exact"
  grep -q -- 'https://mcp.example/mcp' "$TMP/hcall" || fail "MCP URL not requested"
  grep -q -- '--compressed' "$TMP/hcurl.args" && fail "--compressed used for MCP"
fi

[ -z "$(find "$TMP/state" -name 'state.tmp.*')" ] || fail "state.tmp left under the state dir"

if [ -n "$JQ" ]; then echo "PASS: myguide-watch"; else echo "PASS: myguide-watch (details skipped: no jq)"; fi
```

- [ ] **Step 2: Run it against the old script — it must fail**

Run (Git Bash, repo root): `sh scripts/tests/myguide-watch.test.sh`
Expected: `FAIL: …` — the first failing case is in the old "failed reading" block or the §10 block (e.g. `fail count
after four`), because the old script writes no `fail=` line.

- [ ] **Step 3: Replace the script with this content**

```bash
#!/bin/bash
# myguide-watch.sh: a Hermes no-agent cron job on the openbrain profile (spec
# docs/superpowers/specs/2026-12-08-myguide-on-openbrain-design.md §3, §10).
# Once a minute it reads MyGuide's health pulse and prints a WhatsApp message:
# - a tile red on two readings in a row and not yet reported, with get_health's
#   line for each red tile;
# - "nicht erreichbar" once after FAIL_AFTER failed readings in a row;
# - "wieder erreichbar" at the first reading after that message.
# Silent otherwise. The token never in a process argument. Exit 0 always.
set -u
PULSE_URL=${MYGUIDE_PULSE_URL:-https://myguide-mcp.srv1608402.hstgr.cloud/pulse}
MCP_URL=${MYGUIDE_MCP_URL:-https://myguide-mcp.srv1608402.hstgr.cloud/mcp}
TOKEN_FILE=${MYGUIDE_WATCH_TOKEN_FILE:-/opt/data/profiles/openbrain/secrets/myguide-watch.token}
STATE_DIR=${MYGUIDE_WATCH_STATE_DIR:-/opt/data/profiles/openbrain/myguide-watch}
HEALTH_URL=${MYGUIDE_HEALTH_URL:-https://myguide-admin.srv1608402.hstgr.cloud/}
WATCH_TZ=${MYGUIDE_WATCH_TZ:-Europe/Vienna}
FAIL_AFTER=5
LINE_RE='^[0-9]+,[0-9]+,[0-9]+ [0-9a-f]{8}( (red|yellow|grey)=[a-z0-9_:.-]+(,[a-z0-9_:.-]+)*)*$'
TOKEN_RE='^mgmcp_[0-9a-f]{64}$'
NUM_RE='^[0-9]{1,12}$'
HEALTH_CALL='{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_health","arguments":{}}}'
NL=$'\n'

# get_health's answer -> one line per key of $keys (the pulse's red keys, in its
# order): "• label: value · extra – detail" (spec §10.4); an error on any other shape
DETAILS_JQ='
def clean: gsub("[[:cntrl:]]"; " ") | gsub(" +"; " ") | sub("^ "; "") | sub(" $"; "");
def part(f): if (f | type) == "string" then (f | clean) else "" end;
if .result.isError == true then error("tool error") else . end
| (.result.content[0].text | fromjson | .tiles) as $tiles
| if ($tiles | type) != "array" then error("no tiles") else . end
| ($keys | split(","))[] as $key
| ([$tiles[] | objects | select(.key == $key)] | first) // empty
| (part(.label) | if . == "" then $key else . end) as $label
| part(.value) as $value | part(.extra) as $extra | part(.detail) as $detail
| "• " + $label
  + (if $value != "" then ": " + $value else "" end)
  + (if $extra != "" then " · " + $extra else "" end)
  + (if $detail != "" then " – " + $detail else "" end)
| if length > 200 then .[0:199] + "…" else . end
'

in_list() { case ",$2," in *",$1,"*) return 0 ;; esac; return 1; }

# when EPOCH: "10.12. 14:03" in WATCH_TZ
when() { TZ=$WATCH_TZ date -d "@$1" '+%d.%m. %H:%M' 2>/dev/null; }

# details TOKEN KEYS: get_health's line for each red key (spec §10.4); nothing on any failure
details() {
  command -v jq >/dev/null 2>&1 || return 0
  local out code lines
  out=$(printf 'header = "Authorization: Bearer %s"\n' "$1" \
    | curl -q -sS --proto =https --max-time 15 -K - \
        -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
        --data "$HEALTH_CALL" -w '\n%{http_code}' -- "$MCP_URL" 2>/dev/null) || return 0
  code=${out##*"$NL"}
  [ "$code" = 200 ] || return 0
  lines=$(printf '%s' "${out%"$NL"*}" | jq -r --arg keys "$2" "$DETAILS_JQ" 2>/dev/null) || return 0
  [ -n "$lines" ] && printf '%s\n' "$lines"
  return 0
}

watch() {
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0
  chmod 700 "$STATE_DIR" 2>/dev/null || true
  { exec 9>"$STATE_DIR/lock"; } 2>/dev/null || return 0
  flock -n 9 || return 0

  local now=${MYGUIDE_WATCH_NOW:-}
  [[ $now =~ $NUM_RE ]] || now=$(date +%s)

  # the state (spec §3.2 step 5, §10.2)
  local state="$STATE_DIR/state" last="" reported="" fail="" since="" down="" l
  if [ -r "$state" ]; then
    while IFS= read -r l; do
      case $l in
        last=*) last=${l#last=} ;;
        reported=*) reported=${l#reported=} ;;
        fail=*) fail=${l#fail=} ;;
        since=*) since=${l#since=} ;;
        down=*) down=${l#down=} ;;
      esac
    done < "$state"
  fi
  if [[ $fail =~ $NUM_RE ]]; then fail=$((10#$fail)); else fail=0; fi
  [[ $since =~ $NUM_RE ]] || since=""
  [[ $down =~ $NUM_RE ]] || down=""
  [ -n "$since" ] || since=$down

  # the reading (spec §3.2 steps 2-3, §10.1)
  local token="" why="" out="" rc code="" line=""
  { IFS= read -r token < "$TOKEN_FILE"; } 2>/dev/null || true
  token=${token%$'\r'}
  if [[ ! $token =~ $TOKEN_RE ]]; then
    why="Token fehlt oder ungültig"
  else
    out=$(printf 'header = "Authorization: Bearer %s"\n' "$token" \
      | curl -q -sS --proto =https --max-time 10 -K - -w '\n%{http_code}' -- "$PULSE_URL" 2>/dev/null)
    rc=$?
    code=${out##*"$NL"}
    line=${out%"$NL"*}
    line=${line%"$NL"}
    if [ "$rc" -eq 28 ]; then why="Zeitüberschreitung"
    elif [ "$rc" -ne 0 ]; then why="keine Verbindung"
    elif [[ ! $code =~ ^[0-9]{3}$ ]]; then why="ungültige Antwort"
    elif [ "$code" != 200 ]; then why="HTTP $code"
    elif [[ ! $line =~ $LINE_RE ]]; then why="ungültige Antwort"
    fi
  fi

  local message=""
  if [ -n "$why" ]; then
    # a failed reading (spec §10.3): last= and reported= stay as they are
    fail=$((fail + 1))
    [ -n "$since" ] || since=$now
    if [ "$fail" -ge "$FAIL_AFTER" ] && [ -z "$down" ]; then
      down=$now
      message="MyGuide ⚠️ nicht erreichbar seit $(when "$since") ($why)$NL$HEALTH_URL"
    fi
  else
    if [ -n "$down" ]; then
      message="MyGuide ✅ wieder erreichbar (nicht erreichbar von $(when "$since") bis $(when "$now"))$NL$HEALTH_URL"
    fi
    fail=0
    since=""
    down=""

    # the red tiles (spec §3.2 steps 4-5, §10.4)
    local n_red n_yellow n_grey red="" part key kept="" fresh="" warning lines
    IFS=, read -r n_red n_yellow n_grey <<< "${line%% *}"
    for part in $line; do case $part in red=*) red=${part#red=} ;; esac; done
    for key in ${reported//,/ }; do
      if in_list "$key" "$red" || in_list "$key" "$last"; then kept="${kept:+$kept,}$key"; fi
    done
    for key in ${red//,/ }; do
      if in_list "$key" "$last" && ! in_list "$key" "$kept"; then fresh=1; kept="${kept:+$kept,}$key"; fi
    done
    if [ -n "$fresh" ]; then
      warning="MyGuide 🔴 rot: ${red//,/, } ($n_red rot, $n_yellow gelb"
      [ "$n_grey" -gt 0 ] && warning="$warning, $n_grey grau"
      warning="$warning)"
      lines=$(details "$token" "$red")
      [ -n "$lines" ] && warning="$warning$NL$lines"
      warning="$warning$NL$HEALTH_URL"
      message="${message:+$message$NL$NL}$warning"
    fi
    reported=$kept
    last=$red
  fi

  printf 'last=%s\nreported=%s\nfail=%s\nsince=%s\ndown=%s\n' "$last" "$reported" "$fail" "$since" "$down" \
    > "$state.tmp.$$" 2>/dev/null \
    && mv -f "$state.tmp.$$" "$state" 2>/dev/null || { rm -f "$state.tmp.$$"; return 0; }
  [ -n "$message" ] && printf '%s\n' "$message"
  return 0
}

watch
exit 0
```

- [ ] **Step 4: Run the tests — both must pass**

Run (Git Bash, repo root): `sh scripts/tests/myguide-watch.test.sh`
Expected: `PASS: myguide-watch (details skipped: no jq)`

Run the Debian 13 command from the top of this task.
Expected: `jq-1.7…` then `PASS: myguide-watch`

If a case fails, fix the script (or a miscounted expectation in the test, e.g. the 183 `a` of the cut line, with the
count written in the comment) — never weaken a check — and run both again.

- [ ] **Step 5: Static checks**

Run: `bash -n scripts/myguide-watch.sh && sh -n scripts/tests/myguide-watch.test.sh && git diff --stat`
Expected: no output from the two syntax checks; only the two files changed. If `shellcheck` is available, run
`shellcheck scripts/myguide-watch.sh` and fix real findings (SC2086 on `for part in $line` is intended: the line
matched `LINE_RE`, so it holds no glob characters).

- [ ] **Step 6: Commit**

```bash
git add scripts/myguide-watch.sh scripts/tests/myguide-watch.test.sh
git commit -m "feat(myguide-watch): 'nicht erreichbar' after five failed readings, 'wieder erreichbar', get_health lines in red warnings

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 2: Final review, merge, push, install, checks (Stephan's go)

- [ ] **Step 1:** a final review of the branch against spec §10; fixes as their own commits.
- [ ] **Step 2 (Stephan's go):** `git checkout main && git merge --no-ff myguide-watch-down-details && git push`;
  on the VPS `cd /root/HermesPlusOpenbrain && git pull --ff-only`.
- [ ] **Step 3: Install** (the job reads the file at every run; no restart):

```bash
ssh root@srv1608402.hstgr.cloud 'install -m 755 -o 10000 -g 10000 /root/HermesPlusOpenbrain/scripts/myguide-watch.sh /docker/hermes-agent-7qpk/data/profiles/openbrain/scripts/myguide-watch.sh && ls -l /docker/hermes-agent-7qpk/data/profiles/openbrain/scripts/myguide-watch.sh'
```

Expected: `-rwxr-xr-x 1 10000 10000 … myguide-watch.sh`. Within two minutes the real state file has five lines
(`last=`, `reported=`, `fail=0`, `since=`, `down=`): `ssh … 'cat /docker/hermes-agent-7qpk/data/profiles/openbrain/myguide-watch/state'`
(it holds tile keys and numbers only).

- [ ] **Step 4: One manual run** as `hermes` in a test state directory → no output, a five-line state file; the
  directory removed:

```bash
ssh root@srv1608402.hstgr.cloud bash -s <<'EOF'
C=hermes-agent-7qpk-hermes-agent-1
docker exec -u hermes -e MYGUIDE_WATCH_STATE_DIR=/tmp/mgw-check $C bash /opt/data/profiles/openbrain/scripts/myguide-watch.sh </dev/null; echo "rc=$?"
docker exec -u hermes $C sh -c 'cat /tmp/mgw-check/state; rm -rf /tmp/mgw-check' </dev/null
EOF
```

- [ ] **Step 5: The down message through WhatsApp.** A wrapper in the profile's `scripts/` (owner 10000, 755):

```bash
#!/bin/bash
# one-off check of myguide-watch's "nicht erreichbar" message (spec §10.7); removed after the check
export MYGUIDE_PULSE_URL=https://myguide-mcp.srv1608402.hstgr.cloud/pulse-downtest
export MYGUIDE_WATCH_STATE_DIR=/opt/data/profiles/openbrain/myguide-watch-downtest
exec bash /opt/data/profiles/openbrain/scripts/myguide-watch.sh
```

  then `hermes -p openbrain cron create "* * * * *" --name myguide-watch-downtest --no-agent --script
  myguide-watch-downtest.sh --deliver whatsapp:Stephan --failure-deliver local --repeat 5` (inside the container as
  `hermes`). After about 5 minutes Stephan has ONE message „MyGuide ⚠️ nicht erreichbar seit … (HTTP 404)“. Then the
  job (if still listed), the wrapper and `myguide-watch-downtest/` removed.
- [ ] **Step 6: A red tile with details (Stephan):** Kosten → „Guthaben der Anbieter“ → Esri → „Ablauf“ = tomorrow →
  save. Within about 3 minutes one WhatsApp warning with a line „• Esri: …“. Then the real date back (the warning is
  not repeated; no all-clear).

### Task 3: Documentation and memory

- [ ] **Step 1:** spec §10.9 "As built" (merge, install time, the two WhatsApp checks with their times, deviations).
- [ ] **Step 2:** `CaptureBotDocu.md` section "MyGuide on the `openbrain` bot": the three messages and the 5-minute
  rule; `README.md` "Related: MyGuide on the WhatsApp bot": the same in one sentence each. Commit, push (Stephan's go
  from Task 2 covers these doc commits), `git pull` on the VPS.
- [ ] **Step 3 (MyGuide repo, branch, Stephan's go to merge):** `myguide/mcp/README.md` (the agent-watch line),
  `CLAUDE.md` decision-78 entry and `README.md` §1 row „MyGuide on the Hermes WhatsApp bot“: "… and once when the
  pulse could not be read for five minutes (and once when it is back); a red warning carries the tiles' `get_health`
  lines".
- [ ] **Step 4:** memory `project-myguide-agentic-mcp.md` and its `MEMORY.md` line.
