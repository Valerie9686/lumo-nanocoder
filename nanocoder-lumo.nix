{
  pkgs,
  nanocoder,
  lumo-tamer,
  name ? "nanocoder-lumo",
  port ? 3033,
  settings ? { },
  tamerSettings ? { },
}:
let
  inherit (pkgs) lib;

  models = [
    "lumo-max"
    "lumo"
    "lumo-lite"
    "apertus-15"
  ];

  tamerConfig = (pkgs.formats.yaml { }).generate "lumo-tamer-managed.yaml" (
    lib.recursiveUpdate {
      server = {
        inherit port;
        nativeTools = false;
        stallRetry = true;
        customTools.enabled = true;
        instructions = {
          injectInto = "last";
          template = builtins.readFile ./instructions/template.txt;
          forTools = builtins.readFile ./instructions/for-tools.txt;
          forToolBounce = builtins.readFile ./instructions/for-tool-bounce.txt;
          forToolStall = builtins.readFile ./instructions/for-tool-stall.txt;
        };
        reasoning = {
          default = "high";
          surfaceThinking = true;
        };
        log.target = "file";
      };
      # Own keychain entry, so the vault key of an existing lumo-tamer setup is never read or replaced.
      auth.vault.keychain.account = "lumo-nanocoder-vault-key";
    } tamerSettings
  );

  agentsConfig = (pkgs.formats.json { }).generate "agents.config.json" {
    nanocoder = lib.recursiveUpdate {
      providers = [
        {
          name = "lumo";
          baseUrl = "http://127.0.0.1:${toString port}/v1";
          apiKey = "\${LUMO_TAMER_API_KEY}";
          inherit models;
          contextWindow = 20000;
        }
      ];
      tune = {
        enabled = true;
        toolMode = "native";
      };
    } settings;
  };
in
pkgs.writeShellApplication {
  inherit name;

  runtimeInputs = [
    nanocoder
    lumo-tamer
    pkgs.yq-go
    pkgs.curl
    pkgs.coreutils
    pkgs.openssl
  ];

  passthru = {
    inherit
      nanocoder
      agentsConfig
      port
      models
      ;
    tamerSettings = tamerConfig;
  };

  text = ''
    export LUMO_TAMER_HOME="''${LUMO_TAMER_HOME:-''${XDG_STATE_HOME:-$HOME/.local/state}/lumo-nanocoder}"
    export NANOCODER_CONFIG_DIR="''${NANOCODER_CONFIG_DIR:-''${XDG_CONFIG_HOME:-$HOME/.config}/lumo-nanocoder}"
    mkdir -p "$LUMO_TAMER_HOME/sessions" "$NANOCODER_CONFIG_DIR"

    secret() {
      if [ ! -s "$1" ]; then
        (umask 077 && openssl rand "$2" 32 > "$1.tmp" && mv "$1.tmp" "$1")
      fi
      chmod 600 "$1"
    }
    secret "$LUMO_TAMER_HOME/api-key" -hex
    secret "$LUMO_TAMER_HOME/vault-key" -base64
    LUMO_TAMER_API_KEY="$(< "$LUMO_TAMER_HOME/api-key")"
    export LUMO_TAMER_API_KEY

    config="$LUMO_TAMER_HOME/config.yaml"
    touch "$config"
    layers=("$config" ${tamerConfig})
    if [ -n "''${NANOCODER_LUMO_EXTRA_CONFIG:-}" ]; then
      layers+=("$NANOCODER_LUMO_EXTRA_CONFIG")
    fi
    # shellcheck disable=SC2016
    KEY_FILE="$LUMO_TAMER_HOME/vault-key" \
      yq eval-all '
        . as $l ireduce ({}; . * ($l // {}))
        | .server.apiKey = strenv(LUMO_TAMER_API_KEY)
        | .auth.vault.keyFilePath = strenv(KEY_FILE)
      ' "''${layers[@]}" > "$config.tmp"
    chmod 600 "$config.tmp"
    mv "$config.tmp" "$config"

    agents="$NANOCODER_CONFIG_DIR/agents.config.json"
    if [ ! -e "$agents" ] || [ -L "$agents" ]; then
      ln -sfn ${agentsConfig} "$agents"
    fi

    case "''${1:-}" in
      auth)
        shift
        exec tamer auth "$@"
        ;;
      server)
        exec tamer server
        ;;
    esac

    if [ "$(yq '.test.mock.enabled // false' "$config")" != true ]; then
      vault="$(yq '.auth.vault.path // "sessions/vault.enc"' "$config")"
      case "$vault" in
        /*) ;;
        *) vault="$LUMO_TAMER_HOME/$vault" ;;
      esac
      if [ ! -f "$vault" ]; then
        if [ -t 0 ] && [ -t 1 ]; then
          echo "No Lumo login in $LUMO_TAMER_HOME yet, starting tamer auth." >&2
          tamer auth
          [ -f "$vault" ] || { echo "Login did not complete." >&2; exit 1; }
        else
          echo "No Lumo login in $LUMO_TAMER_HOME. Run: ${name} auth" >&2
          exit 1
        fi
      fi
    fi

    url="http://127.0.0.1:$(yq '.server.port' "$config")/v1/models"
    ready() {
      curl -fsS -o /dev/null --max-time 2 -H "Authorization: Bearer $LUMO_TAMER_API_KEY" "$url" 2>/dev/null
    }

    if ! ready; then
      tamer server > "$LUMO_TAMER_HOME/server.out" 2>&1 &
      server_pid=$!
      trap 'kill "$server_pid" 2>/dev/null; wait "$server_pid" 2>/dev/null || true' EXIT
      trap 'exit 130' INT
      trap 'exit 143' TERM
      for _ in $(seq 1 "''${NANOCODER_LUMO_START_TIMEOUT:-60}"); do
        ready && break
        if ! kill -0 "$server_pid" 2>/dev/null; then
          echo "tamer server exited during startup:" >&2
          tail -n 20 "$LUMO_TAMER_HOME/server.out" "$LUMO_TAMER_HOME/lumo-tamer.log" >&2 2>/dev/null || true
          exit 1
        fi
        sleep 1
      done
      if ! ready; then
        echo "tamer server did not answer on $url; see $LUMO_TAMER_HOME/lumo-tamer.log" >&2
        exit 1
      fi
    fi

    nanocoder "$@"
  '';

  meta = {
    description = "nanocoder against Proton Lumo through a private lumo-tamer server";
    platforms = lib.platforms.linux;
    mainProgram = name;
  };
}
