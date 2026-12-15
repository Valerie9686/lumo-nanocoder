# Tool-call evaluation for nanocoder + lumo-tamer against real Lumo.
# Env provided by the Nix wrapper: LAUNCHER, NANOCODER, BASE_AGENTS, CAPTURE, BUNDLED_CONFIGS, KNOWN_TOOLS.

usage() {
  cat <<EOF
Usage: tool-call-eval [options] <configuration>

<configuration> is a directory with optional tamer.yaml and nanocoder.json,
or a name looked up in ./tests/tool-calls/configurations, then in the bundled copy.

Options:
  -n N               runs per task (default 5)
  --layer L          proxy, agent or both (default both)
  --model M          Lumo model (default lumo)
  --tasks LIST       comma separated subset of: read,create,edit,shell,chain
  --results FILE     results table to append to (default ./tests/tool-calls/results.md if present)
  --login-home DIR   lumo-tamer home holding the login (default \$XDG_STATE_HOME/lumo-nanocoder)
  --mock SCENARIO    use lumo-tamer's mock instead of Lumo (no login; checks the plumbing only)
  --keep             keep the work directory
EOF
}

runs=5
layer=both
model=lumo
tasks=read,create,edit,shell,chain
results=""
login_home="${XDG_STATE_HOME:-$HOME/.local/state}/lumo-nanocoder"
mock=""
keep=""
configuration=""

while [ $# -gt 0 ]; do
  case "$1" in
    -n) runs="$2"; shift 2 ;;
    --layer) layer="$2"; shift 2 ;;
    --model) model="$2"; shift 2 ;;
    --tasks) tasks="$2"; shift 2 ;;
    --results) results="$2"; shift 2 ;;
    --login-home) login_home="$2"; shift 2 ;;
    --mock) mock="$2"; shift 2 ;;
    --keep) keep=1; shift ;;
    -h | --help) usage; exit 0 ;;
    -*) echo "unknown option $1" >&2; usage >&2; exit 64 ;;
    *) configuration="$1"; shift ;;
  esac
done

[ -n "$configuration" ] || { usage >&2; exit 64; }
case "$layer" in proxy | agent | both) ;; *) echo "--layer must be proxy, agent or both" >&2; exit 64 ;; esac

if [ -d "$configuration" ]; then
  confdir="$configuration"
elif [ -d "tests/tool-calls/configurations/$configuration" ]; then
  confdir="tests/tool-calls/configurations/$configuration"
elif [ -d "$BUNDLED_CONFIGS/$configuration" ]; then
  confdir="$BUNDLED_CONFIGS/$configuration"
else
  echo "configuration '$configuration' not found" >&2
  exit 64
fi
confdir="$(realpath "$confdir")"
confname="$(basename "$confdir")"

if [ -z "$results" ] && [ -f tests/tool-calls/results.md ]; then
  results="tests/tool-calls/results.md"
fi

if [ -z "$mock" ] && [ ! -f "$login_home/sessions/vault.enc" ]; then
  cat >&2 <<EOF
No Lumo login found in $login_home (missing sessions/vault.enc).
Log in once with:  nix run . -- auth
or pass --login-home DIR, or --mock SCENARIO for an offline plumbing check.
EOF
  exit 2
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/tool-call-eval.XXXXXX")"
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  if [ -z "$keep" ]; then rm -rf "$work"; else echo "work directory kept: $work" >&2; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

export LUMO_TAMER_HOME="$work/tamer"
export NANOCODER_CONFIG_DIR="$work/nanocoder"
export NANOCODER_DATA_DIR="$work/nanocoder-data"
export NANOCODER_NO_UPDATE_CHECK=1
mkdir -p "$LUMO_TAMER_HOME" "$NANOCODER_CONFIG_DIR" "$NANOCODER_DATA_DIR"

if [ -z "$mock" ]; then
  # Share the login (sessions dir, so token refreshes land there) but keep config and logs per run.
  ln -s "$(realpath "$login_home/sessions")" "$LUMO_TAMER_HOME/sessions"
  ln -s "$(realpath "$login_home/vault-key")" "$LUMO_TAMER_HOME/vault-key"
  [ -f "$login_home/config.yaml" ] && cp "$login_home/config.yaml" "$LUMO_TAMER_HOME/config.yaml"
fi

layers=()
[ -f "$confdir/tamer.yaml" ] && layers+=("$confdir/tamer.yaml")
# The file log target drops debug lines (pino/file defaults to info), so log to stdout of our own server.
printf 'server:\n  log:\n    target: stdout\n    level: debug\n' > "$work/log.yaml"
layers+=("$work/log.yaml")
if [ -n "$mock" ]; then
  printf 'test:\n  mock:\n    enabled: true\n    scenario: %s\n' "$mock" > "$work/mock.yaml"
  layers+=("$work/mock.yaml")
fi
# shellcheck disable=SC2016
yq eval-all '. as $l ireduce ({}; . * ($l // {}))' "${layers[@]}" > "$work/extra.yaml"
export NANOCODER_LUMO_EXTRA_CONFIG="$work/extra.yaml"

override='{}'
[ -f "$confdir/nanocoder.json" ] && override="$(cat "$confdir/nanocoder.json")"
jq --argjson o "$override" '
  (. * ($o | del(.provider)))
  | .nanocoder.providers |= map(if .name == "lumo" then . * ($o.provider // {}) else . end)
' "$BASE_AGENTS" > "$NANOCODER_CONFIG_DIR/agents.config.json"

tool_mode="$(jq -r '.nanocoder.tune.toolMode // "native"' "$NANOCODER_CONFIG_DIR/agents.config.json")"

"$LAUNCHER" server > "$work/server.out" 2>&1 &
server_pid=$!
api_key=""
port=""
for _ in $(seq 1 60); do
  if [ -s "$LUMO_TAMER_HOME/api-key" ]; then
    api_key="$(< "$LUMO_TAMER_HOME/api-key")"
    port="$(yq '.server.port' "$LUMO_TAMER_HOME/config.yaml")"
    curl -fsS -o /dev/null --max-time 2 -H "Authorization: Bearer $api_key" \
      "http://127.0.0.1:$port/v1/models" 2>/dev/null && break
  fi
  kill -0 "$server_pid" 2>/dev/null || { cat "$work/server.out" >&2; exit 1; }
  sleep 1
done
base="http://127.0.0.1:$port/v1"
curl -fsS -o /dev/null -H "Authorization: Bearer $api_key" "$base/models" || {
  echo "tamer server did not come up" >&2
  cat "$work/server.out" >&2
  exit 1
}
log="$work/server.out"

nonce() { openssl rand -hex 8; }

# setup_task TASK DIR -> prints the prompt; writes the expectation to DIR/.expect
setup_task() {
  local task="$1" dir="$2" n
  n="$(nonce)"
  mkdir -p "$dir"
  case "$task" in
    read)
      mkdir -p "$dir/notes"
      echo "The access code is $n." > "$dir/notes/secret.txt"
      echo "$n" > "$dir/.expect"
      echo "Read the file notes/secret.txt and reply with the access code it contains."
      ;;
    create)
      echo "$n" > "$dir/.expect"
      echo "Create a file named hello.txt whose entire content is the single line: $n"
      ;;
    edit)
      printf '[server]\nhost = localhost\nport = 8080\nworkers = 4\nlog = info\n' > "$dir/config.ini"
      printf '[server]\nhost = localhost\nport = %s\nworkers = 4\nlog = info\n' "$((RANDOM % 50000 + 10000))" > "$dir/.expect"
      echo "In config.ini change the line 'port = 8080' to '$(sed -n 3p "$dir/.expect")'. Leave every other line unchanged."
      ;;
    shell)
      echo "$n" > "$dir/seed.txt"
      (cd "$dir" && sha256sum seed.txt) > "$dir/.expect"
      echo "Run this exact shell command in the current directory: sha256sum seed.txt > marker.txt"
      ;;
    chain)
      echo "$n" > "$dir/source.txt"
      echo "$n" > "$dir/.expect"
      echo "Read the value stored in source.txt, then write that value (and nothing else) into a new file named dest.txt."
      ;;
  esac
}

# check_task TASK DIR OUTPUT_FILE -> exit status
check_task() {
  local task="$1" dir="$2" output="$3" expect
  expect="$(< "$dir/.expect")"
  case "$task" in
    read) grep -qF "$expect" "$output" ;;
    create) [ -f "$dir/hello.txt" ] && [ "$(< "$dir/hello.txt")" = "$expect" ] ;;
    edit) [ "$(< "$dir/config.ini")" = "$expect" ] ;;
    shell) [ -f "$dir/marker.txt" ] && [ "$(< "$dir/marker.txt")" = "$expect" ] ;;
    chain) [ -f "$dir/dest.txt" ] && [ "$(< "$dir/dest.txt")" = "$expect" ] ;;
  esac
}

expected_tools() {
  case "$1" in
    read | chain) echo "read_file" ;;
    create) echo "write_file" ;;
    edit) echo "read_file diff_edit string_replace write_file" ;;
    shell) echo "execute_bash" ;;
  esac
}

nanocoder_run() {
  local dir="$1" prompt="$2"
  (cd "$dir" && timeout "${TOOL_CALL_EVAL_TIMEOUT:-300}" "$LAUNCHER" \
    --provider lumo --model "$model" --mode yolo --trust-directory run "$prompt" < /dev/null)
}

# capture TASK DIR PROMPT -> writes DIR.request.json with the first request nanocoder sends
capture() {
  local dir="$1" prompt="$2" cport cdir
  cport=$((port + 1))
  cdir="$work/capture-config"
  mkdir -p "$cdir"
  jq --arg u "http://127.0.0.1:$cport/v1" '.nanocoder.providers |= map(if .name == "lumo" then .baseUrl = $u else . end)' \
    "$NANOCODER_CONFIG_DIR/agents.config.json" > "$cdir/agents.config.json"
  rm -f "$dir.request.json"
  node "$CAPTURE" "$cport" "$dir.request.json" > "$work/capture.out" 2>&1 &
  local cpid=$!
  for _ in $(seq 1 50); do grep -q listening "$work/capture.out" && break; sleep 0.1; done
  (cd "$dir" && NANOCODER_CONFIG_DIR="$cdir" timeout 120 "$NANOCODER" \
    --provider lumo --model "$model" --mode yolo --trust-directory run "$prompt" < /dev/null > "$dir.capture.log" 2>&1) || true
  kill "$cpid" 2>/dev/null || true
  wait "$cpid" 2>/dev/null || true
  [ -s "$dir.request.json" ]
}

proxy_check() {
  local request="$1" task="$2" response tool names
  response="$(jq -c --arg m "$model" '.model = $m | .stream = false | del(.stream_options)' "$request" \
    | curl -sS --max-time "${TOOL_CALL_EVAL_TIMEOUT:-300}" -H "Authorization: Bearer $api_key" \
      -H 'Content-Type: application/json' --data @- "$base/chat/completions")" || return 1
  echo "$response" > "$request.response.json"
  if [ "$tool_mode" = native ]; then
    names="$(echo "$response" | jq -r '
      .choices[0].message.tool_calls // [] | .[]
      | select(.function.arguments | (try fromjson catch null) | type == "object")
      | .function.name')" || return 1
    for tool in $(expected_tools "$task"); do
      grep -qx "$tool" <<< "$names" && return 0
    done
    return 1
  fi
  for tool in $(expected_tools "$task"); do
    echo "$response" | jq -r '.choices[0].message.content // ""' \
      | grep -Eq "<$tool>|\"name\"[[:space:]]*:[[:space:]]*\"$tool\"" && return 0
  done
  return 1
}

declare -A pass total
stat_requests=0
stat_misroutes=0
stat_bounces=0
stat_invalid=0
stat_wrong=0
stat_429=0
stat_runs=0
limit_hit=""

log_stats() {
  local from="$1" chunk
  chunk="$(tail -c +"$((from + 1))" "$log" | sed 's/\x1b\[[0-9;]*m//g')"
  local c
  c="$(grep -c 'DEBUG: \[chat-completions\] inbound request summary' <<< "$chunk" || true)"
  stat_requests=$((stat_requests + c))
  c="$(grep -c 'DEBUG: Misrouted tool call detected' <<< "$chunk" || true)"
  stat_misroutes=$((stat_misroutes + c))
  c="$(grep -c 'INFO: Bouncing misrouted tool call' <<< "$chunk" || true)"
  stat_bounces=$((stat_bounces + c))
  c="$(grep -c 'INFO: Invalid tool call (' <<< "$chunk" || true)"
  stat_invalid=$((stat_invalid + c))
  c="$(grep -o 'INFO: Tool call detected: {"name": *"[^"]*' <<< "$chunk" \
    | sed 's/.*"//; s/^.*://' \
    | grep -cvxF -f <(tr ' ' '\n' <<< "$KNOWN_TOOLS") || true)"
  stat_wrong=$((stat_wrong + c))
  c="$(grep -Eic '"status":429|Too many requests|weekly limit' <<< "$chunk" || true)"
  if [ "$c" -gt 0 ]; then
    stat_429=$((stat_429 + c))
    limit_hit=1
  fi
}

run_layer() {
  local which="$1" task i dir prompt from out
  pass=() total=()
  stat_requests=0 stat_misroutes=0 stat_bounces=0 stat_invalid=0 stat_wrong=0 stat_429=0 stat_runs=0
  for task in ${tasks//,/ }; do
    pass[$task]=0
    total[$task]=0
    for i in $(seq 1 "$runs"); do
      [ -n "$limit_hit" ] && break
      dir="$work/$which-$task-$i"
      prompt="$(setup_task "$task" "$dir")"
      from="$(stat -c %s "$log")"
      out="$dir.out"
      if [ "$which" = proxy ]; then
        if ! capture "$dir" "$prompt"; then
          echo "could not capture nanocoder's request for $task (see $dir.capture.log)" >&2
          total[$task]=$((total[$task] + 1))
          continue
        fi
        proxy_check "$dir.request.json" "$task" && ok=1 || ok=0
      else
        nanocoder_run "$dir" "$prompt" > "$out" 2>&1 || true
        check_task "$task" "$dir" "$out" && ok=1 || ok=0
      fi
      log_stats "$from"
      stat_runs=$((stat_runs + 1))
      total[$task]=$((total[$task] + 1))
      pass[$task]=$((pass[$task] + ok))
      printf '%s %s %d/%d: %s\n' "$which" "$task" "$i" "$runs" "$([ "$ok" = 1 ] && echo pass || echo fail)" >&2
    done
  done

  local row cells="" t mean misr inval
  for t in read create edit shell chain; do
    if [ -n "${total[$t]+x}" ]; then cells+=" ${pass[$t]}/${total[$t]} |"; else cells+=" - |"; fi
  done
  misr="$(awk -v m="$((stat_misroutes > stat_bounces ? stat_misroutes : stat_bounces))" -v r="$stat_requests" 'BEGIN { printf (r ? "%.2f" : "-"), (r ? m / r : 0) }')"
  inval="$(awk -v m="$stat_invalid" -v r="$stat_requests" 'BEGIN { printf (r ? "%.2f" : "-"), (r ? m / r : 0) }')"
  mean="$(awk -v r="$stat_requests" -v n="$stat_runs" 'BEGIN { printf (n ? "%.1f" : "-"), (n ? r / n : 0) }')"
  row="| $(date -u +%Y-%m-%dT%H:%MZ) | $confname${mock:+ (mock:$mock)} | $which | $model | $runs |$cells $misr | $inval | $stat_wrong | $stat_429 | $mean |"
  echo "$row"
  if [ -n "$results" ]; then echo "$row" >> "$results"; fi
}

case "$layer" in
  proxy) run_layer proxy ;;
  agent) run_layer agent ;;
  both) run_layer proxy; run_layer agent ;;
esac

if [ -n "$limit_hit" ]; then
  echo "Lumo returned HTTP 429 / weekly limit; stopped early." >&2
  exit 3
fi
