# OpenAI Codex CLI on every host, next to Claude Code.
{
  flake.nixosModules.codex = {
    pkgs,
    config,
    lib,
    ...
  }: {
    options.my.codex.enable = lib.mkEnableOption "the OpenAI Codex CLI";
    config = lib.mkIf config.my.codex.enable {
      environment.systemPackages = [pkgs.codex];
    };
  };
}
