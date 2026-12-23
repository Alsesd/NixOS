_: let
  inventory = import ../../inventory.nix;
  vars = {
    username = inventory.user.name;
    inherit (inventory.user) timeZone;
    wallpaper = "/home/${inventory.user.name}/Pictures/NixWallBin.png";

    # System Defaults
    terminal = "kitty";
    editor = "zed";
    browser = "zen";
    fileManager = "thunar";

    # Blip devices in Thunar's right-click "Blip" submenu ("Send to <name>").
    # peer = "<blip user id>:<device id>" (from Blip's local state).
    blipDevices = [
      {
        name = "marble";
        icon = "phone";
        peer = "a1c272cd-a38a-47c6-9485-764cab2f4624:5eb746e9-48b7-4e58-a432-659e54b5f1e8";
      }
      {
        name = "pipa";
        icon = "tablet";
        peer = "a1c272cd-a38a-47c6-9485-764cab2f4624:e87bc1c0-9a75-4ebf-8a7d-e7d6a76ff9ec";
      }
    ];

    # SSH keys of the user on every host (inventory.nix userKey); allowed to log in to the servers
    sshKeys = builtins.filter (k: k != null) (map (h: h.userKey or null) (builtins.attrValues inventory.hosts));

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
