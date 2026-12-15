{
  pkgs,
  lumo-tamer,
  launcher,
}:
let
  # lumo-tamer's toolCall scenario only emits a native Lumo tool (web_search);
  # misroutedToolCall bounces a custom tool back as JSON text, which is what becomes tool_calls.
  mockConfig = scenario: (pkgs.formats.yaml { }).generate "mock-${scenario}.yaml" {
    test.mock = {
      enabled = true;
      inherit scenario;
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
      NANOCODER_LUMO_EXTRA_CONFIG=${mockConfig "misroutedToolCall"} ${launcher.meta.mainProgram} server > "$TMPDIR/server.out" 2>&1 &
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

    start
    trap 'kill "$pid" 2>/dev/null || true' EXIT
    key="$(< "$LUMO_TAMER_HOME/api-key")"

    [ "$(stat -c %a "$LUMO_TAMER_HOME/api-key")" = 600 ] || fail "api-key is not mode 600"
    [ "$(yq '.server.port' "$LUMO_TAMER_HOME/config.yaml")" = "$port" ] || fail "managed port not merged"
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

    response="$(curl -fsS -H "Authorization: Bearer $key" -H 'Content-Type: application/json' \
      --data @${request} "$base/v1/chat/completions")"
    echo "$response" | jq -e '
      .choices[0].finish_reason == "tool_calls"
      and .choices[0].message.tool_calls[0].function.name == "GetLiveContext"
      and (.choices[0].message.tool_calls[0].function.arguments | fromjson | type == "object")
    ' > /dev/null || fail "no tool_calls in: $response"
    echo "ok: mock tool call returned tool_calls"

    grep -q '"msg":"Bouncing misrouted tool call"' "$LUMO_TAMER_HOME/lumo-tamer.log" \
      || fail "bounce log line missing"
    echo "ok: bounce logged"

    touch "$out"
  ''
