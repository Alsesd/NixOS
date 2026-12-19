{
  self,
  inputs,
  ...
}: {
  flake.nixosModules.myMachineConfiguration = _: {
    _module.args = {
      inherit inputs self;
    };

    imports = with self.nixosModules; [
      # modules/
      user

      # modules/hosts/my-machine/
      myMachineHardware

      # modules/features/
      # (explicit path: inside `with`, a bare `vars` would resolve to this module's `vars` argument)
      self.nixosModules.vars

      # modules/features/system/
      boot
      nix
      nh
      flake-checkout # ~/.config/nixos
      nix-builder # serves builds to the other hosts (sshd on 2222, tailscale0 only)
      remote-builders # and offloads to the laptop when it is up

      # modules/features/hardware/
      cpu
      bluetooth
      intel-undervolt
      nvidia

      # modules/features/GUI/
      gtk
      niri
      noctalia
      noctalia-greeter
      stylix

      # modules/features/services/
      audio
      docker
      mosh
      system-tweaks
      tailscale
      fleet
      wallpaper

      # modules/features/shells/
      fastfetch
      fish

      # modules/features/soft/
      apps
      blip
      creamlinux
      helix
      git
      kitty
      steam
      thunar
      yazi
      zed
      claude-code
    ];

    nixpkgs.config.allowUnfree = true;
    security.polkit.enable = true;

    services = {
      udev.extraRules = ''
        ACTION=="add|change", KERNEL=="event*", ATTRS{idVendor}=="3151", ATTRS{idProduct}=="5007", ENV{LIBINPUT_ACCEL_PROFILE}="flat"
      '';
    };

    networking = {
      hostName = "nixos";
      firewall.interfaces.tailscale0.allowedTCPPorts = [2222]; # nix-builder sshd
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
