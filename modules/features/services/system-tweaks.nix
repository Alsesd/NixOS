{
  flake.nixosModules.system-tweaks = {
    vars,
    config,
    lib,
    ...
  }: {
    options.my.system-tweaks.enable = lib.mkEnableOption "small system tunings (tmp, limits)";
    config = lib.mkIf config.my.system-tweaks.enable {
      services = {
        earlyoom = {
          enable = true;
          freeMemThreshold = 5;
          freeSwapThreshold = 5;
          enableNotifications = true;
          extraArgs = [
            "--prefer"
            "(chrome|firefox|electron|steam|java|python|node|rustc)"
            "--avoid"
            "(systemd|ssh|greetd|niri|pipewire|wireplumber)"
          ];
        };

        fstrim = {
          enable = true;
          interval = "weekly";
        };
      };
      home-manager.users.${vars.username} = {
        programs.direnv = {
          enable = true;
          nix-direnv.enable = true;
          enableFishIntegration = true;
          config = {
            global = {
              warn_timeout = "30s";
              hide_env_diff = true;
            };
          };
        };
      };
      boot.tmp.useTmpfs = true;
      boot.tmp.tmpfsSize = "25%";
    };
  };
}
