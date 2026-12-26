{self, ...}: {
  flake.nixosModules.host-nixos = {inventory, ...}: {
    imports = [self.nixosModules.host-nixos-hardware];

    # roles (inventory.nix): base, workstation, desktop. Host-only switches:
    my = {
      cpu.enable = true;
      bluetooth.enable = true;
      intel-undervolt.enable = true;
      nvidia.enable = true;
      docker.enable = true;
      steam.enable = true;
      creamlinux.enable = true;
      qbittorrent = {
        enable = true; # ~/Videos, web UI on Tailscale only (port 8090)
        trusted = ["100.118.211.29/32"]; # poco-f5: no login from the phone
      };
    };
    security.polkit.enable = true;

    services = {
      udev.extraRules = ''
        ACTION=="add|change", KERNEL=="event*", ATTRS{idVendor}=="3151", ATTRS{idProduct}=="5007", ENV{LIBINPUT_ACCEL_PROFILE}="flat"
      '';
    };

    networking = {
      firewall.interfaces.tailscale0.allowedTCPPorts = [inventory.builderPort]; # nix-builder sshd
      networkmanager = {
        enable = true;
        wifi = {
          powersave = false;
          scanRandMacAddress = false;
        };
      };
    };
  };
}
