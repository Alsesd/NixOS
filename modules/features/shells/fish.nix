{
  flake.nixosModules.fish = {
    lib,
    pkgs,
    vars,
    config,
    ...
  }: let
    # Single-quote a string for fish (backslash and single quote are the only escapes inside them).
    fishQuote = s: "'" + lib.replaceStrings ["\\" "'"] ["\\\\" "\\'"] s + "'";
    tideSettings = lib.concatLines (lib.mapAttrsToList
      (name: values: "set -g ${name} ${lib.concatMapStringsSep " " fishQuote values}")
      (import ./_tide-settings.nix));
  in {
    options.my.fish.enable = lib.mkEnableOption "fish shell and tide prompt";
    config = lib.mkIf config.my.fish.enable {
      # System-level fish enabling: registers fish in /etc/shells, sets up completions
      programs.fish.enable = true;
      home-manager.users.${vars.username} = {
        home.packages = with pkgs; [
          nix-your-shell
        ];

        programs.fish = {
          enable = true;

          plugins = [
            {
              name = "tide";
              src = pkgs.fishPlugins.tide.src;
            }
            {
              name = "autopair";
              src = pkgs.fishPlugins.autopair.src;
            }
            {
              name = "done";
              src = pkgs.fishPlugins.done.src;
            }
          ];

          shellAliases = {
            list-nixos-generations = "nixos-rebuild list-generations";
            ip-show = "curl ifconfig.me";

            my-system = "cd /home/${vars.username}/.config/nixos";

            docker-pyinstaller = "docker run -v \$PWD:/src/ cdrx/pyinstaller-windows pyinstaller --onefile";
          };

          functions.nixos-update = {
            description = "Update flake inputs, build, then commit only flake.lock";
            body = ''
              set -l dir /home/${vars.username}/.config/nixos
              nh os boot --update $dir
              and git -C $dir add flake.lock
              and git -C $dir commit -m "update flake.lock" -- flake.lock
            '';
          };

          # Tide prompt config as globals (declarative; replaces the universal vars `tide configure` writes).
          # shellInit also runs in tide's non-interactive background renderer, which needs these too.
          shellInit = tideSettings;

          interactiveShellInit = ''
            # Disable default welcome greeting
            set -g fish_greeting

            # nix-your-shell integration for fish
            if command -q nix-your-shell
              nix-your-shell fish | source
            end
          '';
        };
      };
    };
  };
}
