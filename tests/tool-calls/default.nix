{
  pkgs,
  lumo-tamer,
  launcher,
}:
let
  knownTools = [
    "read_file"
    "write_file"
    "diff_edit"
    "string_replace"
    "edit_notebook"
    "execute_bash"
    "bash_output"
    "kill_bash"
    "find_files"
    "search_file_contents"
    "list_directory"
    "agent"
  ];
in
pkgs.writeShellApplication {
  name = "tool-call-eval";

  runtimeInputs = [
    launcher
    lumo-tamer
    pkgs.nodejs
    pkgs.yq-go
    pkgs.jq
    pkgs.curl
    pkgs.coreutils
    pkgs.gnugrep
    pkgs.gnused
    pkgs.gawk
    pkgs.openssl
  ];

  runtimeEnv = {
    LAUNCHER = pkgs.lib.getExe launcher;
    NANOCODER = pkgs.lib.getExe' launcher.passthru.nanocoder "nanocoder";
    BASE_AGENTS = launcher.passthru.agentsConfig;
    CAPTURE = ./capture.mjs;
    BUNDLED_CONFIGS = ./configurations;
    KNOWN_TOOLS = toString knownTools;
  };

  text = builtins.readFile ./eval.sh;

  meta = {
    description = "Measure how reliably Lumo calls nanocoder's tools through lumo-tamer";
    platforms = pkgs.lib.platforms.linux;
    mainProgram = "tool-call-eval";
  };
}
