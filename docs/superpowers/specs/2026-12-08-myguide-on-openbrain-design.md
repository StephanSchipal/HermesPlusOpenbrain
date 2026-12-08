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

### 3.3 What it does not do (Stephan's choice, 2026-12-08)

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
- An all-clear, "pulse unreadable" or repeat message; yellow tiles; any write access to MyGuide.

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
