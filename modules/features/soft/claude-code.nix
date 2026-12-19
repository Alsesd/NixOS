# Claude Code on every host, with system-wide (managed) settings that users cannot override:
# no co-author trailers or "Generated with Claude" lines in commits and PRs.
{
  flake.nixosModules.claude-code = {
    pkgs,
    config,
    lib,
    ...
  }: {
    options.my.claude-code.enable = lib.mkEnableOption "Claude Code with managed settings";
    config = lib.mkIf config.my.claude-code.enable {
      environment.systemPackages = [pkgs.claude-code];
      environment.etc = {
        "claude-code/managed-settings.json".text = builtins.toJSON {
          attribution = {
            commit = "";
            pr = "";
          };
          includeCoAuthoredBy = false;
        };
        "claude-code/CLAUDE.md".text = ''
          # Rules for every project on this machine
          - Never add Claude/Anthropic attribution anywhere: no `Co-Authored-By: Claude` trailers,
            no "Generated with Claude Code" lines in commits, PR descriptions, code comments or files.
        '';
      };
    };
  };
}
