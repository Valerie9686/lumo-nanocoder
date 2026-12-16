{
  description = "nanocoder coding agent running against Proton Lumo through lumo-tamer";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    nanocoder = {
      url = "github:Nano-Collective/nanocoder";
      # Its pnpmDeps hash only holds for its own nixpkgs pin; newer nixpkgs rejects fetcherVersion 3 for pnpm 11.
      inputs.flake-utils.follows = "flake-utils";
    };
    lumo-tamer-nix = {
      url = "github:Valerie9686/lumo-tamer-nix";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-utils.follows = "flake-utils";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      nanocoder,
      lumo-tamer-nix,
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs { inherit system; };

        nanocoder-pkg = nanocoder.packages.${system}.default.overrideAttrs (old: {
          postInstall = (old.postInstall or "") + ''
            mkdir -p $out/lib/${old.pname}/source/subagents
            cp -r source/subagents/built-in $out/lib/${old.pname}/source/subagents/
          '';
        });
        # server.nativeTools: true (upstream default list), false (no native tools) or a list of tool names.
        lumo-tamer = lumo-tamer-nix.packages.${system}.lumo-tamer.overrideAttrs (old: {
          # Recover tool calls Lumo emits in odd shapes, and server.stallRetry for announced-but-missing calls.
          patches = (old.patches or [ ]) ++ [ ./patches/lumo-tamer/tool-call-recovery.patch ];
          preBuild = (old.preBuild or "") + ''
            npx vitest run tests/unit/tool-call-recovery.test.ts tests/unit/stall-retry.test.ts tests/unit/streaming-tool-detector.test.ts tests/unit/lumo-client.test.ts
          '';
          postPatch = (old.postPatch or "") + ''
            substituteInPlace src/app/config.ts \
              --replace-fail "  customTools: customToolsConfigSchema," \
                             "  customTools: customToolsConfigSchema,
              nativeTools: z.union([z.boolean(), z.array(z.enum(['proton_info', 'web_search', 'weather', 'stock', 'cryptocurrency']))]),
              upstreamRetries: z.number().int().min(0),"
            cat >> src/app/config.ts <<'EOF'

            export const getNativeTools = () =>
              configMode === 'server' ? (getConfig() as ServerMergedConfig).nativeTools : true;

            export const getUpstreamRetries = () =>
              configMode === 'server' ? (getConfig() as ServerMergedConfig).upstreamRetries : 2;
            EOF

            cat > "$TMPDIR/retry-helper.ts" <<'EOF'
            const UPSTREAM_RETRY_DELAYS_MS = [1000, 3000];

            function isTransientNetworkError(error: unknown): boolean {
                if (!(error instanceof Error) || error.name === 'AbortError' || (error as { status?: unknown }).status !== undefined) {
                    return false;
                }
                const cause = (error as { cause?: { code?: unknown; message?: unknown } }).cause;
                const code = String((error as { code?: unknown }).code ?? cause?.code ?? ''');
                if (code === 'UND_ERR_ABORTED') return false;
                return error.message === 'fetch failed'
                    || error.message === 'terminated'
                    || /socket hang up/i.test(error.message + ' ' + String(cause?.message ?? '''))
                    || code.startsWith('UND_ERR_')
                    || ['ECONNRESET', 'ECONNREFUSED', 'EPIPE', 'ETIMEDOUT', 'EAI_AGAIN'].includes(code);
            }

            export class LumoClient {
            EOF

            cat > "$TMPDIR/retry-method.ts" <<'EOF'
                private async runCompletion(
                    turns: Turn[],
                    params: Parameters<LumoClient['runCompletionOnce']>[1],
                ): Promise<CompletionResult> {
                    const retries = getUpstreamRetries();
                    for (let attempt = 1; ; attempt++) {
                        let forwarded = false;
                        const track = (fn?: (content: string) => void) => fn && ((content: string) => {
                            forwarded = true;
                            fn(content);
                        });
                        try {
                            return await this.runCompletionOnce(turns, {
                                ...params,
                                onChunk: track(params.onChunk),
                                onReasoning: track(params.onReasoning),
                            });
                        } catch (error) {
                            if (forwarded || attempt > retries || !isTransientNetworkError(error)) throw error;
                            logger.info({ attempt, error: String(error) }, 'Retrying Lumo request after network error');
                            await new Promise((resolve) => setTimeout(resolve, UPSTREAM_RETRY_DELAYS_MS[attempt - 1] ?? 3000));
                        }
                    }
                }

                private async runCompletionOnce(
            EOF

            substituteInPlace src/lumo-client/client.ts \
              --replace-fail "getCustomToolsConfig, getEnableWebSearch }" \
                             "getCustomToolsConfig, getEnableWebSearch, getNativeTools, getUpstreamRetries }" \
              --replace-fail "const tools: ToolName[] = getEnableWebSearch()" \
                             "const nativeTools = getNativeTools();
                    const tools: ToolName[] = Array.isArray(nativeTools) ? [...nativeTools] : !nativeTools ? [] : getEnableWebSearch()" \
              --replace-fail "export class LumoClient {" "$(< "$TMPDIR/retry-helper.ts")" \
              --replace-fail "    private async runCompletion(" "$(< "$TMPDIR/retry-method.ts")"

            substituteInPlace config.defaults.yaml \
              --replace-fail "  # Custom tool detection for API clients" \
                             "  # Native Lumo tools: true (proton_info, plus external tools if enableWebSearch), false (none) or a list of names
              nativeTools: true

              # Retries of a Lumo request after a network error (fetch failed, terminated, ECONNRESET),
              # only while nothing has been streamed to the client yet
              upstreamRetries: 2

              # Custom tool detection for API clients"
          '';
        });

        mkLauncher = pkgs.lib.makeOverridable (
          args:
          import ./nanocoder-lumo.nix (
            {
              inherit pkgs lumo-tamer;
              nanocoder = nanocoder-pkg;
            }
            // args
          )
        );
      in
      {
        packages = {
          nanocoder-lumo = mkLauncher { };

          tool-call-eval = import ./tests/tool-calls {
            inherit pkgs lumo-tamer;
            launcher = self.packages.${system}.nanocoder-lumo;
          };

          default = self.packages.${system}.nanocoder-lumo;
        };

        checks.mock-server = import ./tests/mock-server {
          inherit pkgs lumo-tamer;
          launcher = self.packages.${system}.nanocoder-lumo;
        };

        devShells.default = pkgs.mkShell {
          packages = [
            self.packages.${system}.nanocoder-lumo
            self.packages.${system}.tool-call-eval
            lumo-tamer
          ];
          shellHook = ''
            echo "nanocoder-lumo, tamer and tool-call-eval are on PATH. Sign in once with: nanocoder-lumo auth"
            echo "Run a 20-run batch from the repo root with: tool-call-eval native-hint-setup -n 4 --layer agent"
          '';
        };
      }
    )
    // {
      homeManagerModules.default = import ./hm-module.nix self;
    };
}
