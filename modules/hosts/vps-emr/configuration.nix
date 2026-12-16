{self, ...}: let
  # Contabo public network (values from the Contabo panel).
  net = {
    ipv4 = "77.216.242.150";
    ipv4Prefix = 17; # 255.255.128.0 (Contabo panel)
    ipv4Gateway = "77.216.128.1"; # Contabo panel
  };
in {
  flake.nixosModules.vpsEmrConfiguration = {
    pkgs,
    vars,
    ...
  }: {
    imports = with self.nixosModules; [
      # modules/
      user

      # modules/hosts/vps-emr/
      vpsEmrHardware
      vpsEmrDisko

      # modules/features/
      # (explicit path: inside `with`, a bare `vars` would resolve to this module's `vars` argument)
      self.nixosModules.vars

      # modules/features/system/
      nix
      server-hardening

      # modules/features/services/
      tailscale
      telegram-notify
      legkyi
      legkyi-monitor
      legkyi-backup

      # modules/features/shells/
      fish
    ];

    nixpkgs.config.allowUnfree = true;

    environment.systemPackages = with pkgs; [
      git
      claude-code
      tmux
      kitty.terminfo # TERM=xterm-kitty when connecting from kitty (tmux, htop, etc. need it)
    ];

    # ---------------------------------------------------------------- network
    networking = {
      hostName = "vps-emr";
      useNetworkd = true;
      useDHCP = false;
      nameservers = ["1.1.1.1" "9.9.9.9"];

      firewall = {
        enable = true;
        allowPing = true;
        # SSH (22/tcp) is opened by services.openssh; Tailscale (41641/udp) by the tailscale module.
        trustedInterfaces = ["tailscale0"];
      };
    };

    systemd.network.networks."10-wan" = {
      matchConfig.Name = "en* eth*";
      address = ["${net.ipv4}/${toString net.ipv4Prefix}"];
      routes = [
        {
          Gateway = net.ipv4Gateway;
          GatewayOnLink = true;
        }
      ];
      linkConfig.RequiredForOnline = "routable";
    };

    # -------------------------------------------------------------------- ssh
    services.openssh = {
      enable = true;
      openFirewall = true;
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        PermitRootLogin = "prohibit-password"; # key-only root, used for deploys
        X11Forwarding = false;
        AllowUsers = ["root" vars.username];
      };
    };

    users.users = {
      root.openssh.authorizedKeys.keys = vars.sshKeys;
      ${vars.username}.openssh.authorizedKeys.keys = vars.sshKeys;
    };

    # Outgoing SSH (pinned host keys):
    # - github.com: per-repo deploy key. ~/.ssh/github_emr is generated on the server and never
    #   committed; its public half is a write-enabled deploy key in the EasyMourningReport repo.
    # - desktop-builder: the desktop as a remote Nix builder over Tailscale (see nix.buildMachines).
    programs.ssh = {
      extraConfig = ''
        Host desktop-builder
          HostName 100.109.108.22
          Port 2222
      '';
      knownHosts = {
        "github.com" = {
          hostNames = ["github.com"];
          publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";
        };
        "desktop-builder" = {
          hostNames = ["[100.109.108.22]:2222"];
          publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDKaHlet13G2RExFoRo6kUgNYdNPkAtNZHz12GDLidGz";
        };
      };
    };

    home-manager.users.${vars.username}.programs.ssh = {
      enable = true;
      enableDefaultConfig = false;
      settings."github.com" = {
        User = "git";
        IdentityFile = "~/.ssh/github_emr";
        IdentitiesOnly = "yes";
      };
    };

    # Console (VNC) passwords are set on the server with `passwd` and live only in /etc/shadow,
    # never in this public repo. Keep this true, or rebuilds would wipe them.
    users.mutableUsers = true;

    # SSH is key-only, so sudo does not ask for a password.
    security.sudo.wheelNeedsPassword = false;

    services.fail2ban = {
      enable = true;
      maxretry = 5;
      ignoreIP = ["100.64.0.0/10"]; # tailnet
      bantime-increment.enable = true;
    };

    # -------------------------------------------------------------------- nix
    # Offload builds to the desktop over Tailscale; if it is offline, Nix builds locally.
    # /root/.ssh/nixremote is generated on the server (never committed); its public half is
    # authorized for the `nixremote` user in modules/hosts/my-machine/configuration.nix.
    nix = {
      distributedBuilds = true;
      buildMachines = [
        {
          hostName = "desktop-builder";
          sshUser = "nixremote";
          sshKey = "/root/.ssh/nixremote";
          protocol = "ssh-ng";
          system = "x86_64-linux";
          maxJobs = 4;
          speedFactor = 4;
          supportedFeatures = ["nixos-test" "benchmark" "big-parallel" "kvm"];
        }
      ];
      settings = {
        trusted-users = ["root" "@wheel"];
        builders-use-substitutes = true; # the desktop fetches from caches itself
        connect-timeout = 5; # fall back to local builds quickly when the desktop is offline
      };
      gc = {
        automatic = true;
        dates = "weekly";
        options = "--delete-older-than 14d";
      };
    };
  };
}
