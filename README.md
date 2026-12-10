# HermesPlusOpenbrain

A self-hosted, [OpenBrain](https://github.com/RadixSeven/OpenBrain)-style **secondary semantic
memory** for a self-hosted **Hermes-Agent** WhatsApp bot.

**Use case:** send a link (YouTube, Substack, …) or a note to Hermes-Agent over WhatsApp → Hermes
reads it, writes a summary, and extracts ~5 keywords → it's stored in a self-hosted Postgres +
pgvector database on the same VPS → later, ask for it back — from WhatsApp, or from a laptop via
Claude Desktop / Claude Code — using natural language. Retrieval is by **meaning**, not keyword
match: a query worded completely differently from the original note still finds it.

No third-party memory SaaS, no API metering — the database and the embedding model both run on
infrastructure you already own.

## Status

| Phase | What | Status |
|---|---|---|
| 0 | Resolve VPS/network prerequisites | ✅ Done |
| 1 | Postgres + pgvector schema | ✅ Done |
| 2 | `openbrain-mcp` service (6 MCP tools, TDD, 18 tests) | ✅ Done |
| 3 | Containerize (Dockerfile + Compose), verified end-to-end locally | ✅ Done |
| 4 | Deploy behind Traefik on the real VPS | ✅ Done |
| 5 | Wire Hermes-Agent to call `openbrain-mcp` | ✅ Done |
| 6 | Connect Claude Desktop / Claude Code | ✅ Done |
| 7 | End-to-end acceptance on the real stack | ✅ Done |
| 8 | Cost & token usage page — see [`costpage.md`](costpage.md) | ✅ Live 2026-07-31; saved reports 2026-08-02; per-bot view 2026-08-29 |

Full details, every design decision, and a running log of bugs found/fixed during implementation:
- Design spec — [`docs/superpowers/specs/2026-06-30-hermes-openbrain-memory-design.md`](docs/superpowers/specs/2026-06-30-hermes-openbrain-memory-design.md)
- Implementation plan — [`docs/superpowers/plans/2026-06-30-hermes-openbrain-memory.md`](docs/superpowers/plans/2026-06-30-hermes-openbrain-memory.md)

## Architecture

```
          WhatsApp                      Phone call
          │                             │
          │                             ▼
          │                             Twilio (PSTN, inbound)
          │                             │  POST /voice/inbound
          │                             ▼
          │                             Traefik (host net, file-provider /voice/*)
          │                             │  http://<bridge-ip>:8765
          ▼                             ▼
   ┌────────────────────────────────────────────┐
   │           hermes-agent container           │
   │  WhatsApp bot (existing)                   │
   │  Voice server (FastAPI, port 8765)         │
   │    STT: Twilio speech recognition (de-DE)  │
   │    TTS: edge-tts (de-AT-JonasNeural)       │
   └────────────────────────────────────────────┘
                         │  MCP (internal Docker network)
                         │  http://openbrain-mcp:8080/mcp
                         │  Authorization: Bearer <token>
                         ▼
                                               ┌──────────────┐      ┌────────────┐
                                               │ openbrain-mcp │ ───▶ │ openbrain-db │
                                               │   (Python)    │      │ Postgres 16  │
                                               └──────┬───────┘      │  + pgvector  │
                                                      │              └────────────┘
                      Traefik (HTTPS, Docker-label route, host network)
                brain.<vps-host>.hstgr.cloud   ◀──────┘
                ▲
                │  Authorization: Bearer <token>
                Claude Desktop / Claude Code
                     (laptop, remote MCP)
```

The `hermes-agent` container runs two independent processes: the existing WhatsApp bot, and a
FastAPI voice server (port 8765) added for Twilio inbound calls. Both drive the same underlying
Hermes agent and can both call `openbrain-mcp` over the shared internal Docker network. Traefik
fronts both entry points — WhatsApp doesn't go through Traefik at all (it's driven by the bot's own
outbound connection to WhatsApp), while the phone call and the `openbrain-mcp`/laptop-client
traffic each reach Traefik via a different provider (file-provider route for `/voice/*`,
Docker-label route for `brain.<vps-host>.hstgr.cloud`). Full Twilio details: [`TwilioDocu.md`](TwilioDocu.md).

Two new containers join the existing `hermes-agent` + `traefik` stack:

- **`openbrain-db`** — Postgres 16 + the `pgvector` extension. Owns one table, `captures`. Never
  published, never on Hermes' network — reachable only from `openbrain-mcp`, enforced at the
  Docker network layer (not just by convention).
- **`openbrain-mcp`** — a small Python service. Loads a local multilingual sentence-embedding
  model once (`intfloat/multilingual-e5-small`, 384-dim) and exposes eleven tools over the
  [Model Context Protocol](https://modelcontextprotocol.io) (Streamable HTTP transport). Sits on
  *two* Docker networks: `openbrain_internal` (talks to the db) and Hermes' own network (so Hermes
  can call it by container name), and is fronted by Traefik for TLS + remote laptop access.
  Every request except `/health` requires a bearer token — that token, not network topology, is
  the actual access-control boundary once the service is reachable from the internet.

**Why build instead of reuse:** the canonical [OB1](https://github.com/NateBJones-Projects/OB1)
self-host paths are Supabase or Kubernetes — neither fits comfortably on an 8GB VPS already running
Hermes. This is a deliberately lean, single-purpose service instead.

## Data model

One table, `captures` (see [`openbrain-mcp/migrations/001_init.sql`](openbrain-mcp/migrations/001_init.sql)):

| Column | Type | Notes |
|---|---|---|
| `id` | `uuid` | Primary key |
| `raw_text` | `text` | The original content (transcript, article text, or the pasted message) |
| `summary` | `text` | What actually gets embedded and semantically searched |
| `keywords` | `text[]` | ~5 keywords, deduped case-insensitively, capped at 8 |
| `source` | `text` | e.g. `youtube`, `substack`, `other` |
| `source_url` | `text` | Original link, if any |
| `lang` | `text` | Optional |
| `metadata` | `jsonb` | Freeform extension field (people, topics, action items, …). Currently write-only — `save`/`update` accept and persist it, but no tool reads it back (`search`/`list_recent` don't select it, and there's no get-by-id). |
| `fingerprint` | `text` | SHA-256 dedup key — normalized URL (tracking params/`www.` stripped) or normalized text |
| `embedding` | `vector(384)` | HNSW cosine-distance index for semantic search |
| `created_at` / `updated_at` | `timestamptz` | |

Sending the same link twice (WhatsApp forwards routinely carry different tracking parameters,
e.g. YouTube's `?si=`) is deduped via `fingerprint` — the second send returns the existing row
instead of creating a duplicate.

## The eleven MCP tools

Implemented in [`openbrain-mcp/app/server.py`](openbrain-mcp/app/server.py), delegating to
[`openbrain-mcp/app/store.py`](openbrain-mcp/app/store.py):

| Tool | Purpose |
|---|---|
| `save(raw_text, summary, keywords, source?, source_url?, lang?, metadata?)` | Store a note. Idempotent — resending the same link/text returns the existing id (`deduped: true`), no re-embedding. |
| `search(query?, capture_id?, k=5, source?, date_from?, date_to?, keywords?, keyword_mode="or")` | Semantic search — by free text (`query`) or by an existing capture's own embedding (`capture_id`, "find similar," excludes itself from its own results); exactly one of the two is required. Optional filters: exact `source`, `date_from`/`date_to` (inclusive, by calendar day), and `keywords` (`keyword_mode` "and"/"or"). Each result includes `raw_text` and its cosine-similarity `score`. |
| `list_recent(n=10, source?, date_from?, date_to?, keywords?, keyword_mode="or")` | Most recently captured notes, newest first — optionally narrowed by the same source/date/keyword filters as `search`, with no query text at all. Each result includes `raw_text`. |
| `stats()` | Total captures, counts by source, first/last capture timestamp. |
| `delete(id)` | Remove a capture (prune a mis-capture). |
| `update(id, summary?, raw_text?, keywords?, metadata?)` | Edit a capture. Changing `summary` re-embeds it; `raw_text` is reference-only (no re-embed, no dedup effect). `metadata` is a full replace, not a merge. |
| `find_near_duplicates(threshold=0.95, limit=50)` | Read-only. Lists capture pairs whose summaries are near-duplicates by embedding cosine similarity — catches near-duplicates the exact-fingerprint dedup in `save` misses. Delete one side of a pair via the existing `delete` tool. |
| `compute_fingerprint(raw_text, source_url?)` | Read-only, no DB access. Shows the SHA-256 dedup fingerprint `save` would compute for this input, plus the normalized string it's based on — for debugging the fingerprint mechanism, not for checking against existing captures. |
| `cluster_captures(k?)` | Read-only. Groups all captures into thematic clusters by embedding similarity (k-Means). If `k` is omitted, the cluster count is chosen automatically via silhouette score. Returns full cluster membership with a `central` flag marking each cluster's up to 3 most representative entries — cluster *labeling* is left to the calling client. |
| `classify_captures(categories, ids?)` | Read-only. Classifies captures into caller-supplied `{name, example}` categories by embedding similarity (zero-shot, no pre-labeled data needed), returning each capture's assigned `category` and a similarity `score`. Omit `ids` to classify everything. Persist a result via the existing `update` tool if desired — this tool writes nothing itself. |
| `list_keywords()` | Read-only. Lists every distinct keyword across all captures with its frequency, most-frequent first (aggregated case-insensitively). Powers the OpenBrain GUI's keyword panel. |

All of these are exercised by the test suite (`openbrain-mcp/tests/`, 64 tests, mostly run
against a real Postgres+pgvector instance; `compute_fingerprint`'s tests are the exception and
need no database). `metadata` round-trips: `save`/`update` persist it, `search`/`list_recent`
return it (only when non-empty), and `update` shallow-merges rather than replacing it.

## Repository layout

```
openbrain-mcp/
  app/
    config.py      # env-var loading
    keywords.py     # normalize_keywords() — trim/dedupe/cap keyword lists
    fingerprint.py   # content_fingerprint() / content_fingerprint_debug() — SHA-256 dedup key
    embeddings.py     # e5 model wrapper (passage:/query: prefixes)
    db.py              # get_conn() — psycopg + pgvector registration
    store.py            # save/search/recent/stats/delete/update/find_near_duplicates/cluster_captures/classify_captures/list_keywords — the only file with SQL
    server.py             # the 11 MCP tools + bearer auth + /health
  migrations/001_init.sql   # schema
  tests/                     # 64 tests, pytest
  Dockerfile
  pyproject.toml
openbrain-gui/                # Phase 1 web GUI — see its own section below
  Dockerfile                    # multi-stage: builds the frontend, copies dist/ into the backend image
  .dockerignore
  backend/
    app/
      config.py                    # env-var loading
      db.py                         # SQLite connection + schema (prompts, delete_log, cost tables)
      mcp_client.py                  # openbrain-mcp client wrapper (bearer-token auth)
      subject_line.py                 # subject-line truncation heuristic (no model call)
      prompts_store.py                  # saved-prompts CRUD (SQLite)
      delete_log_store.py                 # delete-log insert/list (SQLite)
      hermes_usage.py                      # read-only snapshot of Hermes' state.db + aggregations
      ledger_store.py                       # 5-min poller: lifetime counters -> daily deltas
      external_costs_store.py                # the cost spreadsheet: CRUD, period + currency maths
      fx.py                                   # USD->EUR rate (frankfurter.app / manual)
      cost_reports_store.py                    # save/load cost-report snapshots (JSON blob per name)
      routes.py                                 # the /api/* FastAPI routes
      main.py                                    # app factory, ledger poller, static frontend mount
    tests/                                       # 177 tests, pytest
    pyproject.toml
  frontend/
    src/                                        # React components (Vite, plain JS/JSX, no TS)
    package.json
deploy/
  docker-compose.openbrain.yml   # openbrain-db + openbrain-mcp + openbrain-gui, Traefik labels
  .env.example                    # required env vars (no real secrets)
docs/superpowers/
  specs/2026-06-30-hermes-openbrain-memory-design.md    # the "what" and "why"
  plans/2026-06-30-hermes-openbrain-memory.md            # the "how", task-by-task, with a
                                                            revision log of every bug found+fixed
  specs/2026-07-24-openbrain-gui-phase1-design.md         # the web GUI's design spec
  plans/2026-07-24-openbrain-gui-phase1.md                 # the web GUI's implementation plan
  specs/2026-07-31-openbrain-gui-cost-page-design.md        # the cost page's design spec
  plans/2026-07-31-openbrain-gui-cost-page.md                # the cost page's implementation plan
costpage.md                      # cost & token usage page — usage, limits, API, operations
```

## Running it locally

Requires Docker.

```bash
cd deploy
cp .env.example .env
# edit .env: set POSTGRES_PASSWORD (URL-safe — e.g. `openssl rand -hex 32`,
# avoid @ : / # % ?) and OPENBRAIN_TOKEN to any long random string.
# OPENBRAIN_HOST doesn't matter for local use (no Traefik involved).

docker compose -f docker-compose.openbrain.yml up -d --build
docker compose -f docker-compose.openbrain.yml ps   # both services should show (healthy)
```

The embedding model is pinned via `OPENBRAIN_MODEL` (default `intfloat/multilingual-e5-small`,
384-dim) — override it in `.env` if you ever want a different e5-family model, but note the
schema's `vector(384)` column would need to match the new model's output dimension.

`search`/`list_recent`'s `date_from`/`date_to` filters interpret "calendar day" in the timezone set
via `OPENBRAIN_TIMEZONE` (an IANA name, e.g. `Europe/Vienna`; defaults to `UTC`) — set this to your
own timezone in `.env`, or captures made in the first few hours of your local day can be
misattributed to the previous calendar day.

> The compose file references Hermes' production Docker network
> (`hermes-agent-7qpk_default`) as external, since on the real VPS `openbrain-mcp` needs to be
> reachable from Hermes by container name. That network only exists there. To bring up the full
> stack locally (not just `openbrain-db` alone), create a stand-in first:
> `docker network create hermes-agent-7qpk_default`.

Once running:

```bash
curl http://localhost:8080/health                                          # {"ok":true}, no auth
curl -H "Authorization: Bearer <your token>" http://localhost:8080/mcp     # MCP endpoint
```

Any MCP client (the `mcp` Python SDK, Claude Desktop, Claude Code) can connect to
`http://localhost:8080/mcp` with that bearer token and call the eleven tools directly — useful for
testing before Hermes/laptop wiring exists (Phases 5-6).

Run the test suite against a live database:

```bash
DATABASE_URL="postgresql://openbrain:<password>@localhost:5432/openbrain" \
  python -m pytest openbrain-mcp/tests/ -v
```

(Note: the compose file doesn't publish Postgres' port by default — either run pytest from a
container on `openbrain_internal`, or add a temporary port mapping via a local, gitignored
`docker-compose.override.yml`.)

## Phase 4 — Deployed behind Traefik on the VPS

The two containers are live on the real server (`brain.srv1608402.hstgr.cloud`), both `healthy`,
and reachable over real HTTPS with a valid Let's Encrypt cert:

- `curl https://$OPENBRAIN_HOST/health` → `{"ok":true}` (valid cert, no TLS warning)
- `curl https://$OPENBRAIN_HOST/mcp` with no token → `401`; with the bearer token → not `401`
  (`406` is expected for a bare `curl GET` — MCP's Streamable HTTP endpoint requires proper
  `Accept`/session headers; the point of that check is only that auth isn't rejecting it)

`docker compose -f docker-compose.openbrain.yml up -d --build` was run on the VPS from a fresh
`git clone`, with `deploy/.env` filled in from `.env.example` (real `POSTGRES_PASSWORD`,
`OPENBRAIN_TOKEN`, and `OPENBRAIN_HOST`). Traefik picked up the compose labels automatically —
no Traefik config changes were needed.

## Phase 5 — Hermes-Agent wired to OpenBrain

Live since 2026-07-18. `openbrain-mcp` is registered as an MCP server inside Hermes'
own configuration (internal address `http://openbrain-mcp:8080/mcp`, no TLS hop needed — Hermes
and `openbrain-mcp` share a Docker network), and Hermes has a capture directive saved as a
persistent Skill (`openbrain-capture`): on receiving a link/note it fetches, summarizes, pulls ~5
keywords, and calls `save`; on a recall request it calls `search`.

Verified end-to-end over real WhatsApp messages (not a self-triggered test):
- **Capture:** sent a Substack link → Hermes replied with a German summary + 5 keywords → `psql`
  confirmed the row (`source=substack`, correct `source_url`, matching summary/keywords, fresh
  `created_at`).
- **Recall:** asked Hermes to find the note using deliberately different wording than the
  original → it returned the correct summary and source URL, confirming semantic search (not a
  keyword-string match).

Note: registering the MCP server via direct `config.yaml` edits on the host did not survive a
Hermes container restart (the Hostinger-managed image appears to regenerate `mcp_servers` from
another source of truth on boot — not fully root-caused). Both the MCP registration and the
capture directive ended up being set via Hermes' own in-container tooling (`hermes mcp configure`)
and a WhatsApp chat instruction (saved as a Skill) instead of hand-edited config files.

## Phase 6 — Laptop clients

Independent of Phase 5 — it only needs Phase 4's public HTTPS endpoint, not Hermes.

**Claude Code: done (2026-07-18).** Registered as a remote `http`-transport MCP server pointed at
`https://<OPENBRAIN_HOST>/mcp` with the bearer token as a header. Getting there took real
debugging: `claude mcp add`'s `--header` flag silently doesn't persist on Windows (CLI v2.1.214,
both `http` and `stdio` transport) — it's accepted with no error, but the stored config ends up
with no header at all, which later surfaces as a generic `-32000: Connection closed`. Confirmed via
a direct authenticated HTTP request (bypassing the CLI) that the token/server/network were all
fine, isolating the bug to the CLI's own header handling. Fixed by writing the `headers` field
directly into `~/.claude.json` rather than going through `claude mcp add`. Full writeup in the
plan's Task 6.2 resolution note.

**Claude Desktop: done (2026-07-18).** Took a different fix than Claude Code, because this Desktop
version doesn't support Claude Code's native `"type": "http"` config shape at all — it silently
schema-rejects and prunes it, which was the real reason the config kept appearing to "lose" its
`openbrain` entry earlier. Desktop only accepts the stdio config shape, so the fix goes through the
`mcp-remote` bridge, combined with a Windows-specific fix: `mcp-remote` mangles a `--header` value
that contains a space (e.g. `"Authorization: Bearer <token>"`), so the token has to live in an
environment variable referenced as `${AUTH_HEADER}` inside a space-free header arg
(`Authorization:${AUTH_HEADER}`). A second, unrelated bug (`Set-Content -Encoding utf8` writing a
BOM that Desktop's JSON parser rejects) also had to be fixed by writing the config file with
`[System.IO.File]::WriteAllText(...)` instead. Full writeup in the plan's Task 6.1 resolution note.

**claude.ai personal connector (web + mobile), done (2026-09-20).** Unlike Claude Code/Desktop,
claude.ai's personal "Add custom connector" dialog has no field for a raw bearer token — only a
Server URL and optional OAuth Client ID/Secret. `openbrain-mcp` now also runs a minimal OAuth 2.0
authorization server (RFC 7591 Dynamic Client Registration + PKCE) alongside its existing bearer-
token check, so claude.ai can self-register and authenticate automatically: paste
`https://<OPENBRAIN_HOST>/mcp` into the connector dialog, leave Client ID/Secret blank. The one
browser-facing step (`/authorize`) is gated by its own Traefik basic-auth router, using the same
credentials as `openbrain-gui`. The OAuth flow's `/token` endpoint hands back the existing
`OPENBRAIN_TOKEN` itself as the access token — it's a login wrapper around the same secret every
other client uses, not a parallel credential system. Deployed and verified on the VPS: health,
both `.well-known` metadata endpoints, `/mcp`'s unchanged bearer requirement (including a real
authenticated MCP handshake), and `/authorize`'s Traefik basic-auth gate all confirmed working.
Design/implementation details:
[`docs/superpowers/specs/2026-09-20-openbrain-mcp-oauth-connector-design.md`](docs/superpowers/specs/2026-09-20-openbrain-mcp-oauth-connector-design.md).

## Using it

- **From WhatsApp (live):** send a link or a note to Hermes. It replies confirming what it stored
  (summary + keywords), or that it was already saved if you sent the same link again. Later, ask
  Hermes to recall something — in different words than you sent it, even a different language —
  and it answers from what's stored.
- **From Claude Code (live):** ask directly — *"search my brain for the thing I saved about X"* —
  and it uses the same `search` tool over the same database.
- **From Claude Desktop (live):** same idea, using the `mcp-remote` stdio bridge instead of a
  native remote entry.

## Security model

- `openbrain-db` is unreachable from anywhere except `openbrain-mcp` — enforced by Docker network
  membership, not just convention.
- Every `openbrain-mcp` endpoint except `/health` requires `Authorization: Bearer <OPENBRAIN_TOKEN>`.
- TLS is terminated by Traefik; `openbrain-mcp` itself only ever speaks plain HTTP, on the internal
  Docker network.
- No secrets are committed — `deploy/.env` (the real one, not `.env.example`) is gitignored.

See the design spec §6 and the plan's "Known follow-ups" section for lower-priority hardening
ideas already identified but deliberately deferred (e.g. a read-only token for laptop clients vs.
a write token for Hermes, constant-time token comparison).

## OpenBrain Web GUI

A single-user React + FastAPI web GUI for browsing, searching, editing, and deleting captures — a
friendlier alternative to querying via Claude Desktop/Code or WhatsApp. Phase 1 (search/browse/
change/delete, saved prompts, delete log) and Phase 3 (a keyword graph — see below) are both live.
**Phase 2 (dynamic word cloud + AND/OR keyword search) was explicitly skipped** in favor of Phase
3's graph.

Full details:
- Phase 1 design spec — [`docs/superpowers/specs/2026-07-24-openbrain-gui-phase1-design.md`](docs/superpowers/specs/2026-07-24-openbrain-gui-phase1-design.md)
- Phase 1 implementation plan — [`docs/superpowers/plans/2026-07-24-openbrain-gui-phase1.md`](docs/superpowers/plans/2026-07-24-openbrain-gui-phase1.md)
- Phase 3 design spec — [`docs/superpowers/specs/2026-07-25-openbrain-gui-phase3-keyword-graph-design.md`](docs/superpowers/specs/2026-07-25-openbrain-gui-phase3-keyword-graph-design.md)
- Phase 3 implementation plan — [`docs/superpowers/plans/2026-07-25-openbrain-gui-phase3-keyword-graph.md`](docs/superpowers/plans/2026-07-25-openbrain-gui-phase3-keyword-graph.md)
- Search filters design spec — [`docs/superpowers/specs/2026-07-26-openbrain-gui-search-filters-design.md`](docs/superpowers/specs/2026-07-26-openbrain-gui-search-filters-design.md)
- Search filters implementation plan — [`docs/superpowers/plans/2026-07-26-openbrain-gui-search-filters.md`](docs/superpowers/plans/2026-07-26-openbrain-gui-search-filters.md)

**Architecture:** one new container (`openbrain-gui`), combining a Vite-built React SPA (served as
static files) with a FastAPI backend, built via a multi-stage Dockerfile. The backend is the only
thing holding secrets (`OPENBRAIN_TOKEN`) and the only thing that talks to `openbrain-mcp` — as
just another authenticated MCP client, the same way Claude Desktop/Code do. Per-row subject lines
are derived by truncating the capture's existing `summary` (already concise, LLM-authored text at
capture time) — no separate model call. A small SQLite file (`gui.db`), owned directly by the
backend, holds saved search prompts and a delete audit log, entirely separate from `openbrain-db`.
Access is single-user, gated by Traefik basic-auth — no login screen, no per-user data model.

```
              Browser
                 │  HTTPS, Traefik basic-auth
                 ▼
  ┌─────────────────────────────┐
  │  openbrain-gui               │
  │  React (Vite) + FastAPI      │──MCP──▶ openbrain-mcp ──▶ openbrain-db
  │  gui.db (SQLite): prompts,   │
  │  delete log                   │
  └─────────────────────────────┘
```

**Status:** built, TDD'd (35 backend tests, plus the 3 `list_keywords` tests folded into
`openbrain-mcp`'s 36 above), and **live since 2026-07-25** at
`https://gui.<vps-host>.hstgr.cloud`, behind Traefik basic-auth (single credential pair in
`deploy/.env`'s `GUI_BASIC_AUTH_USERS`). Its security model relies solely on Traefik's edge
basic-auth (no app-level token of its own, unlike `openbrain-mcp`) — a deliberately accepted,
revisitable tradeoff for this personal, single-VPS deployment.

**Keyword graph (Phase 3):** live since 2026-07-26. A "Show keyword graph" toggle (next to "Show
delete log") renders every keyword as a bubble, sized by frequency and colored by an
automatically-detected thematic cluster — powered entirely by the existing `cluster_captures` MCP
tool, no new `openbrain-mcp` capability needed. Hovering a bubble or a cluster in the legend shows
the captures behind it (central/most-representative ones starred); clicking a bubble inserts that
keyword into the search prompt, same as the existing keyword-filter list. Pan/zoom via scroll,
drag, or the on-screen +/− buttons.

**Search filters, sorting & find-similar:** the search bar now sits above a filter bar (source
dropdown, from/to date range with quick-range buttons, and its own keyword chips with an AND/OR
toggle — separate from the existing keyword-panel/keyword-graph click-to-insert behavior, which is
unchanged). Filters apply whether or not a search prompt is given — an empty prompt with filters
set browses recent captures directly (`GET /api/recent`). Results can be sorted by relevance or by
date; a "Find similar" button on each result finds neighbors of that capture by its own stored
embedding (`capture_id` search mode), respecting whatever filters are currently active.

### Running it locally

```bash
# Backend
cd openbrain-gui/backend
pip install -e ".[dev]"
OPENBRAIN_MCP_URL=http://localhost:8080/mcp OPENBRAIN_TOKEN=<your local openbrain-mcp token> \
  GUI_DB_PATH=/tmp/gui-dev.db python -m uvicorn app.main:app --port 8000

# Frontend (separate terminal)
cd openbrain-gui/frontend
npm install
npm run dev   # http://localhost:5173, proxies /api to :8000
```

Requires a local `openbrain-mcp` already running (see "Running it locally" above) with its port
published — the committed compose file doesn't publish it by default; add a temporary
`docker-compose.override.yml` publishing `8080:8080` for `openbrain-mcp`, same caveat as the
Postgres port note above.

Run the backend test suite (no live `openbrain-mcp` needed — everything's mocked at the module
boundary except the SQLite stores, which use real throwaway files):

```bash
cd openbrain-gui/backend && python -m pytest tests/ -v
```

The Cost page (below) works locally without a VPS: its Part 2 spreadsheet needs nothing but
`gui.db`, and the Hermes panels return a clean 503 when `/hermes-data` isn't mounted. Point
`HERMES_DATA_DIR` at a **copy** of a real Hermes data directory to exercise them.

## Cost & token usage page

A **`Show cost report`** button next to "Show keyword graph" opens a page reporting where Hermes'
tokens and dollars actually go, plus a spreadsheet for external costs (VPS, Anthropic invoice, …)
combined into one monthly total. **Live since 2026-07-31.**

**Full documentation: [`costpage.md`](costpage.md)** — how to read the numbers, the honest limits
of the underlying data, the API, and operations.

In short:

- **Part 1** reads Hermes Agent's own `state.db` through a **read-only** bind mount — total cost
  of ownership, per-model/platform/session breakdowns, a session drill-down showing the actual
  system prompt and compression state, token composition, per-call efficiency figures, top tools,
  prompt budget, and the cost-relevant `config.yaml` knobs (via a strict per-key whitelist, so no
  credentials can leak). A range selector (Today/7/30/90 days) drives all of it.
- **Part 2** is an editable grid: Name, Period (yearly/monthly/onetime/none), `$`/`€` with ECB
  rate refresh, billing URL, comments. Flag one row as your real Anthropic invoice and the page
  shows it against Hermes' own estimate.
- **Save report / Load stored report** (added 2026-08-02) snapshot Part 1 into `gui.db` under a
  deterministic name (`CostReport_all_07_26.07.2026-02.08.2026`, …) and can reload it later in
  place, with a "back to live" banner — comparing two ranges just means loading each in its own
  browser window. Details in `costpage.md`.
- **Per-bot view** (added 2026-08-29) — Hermes now runs several bots, each its own profile with
  its own `state.db`. A bot dropdown next to the range buttons: **All** merges every bot's spend
  into the panels and adds a *Cost by bot* + *Config by bot* table; picking a bot scopes the whole
  page to it. Total-cost-of-ownership and the estimate-vs-invoice check stay fleet-wide (the
  invoice covers every bot). No compose change — the named profiles' `state.db` files are already
  under the existing `/hermes-data` mount.

Three data facts shape the design, and the page states each rather than hiding it: Hermes stores
**lifetime totals per session** (so a 5-minute poller samples deltas into `gui.db` to build a real
daily chart — history starts at install), **`messages.token_count` is NULL throughout** (so tools
show call counts only), and every cost figure is **estimated** from a pricing snapshot, not an
invoice.

Deploy needs one extra volume on `openbrain-gui`:

```yaml
      - /docker/hermes-agent-7qpk/data:/hermes-data:ro
```

Design spec — [`docs/superpowers/specs/2026-07-31-openbrain-gui-cost-page-design.md`](docs/superpowers/specs/2026-07-31-openbrain-gui-cost-page-design.md) ·
plan — [`docs/superpowers/plans/2026-07-31-openbrain-gui-cost-page.md`](docs/superpowers/plans/2026-07-31-openbrain-gui-cost-page.md).
Per-bot view — [spec](docs/superpowers/specs/2026-08-28-openbrain-gui-cost-page-profiles-design.md) ·
[plan](docs/superpowers/plans/2026-08-28-openbrain-gui-cost-page-profiles.md).
A follow-up **Spec B** (action buttons via a whitelisted command bridge, and a switchable
per-request logger) is designed but not built — see `costpage.md` §7.

## Related: Hermes cost tuning (2026-08-14)

Two production settings on Hermes-Agent's own `config.yaml`
(`/docker/hermes-agent-7qpk/data/config.yaml` on the VPS — not part of this repo) were changed
after the cost page's data pointed at the actual cost driver: WhatsApp was 62% of spend
(`$58.78`/30d, see `costpage.md` §2.2), driven by cache-**write** frequency, not prompt size.

- **`prompt_caching.cache_ttl`: `5m` → `1h`.** Anthropic only honors `"5m"`/`"1h"` for this
  setting (any other value is silently ignored). A 5-minute TTL suits CLI/TUI's rapid back-to-back
  turns, but is wrong for WhatsApp's human-paced replies — a gap over 5 minutes forces a full
  (12.5× a cache-read) cache-write on the next message instead of a cheap read. `1h` is the tier
  Hermes documents for "long-running sessions where the user takes breaks between turns."
- **`compression.threshold`: `0.5` → `0.2`.** Root cause found by Hermes itself: one WhatsApp DM
  session (`20260725_065112_6ef40f7a`) had been reused continuously for 3 weeks — Hermes has no
  automatic reset for WhatsApp sessions, only a manual `/new`. With Sonnet 5's 1M-token context
  window, the 50% threshold meant compaction fired only once (2,422 messages, 7 Aug) before the
  session resumed growing — ~97.7M cumulative cache-read tokens over 481 calls by the time this was
  found. Lowering the threshold caps growth much sooner. This applies globally, not just to
  WhatsApp — Hermes has no per-platform config profile yet (`hermes profile list` shows only
  `default`).
- **New weekly reminder cron**, native to Hermes (`hermes cron create`, job
  `weekly-whatsapp-session-reset-reminder`, Mondays 09:00 UTC, `--no-agent` mode — script stdout is
  delivered directly with no LLM call, so the reminder itself costs nothing): sends a WhatsApp
  message asking for `/new`. The reset itself still needs that manual tap — forcing a session
  rotation from the CLI/cron side wasn't attempted, since it's unverified whether the WhatsApp
  gateway would actually open a fresh session afterward rather than resuming the same one.

No changes to this repo — both settings and the cron job live entirely in Hermes' own VPS data
directory, outside anything `HermesPlusOpenbrain` deploys or owns.

## Related: MyGuide on the WhatsApp bot

Since 2026-12-08 the `openbrain` profile also works for MyGuide, Stephan's art and culture guide on the same VPS (a
separate repository):

- **Ask on WhatsApp** — the bot (and its Buzz agent `Hermes-openbrain`) reads MyGuide's operations data through
  MyGuide's read-only MCP server `myguide` (`https://myguide-mcp.srv1608402.hstgr.cloud/mcp`, agent
  `agent-openbrain`): 14 of its 16 tools, by an include list in Hermes' config. `search_logs` and `list_log_events`
  stay off, because their rows carry request paths anyone can write and this bot can run shell commands. Example:
  „Wie geht's MyGuide?“. Name the tool when the answer matters („Benutze get_costs: Was hat MyGuide gestern
  gekostet?“): the bot sometimes answers without calling one.
- **Red-tile warning** — the no-agent cron job `myguide-watch` (job `db617657c164`, every minute, agent
  `agent-watch`) runs [`scripts/myguide-watch.sh`](scripts/myguide-watch.sh): it reads MyGuide's `GET /pulse` and sends
  one WhatsApp message when a Health tile is red on two readings in a row, once per tile, with MyGuide's
  `get_health` line for each red tile. Since 2026-12-10 also once „nicht erreichbar“ after five minutes without a
  reading and once „wieder erreichbar“ after it. Silent otherwise (no all-clear), no model, no cost. Tested by
  [`scripts/tests/myguide-watch.test.sh`](scripts/tests/myguide-watch.test.sh).
- **Checked 2026-12-08:** the bot reconnects by itself after a `myguide-mcp` recreate, and the include list survives
  a container restart.
- **Off:** `hermes -p openbrain cron pause db617657c164` (the watcher); `hermes -p openbrain mcp remove myguide` (the
  tools). The tokens are made and removed only by Stephan on the VPS (`mcp-token.sh` in MyGuide's repo).

Details: [`CaptureBotDocu.md`](CaptureBotDocu.md), "MyGuide on the `openbrain` bot"; spec and as built:
[`docs/superpowers/specs/2026-12-08-myguide-on-openbrain-design.md`](docs/superpowers/specs/2026-12-08-myguide-on-openbrain-design.md).

## Related: Laptop-Dateizugriff via Tailscale

Ein weiterer, unabhängiger Baustein auf demselben Hermes-Agent: kontrollierter Lese-/Schreibzugriff
auf ein einzelnes, selbst gewähltes Verzeichnis auf einem Laptop — nicht auf der VPS. Da ein Laptop
kein Server ist (wechselnde IP, NAT, nicht immer online), läuft die Verbindung über ein privates
Tailscale-VPN statt über eine öffentliche Portfreigabe. Auf dem Laptop läuft ein MCP-Filesystem-Server
(`@modelcontextprotocol/server-filesystem`, gebridged via `supergateway` auf HTTP), erreichbar für
Hermes nur über die Tailscale-IP und zusätzlich per Windows-Firewall auf das Tailscale-Subnetz
beschränkt; der Filesystem-Server selbst erzwingt zusätzlich eine harte Verzeichnis-Whitelist. Ein
Windows Scheduled Task hält den Server dauerhaft am Laufen.

> Status: **Live** (seit 2026-07-29) — freigegebenes Verzeichnis: `D:\projects\Hermes`

Full details: [`Tailscale.md`](Tailscale.md).

## Related: Hermes Voice (Twilio)

A separate, parallel channel on the same VPS — not part of OpenBrain, but deployed alongside it on
the same Hermes-Agent host. Full details: [`TwilioDocu.md`](TwilioDocu.md).

> Status: **Live & productive** (since 2026-07-17) — Number: **+43 1 4351876**

Calling that number reaches Hermes over the phone: Twilio's built-in speech recognition (`de-DE`)
transcribes what you say, a FastAPI voice server (running as a second process inside the existing
Hermes container, port 8765) forwards it to the Hermes CLI with per-call session context (keyed by
Twilio's `CallSid`), and the reply is spoken back via `edge-tts` (`de-AT-JonasNeural`). It runs
independently of the WhatsApp channel and doesn't replace it.

Routing is the interesting part: Traefik reaches the voice server directly over the Docker bridge
IP via a **file-provider** route (`/docker/traefik/dynamic/voice.yml`), added alongside its
existing Docker-label-based routes — the live Hermes/WhatsApp container was never touched or
rebuilt to wire this up, and the existing Let's Encrypt certificate volume was preserved across
the Traefik recreate. Every inbound Twilio webhook is validated via `X-Twilio-Signature`; Twilio
credentials live only in `~/.hermes/.env` (mode `600`), never in code or docs.

## Related: OpenBrain WhatsApp bot (`openbrain` profile)

WhatsApp now runs on a dedicated Hermes profile, **`openbrain`** — a clone of the main
`default` profile with the `laptop_fs` MCP removed — so it can be tuned down independently
(prune skills, swap model) without touching voice or CLI. `default` keeps Twilio voice, the
CLI, `laptop_fs`, and the `openbrain` MCP for laptop/desktop recall; it just no longer serves
WhatsApp. The Hostinger image supervises one gateway per profile (s6 + a boot-time reconciler),
so the second gateway needs no watchdog and survives container recreates and image updates.

> Status: **Live** (since 2026-08-28)

Full details, including the one-profile-per-WhatsApp constraint, the per-profile `api_server`
port requirement, the cutover steps, and how to reverse it:
[`CaptureBotDocu.md`](CaptureBotDocu.md).

## Related: Buzz relay (self-hosted Nostr collaboration)

Another separate stack on the same VPS — not part of OpenBrain, but deployed alongside it the same
git-from-checkout way (own compose project `buzz`, behind the existing Traefik, no bundled Caddy).
Self-hosted [Buzz](https://github.com/block/buzz) — Block's Nostr collaboration platform (team chat,
code repos, workflows, human + AI agents in shared rooms). From `deploy/docker-compose.buzz.yml`
(image pinned to `ghcr.io/block/buzz:sha-<7>`, Buzz publishes no semver image tags):

- **relay** + Postgres + Redis + MinIO — the closed relay (`BUZZ_REQUIRE_RELAY_MEMBERSHIP=true`);
  the owner community and its `general` / `Welcome` channels bootstrap on first boot from
  `RELAY_OWNER_PUBKEY`.
- **pair-relay** — a stateless `buzz-pair-relay` sidecar at `wss://buzzpair.srv1608402.hstgr.cloud`
  for NIP-AB device pairing (desktop QR → phone), so pairing doesn't route through Block's
  `pairing.buzz.xyz`. Advertised in the relay's NIP-11 via `BUZZ_PAIR_DOMAIN`.

> Status: **Live** since 2026-09-09 — `https://buzz.srv1608402.hstgr.cloud` (`wss://` for the Nostr
> relay). Owner desktop + phone paired; 7 Hermes agents connected.

Container map, redeploy / upgrade runbook, member admin, phone pairing, and backup/restore:
[`buzz.md`](buzz.md).

### Hermes agents in Buzz

All 7 Hermes profiles join Buzz channels as their own member identities, via `buzz-acp` bridging
`hermes -p <profile> acp` — `default` answers as `@Hermes`, the rest as `@Hermes-<profile>`. Runs
inside the Hermes container, host-cron-supervised, all state under `/opt/data`. Reply auth is a
`buzz` CLI wrapper (the Hermes terminal sandbox strips `BUZZ_*` from the env). v1:
`--respond-to owner-only` is the trust boundary; agents otherwise have their full Hermes
capability. Code changes go through Buzz-native feature-branch review.

> Status: **v1 Live** since 2026-09-09 — all 7 profiles in `#hermes`; see [`buzz-agents.md`](buzz-agents.md)

## License

The code in this repository is released under the [MIT License](LICENSE) — free to use, modify,
and redistribute with attribution.

The scope is the code only. `Openbrain.pdf` and `Openskills.pdf` are third-party reference
material included for context and are not covered by that license; third-party dependencies keep
their own licenses.
