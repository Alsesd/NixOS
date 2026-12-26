{self, ...}: let
  # Contabo public network (values from the Contabo panel).
  net = {
    ipv4 = (import ../../../inventory.nix).hosts.vps-emr.publicAddress;
    ipv4Prefix = 17; # 255.255.128.0 (Contabo panel)
    ipv4Gateway = "77.216.128.1"; # Contabo panel
  };
in {
  flake.nixosModules.host-vps-emr = {
    pkgs,
    vars,
    ...
  }: {
    imports = with self.nixosModules; [host-vps-emr-hardware host-vps-emr-disko];

    # roles (inventory.nix): base, server, headless. Host-only switches:
    my = {
      legkyi.enable = true;
      legkyi-monitor.enable = true;
      legkyi-backup.enable = true;
      legkyi-panel.enable = true; # JSON API of the bot card for a widget; tailnet only (tailscale serve)
      # the desktop's generations for the widget, pulled from here over SSH with the nix build account
      legkyi-panel.pollHosts = [
        {
          name = "nixos";
          target = "nixremote@nixos-builder";
          key = "/root/.ssh/nixremote";
        }
      ];
      legkyi-dev = {
        enable = true; # legkyi-dev-up / -down / -reset (or the bot); a new commit on dev starts it too; on test data only
        url = "https://dev.mourningreport.pp.ua";
      };
      agent-sessions.enable = false; # No unattended agent with deployment privileges.
      remote-builders.auto = true; # offload to desktop/laptop, build here only if both are offline
    };

    environment.systemPackages = with pkgs; [
      git
      tmux
      kitty.terminfo # TERM=xterm-kitty when connecting from kitty (tmux, htop, etc. need it)
    ];

    # ---------------------------------------------------------------- network
    networking = {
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
    #   committed; its public half is a read-only deploy key (rotate before activation) in the EasyMourningReport repo.
    # (remote builders: see modules/features/system/remote-builders.nix)
    programs.ssh.knownHosts."github.com" = {
      hostNames = ["github.com"];
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";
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

    # Confirm console and password access before activation. Automation only gets named helpers.
    security.sudo.wheelNeedsPassword = true;

    services.fail2ban = {
      enable = true;
      maxretry = 5;
      ignoreIP = ["100.64.0.0/10"]; # tailnet
      bantime-increment.enable = true;
    };

    # -------------------------------------------------------------------- nix
    # Builds are offloaded to the desktop/laptop builders (remote-builders module);
    # if they are offline, Nix builds locally. /root/.ssh/nixremote is generated on the server.
    nix = {
      settings.trusted-users = ["root"];
      gc = {
        automatic = true;
        dates = "weekly";
        options = "--delete-older-than 14d";
      };
    };
  };
}
