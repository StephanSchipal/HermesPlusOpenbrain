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
