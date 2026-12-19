_: {
  flake.nixosModules.nh = {
    vars,
    config,
    lib,
    ...
  }: {
    options.my.nh.enable = lib.mkEnableOption "nh (nixos-rebuild helper) and auto-clean";
    config = lib.mkIf config.my.nh.enable {
      programs.nh = {
        enable = true;
        flake = "/home/${vars.username}/.config/nixos";
        clean = {
          enable = true;
          extraArgs = "--keep-since 4d --keep 3";
        };
      };
    };
  };
}
