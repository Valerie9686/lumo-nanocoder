{
  pkgs,
  lumo-tamer,
  launcher,
}:
let
  # lumo-tamer's toolCall scenario only emits a native Lumo tool (web_search);
  # misroutedToolCall bounces a custom tool back as JSON text, which is what becomes tool_calls.
  mockConfig =
    name: server:
    (pkgs.formats.yaml { }).generate "mock-${name}.yaml" {
      test.mock = {
        enabled = true;
        scenario = "misroutedToolCall";
      };
      inherit server;
    };

  staleConfig = (pkgs.formats.yaml { }).generate "stale-config.yaml" {
    server = {
      nativeTools = true;
      upstreamRetries = 5;
      customTools.enabled = false;
      instructions = {
        template = "STALE {{forTools}}";
        forTools = "STALE for tools";
        forToolBounce = "STALE bounce";
      };
    };
  };

  request = pkgs.writeText "chat-request.json" (
    builtins.toJSON {
      model = "lumo";
      messages = [
        {
          role = "user";
          content = "Read the file README.md";
        }
      ];
      tools = [
        {
          type = "function";
          function = {
            name = "GetLiveContext";
            description = "Return live context";
            parameters = {
              type = "object";
              properties = { };
            };
          };
        }
      ];
    }
  );

  expectedModels = builtins.toJSON (builtins.sort builtins.lessThan launcher.passthru.models);
in
pkgs.runCommand "lumo-nanocoder-mock-server"
  {
    nativeBuildInputs = [
      launcher
      lumo-tamer
      pkgs.curl
      pkgs.jq
      pkgs.yq-go
    ];
  }
  ''
    export HOME="$TMPDIR/home"
    export LUMO_TAMER_HOME="$TMPDIR/tamer"
    export NANOCODER_CONFIG_DIR="$TMPDIR/nanocoder"
    port=${toString launcher.passthru.port}
    base="http://127.0.0.1:$port"

    start() {
      NANOCODER_LUMO_EXTRA_CONFIG="$1" ${launcher.meta.mainProgram} server > "$TMPDIR/server.out" 2>&1 &
      pid=$!
      for _ in $(seq 1 60); do
        curl -fsS -o /dev/null "$base/health" 2>/dev/null && return 0
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.5
      done
      echo "server did not start"; cat "$TMPDIR/server.out" "$LUMO_TAMER_HOME/lumo-tamer.log" || true
      exit 1
    }
    fail() {
      echo "FAIL: $*"
      cat "$LUMO_TAMER_HOME/lumo-tamer.log" || true
      exit 1
    }

    mkdir -p "$LUMO_TAMER_HOME"
    cp ${staleConfig} "$LUMO_TAMER_HOME/config.yaml"
    start ${mockConfig "default" { }}
    trap 'kill "$pid" 2>/dev/null || true' EXIT
    key="$(< "$LUMO_TAMER_HOME/api-key")"
    config="$LUMO_TAMER_HOME/config.yaml"

    [ "$(stat -c %a "$LUMO_TAMER_HOME/api-key")" = 600 ] || fail "api-key is not mode 600"
    [ "$(yq '.server.port' "$config")" = "$port" ] || fail "managed port not merged"
    [ "$(yq '.server.nativeTools' "$config")" = false ] || fail "managed nativeTools false not merged"
    [ "$(yq '.server.customTools.enabled' "$config")" = true ] || fail "stale customTools.enabled kept"
    grep -qF "I set up this project so I can use you as my coding assistant through nanocoder" "$config" \
      || fail "managed forTools not merged"
    if grep -q STALE "$config"; then fail "stale instructions kept"; fi
    [ "$(yq '.server.upstreamRetries' "$config")" = 5 ] || fail "unmanaged user setting dropped"
    echo "ok: managed settings override a stale config.yaml"
    [ "$(readlink "$NANOCODER_CONFIG_DIR/agents.config.json")" = ${launcher.passthru.agentsConfig} ] \
      || fail "agents.config.json is not linked"

    models="$(curl -fsS -H "Authorization: Bearer $key" "$base/v1/models" | jq -c '[.data[].id] | sort')"
    [ "$models" = '${expectedModels}' ] || fail "unexpected models: $models"
    echo "ok: /v1/models lists $models"

    code="$(curl -s -o /dev/null -w '%{http_code}' "$base/v1/models")"
    [ "$code" = 401 ] || fail "request without key returned $code"
    code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer wrong' "$base/v1/models")"
    [ "$code" = 401 ] || fail "request with wrong key returned $code"
    echo "ok: unauthenticated requests rejected"

    chat() {
      response="$(curl -fsS -H "Authorization: Bearer $key" -H 'Content-Type: application/json' \
        --data @${request} "$base/v1/chat/completions")"
      echo "$response" | jq -e '
        .choices[0].finish_reason == "tool_calls"
        and .choices[0].message.tool_calls[0].function.name == "GetLiveContext"
        and (.choices[0].message.tool_calls[0].function.arguments | fromjson | type == "object")
      ' > /dev/null || fail "no tool_calls in: $response"
    }
    chat
    echo "ok: mock tool call returned tool_calls"

    grep -q '"msg":"Bouncing misrouted tool call"' "$LUMO_TAMER_HOME/lumo-tamer.log" \
      || fail "bounce log line missing"
    echo "ok: bounce logged"

    restart() {
      kill "$pid"
      wait "$pid" 2>/dev/null || true
      start "$1"
      [ "$(yq -o json -I0 '.server.nativeTools' "$LUMO_TAMER_HOME/config.yaml")" = "$2" ] || fail "nativeTools $2 not merged"
      chat
      echo "ok: server.nativeTools $2 accepted"
    }
    restart ${mockConfig "no-native-tools" { nativeTools = false; }} false
    restart ${mockConfig "web-search-only" { nativeTools = [ "web_search" ]; }} '["web_search"]'

    kill "$pid"
    wait "$pid" 2>/dev/null || true
    if NANOCODER_LUMO_EXTRA_CONFIG=${
      mockConfig "unknown-native-tool" { nativeTools = [ "no_such_tool" ]; }
    } timeout 30 ${launcher.meta.mainProgram} server > "$TMPDIR/invalid.out" 2>&1; then
      fail "unknown native tool name accepted"
    fi
    grep -q 'nativeTools' "$TMPDIR/invalid.out" || { cat "$TMPDIR/invalid.out"; fail "no nativeTools validation error"; }
    echo "ok: unknown native tool name rejected"

    touch "$out"
  ''
