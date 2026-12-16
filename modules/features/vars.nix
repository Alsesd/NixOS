_: let
  vars = {
    username = "alsesd";
    timeZone = "Europe/Kyiv";
    wallpaper = "/home/alsesd/Pictures/NixWallBin.png";

    # System Defaults
    terminal = "kitty";
    editor = "zed";
    browser = "zen";
    fileManager = "thunar";

    # Blip one-click target (Thunar "Send to phone").
    # Format "<blip user id>:<device id>" (from Blip's local state).
    blipPhone = {
      name = "marble";
      peer = "a1c272cd-a38a-47c6-9485-764cab2f4624:5eb746e9-48b7-4e58-a432-659e54b5f1e8";
    };

    # SSH public keys allowed to log in to servers (desktop key)
    sshKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIp9bu8kUV3QJ8YTFQljsTR60hxWcTo5UukXdATDpIB1 alsesd@nixos"
    ];

    # System & Kernel Parameters
    stateVersion = "26.11";
    kernel = "latest"; # e.g. "latest", "6_12", "xanmod_latest"
    videoDriver = "nvidia";
    nvidiaDriver = "latest"; # e.g. "latest", "production", "beta"
  };
in {
  flake.nixosModules.vars = _: {
    _module.args.vars = vars;
    system.stateVersion = vars.stateVersion;
  };
}
