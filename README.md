# lumo-nanocoder

[nanocoder](https://github.com/Nano-Collective/nanocoder), the terminal coding agent, running against [Proton Lumo](https://proton.me/lumo) through a private [lumo-tamer](https://github.com/Valerie9686/lumo-tamer-nix) server.

This flake glues the pieces together:

- Builds a `nanocoder-lumo` launcher that starts a local lumo-tamer server (OpenAI-compatible, on `127.0.0.1:3033`), generates an API key and vault key for it, wires nanocoder to that endpoint, and then drops you into a nanocoder session using Lumo as the model provider.
- Patches lumo-tamer with extra server options, applied at Nix build time so no upstream fork is needed:
  - `server.nativeTools` — `true` (upstream default tool set), `false` (none, so all tools come from nanocoder), or an explicit list of Lumo native tool names (`proton_info`, `web_search`, `weather`, `stock`, `cryptocurrency`). Defaults to `false` in this launcher.
  - `server.upstreamRetries` — how many times to retry a Lumo request after a transient network error (fetch failed, terminated, socket hang up, `ECONNRESET`, …), only while nothing has been streamed to the client yet. Defaults to `2`.
  - `server.stallRetry` — when Lumo announces an action (a message ending in `:`, or a last sentence like "Let me …" / "I'll …") but sends no tool call, ask it once for the call (`instructions/for-tool-stall.txt`) and stream the reply after the original text. Defaults to `true` in this launcher.
- Patches lumo-tamer's tool-call detector (`patches/lumo-tamer/tool-call-recovery.patch`) to also pick up calls wrapped in `{"tool_calls": [...]}` / `{"function_call": ...}`, calls placed mid-line after prose, and calls that only lack their closing brackets at the end of the message. Its unit tests run during the build.
- Patches nanocoder to ship its built-in subagents with the package.
- Injects instruction templates from `instructions/` (base template, tool-specific text, a bounce message for unsupported tools, and the stall-retry prompt) into the Lumo conversation.

## Usage

Requires Nix with flakes enabled. Linux only.

```console
# enter the dev shell (puts nanocoder-lumo, tool-call-eval and tamer on PATH)
nix develop

# one-time Lumo login (stored under ~/.local/state/lumo-nanocoder)
nanocoder-lumo auth

# start coding (auto-starts the tamer server in the background)
nanocoder-lumo

# or run straight from the flake without a dev shell
nix run . -- auth
nix run .
```

If no login exists yet, `nanocoder-lumo` starts the login flow automatically when run interactively; non-interactively it exits and tells you to run `nanocoder-lumo auth` first.

Any nanocoder arguments are passed through, e.g. `nanocoder-lumo -c`. Launcher subcommands:

- `nanocoder-lumo auth` — run `tamer auth` (flags pass through).
- `nanocoder-lumo server` — run the tamer server in the foreground.

### Configuration

Sane defaults are baked in; override without rebuilding via:

- `NANOCODER_LUMO_EXTRA_CONFIG` — path to a YAML file merged on top of the generated tamer config (see the patched options above, plus everything lumo-tamer supports).
- `NANOCODER_LUMO_START_TIMEOUT` — seconds to wait for the server to come up (default 60).
- `LUMO_TAMER_HOME`, `NANOCODER_CONFIG_DIR` — state and config directories (default `~/.local/state/lumo-nanocoder` and `~/.config/lumo-nanocoder`).

The launcher keeps its own vault keychain account (`lumo-nanocoder-vault-key`) and API key, so it never touches the credentials of an existing standalone lumo-tamer setup.

Models exposed to nanocoder: `lumo-max` (default for evals), `lumo`, `lumo-lite`, `apertus-15`.

## Home Manager

The flake provides a Home Manager module (`homeManagerModules.default`) so the launcher can be installed declaratively:

```nix
# in your Home Manager / flake config
imports = [ inputs.lumo-nanocoder.homeManagerModules.default ];

programs.nanocoder-lumo = {
  enable = true;
};
```

Options:

- `programs.nanocoder-lumo.enable` — add the launcher to `home.packages`.
- `programs.nanocoder-lumo.settings` — free-form JSON, recursively merged into the `nanocoder` key of the generated `agents.config.json` (providers, models, `contextWindow`, `tune`, …).
- `programs.nanocoder-lumo.tamerSettings` — free-form YAML, recursively merged into the managed lumo-tamer config (port, `nativeTools`, instruction injection, reasoning, logging, vault account, …).
- `programs.nanocoder-lumo.package` — the package to install; defaults to this flake's `nanocoder-lumo` build for your system.

The state directories, login flow, and launcher subcommands are the same as in plain usage above; the module just installs the package with your settings baked in.

## Repository layout

- `flake.nix` — flake entry point: packages, checks, dev shell, and the lumo-tamer/nanocoder patches.
- `hm-module.nix` — Home Manager module (exported as `homeManagerModules.default`).
- `nanocoder-lumo.nix` — the launcher builder (config generation, secret handling, server lifecycle).
- `instructions/` — instruction texts injected into Lumo requests (`template.txt`, `for-tools.txt`, `for-tool-bounce.txt`, `for-tool-stall.txt`).
- `patches/lumo-tamer/` — source patches applied to lumo-tamer at build time.
- `tests/tool-calls/` — tool-call reliability harness (`tool-call-eval`).
- `tests/mock-server/` — flake check that exercises the stack against lumo-tamer's mock.

## Tool-call evaluation

`tool-call-eval` measures how reliably Lumo calls nanocoder's tools through lumo-tamer. It spins up its own isolated server, runs the same tasks repeatedly through the proxy and/or the agent, and records pass/fail counts.

```console
# 20 runs of every task, agent layer only, using the bundled native-hint-setup config
tool-call-eval native-hint-setup -n 4 --layer agent
```

Options (see also `tool-call-eval --help`):

- `-n N` — runs per task (default 5).
- `--layer L` — `proxy`, `agent` or `both` (default both).
- `--model M` — Lumo model (default `lumo-max`).
- `--tasks LIST` — comma-separated subset of `read,create,edit,shell,chain`.
- `--results FILE` — results table to append to (defaults to `tests/tool-calls/results.md` if present).
- `--login-home DIR` — tamer home holding the Lumo login (default `~/.local/state/lumo-nanocoder`).
- `--mock SCENARIO` — use lumo-tamer's mock instead of real Lumo; no login needed, checks plumbing only.
- `--keep` — keep the work directory for debugging.

A configuration is a directory with optional `tamer.yaml` and `nanocoder.json`; names are looked up in `tests/tool-calls/configurations/`, with `native-hint-setup` bundled as an example.

## Tests

```console
nix flake check          # runs the mock-server check
nix build .#tool-call-eval # build the eval harness
```

Note: nanocoder's pnpm deps hash only holds for its own nixpkgs pin — newer nixpkgs rejects the fetcher version used by pnpm 11 — hence the pinned flake inputs.
