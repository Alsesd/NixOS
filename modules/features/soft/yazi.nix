_: {
  flake.nixosModules.yazi = {
    vars,
    config,
    lib,
    ...
  }: {
    options.my.yazi.enable = lib.mkEnableOption "yazi file manager";
    config = lib.mkIf config.my.yazi.enable {
      home-manager.users.${vars.username} = {
        programs.yazi = {
          enable = true;
          shellWrapperName = "y";
          enableFishIntegration = true;
          settings = {
            manager = {
              show_hidden = true;
              sort_by = "mtime";
            };
          };
        };
      };
    };
  };
}
