{
  flake.nixosModules.fish = {
    pkgs,
    vars,
    ...
  }: {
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
}
