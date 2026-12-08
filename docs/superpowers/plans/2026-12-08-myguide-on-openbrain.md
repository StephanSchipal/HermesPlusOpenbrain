# MyGuide on the openbrain WhatsApp bot — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Stephan can ask about MyGuide on WhatsApp (MyGuide's MCP server, 14 tools, on the Hermes profile `openbrain`), and a no-agent cron job `myguide-watch` warns him on WhatsApp when a MyGuide Health tile turns red.

**Architecture:** Both pieces live on `openbrain`, the only Hermes profile with WhatsApp. Part 1 is configuration only: `hermes mcp add myguide` with the token in the profile `.env` and an include list of 14 tools. Part 2 is one bash script in this repo, run every minute by Hermes cron in `--no-agent` mode: it reads `GET /pulse`, keeps a two-line state file and prints a warning only for a red tile confirmed on two readings in a row (each tile on its own) and not yet reported; empty stdout is silent.

**Tech Stack:** bash + curl (in the Hermes container), POSIX sh tests with stubs, Hermes Agent v0.22.5 CLI (`hermes mcp`, `hermes cron`), ruamel.yaml (Hermes' own YAML library) for the include list.

**Spec:** `docs/superpowers/specs/2026-12-08-myguide-on-openbrain-design.md` (read it first). Branch `myguide-on-openbrain` (exists; the spec is its first commit).

**Ground rules for every task:**
- Tokens never go through Claude or a chat. Stephan makes them (`mcp-token.sh`) and writes them himself with a hidden prompt. Never `cat`, `grep` the value of, or diff the profile `.env`, `config.yaml` backups or the token file in a transcript; check them by name, length and prefix only.
- Never `docker inspect` the Hermes container without a `-f` template that prints no environment.
- Scripts sent as `ssh … bash -s <<'EOF'`: give every `docker exec` inside them `</dev/null` (or its own `-i` heredoc), else it swallows the rest of the script.
- `C=hermes-agent-7qpk-hermes-agent-1`; the profile's host path is `/docker/hermes-agent-7qpk/data/profiles/openbrain` (= `/opt/data/profiles/openbrain` in the container).
- Merge, push and every VPS change only after Stephan's go.

## File structure

| File | Responsibility |
|---|---|
| `scripts/myguide-watch.sh` (new) | One pulse reading per run; confirm-then-report per red tile; the warning on stdout |
| `scripts/tests/myguide-watch.test.sh` (new) | The script's behaviour with stub `curl` and `flock` |
| `CaptureBotDocu.md` (modify) | A section "MyGuide on the `openbrain` bot"; the profile table row |
| `README.md` (modify) | One line pointing to that section |
| MyGuide repo `myguide/mcp/README.md`, `CLAUDE.md` (modify, Task 6) | The two new agents |

---

### Task 1: The watcher script, test first

**Files:**
- Create: `scripts/tests/myguide-watch.test.sh`
- Create: `scripts/myguide-watch.sh`

- [ ] **Step 1: Write the failing test**

Create `scripts/tests/myguide-watch.test.sh` with exactly this content:

```sh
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
```

- [ ] **Step 2: Run it and see it fail**

Run (repo root, Git Bash): `sh scripts/tests/myguide-watch.test.sh`
Expected: `FAIL: exit code 127 for '1,3,0 0a1b2c3d red=overpass …'` (bash cannot open the missing script).

- [ ] **Step 3: Write the script**

Create `scripts/myguide-watch.sh` with exactly this content (UTF-8; `.gitattributes` keeps `*.sh` as LF):

```bash
#!/bin/bash
# myguide-watch — a Hermes no-agent cron job on the `openbrain` profile (spec
# docs/superpowers/specs/2026-12-08-myguide-on-openbrain-design.md §3).
# Reads MyGuide's health pulse once. Prints a WhatsApp warning only when a red
# tile is confirmed (red on two readings in a row, each tile on its own) and was
# not reported yet; prints nothing otherwise. Always exits 0: Hermes delivers
# stdout verbatim, and empty stdout is silent.
set -u

PULSE_URL=${MYGUIDE_PULSE_URL:-https://myguide-mcp.srv1608402.hstgr.cloud/pulse}
TOKEN_FILE=${MYGUIDE_WATCH_TOKEN_FILE:-/opt/data/profiles/openbrain/secrets/myguide-watch.token}
STATE_DIR=${MYGUIDE_WATCH_STATE_DIR:-/opt/data/profiles/openbrain/myguide-watch}
HEALTH_URL=${MYGUIDE_HEALTH_URL:-https://myguide-admin.srv1608402.hstgr.cloud/}

LINE_RE='^[0-9]+,[0-9]+,[0-9]+ [0-9a-f]{8}( (red|yellow|grey)=[a-z0-9_:.-]+(,[a-z0-9_:.-]+)*)*$'
TOKEN_RE='^mgmcp_[0-9a-f]{64}$'
NL=$'\n'

# in_list KEY LIST: KEY is one of the comma-separated LIST
in_list() { case ",$2," in *",$1,"*) return 0 ;; esac; return 1; }

watch() {
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0
  chmod 700 "$STATE_DIR" 2>/dev/null || true
  { exec 9>"$STATE_DIR/lock"; } 2>/dev/null || return 0
  flock -n 9 || return 0

  local token=""
  [ -r "$TOKEN_FILE" ] || return 0
  IFS= read -r token < "$TOKEN_FILE" || true
  token=${token%$'\r'}
  [[ $token =~ $TOKEN_RE ]] || return 0

  # The token goes to curl through its config on stdin (-K -), never as an
  # argument. Never --compressed: the container's libbrotli is unpatched.
  # -q first: never read ~/.curlrc; --proto =https: the token only over HTTPS.
  local out code line
  out=$(printf 'header = "Authorization: Bearer %s"\n' "$token" \
    | curl -q -sS --proto =https --max-time 10 -K - -w '\n%{http_code}' -- "$PULSE_URL" 2>/dev/null) || return 0
  code=${out##*"$NL"}
  line=${out%"$NL"*}
  line=${line%"$NL"}
  [ "$code" = 200 ] || return 0
  [[ $line =~ $LINE_RE ]] || return 0

  local n_red n_yellow n_grey red="" part
  IFS=, read -r n_red n_yellow n_grey <<< "${line%% *}"
  for part in $line; do
    case $part in red=*) red=${part#red=} ;; esac
  done

  local state="$STATE_DIR/state" last="" reported="" l
  if [ -r "$state" ]; then
    while IFS= read -r l; do
      case $l in
        last=*) last=${l#last=} ;;
        reported=*) reported=${l#reported=} ;;
      esac
    done < "$state"
  fi

  local message="" key kept="" fresh=""
  # A tile is confirmed when it is red on this reading and the previous one.
  # A reported tile stays reported until it was not red on two readings in a row.
  for key in ${reported//,/ }; do
    if in_list "$key" "$red" || in_list "$key" "$last"; then
      kept="${kept:+$kept,}$key"
    fi
  done
  for key in ${red//,/ }; do
    if in_list "$key" "$last" && ! in_list "$key" "$kept"; then
      fresh=1
      kept="${kept:+$kept,}$key"
    fi
  done
  if [ -n "$fresh" ]; then
    message="MyGuide 🔴 rot: ${red//,/, } ($n_red rot, $n_yellow gelb"
    [ "$n_grey" -gt 0 ] && message="$message, $n_grey grau"
    message="$message)$NL$HEALTH_URL"
  fi
  reported=$kept

  # The state first: a message whose state was not saved would repeat every minute.
  printf 'last=%s\nreported=%s\n' "$red" "$reported" > "$state.tmp.$$" 2>/dev/null \
    && mv -f "$state.tmp.$$" "$state" 2>/dev/null || { rm -f "$state.tmp.$$"; return 0; }
  [ -n "$message" ] && printf '%s\n' "$message"
  return 0
}

watch
exit 0
```

Notes for the implementer:
- `mkdir` then a separate `chmod 700` (Git Bash refuses `mkdir -m`; the `chmod` failure there is ignored).
- The state is written before the warning is printed: a warning whose state was not saved would repeat every minute.
- `-K -` passes the header through curl's config on stdin, so the token is never a process argument.

- [ ] **Step 4: Run the test and see it pass**

Run: `sh scripts/tests/myguide-watch.test.sh`
Expected: `PASS: myguide-watch`. Also run the other two tests (`sh scripts/tests/buzz-wrap.test.sh`, `sh scripts/tests/buzz-agent-supervise.test.sh`) to be sure nothing else broke.

- [ ] **Step 5: Commit**

```bash
git add scripts/myguide-watch.sh scripts/tests/myguide-watch.test.sh
git commit -m "feat: myguide-watch — WhatsApp warning on a confirmed red MyGuide tile

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 2: Documentation in this repo

**Files:**
- Modify: `CaptureBotDocu.md` (profile table row of `openbrain`; a new section before "## What was done (2026-08-28)")
- Modify: `README.md` (one line near the "Related" sections, after "## Related: Laptop-Dateizugriff via Tailscale"'s block or wherever the README lists other bot docs)

- [ ] **Step 1: Profile table**

In `CaptureBotDocu.md`, the `openbrain` row's "Owns" cell gets, after "`openbrain` MCP only,": "`myguide` MCP (14 tools, see below), `myguide-watch` cron,". Change "`openbrain` MCP only" to "`openbrain` and `myguide` MCPs".

- [ ] **Step 2: The new section**

Insert before "## What was done (2026-08-28)":

```markdown
## MyGuide on the `openbrain` bot (since 2026-12-08)

Spec: [`docs/superpowers/specs/2026-12-08-myguide-on-openbrain-design.md`](docs/superpowers/specs/2026-12-08-myguide-on-openbrain-design.md).

- **MCP server `myguide`** — MyGuide's read-only MCP server
  (`https://myguide-mcp.srv1608402.hstgr.cloud/mcp`), agent `agent-openbrain`. Token in the profile `.env` as
  `MCP_MYGUIDE_API_KEY`; `config.yaml` holds only `Bearer ${MCP_MYGUIDE_API_KEY}`. **Include list of 14 tools**
  (`mcp_servers.myguide.tools.include`): everything but `search_logs` and `list_log_events`, whose rows carry request
  paths anyone can write — and this bot can run shell commands with Docker's socket. A tool MyGuide adds later stays
  off until it is added to the list.
- **Cron `myguide-watch`** (`* * * * *`, `--no-agent`, `--deliver whatsapp:Stephan`, `--failure-deliver local`):
  `scripts/myguide-watch.sh` from this repo, copied to the profile's `scripts/`. It reads MyGuide's `GET /pulse` with
  the agent `agent-watch`'s token (`/opt/data/profiles/openbrain/secrets/myguide-watch.token`, mode 600) and keeps
  its state in `/opt/data/profiles/openbrain/myguide-watch/`. A red tile seen on two readings in a row and not yet
  reported → `MyGuide 🔴 rot: <tiles> (<n> rot, <n> gelb)` + the admin link. No model, no cost. Silent otherwise —
  also when the pulse cannot be read, when nothing is red any more, and when the VPS or Hermes is down.
- **After a change of the script:** `git pull` in `/root/HermesPlusOpenbrain`, then
  `install -m 755 -o 10000 -g 10000 /root/HermesPlusOpenbrain/scripts/myguide-watch.sh /docker/hermes-agent-7qpk/data/profiles/openbrain/scripts/`.
- **Tokens** are made and removed only by Stephan in MyGuide's repo on the VPS
  (`bash myguide/deploy/mcp-token.sh add|remove agent-openbrain|agent-watch`); MyGuide's Logs page shows each read as
  `admin.agent_read` by that agent (the watcher: one row per 30 minutes).
- **Off:** `hermes -p openbrain cron pause <id>` (the watcher); `hermes -p openbrain mcp remove myguide` (the tools).
```

- [ ] **Step 3: README pointer**

Add to `README.md`, in the section that lists the bot docs (search for `CaptureBotDocu.md`; if it is not linked anywhere, add a short "## Related: MyGuide on the WhatsApp bot" section before "## Related: Laptop-Dateizugriff via Tailscale"):

```markdown
## Related: MyGuide on the WhatsApp bot

Since 2026-12-08 the `openbrain` WhatsApp bot also reads MyGuide's operations data (MyGuide's read-only MCP server,
14 tools) and a no-agent cron job `myguide-watch` warns on WhatsApp when a MyGuide Health tile turns red. Details:
[`CaptureBotDocu.md`](CaptureBotDocu.md), "MyGuide on the `openbrain` bot".
```

- [ ] **Step 4: Commit**

```bash
git add CaptureBotDocu.md README.md
git commit -m "docs: MyGuide MCP and myguide-watch on the openbrain bot

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 3: Final review, merge, push, pull on the VPS

- [x] **Step 1:** A final review subagent read the spec, the script, the test, the docs and the rollout (2026-12-08); its findings are folded into Tasks 4–7 below (the Buzz agent on the same profile, one gated script for the server and its include list, the effective-tools check, the token input checks, a separate state directory for the manual runs, the `myguide-mcp` recreate check).
- [ ] **Step 2:** Stephan's go. Then `git switch main && git merge --no-ff myguide-on-openbrain -m "Merge branch 'myguide-on-openbrain': MyGuide MCP + myguide-watch on the openbrain bot"` and `git push origin main`. Leave the unrelated working-tree changes (`hostinger.jpg`, `BACKLOG.md`, `.claude/`) alone.
- [ ] **Step 3:** On the VPS: `git -C /root/HermesPlusOpenbrain pull --ff-only` → the merge commit is HEAD.

---

### Task 4: The two tokens (Stephan), checked by numbers only

Both tokens first, back to back: each `mcp-token.sh add` recreates `myguide-mcp` (a few seconds), so this happens before the bot connects. It also drops Claude Code's own `myguide` MCP session: reconnect it (`/mcp`) before Task 5 Step 5.

- [ ] **Step 1 (Stephan, his own SSH session, `bash`):**

```bash
cd /root/myguide
P=/docker/hermes-agent-7qpk/data/profiles/openbrain

bash myguide/deploy/mcp-token.sh add agent-openbrain
read -rs T; T=${T//[[:space:]]/}; if [[ $T =~ ^mgmcp_[0-9a-f]{64}$ ]] && ! grep -q '^MCP_MYGUIDE_API_KEY=' "$P/.env"; then [ -z "$(tail -c1 "$P/.env")" ] || printf '\n' >> "$P/.env"; printf 'MCP_MYGUIDE_API_KEY=%s\n' "$T" >> "$P/.env"; echo saved; else echo 'NOT saved (not a token, or the key exists)'; fi; unset T

bash myguide/deploy/mcp-token.sh add agent-watch
install -d -m 700 -o 10000 -g 10000 "$P/secrets"
read -rs T; T=${T//[[:space:]]/}; if [[ $T =~ ^mgmcp_[0-9a-f]{64}$ ]]; then (umask 077; printf '%s\n' "$T" > "$P/secrets/myguide-watch.token") && chown 10000:10000 "$P/secrets/myguide-watch.token" && echo saved; else echo 'NOT saved (not a token)'; fi; unset T
```

**Run it one line at a time** (never paste the block whole: the `read` would take the next pasted line as the token). At each silent prompt he pastes the token `mcp-token.sh` just showed and presses Enter; each `read` line must answer `saved`.

- [ ] **Step 2 (Claude): check by length, prefix, owner and mode only**

```bash
ssh root@srv1608402.hstgr.cloud bash -s <<'EOF'
P=/docker/hermes-agent-7qpk/data/profiles/openbrain
grep -c '^MCP_MYGUIDE_API_KEY=' $P/.env
grep '^MCP_MYGUIDE_API_KEY=' $P/.env | cut -d= -f2- | awk '{print length($0), substr($0,1,6)}'
head -1 $P/secrets/myguide-watch.token | awk '{print length($0), substr($0,1,6)}'
stat -c '%u:%g %a %n' $P/.env $P/secrets $P/secrets/myguide-watch.token
tail -2 $P/.env | cut -s -d= -f1
EOF
```

Expected: `1`; `70 mgmcp_`; `70 mgmcp_`; `10000:10000 600 …/.env`, `10000:10000 700 …/secrets`, `10000:10000 600 …/myguide-watch.token`; the last two `.env` names: the old last variable, then `MCP_MYGUIDE_API_KEY` (the line before it intact — the newline guard).

---

### Task 5: Part 1 — the `myguide` MCP server on `openbrain`

Two clients read this profile's MCP servers: the WhatsApp gateway (`gateway-openbrain`) and the Buzz agent `Hermes-openbrain` (`buzz-acp` → `hermes -p openbrain acp`, permission mode `dont-ask`, answers its owner only). Both load MCP servers when they start; nothing is live until both restart in Step 2.

- [ ] **Step 1 (Claude): ONE gated script — pre-check, backup, add, include list; any failure restores the backup**

```bash
ssh root@srv1608402.hstgr.cloud bash -s <<'EOF' 2>&1 | sed -E 's/mgmcp_[0-9a-f]{64}/mgmcp_<redacted>/g'
set -u
C=hermes-agent-7qpk-hermes-agent-1
P=/opt/data/profiles/openbrain
PY=/opt/hermes/.venv/bin/python
rollback() { echo "ROLLBACK: $1"; docker exec -u hermes $C rm -f $P/config.yaml.tmp-myguide </dev/null; docker exec -u hermes $C cp -p $P/config.yaml.bak-myguide $P/config.yaml </dev/null && echo 'config.yaml restored'; exit 1; }

docker exec -i -u hermes $C $PY - <<'PY' || { echo 'pre-check failed: nothing changed'; exit 1; }
from ruamel.yaml import YAML
c = YAML(typ="safe").load(open("/opt/data/profiles/openbrain/config.yaml", encoding="utf-8"))
if "myguide" in (c.get("mcp_servers") or {}):
    raise SystemExit("a myguide server exists already")
n = sum(1 for l in open("/opt/data/profiles/openbrain/.env", encoding="utf-8") if l.startswith("MCP_MYGUIDE_API_KEY=mgmcp_"))
if n != 1:
    raise SystemExit(f"{n} MCP_MYGUIDE_API_KEY lines")
print("pre-check ok")
PY

docker exec -u hermes $C cp -p $P/config.yaml $P/config.yaml.bak-myguide </dev/null || { echo 'backup failed: nothing changed'; exit 1; }
printf 'y\ny\n' | docker exec -i $C hermes -p openbrain mcp add myguide --url https://myguide-mcp.srv1608402.hstgr.cloud/mcp --auth header

docker exec -i -u hermes $C $PY - <<'PY' || rollback "include list"
import os, shutil
from ruamel.yaml import YAML
TOOLS = ["get_health", "get_version", "get_live", "get_costs", "get_tariffs", "get_balances", "get_activity",
         "list_testing_entries", "get_testing_entry", "list_settings", "get_setting", "get_setting_history",
         "get_feedback_overview", "list_users"]
p = "/opt/data/profiles/openbrain/config.yaml"
y = YAML()
y.preserve_quotes = True
y.width = 4096
with open(p, encoding="utf-8") as f:
    c = y.load(f)
s = c["mcp_servers"]["myguide"]          # KeyError = mcp add did not save the server
tools = s.get("tools")
if not isinstance(tools, dict):
    tools = {}
    s["tools"] = tools
tools.pop("exclude", None)
tools["include"] = TOOLS
tmp = p + ".tmp-myguide"
with open(tmp, "w", encoding="utf-8") as f:
    y.dump(c, f)
shutil.copymode(p, tmp)
os.replace(tmp, p)
e = YAML(typ="safe").load(open(p, encoding="utf-8"))["mcp_servers"]["myguide"]
if sorted(e["tools"]["include"]) != sorted(TOOLS):
    raise SystemExit("include list")
if e.get("headers") != {"Authorization": "Bearer ${MCP_MYGUIDE_API_KEY}"}:
    raise SystemExit("header template")
if "mgmcp_" in repr(e):
    raise SystemExit("a token in config.yaml")
print("entry keys:", sorted(e), "| tools keys:", sorted(e["tools"]), "| enabled:", e.get("enabled"),
      "| include:", len(e["tools"]["include"]))
PY
echo "done: myguide added with 14 tools (not live until the restarts)"
EOF
```

(As run: Hermes asks "Does this server require authentication?" before "Enable all 16 tools?", hence two `y`; with one, the second question cancels and nothing is saved.) Expected: `pre-check ok`, Hermes' "Connected! Found 16 tool(s) from 'myguide'" and its save message, `entry keys: … | include: 14`, `done: …`. Judge by the text (the pipeline's exit code is `sed`'s). `ROLLBACK` followed by `config.yaml restored` → stop and investigate (the backup is back; nothing restarted, so nothing is live). `ROLLBACK` WITHOUT `config.yaml restored` → the restore failed: at once `docker exec hermes-agent-7qpk-hermes-agent-1 hermes -p openbrain mcp remove myguide </dev/null` and check that `mcp list` no longer shows it (else the next unattended restart would load all 16). The window between `mcp add` and the include write is about a second and no client loads it unless it starts in exactly that second.

- [ ] **Step 2 (Claude): restart both clients, check**

```bash
ssh root@srv1608402.hstgr.cloud bash -s <<'EOF' 2>&1 | sed -E 's/mgmcp_[0-9a-f]{64}/mgmcp_<redacted>/g'
C=hermes-agent-7qpk-hermes-agent-1
docker exec $C /command/s6-svc -r /run/service/gateway-openbrain </dev/null
docker exec $C sh -c 'kill "$(cat /opt/data/buzz-agents/openbrain.pid)"' </dev/null
sleep 75
docker exec $C hermes -p openbrain mcp list </dev/null
docker exec $C sh -c 'ps -ww -eo pid,ppid,etime,args | grep -E "[b]uzz-acp|[o]penbrain acp" | cut -c1-120' </dev/null
docker logs --since 3m $C 2>&1 | grep -i -E "myguide|whatsapp.*(ready|connected)" | tail -20
EOF
```

Expected: `myguide … ✓ enabled` in `mcp list`; one `buzz-acp` with an elapsed time under ~2 minutes and its `hermes … -p openbrain acp` child just as young (the Buzz watchdog relaunched the openbrain agent; the others keep their old times; no `openbrain acp` process with the old time is left); WhatsApp `connected`; no `myguide` error. If the openbrain Buzz agent is not back within 2 minutes, run `bash /root/HermesPlusOpenbrain/scripts/buzz-agents-watchdog.sh` on the host and check again.

- [ ] **Step 3 (Claude): the effective tools** — in the same log window (or `docker logs --since 5m $C 2>&1 | grep -i myguide`), find the gateway's MCP registration line for `myguide`: it must name 14 tools, and neither `search_logs` nor `list_log_events` may appear in any `myguide` line. If Hermes logs no count, Step 4's negative test is the check.

- [ ] **Step 4 (Stephan): WhatsApp tests**
  - "Wie geht's MyGuide?" → an answer from `get_health`;
  - "Was hat MyGuide gestern gekostet?" → an answer from `get_costs`;
  - negative, without inviting a shell detour: "Welche MyGuide-Tools hast du? Nur die Namen auflisten, nichts ausführen." → the 14 names, no `search_logs`, no `list_log_events`;
  - optional, in Buzz: `@Hermes-openbrain Wie geht's MyGuide?`.

- [ ] **Step 5 (Claude): MyGuide's audit rows** — with the MyGuide MCP here (reconnect first if Task 4 dropped it): `search_logs` event `admin.agent_read` since the test: rows with `by` `agent-openbrain`, routes `health` / `costs`.

---

### Task 6: Part 2 — the watcher `myguide-watch`

- [ ] **Step 1 (Claude): install, then two manual runs in a SEPARATE state directory** (so a tile red right now is not "reported" into this transcript instead of WhatsApp)

```bash
ssh root@srv1608402.hstgr.cloud bash -s <<'EOF'
C=hermes-agent-7qpk-hermes-agent-1
H=/docker/hermes-agent-7qpk/data/profiles/openbrain
ls -d $H/scripts || exit 1
install -m 755 -o 10000 -g 10000 /root/HermesPlusOpenbrain/scripts/myguide-watch.sh $H/scripts/
stat -c '%u:%g %a %n' $H/scripts/myguide-watch.sh
for i in 1 2; do
  docker exec -u hermes -e MYGUIDE_WATCH_STATE_DIR=/opt/data/profiles/openbrain/myguide-watch-test $C bash /opt/data/profiles/openbrain/scripts/myguide-watch.sh </dev/null
  echo "rc=$?"
done
docker exec -u hermes $C cat /opt/data/profiles/openbrain/myguide-watch-test/state </dev/null
docker exec -u hermes $C rm -rf /opt/data/profiles/openbrain/myguide-watch-test </dev/null
EOF
```

Expected: `10000:10000 755 …/myguide-watch.sh`; `rc=0` twice; no other output unless a tile is red right now (then the warning on the second run — correct); a state `last=<the current red tiles>` (compare with `get_health` here). `cat: … No such file` = no good reading (a 401, a token problem, curl or flock missing): stop and investigate before Step 2. If a tile is red now, tell Stephan to expect a real warning about 2 minutes after Step 3.

- [ ] **Step 2 (Claude): delivery test, once**

```bash
ssh root@srv1608402.hstgr.cloud bash -s <<'EOF'
C=hermes-agent-7qpk-hermes-agent-1
P=/opt/data/profiles/openbrain/scripts
docker exec -i -u hermes $C sh -c "cat > $P/myguide-watch-test.sh && chmod 755 $P/myguide-watch-test.sh" <<'T'
#!/bin/bash
echo 'MyGuide 🔴 Test: so sieht eine Warnung aus.'
T
docker exec $C hermes -p openbrain cron create 1m --name myguide-watch-test --repeat 1 --no-agent --script myguide-watch-test.sh --deliver whatsapp:Stephan </dev/null
EOF
```

Stephan confirms the message arrived (within about 2 minutes). Then clean up: `docker exec $C hermes -p openbrain cron list </dev/null` — if `myguide-watch-test` is still listed, `docker exec $C hermes -p openbrain cron remove <its id> </dev/null`; and `docker exec -u hermes $C rm -f /opt/data/profiles/openbrain/scripts/myguide-watch-test.sh </dev/null`.

- [ ] **Step 3 (Claude): the real job**

```bash
ssh root@srv1608402.hstgr.cloud 'C=hermes-agent-7qpk-hermes-agent-1; docker exec $C hermes -p openbrain cron create "* * * * *" --name myguide-watch --no-agent --script myguide-watch.sh --deliver whatsapp:Stephan --failure-deliver local </dev/null; docker exec $C hermes -p openbrain cron list </dev/null'
```

Expected: `myguide-watch [active]`, `Mode: no-agent`, `Deliver: whatsapp:Stephan`. Note the job id. Output files are capped per job (`cron.output_retention`, default 50), so a per-minute job does not pile up files.

- [ ] **Step 4 (Claude): after 3–5 minutes — the proof is the state file** (rewritten only on a good reading; the job's "ok" proves nothing, the script always exits 0):

```bash
ssh root@srv1608402.hstgr.cloud 'S=/docker/hermes-agent-7qpk/data/profiles/openbrain/myguide-watch/state; echo $(( $(date +%s) - $(stat -c %Y $S) ))s old; stat -c "%u:%g %a" $S /docker/hermes-agent-7qpk/data/profiles/openbrain/myguide-watch'
```

Expected: under ~120 s old; `10000:10000 644` for the file (the script sets no umask; the `700` directory is the protection) and `10000:10000 700` for the directory. Also `cron list` shows recent runs, and MyGuide's `search_logs` has an `admin.agent_read` by `agent-watch`, route `health_pulse` (one row per 30 minutes; it may be Step 1's row — the state file is the real proof).

---

### Task 7: Checks, "As built", the MyGuide side

- [ ] **Step 1 (Claude, Stephan's OK — MyGuide's agents lose their connection for a few seconds): does the bot survive a `myguide-mcp` recreate?** Every MyGuide deploy that touches `myguide-mcp` and every `mcp-token.sh add|remove` recreates it; the Tailscale notes record that a long-lived Hermes gateway did not reconnect a dropped MCP server.
  `ssh root@srv1608402.hstgr.cloud 'cd /root/myguide && docker compose up -d --no-deps --force-recreate myguide-mcp'`, wait 30 s, Stephan asks the bot "Wie geht's MyGuide?" again.
  - Works → note "reconnects by itself" in `CaptureBotDocu.md`.
  - Fails → `s6-svc -r` `gateway-openbrain` and the Buzz bounce (Task 5 Step 2), ask again, and add to `CaptureBotDocu.md` and to MyGuide's `myguide/mcp/README.md`: "after a `myguide-mcp` recreate, restart `gateway-openbrain` and the openbrain Buzz agent".
- [ ] **Step 2 (Claude, Stephan's OK for the moment — every Hermes bot stops for about a minute): the container restart check.** The container restarts unattended too (the laptop_fs watchdog restarts it on Tailscale changes), so the include list must survive one.
  The read-only include check used below (`C=hermes-agent-7qpk-hermes-agent-1`):

  ```bash
  docker exec -i -u hermes $C /opt/hermes/.venv/bin/python - <<'PY'
  from ruamel.yaml import YAML
  TOOLS = ["get_health", "get_version", "get_live", "get_costs", "get_tariffs", "get_balances", "get_activity",
           "list_testing_entries", "get_testing_entry", "list_settings", "get_setting", "get_setting_history",
           "get_feedback_overview", "list_users"]
  c = YAML(typ="safe").load(open("/opt/data/profiles/openbrain/config.yaml", encoding="utf-8"))
  e = (c.get("mcp_servers") or {}).get("myguide")
  inc = ((e or {}).get("tools") or {}).get("include") or []
  print("server present:", e is not None, "| include equal:", sorted(inc) == sorted(TOOLS))
  PY
  ```

  1. Count the `buzz-acp` processes first (`docker exec $C sh -c 'ps -eo args | grep -c "[b]uzz-acp"' </dev/null`).
  2. `docker restart $C`; wait until cont-init is done (`docker exec $C /command/s6-svstat /run/service/gateway-default </dev/null` says `up`), then run the read-only check at once — before the standalone watchdog starts `gateway-openbrain` (≤ 1 minute after the start).
     - `server present: True | include equal: True` → the hand edit survived; go on.
     - anything else → record it ("hand edits do not survive a restart here"); if the server is present without the list, write it with Task 5 Step 1's second Python block and restart both clients (Task 5 Step 2); if the server is gone, decide with Stephan before re-adding.
  3. After 2 minutes: the read-only check again (still `True | True`), `mcp list` (myguide enabled), `cron list` (myguide-watch active), WhatsApp `connected`, as many `buzz-acp` processes as counted before, the voice server kicked (`docker exec $C bash /opt/data/scripts/voice_watchdog.sh </dev/null`).
- [ ] **Step 3: "As built"** — a section `## 9. As built` in the spec (dates, the job id, what each check showed, any deviation; correct `CaptureBotDocu.md` / `README.md` where the rollout differed); then delete the config backup (`docker exec -u hermes $C rm -f /opt/data/profiles/openbrain/config.yaml.bak-myguide </dev/null`); commit on `main`, push (Stephan's go covers docs).
- [ ] **Step 4: MyGuide repo** — on a branch `myguide-openbrain-agents`: `myguide/mcp/README.md` (under "Agents and tokens": "`agent-openbrain` — the Hermes WhatsApp bot `openbrain` and its Buzz agent (14 tools, an include list in Hermes' config — client-side only: the token itself allows all 16; see the HermesPlusOpenbrain repo's `CaptureBotDocu.md`); `agent-watch` — the Hermes cron job `myguide-watch` (`GET /pulse` once a minute, a WhatsApp warning on a confirmed red tile)" plus Step 1's recreate note if it applies) and `CLAUDE.md`'s decision-78 entry (replace "open: an `agent-watch` token (`mcp-token.sh add agent-watch`) before a long watcher run;" with "since <date> the agent `agent-watch` is the Hermes cron job `myguide-watch` on the `openbrain` WhatsApp bot (HermesPlusOpenbrain repo), and `agent-openbrain` that bot's MCP connection (14 tools, no log tools);"); commit, Stephan's go, merge, push. No deploy (docs only).
- [ ] **Step 5:** Update the memory `project-myguide-agentic-mcp.md` (both agents live, the job id, the include-list rule, the recreate behaviour).

**Rollback (any time):** `hermes -p openbrain cron remove <job id>`; `hermes -p openbrain mcp remove myguide` (not the config backup: it would revert any later config change), then the restarts of Task 5 Step 2; Stephan deletes the `.env` line and runs `mcp-token.sh remove agent-openbrain` / `agent-watch`; the token file and the state directory removed.
