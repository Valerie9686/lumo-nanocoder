self:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.nanocoder-lumo;
in
{
  options.programs.nanocoder-lumo = {
    enable = lib.mkEnableOption "nanocoder against Proton Lumo";
    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
    };
    settings = lib.mkOption {
      type = (pkgs.formats.json { }).type;
      default = { };
      description = "Merged into the nanocoder key of agents.config.json.";
    };
    tamerSettings = lib.mkOption {
      type = (pkgs.formats.yaml { }).type;
      default = { };
      description = "Merged into the managed lumo-tamer config.";
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ (cfg.package.override { inherit (cfg) settings tamerSettings; }) ];
  };
}
