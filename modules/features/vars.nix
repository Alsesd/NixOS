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

    # Blip one-click target (Thunar "Send to phone").
    # Format "<blip user id>:<device id>" (from Blip's local state).
    blipPhone = {
      name = "marble";
      peer = "a1c272cd-a38a-47c6-9485-764cab2f4624:5eb746e9-48b7-4e58-a432-659e54b5f1e8";
    };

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
