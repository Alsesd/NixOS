{
  flake.nixosModules.bluetooth = {
    hardware.bluetooth = {
      enable = true;
      powerOnBoot = true;
    };
    # No blueman: Noctalia's Bluetooth widget talks to BlueZ directly
    # (scan / pair / connect). blueman-applet added a second tray menu.
  };
}
