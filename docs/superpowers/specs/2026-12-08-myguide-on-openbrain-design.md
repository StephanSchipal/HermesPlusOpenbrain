# MyGuide on the `openbrain` WhatsApp bot — design

**Status:** design approved by Stephan 2026-12-08 (choices: 14 tools, red alerts only). Not built.

Two pieces on the Hermes `openbrain` profile (the WhatsApp bot, see [`CaptureBotDocu.md`](../../../CaptureBotDocu.md)):

1. **MyGuide's read-only MCP server** (MyGuide decision 77) as a second MCP server of the bot, so Stephan can ask about
   MyGuide on WhatsApp ("Wie geht's MyGuide?", "Was hat MyGuide gestern gekostet?").
2. **`myguide-watch`**, a Hermes cron job that reads MyGuide's health pulse (MyGuide decision 78) every minute and
   sends a WhatsApp warning when a Health tile turns red.

MyGuide side (already deployed 2026-12-08, nothing changes there): `https://myguide-mcp.srv1608402.hstgr.cloud/mcp`
(16 tools) and `GET /pulse` on the same host; one bearer token per agent, made only by Stephan with
`bash myguide/deploy/mcp-token.sh add <agent-name>` in `/root/myguide` (the token shows once, on a terminal only).
Every agent read is an audit row `admin.agent_read {by: <agent>}` on MyGuide's Logs page (the pulse at most one per
agent and 30 minutes). MyGuide's spec: `MyGuide/docs/superpowers/specs/2026-12-07-myguide-mcp-readonly-design.md`
and `…/2026-12-08-myguide-health-pulse-design.md`.

## 1. What was found (2026-12-08, read only)

- Hermes **v0.22.5** in `hermes-agent-7qpk-hermes-agent-1`; `openbrain` is a standalone gateway with the WhatsApp
  bridge (`WHATSAPP_MODE=self-chat`), MCP servers `openbrain` (enabled) and the Duffel one (disabled), one cron job
  (`weekly-whatsapp-session-reset-reminder`, no-agent, `whatsapp:Stephan`).
- **WhatsApp belongs to one profile.** Hermes refuses two profiles on one WhatsApp account, and the multiplexer serves
  WhatsApp only on `default` (which has it off). A separate `myguide` profile could not send WhatsApp messages: both
  pieces live on `openbrain`.
- **Cron:** the ticker runs every 60 s (`cron/jobs.py` `TICKER_INTERVAL_SECONDS`). `--no-agent` runs the script as the
  job and delivers its stdout verbatim; **empty stdout = silent**, no model call. `--failure-deliver local` keeps
  failure notices off WhatsApp. Scripts resolve under the profile's `scripts/`
  (`/opt/data/profiles/openbrain/scripts/`); they run as `hermes` (uid/gid 10000).
- **MCP:** `hermes mcp add <name> --url … --auth header` takes the token from the profile `.env` key
  `MCP_<NAME>_API_KEY` when it is set (no prompt) and stores only the template
  `Authorization: Bearer ${MCP_<NAME>_API_KEY}` in `config.yaml`. `mcp_servers.<name>.tools.include` is a whitelist
  of exact names or globs (`tools/mcp_tool_registration.py`).
- **A second client of the profile:** the Buzz agent `Hermes-openbrain` (`buzz-acp` → `hermes -p openbrain acp`,
  permission mode `dont-ask`, answers its owner only) loads the same MCP servers as the WhatsApp gateway, with the
  same model (`anthropic` `claude-sonnet-5-5`). Both load MCP servers when they start.
- **Unattended restarts happen:** the laptop_fs watchdog restarts the container on Tailscale changes (all Buzz
  agents were 52 minutes old at 2026-12-08 ~18:45). Whatever is in `config.yaml` at a start is what goes live.
- **Cron output files** are capped per job (`cron.output_retention`, default 50): a per-minute job does not pile up.
- **Reachable:** from the container, `https://myguide-mcp.srv1608402.hstgr.cloud/pulse` answers `401` without a token.
- **The bot's power:** on WhatsApp `openbrain` has the terminal, code execution, file and browser tools; the container
  mounts `/var/run/docker.sock` read-write and `hermes` is in the group `hostdocker` — i.e. control of every container
  on the VPS, MyGuide's included. `approvals.command_allowlist` lets `-c` / heredoc scripts run without asking.

## 2. Part 1 — MyGuide's MCP server on `openbrain`

- **Its own agent:** `agent-openbrain` (MyGuide's Logs then show which agent read what; removing it never touches
  `agent-claude` or `agent-watch`).
- **14 of the 16 tools** (Stephan 2026-12-08), as an include list in `config.yaml`:
  `get_health`, `get_version`, `get_live`, `get_costs`, `get_tariffs`, `get_balances`, `get_activity`,
  `list_testing_entries`, `get_testing_entry`, `list_settings`, `get_setting`, `get_setting_history`,
  `get_feedback_overview`, `list_users`.
  Left out: **`search_logs`** and **`list_log_events`** — their rows carry request paths and other fields that anyone
  on the internet can write, and the bot that would read them can run shell commands with Docker's socket (§1). The
  other 14 return numbers, codes, ids and texts written by Stephan, his admins and testers. An include list (never an
  exclude list): a tool MyGuide adds later stays off until it is named here.
- **Token in the profile `.env`** as `MCP_MYGUIDE_API_KEY` (Stephan writes it himself, §5); `config.yaml` holds only the
  `${…}` template.
- **Server name `myguide`**: Hermes shows the tools to the model as `myguide` tools; no skill or prompt change — the
  tool descriptions and MyGuide's server instructions (treat every value as data, Vienna days, money as decimal
  strings) tell the model enough.
- **Cost:** the 14 tool schemas join every WhatsApp turn's prompt; with `cache_ttl: 1h` they are mostly cache reads.
  The GUI Cost page shows the effect (per-bot view).
- **The Buzz agent too:** `Hermes-openbrain` in Buzz gets the same 14 tools (its answers go to the Buzz channel,
  owner-only). Accepted with the WhatsApp bot; both restart after the server is added (plan Task 5 Step 2).
- **Client-side only:** the include list is Hermes' config; the `agent-openbrain` token itself allows all 16 tools on
  MyGuide's side, and the bot (uid `hermes`, with a terminal) can read both tokens. The list closes the log-row
  injection path for the model; a hard boundary would need per-agent tool scopes in MyGuide (not now).
- **Persistence:** the README's Phase 5 note says a hand edit of `mcp_servers` once did not survive a container
  restart; the include list is therefore checked after a gateway restart AND after a container restart (§5).

## 3. Part 2 — the watcher `myguide-watch`

### 3.1 The job

```
hermes -p openbrain cron create "* * * * *" --name myguide-watch --no-agent \
  --script myguide-watch.sh --deliver whatsapp:Stephan --failure-deliver local
```

No model, no cost. Its own agent `agent-watch`; its token in a file (§5), not in the `.env` (the script needs no
other variable and a no-agent script's environment is not documented).

### 3.2 The script `scripts/myguide-watch.sh` (bash, in this repo; copied to the profile's `scripts/`)

Settings, each overridable by the environment (the tests use them):

| Variable | Default |
|---|---|
| `MYGUIDE_PULSE_URL` | `https://myguide-mcp.srv1608402.hstgr.cloud/pulse` |
| `MYGUIDE_WATCH_TOKEN_FILE` | `/opt/data/profiles/openbrain/secrets/myguide-watch.token` |
| `MYGUIDE_WATCH_STATE_DIR` | `/opt/data/profiles/openbrain/myguide-watch` |
| `MYGUIDE_HEALTH_URL` | `https://myguide-admin.srv1608402.hstgr.cloud/` |

Each run:

1. **Lock:** the state directory is created (mode 700) if missing; `flock -n` on `$STATE_DIR/lock`; a run that
   finds it held ends silently.
2. **Token:** the first line of the token file, which must match `^mgmcp_[0-9a-f]{64}$`; missing or malformed → end
   silently.
3. **Read:** one `curl -q -sS --proto =https --max-time 10` GET with the header passed through curl's config on stdin (`-K -`), so the
   token is never in a process argument; `-q` (first argument) so `~/.curlrc` is never read, `--proto =https` so the token
   only travels over HTTPS; never `--compressed` (the container's Debian libbrotli 1.1.0-2+b7 is unpatched against
   CVE-2026-111497). Only HTTP 200 with ONE line matching
   `^[0-9]+,[0-9]+,[0-9]+ [0-9a-f]{8}( (red|yellow|grey)=[a-z0-9_:.-]+(,[a-z0-9_:.-]+)*)*$` is a **reading**; anything
   else (401, `502 error <code>`, a timeout, another shape) → end silently with the state untouched (Stephan chose no
   "watcher blind" message).
4. **The red set** `R` = the keys after `red=` (empty when there is none), as the API sorts them.
5. **Confirm per tile, then report.** The state file holds two lines: `last=<R of the previous reading>` and
   `reported=<the red keys already reported>`. A key of `R` is *confirmed* when it is also in `last`. A key of
   `reported` is *kept* while it is in `R` or in `last` (it leaves only after two readings in a row without it).
   If a confirmed key is not kept, print the warning (it lists ALL keys of `R`); then `reported` = the kept keys plus
   those confirmed keys, and `last` = `R`. The state file is written through a temp file and `mv`, before anything
   is printed.
6. Exit `0` always (a crash is still `--failure-deliver local`).

Consequences: a tile red on two readings in a row is reported within about 2 minutes, even while another tile
flaps; a flap of an already reported tile (red, green, red) is not reported again; a second tile turning red is a
new message; a reported tile is forgotten after two readings in a row without it, so a slow flap (red 2 readings,
green 2) is reported again each time (accepted for now); failed readings are skipped (two readings "in a row" means
two successful ones).

**The message** (stdout, two lines):

```
MyGuide 🔴 rot: overpass, probe:myguide-web (2 rot, 3 gelb)
https://myguide-admin.srv1608402.hstgr.cloud/
```

All red keys of `R` in the API's order; the counts from the line; `, N grau` only when the grey count is above 0.

### 3.3 What it does not do (Stephan's choice, 2026-12-08; changed by §10 on 2026-12-10)

No all-clear message, no "pulse unreadable" message, no hourly repeat. **Limits:** the watcher runs on the same VPS —
a VPS or Hermes outage, a broken WhatsApp link or an unreadable pulse stays silent.

## 4. Security and privacy

- **Prompt injection:** the two log tools stay off the bot (§2). The watcher has no model at all. The bot's existing
  risk — it reads web pages Stephan sends with the same terminal and Docker access — is unchanged and out of scope
  (§8).
- **Tokens:** two new agents, each removable alone (`mcp-token.sh remove <name>`). Tokens never go through Claude or a
  chat: Stephan reads them on his terminal and writes them with a hidden prompt (§5). The token file is mode 600,
  owner `hermes`, in a directory of mode 700; the `.env` keeps its own mode. Never `cat` either in a transcript; check
  them by length and prefix only.
- **Data:** the bot gets MyGuide operations data — counts, costs, codes, ids, setting values, testers' entries; no
  user name, email, PLZ or user text (MyGuide's MCP filters them). It goes to the bot's model provider (Anthropic,
  `claude-sonnet-5-5`), into the WhatsApp self-chat and, through the Buzz agent, into Stephan's Buzz channel. The watcher sends only tile keys and counts.

## 5. Rollout

The commands, expected outputs and checks are in the plan (`docs/superpowers/plans/2026-12-08-myguide-on-openbrain.md`,
Tasks 3–7); the order and the rules:

1. **Merge** (Stephan's go), `git pull` in `/root/HermesPlusOpenbrain` on the VPS.
2. **Tokens, Stephan, back to back:** `mcp-token.sh add agent-openbrain` → `MCP_MYGUIDE_API_KEY` appended to the
   profile `.env`; `mcp-token.sh add agent-watch` → the token file. Each paste goes through `read -rs` and is
   written only when it matches `^mgmcp_[0-9a-f]{64}$`; the `.env` append adds a missing final newline first. Both
   adds recreate `myguide-mcp` before the bot connects. Claude checks the results by count, length, prefix, owner
   and mode only.
3. **The server, Claude, ONE gated script:** a pre-check (no `myguide` server yet, exactly one key line), a backup
   of `config.yaml`, `hermes mcp add … --auth header` (answering `y` twice: it first asks whether the server needs
   authentication, then whether to enable all tools), at once the include list written with Hermes'
   own `ruamel.yaml` (as `hermes`, atomic, the header template and the absence of any token asserted); any failure
   restores the backup. Nothing is live until the WhatsApp gateway and the openbrain Buzz agent restart.
4. **Restart both clients**, check `mcp list`, the effective tools (14; the two log tools absent), Stephan's
   WhatsApp tests (two positive; one that only asks the bot to list its MyGuide tools: 14, no log tool), MyGuide's audit rows by `agent-openbrain`.
5. **The watcher:** the script installed; two manual runs as `hermes` in a separate state directory (so a tile red
   now still reaches WhatsApp), then removed; a one-off delivery test (`--repeat 1`) Stephan confirms; the real job
   (§3.1); proof = a state file rewritten within the last ~2 minutes.
6. **Checks:** does the bot survive a `myguide-mcp` recreate (else: restart the clients after one, documented); a
   container restart with the include list checked before the gateway is back; "As built"; the MyGuide repo's docs.

**Rollback:** `hermes -p openbrain cron remove <job id>`; `hermes -p openbrain mcp remove myguide` (not the backup: it would revert later config
changes) and the two clients restarted; Stephan deletes the `.env` line and runs `mcp-token.sh remove agent-openbrain` /
`agent-watch`; the token file and the state directory removed.

## 6. Tests

`scripts/tests/myguide-watch.test.sh` (POSIX shell like the existing tests): a stub `curl` early on `PATH` that
prints a canned body and HTTP code from files and records its arguments and stdin.

- one red reading → silent; the same again → the warning (both lines, counts, the link); a third time → silent;
- a second red key added (twice) → a new warning listing both; one key gone (twice) → silent, `reported` shrinks;
- empty twice → silent and reset; the same red twice → warned again;
- flapping (red, empty, red, red) after a report → silent;
- grey count above 0 → `, N grau`;
- 401, `502 error unreachable`, an empty body, a second line, a malformed line → silent, state file unchanged;
- token file missing or malformed → silent, curl never called;
- the token never appears in curl's arguments; it does appear in the stdin config; no `--compressed`;
- a held lock → silent;
- a tile that flaps beside one that stays red: the steady one is reported once, then silent;
- a failed `mv` (state not saved) → silent, no `state.tmp.*` left; an unusable state directory → silent;
- a token file with CRLF or without a trailing newline still reads the pulse; a body without a trailing newline too;
- the flags are pinned: `-q` first, `--proto =https`, `-K -`, `--max-time 10`, `flock -n 9`, the exact stdin config line;
- exit code 0 in every case.

## 7. Documentation

- This repo: a section "MyGuide on the `openbrain` bot" in `CaptureBotDocu.md` (profile table: `myguide` MCP, the cron
  job), a line in `README.md`.
- MyGuide repo: `myguide/mcp/README.md` names the agents `agent-openbrain` (Hermes `openbrain`, WhatsApp, 14 tools) and
  `agent-watch` (Hermes cron `myguide-watch`); MyGuide's `CLAUDE.md` decision-78 entry: the `agent-watch` item done.

## 8. Out of scope

- Narrowing the WhatsApp bot's own tools (terminal, code execution, Docker socket) — a real, older risk (it reads web
  pages); a separate task.
- A separate `myguide` Hermes profile (no WhatsApp possible, §1).
- An all-clear or repeat message; yellow tiles; any write access to MyGuide. (The "pulse unreadable" message and
  the tiles' details came with §10 on 2026-12-10.)

## 9. As built (2026-12-08, times UTC)

- **Merge** `f9d12c1`, pulled on the VPS.
- **Tokens:** `agent-openbrain` → the profile `.env` (`MCP_MYGUIDE_API_KEY`, one line); `agent-watch` →
  `secrets/myguide-watch.token` (file 600, directory 700, both `10000:10000`, 70 characters). Deviation: the first
  pastes put the `agent-openbrain` token into both places. It was found by comparing the SHA-256 of each stored token
  with MyGuide's token list (printing only the agent name), and the token file was written again with `agent-watch`'s
  token. The `read` lines now drop whitespace (`T=${T//[[:space:]]/}`) and print the length they got when they refuse.
- **Server:** `hermes mcp add` asks two questions here — "Does this server require authentication?", then "Enable all
  16 tools?" — so the script pipes `y\ny\n`. The first run sent one `y`: the second question read end-of-input and
  cancelled, nothing was saved, and the rollback restored the unchanged `config.yaml`. The second run saved the
  server and wrote the include list (14); `config.yaml` stayed `10000:10000 640`.
- **Effective tools:** the log says `MCP server 'myguide' (HTTP): registered 18 tool(s)` = the 14 plus the 4 generic
  helpers Hermes adds to every server (`list_resources`, `read_resource`, `list_prompts`, `get_prompt`; `openbrain`
  has them too). Neither log tool is among them, before and after the container restart.
- **WhatsApp tests:** health ✓ (`admin.agent_read` route `health`); the tool list ✓. The first cost question was
  answered **without a tool call** (the bot's log shows only `get_health`); asked again naming the tool ("Benutze das
  Tool get_costs: …"), it read route `costs`, 200. The bot does not always call a tool: name it when the answer
  matters.
- **Watcher:** two manual runs in a test state directory → `last=` / `reported=` (nothing red), then removed. The
  delivery test (job `867f448ab801`, `--repeat 1`) arrived and removed itself. The real job is **`db617657c164`**
  (`* * * * *`, no-agent, `deliver: whatsapp:Stephan`, `failure_deliver: local` in `cron/jobs.json`). Its state file
  was 2 s old (644, directory 700), the runs `ok`, and MyGuide logged `admin.agent_read` by `agent-watch`, route
  `health_pulse`.
- **`myguide-mcp` recreate (19:16:50):** while the new container started, the gateway got a few 404s ("legacy
  handshake rejected"), then connected again by itself (19:16:59, about 7 s later). The next WhatsApp question went
  through `get_health`. No client restart is needed after a recreate.
- **Container restart (19:19:26):** `gateway-default` up after 19 s; the include list present and equal before
  `gateway-openbrain` started and again 2 minutes later; `mcp list` `myguide … 14 selected ✓ enabled`; the cron job ran
  `ok`; 7 `buzz-acp` processes before and after; WhatsApp `connected`; the watcher's state file 45 s old.
- **Clean-up:** `config.yaml.bak-myguide` deleted after these checks.

## 10. Round 2 (2026-12-10): "nicht erreichbar" and the tiles' details

Stephan, 2026-12-10: when the connection to MyGuide is down the watcher should say so, and a red warning should carry
what `get_health` says about the red tiles. This changes §3.3 (a "pulse unreadable" message is now sent) and keeps
everything else of §3: the job, the confirm rule, the lock, the token handling and the red message's first and last
line.

### 10.1 A failed reading

A run that cannot make a reading counts one **failed reading**, with a reason:

| What happened | Reason in the message |
|---|---|
| the token file missing, unreadable or not `^mgmcp_[0-9a-f]{64}$` | `Token fehlt oder ungültig` |
| curl exit 28 | `Zeitüberschreitung` |
| any other curl exit other than 0 | `keine Verbindung` |
| an HTTP code other than 200 | `HTTP <code>` (e.g. `HTTP 502`, `HTTP 401`) |
| HTTP 200 but not ONE line of the pulse's shape | `ungültige Antwort` |

Not counted (the run ends silently with the state untouched, as before): a held lock and an unusable state
directory. A failed reading never touches `last` or `reported`: two readings "in a row" still means two successful
ones.

### 10.2 The state file

Three more lines beside `last=` and `reported=` (any order; a missing or malformed value reads as the default, so the
old two-line file works):

| Line | Meaning | Default |
|---|---|---|
| `fail=<n>` | failed readings in a row | `0` |
| `since=<epoch>` | the time of the first of them | empty |
| `down=<epoch>` | when the "nicht erreichbar" message was sent | empty |

The values must be `^[0-9]{1,12}$` (a longer value would overflow bash's arithmetic; `08` is eight); anything else
reads as the default. A `since` that is empty while `down` is set reads as `down` (only a damaged file has that;
it keeps the back message's „von …“ from being empty). `last=` and `reported=` must be a comma list of pulse keys
(`^([a-z0-9_:.-]+(,[a-z0-9_:.-]+)*)?$`), else they read as empty. The file is still written through a temp file and
`mv` before anything is printed; a failed write prints nothing.

### 10.3 The rules

- **A failed reading:** `fail` + 1; `since` = now when it was empty. When `fail` reaches **5** (`FAIL_AFTER`, about
  five minutes at one run a minute) and `down` is empty: `down` = now and the message

  ```
  MyGuide ⚠️ nicht erreichbar seit 10.12. 14:03 (HTTP 502)
  https://myguide-admin.srv1608402.hstgr.cloud/
  ```

  with `since` as the time and the reason of THIS reading. Later failed readings are silent (one message per outage).
- **A reading after failed ones:** when `down` is set, first the message

  ```
  MyGuide ✅ wieder erreichbar (nicht erreichbar von 10.12. 14:03 bis 10.12. 14:21)
  https://myguide-admin.srv1608402.hstgr.cloud/
  ```

  with `since` and now. Then (also when `down` was empty: fewer than 5 failures stay silent) `fail` = 0, `since` and
  `down` empty, and the reading is judged by §3.2 step 5 as before. A red warning of the same run follows the back
  message after one empty line, both complete with their link.
- **Times** are Europe/Vienna, `%d.%m. %H:%M` (`date -d @<epoch>`). Two settings for the tests:
  `MYGUIDE_WATCH_TZ` (default `Europe/Vienna`) and `MYGUIDE_WATCH_NOW` (an epoch; default: the clock).
- A deploy of MyGuide (seconds to a minute without the pulse) stays silent. A VPS or Hermes outage still sends
  nothing: the watcher runs on the same VPS (§3.3).

### 10.4 The tiles' details in a red warning

When a red warning is due (and only then), the script asks MyGuide's MCP server for `get_health`: ONE JSON-RPC call,
the same token through curl's config on stdin, the same curl rules as the pulse (`-q` first, `--proto =https`, never
`--compressed`), `--max-time 15`:

```
POST $MYGUIDE_MCP_URL   (default https://myguide-mcp.srv1608402.hstgr.cloud/mcp)
Content-Type: application/json
Accept: application/json, text/event-stream
{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_health","arguments":{}}}
```

(The server is stateless Streamable HTTP with JSON answers: no `initialize` is needed; checked from the container on
2026-12-10.) Only an HTTP 200 whose JSON has `result.isError` not `true` and `result.content[0].text` holding JSON
with a `tiles` list counts; `jq` reads it. For each key of `R`, in the pulse's order, the tile with that key gives
one line:

```
• <label>[: <value>][ · <extra>][ – <detail>]
```

Each part is cleaned: every control character (also the line break in `extra`) becomes one space, runs of spaces
become one, leading and trailing spaces are dropped. `label` falls back to the key; `value`, `extra` and `detail` only
when they are strings that are not empty after cleaning; a line longer than 200 characters is cut to 199 and `…`. A key whose tile is missing gives no line. The lines go between the message's first line and the
link:

```
MyGuide 🔴 rot: containers (1 rot, 3 gelb)
• Container: 12 / 13 laufen – myguide-dbview läuft nicht
https://myguide-admin.srv1608402.hstgr.cloud/
```

Anything else — curl fails, another HTTP code, an error answer, broken JSON, no `jq` — sends the warning without
detail lines, as before. A failed `get_health` is no failed reading (the pulse was read). Each red warning writes one
more `admin.agent_read` row (route `health`, by `agent-watch`) in MyGuide's audit log.

### 10.4.1 Hardening (code review, 2026-12-10)

- The pulse line's three counts are at most 6 digits: `LINE_RE` starts `^[0-9]{1,6},[0-9]{1,6},[0-9]{1,6} ` (this
  replaces §3.2's `[0-9]+`; MyGuide's own check bounds them far lower).
- Both curls get `--max-filesize`: 8192 bytes for the pulse, 1000000 for `get_health`. curl exit 63 (too large) on the
  pulse is the reason `ungültige Antwort`.
- `jq` reads only the first JSON document of the answer (`jq -n … 'input | …'`).
- Cleaning also turns U+2028, U+2029, U+200B–U+200F, U+202A–U+202E and U+2066–U+2069 (line/paragraph separators,
  zero-width and direction marks) into a space.
- A run never writes to stderr (Hermes captures it): every redirection that can fail is inside a group whose stderr
  goes to `/dev/null`.

### 10.5 Security and privacy

The token rules of §3.2 hold for both calls (never an argument; a test checks both). The message now also carries the
red tiles' German labels, values, extras and details. They are the same data `get_health` gives the bot (§4): counts,
states, service names, dates, codes; MyGuide's MCP contract leaves out the Live-Talks tile's detail, the only one that
names users. They go to the WhatsApp self-chat only; the watcher still has no model.

### 10.6 Tests (added to `scripts/tests/myguide-watch.test.sh`)

The curl stub answers by URL: the pulse URL from `body` / `code` (as before), the MCP URL from `hbody` / `hcode`; a
file `curl.fail` (pulse) or `hcurl.fail` (MCP) makes it exit with the code written in it (28 when empty). The tests run
with `MYGUIDE_WATCH_TZ=UTC` and a fixed `MYGUIDE_WATCH_NOW`.

- four failed readings → silent; the fifth → the "nicht erreichbar" message with the first failure's time and the
  fifth's reason; a sixth → silent; the next reading → the back message with both times; the one after → silent;
- each reason: no token file, a malformed token, curl exit 28, curl exit 7, HTTP 502, HTTP 401, a malformed line;
- three failed readings, then a reading → silent, `fail=0`; the next streak needs five again;
- a held lock and an unusable state directory count no failure;
- a failed reading leaves `last=` and `reported=` unchanged;
- an old two-line state file still works; malformed `fail=` / `since=` / `down=` read as defaults (also a
  13-digit `fail=`); `fail=08` is eight; an empty `since=` with `down=` set reads as `down`;
- a failed state write: no message (also for the down and back messages), the warning comes with the next run;
- the back message and a red warning in one run: both, back first, one empty line between;
- details: the red warning gets one `•` line per red key in the pulse's order (label, value, extra with its line break
  as a space, detail); a key without a tile gets none; a label missing → the key; an empty or missing value → no
  `: `; parts trimmed; a line over 200 characters is cut with `…`; control characters become spaces;
- details fail → the warning without them: HTTP 500, curl exit 28, `isError: true`, a JSON-RPC `error`, broken JSON,
  `text` not JSON, no `tiles`;
- `get_health` is called only when a red warning is due: never on a silent run, a down or a back message;
- the MCP call: the token only in stdin (never an argument), `-q` first, `--proto =https`, `--max-time 15`, the exact
  JSON body, both headers, the MCP URL, no `--compressed`;
- the hardening of §10.4.1: a 7-digit count is no reading; curl exit 63 → `ungültige Antwort`; `--max-filesize 8192` /
  `1000000` on the right call; two JSON documents give each detail line once; U+2028 / U+202E / U+200B become spaces;
  `last=*` or `reported=*` in the state read as empty; no case writes to stderr;
- the pulse call and the MCP call are checked from their own argument files (an MCP call must not hide a missing
  `--proto =https` or `-K -` on the pulse call), and the stub records stdin only for a call with `-K -`;
- every existing test keeps passing, except "a failed reading leaves the state file unchanged", which now checks
  `last=` and `reported=` only.

### 10.7 Rollout

Stephan's go → merge, push, `git pull` in `/root/HermesPlusOpenbrain`, then `install -m 755 -o 10000 -g 10000
scripts/myguide-watch.sh` into the profile's `scripts/` (the job `db617657c164` stays; it reads the file at every
run). Checks:

1. one manual run as `hermes` with a test state directory → silent, state file with the new lines; removed;
2. the down message through WhatsApp: a wrapper script `myguide-watch-downtest.sh` in the profile's `scripts/` that
   sets `MYGUIDE_PULSE_URL` to a path the MCP host answers 404 and its own state directory, then runs the real
   script; a one-off job (`--repeat 5`, every minute, no-agent, the same delivery) → Stephan gets ONE "nicht
   erreichbar … (HTTP 404)" message after the fifth run; the wrapper, its job and its state directory removed;
3. a red tile with details through WhatsApp (Stephan, §10.8): the Esri key's „Ablauf“ set to tomorrow on the Kosten
   page → within about 3 minutes one red warning with the line „• Esri: …“; the real date back.

### 10.8 How to make a tile red for a test

- **Esri key (recommended):** Kosten → „Guthaben der Anbieter“ → row Esri → „Ablauf“ = tomorrow → save: the Esri
  tile is red (7 days or less before the date). Then the real date again (each save is a `provider_keys` version).
- **A container:** `docker compose stop myguide-dbview` in `/root/myguide` → the Container tile is red („läuft
  nicht“); `docker compose start myguide-dbview` afterwards (yellow for 10 minutes after a start; no all-clear message).

Either way the warning comes after two readings in a row (about 2–3 minutes; the pulse is cached 20 s).

### 10.9 As built (2026-12-10, times UTC)

- **Build:** commits `cfa45bd` (feature), `c8b3677` (tests pinning the 12-digit guard, the `since` fallback, trimmed
  parts, the curl exit checks), `0ec8d2e` (code review: the pulse checks on their own argument file — with `jq` the
  MCP calls had hidden a pulse call without `--proto =https` or `-K -` —, no stderr, bounded answers, wider cleaning,
  §10.4.1), `de2dc89` (`mv -fT`: a directory named `state` is refused, never filled). Spec review and code review
  passed; every new check was proven by a mutant that fails it. Tests: Git Bash (details skipped, no `jq`) and
  `debian:trixie-slim` with `jq` 1.7 (the Hermes container's Debian 13 and `jq`).
- **Merge** `8c27e05`, pushed, pulled on the VPS, installed 13:51; the real job `db617657c164` wrote the five-line
  state at 13:51:59. A manual run in a test state directory was silent.
- **Down message:** a wrapper with a 404 path and its own state directory as a one-off job (`--repeat 5`, job
  `e7caa3fb9c18`): runs 13:53:59–13:56:59 silent, 13:57:59 „MyGuide ⚠️ nicht erreichbar seit 10.12. 14:53 (HTTP
  404)“ + the link, `last_delivery_error` none; Stephan got it. The job, the wrapper and its state directory removed.
- **Red with details:** Stephan set the Esri key's „Ablauf“ to 12.12.2026; at 15:53:58 the real job sent „MyGuide 🔴
  rot: esri_key (1 rot, 3 gelb)“ / „• Esri: 12.12.2026 – Key bis · noch 2 Tage“ / the link. He set the real date
  back; the state is empty again.
- **Hermes:** the job's output files (`cron/output/<job>/`) are kept for the last 50 runs only.
