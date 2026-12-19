_: {
  flake.nixosModules.gtk = {
    vars,
    config,
    lib,
    ...
  }: {
    options.my.gtk.enable = lib.mkEnableOption "GTK settings";
    config = lib.mkIf config.my.gtk.enable {
      home-manager.users.${vars.username} = {
        home.pointerCursor.enable = true;

        gtk = {
          enable = true;
          gtk4.extraConfig = {
            gtk-application-prefer-dark-theme = 1;
          };
        };
      };
    };
  };
}
