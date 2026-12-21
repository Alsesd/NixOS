# NixOS-WSL on the Windows laptop "alkologe": dev + maintenance workstation and Nix builder.
#
# - develop current projects (EasyMourningReport, this flake) with direnv-loaded dev shells
# - maintain every host (`deploy <host>`, vps-*) and serve/offload builds (remote-builders)
# - one-off Linux tools Windows lacks: `, <tool>` (comma) or the toolbox below
#
# Networking comes from Windows in mirrored mode (C:\Users\<user>\.wslconfig), including
# Tailscale (Windows client "alkologe", 100.92.252.123), so no tailscale service runs here.
# Inbound 2222 (builder/deploy sshd) is allowed by a Windows Hyper-V firewall rule for the tailnet only.
# Docker is deliberately not configured here.
{inputs, ...}: {
  flake.nixosModules.host-alkologe-wsl = {
    inventory,
    pkgs,
    vars,
    ...
  }: {
    imports = [
      inputs.nixos-wsl.nixosModules.default
      inputs.nix-index-database.nixosModules.nix-index
    ];
    # roles (inventory.nix): base, workstation, headless. No host-only switches.

    wsl = {
      enable = true;
      defaultUser = vars.username;
      startMenuLaunchers = false;
      interop.includePath = false; # keep Windows' PATH out of the Linux shell (see aliases below)
    };

    nixpkgs.config.allowUnfree = true;

    # Lets the Zed installed on Windows run its downloaded remote server here
    # ("Open WSL folder"), and other prebuilt Linux binaries.
    programs.nix-ld.enable = true;

    # Swap in compressed RAM instead of a swap file (.wslconfig: swap=0).
    # Not `zramSwap`: its generator runs at boot before the module can load, and NixOS's modprobe
    # looks in its own kernel dir while WSL mounts its modules at /lib/modules/<version>.
    # The WSL kernel offers only lzo-rle/lzo for zram (no zstd).
    # Sized at 100% of the VM's RAM: at ~2-3x compression it costs ~3-4 GB, so the 8 GB VM
    # (.wslconfig memory=8GB, the hard cap Windows sees) holds ~12 GB of working memory.
    systemd.services.zram-swap = {
      description = "zram swap (module from WSL's /lib/modules)";
      wantedBy = ["multi-user.target"];
      path = [pkgs.kmod pkgs.util-linux pkgs.gawk];
      # Swap in use cannot be resized safely; a new size applies at the next WSL start.
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        modprobe -d / zram
        swapon --show=NAME --noheadings | grep -q zram && exit 0
        dev=$(zramctl --find --algorithm lzo-rle --size "$(awk '/MemTotal/ {print $2}' /proc/meminfo)KiB")
        mkswap -q "$dev"
        swapon --priority 5 "$dev"
      '';
      preStop = ''
        for dev in $(swapon --show=NAME --noheadings | grep zram); do
          swapoff "$dev" && zramctl --reset "$dev" || true
        done
      '';
    };

    # WSL stops a distro with `systemctl poweroff` looked up on a FHS PATH; without this link
    # it gives up after 10 s and kills the VM uncleanly.
    systemd.tmpfiles.rules = ["L+ /usr/bin/systemctl - - - - /run/current-system/sw/bin/systemctl"];

    boot.kernel.sysctl."vm.swappiness" = 180; # usual for zram: swap early, it is cheap

    # `, <tool>` runs any nixpkgs tool once; command-not-found suggests packages
    programs.nix-index-database.comma.enable = true;

    # ------------------------------------------------ sshd: builder + deploy target
    # nix-builder opens sshd on 2222 for `nixremote`; also allow key-only root for `deploy alkologe-wsl`.
    services.openssh.settings = {
      PermitRootLogin = "prohibit-password";
      AllowUsers = ["root"];
    };
    users.users.root.openssh.authorizedKeys.keys = vars.sshKeys;
    networking.firewall.allowedTCPPorts = [inventory.builderPort]; # Windows' Hyper-V firewall limits it to the tailnet

    environment.systemPackages = with pkgs; [
      # dev + maintenance
      gh
      tmux
      helix
      mosh

      # toolbox
      ripgrep
      fd
      bat
      btop
      jq
      dig
      mtr
      nmap
      tcpdump
      iperf3
      rsync
      sqlite
      openssl
      unzip
      p7zip
      file
      tree
    ];

    home-manager.users.${vars.username} = {
      programs = {
        # cd into a project with `.envrc` (e.g. `use flake github:Alsesd/NixOS#go`) loads its dev shell
        direnv = {
          enable = true;
          nix-direnv.enable = true;
          config.global.hide_env_diff = true;
        };

        fish.shellAliases = {
          explorer = "/mnt/c/Windows/explorer.exe";
          open = "/mnt/c/Windows/explorer.exe"; # open a file/folder/URL with its Windows app
          clip = "/mnt/c/Windows/System32/clip.exe";
          projects = "cd ~/Projects";
        };
      };
    };

    nix.settings.trusted-users = ["root" "@wheel"];
    security.sudo.wheelNeedsPassword = false; # no password is set for the WSL user
  };
}
