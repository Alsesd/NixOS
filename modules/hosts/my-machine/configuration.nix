{
  self,
  inputs,
  ...
}: {
  flake.nixosModules.myMachineConfiguration = {vars, ...}: {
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
      wallpaper

      # modules/features/shells/
      fastfetch
      fish

      # modules/features/soft/
      apps
      blip
      creamlinux
      helix
      kitty
      steam
      thunar
      yazi
      zed
    ];

    nixpkgs.config.allowUnfree = true;
    security.polkit.enable = true;

    services = {
      udev.extraRules = ''
        ACTION=="add|change", KERNEL=="event*", ATTRS{idVendor}=="3151", ATTRS{idProduct}=="5007", ENV{LIBINPUT_ACCEL_PROFILE}="flat"
      '';

      # sshd only for the vps-emr remote builder (see below); port 22 on the tailnet is Tailscale SSH.
      openssh = {
        enable = true;
        ports = [2222];
        openFirewall = false; # opened on tailscale0 only, in networking.firewall
        settings = {
          PasswordAuthentication = false;
          KbdInteractiveAuthentication = false;
          PermitRootLogin = "no";
          AllowUsers = ["nixremote"];
        };
      };
    };

    # ------------------------------------------------ remote Nix builder for vps-emr
    # The VPS offloads builds here over Tailscale. Tailscale SSH owns port 22 on the tailnet,
    # so the builder login uses its own sshd on 2222 (services.openssh), reachable only via tailscale0.
    users.users.nixremote = {
      isSystemUser = true;
      group = "nixremote";
      useDefaultShell = true; # nix needs a shell to run `nix-daemon --stdio`
      openssh.authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKpoSzG05Z2XiqiGGUFagAhTCDGR0PtssJC+g5c9szuH vps-emr nix remote builds"
      ];
    };
    users.groups.nixremote = {};
    nix.settings.trusted-users = ["root" "nixremote"];

    # Pinned host key of the VPS (generated on first boot of vps-emr)
    programs.ssh.knownHosts."vps-emr" = {
      hostNames = ["vps-emr" "77.216.242.150"];
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINXnUJXaHrdT0e8tb8MpoO189M/2RjwYBb0bFNQ8MN/D";
    };

    home-manager.users.${vars.username} = {
      # SSH client entries for servers
      programs.ssh = {
        enable = true;
        enableDefaultConfig = false;
        settings = {
          "vps-emr" = {
            HostName = "77.216.242.150";
            User = vars.username;
            IdentityFile = "~/.ssh/id_ed25519";
            ServerAliveInterval = 30;
          };
          "vps-emr-root" = {
            HostName = "77.216.242.150";
            User = "root";
            IdentityFile = "~/.ssh/id_ed25519";
          };
        };
      };

      # VPS maintenance from this machine: builds here, activates on the VPS over SSH (as root).
      programs.fish = let
        flake = "/home/${vars.username}/.config/nixos";
      in {
        shellAliases.vps = "ssh vps-emr";
        functions = {
          vps-update = {
            description = "Build vps-emr here and switch the VPS to it";
            body = "nh os switch ${flake} -H vps-emr --target-host vps-emr-root -e none $argv";
          };
          vps-boot = {
            description = "Build vps-emr here and activate it on the VPS's next reboot";
            body = "nh os boot ${flake} -H vps-emr --target-host vps-emr-root -e none $argv";
          };
          vps-build = {
            description = "Build vps-emr here only (check it evaluates and builds; nothing is deployed)";
            body = "nh os build ${flake} -H vps-emr $argv";
          };
          vps-rollback = {
            description = "Switch the VPS back to its previous generation";
            body = "ssh vps-emr-root nixos-rebuild switch --rollback";
          };
        };
      };
    };

    networking = {
      hostName = "nixos";
      firewall.interfaces.tailscale0.allowedTCPPorts = [2222]; # remote builder sshd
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
