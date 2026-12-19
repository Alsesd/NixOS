{
  flake.nixosModules.bluetooth = {
    config,
    lib,
    ...
  }: {
    options.my.bluetooth.enable = lib.mkEnableOption "Bluetooth (BlueZ)";
    config = lib.mkIf config.my.bluetooth.enable {
      hardware.bluetooth = {
        enable = true;
        powerOnBoot = true;
      };
      # No blueman: Noctalia's Bluetooth widget talks to BlueZ directly
      # (scan / pair / connect). blueman-applet added a second tray menu.
    };
  };
}
