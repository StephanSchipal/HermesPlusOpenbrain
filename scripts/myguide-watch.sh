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
LINE_RE='^[0-9]{1,6},[0-9]{1,6},[0-9]{1,6} [0-9a-f]{8}( (red|yellow|grey)=[a-z0-9_:.-]+(,[a-z0-9_:.-]+)*)*$'
TOKEN_RE='^mgmcp_[0-9a-f]{64}$'
NUM_RE='^[0-9]{1,12}$'
KEYS_RE='^([a-z0-9_:.-]+(,[a-z0-9_:.-]+)*)?$'
HEALTH_CALL='{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_health","arguments":{}}}'
NL=$'\n'

# get_health's answer (its first JSON document only, jq -n) -> one line per key
# of $keys (the pulse's red keys, in its order): "• label: value · extra –
# detail" (spec §10.4, §10.4.1); an error on any other shape
DETAILS_JQ='
def clean: gsub("[[:cntrl:]\u2028\u2029\u200b-\u200f\u202a-\u202e\u2066-\u2069]"; " ")
  | gsub(" +"; " ") | sub("^ "; "") | sub(" $"; "");
def part(f): if (f | type) == "string" then (f | clean) else "" end;
input
| if .result.isError == true then error("tool error") else . end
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
    | curl -q -sS --proto =https --max-time 15 --max-filesize 1000000 -K - \
        -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
        --data "$HEALTH_CALL" -w '\n%{http_code}' -- "$MCP_URL" 2>/dev/null) || return 0
  code=${out##*"$NL"}
  [ "$code" = 200 ] || return 0
  lines=$(printf '%s' "${out%"$NL"*}" 2>/dev/null \
    | jq -n -r --arg keys "$2" "$DETAILS_JQ" 2>/dev/null) || return 0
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
    {
      while IFS= read -r l; do
        case $l in
          last=*) last=${l#last=} ;;
          reported=*) reported=${l#reported=} ;;
          fail=*) fail=${l#fail=} ;;
          since=*) since=${l#since=} ;;
          down=*) down=${l#down=} ;;
        esac
      done < "$state"
    } 2>/dev/null
  fi
  [[ $last =~ $KEYS_RE ]] || last=""
  [[ $reported =~ $KEYS_RE ]] || reported=""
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
      | curl -q -sS --proto =https --max-time 10 --max-filesize 8192 -K - -w '\n%{http_code}' -- "$PULSE_URL" \
          2>/dev/null)
    rc=$?
    code=${out##*"$NL"}
    line=${out%"$NL"*}
    line=${line%"$NL"}
    if [ "$rc" -eq 28 ]; then why="Zeitüberschreitung"
    elif [ "$rc" -eq 63 ]; then why="ungültige Antwort"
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

  # never stderr (spec §10.4.1): a failing redirection reports to the stderr of
  # its enclosing group, so the group's stderr is /dev/null; mv -T: a directory
  # named state is refused, never filled
  { printf 'last=%s\nreported=%s\nfail=%s\nsince=%s\ndown=%s\n' "$last" "$reported" "$fail" "$since" "$down" \
      > "$state.tmp.$$"; } 2>/dev/null \
    && mv -fT "$state.tmp.$$" "$state" 2>/dev/null || { rm -f "$state.tmp.$$" 2>/dev/null; return 0; }
  [ -n "$message" ] && printf '%s\n' "$message"
  return 0
}

watch
exit 0
