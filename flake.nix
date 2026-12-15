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

        nanocoder-pkg = nanocoder.packages.${system}.default;
        lumo-tamer = lumo-tamer-nix.packages.${system}.lumo-tamer;

        mkLauncher =
          args:
          import ./nanocoder-lumo.nix (
            {
              inherit pkgs lumo-tamer;
              nanocoder = nanocoder-pkg;
            }
            // args
          );
      in
      {
        packages = {
          nanocoder-lumo = mkLauncher { };

          nanocoder-lumo-xml = mkLauncher {
            name = "nanocoder-lumo-xml";
            toolMode = "xml";
          };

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
          buildInputs = [
            self.packages.${system}.nanocoder-lumo
            self.packages.${system}.nanocoder-lumo-xml
            lumo-tamer
          ];
        };
      }
    );
}
