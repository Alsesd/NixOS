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
{
  self,
  inputs,
  ...
}: {
  flake.nixosModules.alkologeWslConfiguration = {
    pkgs,
    vars,
    ...
  }: {
    imports = with self.nixosModules; [
      inputs.nixos-wsl.nixosModules.default
      inputs.nix-index-database.nixosModules.nix-index

      # modules/
      user

      # modules/features/
      # (explicit path: inside `with`, a bare `vars` would resolve to this module's `vars` argument)
      self.nixosModules.vars

      # modules/features/system/
      nix
      nh
      flake-checkout # ~/.config/nixos
      nix-builder
      remote-builders

      # modules/features/GUI/
      stylix # theme + fonts for Zed (same as the desktop)

      # modules/features/services/
      fleet

      # modules/features/shells/
      fish

      # modules/features/soft/
      claude-code
      zed # Linux Zed, shown on the Windows desktop through WSLg
    ];

    wsl = {
      enable = true;
      defaultUser = vars.username;
      startMenuLaunchers = false;
      interop.includePath = false; # keep Windows' PATH out of the Linux shell (see aliases below)
    };

    networking.hostName = "alkologe-wsl";
    nixpkgs.hostPlatform = "x86_64-linux";
    nixpkgs.config.allowUnfree = true;

    # Lets the Zed installed on Windows run its downloaded remote server here
    # ("Open WSL folder"), and other prebuilt Linux binaries.
    programs.nix-ld.enable = true;

    # `, <tool>` runs any nixpkgs tool once; command-not-found suggests packages
    programs.nix-index-database.comma.enable = true;

    # ------------------------------------------------ sshd: builder + deploy target
    # nix-builder opens sshd on 2222 for `nixremote`; also allow key-only root for `deploy alkologe-wsl`.
    services.openssh.settings = {
      PermitRootLogin = "prohibit-password";
      AllowUsers = ["root"];
    };
    users.users.root.openssh.authorizedKeys.keys = vars.sshKeys;
    networking.firewall.allowedTCPPorts = [2222]; # Windows' Hyper-V firewall limits it to the tailnet

    environment.systemPackages = with pkgs; [
      # dev + maintenance
      gh
      tmux
      helix
      lazygit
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
        git = {
          enable = true;
          settings = {
            user.name = "Alsesd";
            user.email = "mr.alsesd@gmail.com";
            init.defaultBranch = "main";
            pull.rebase = true;
            push.autoSetupRemote = true;
            fetch.prune = true;
          };
        };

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
          lg = "lazygit";
          projects = "cd ~/Projects";
        };
      };
    };

    nix.settings.trusted-users = ["root" "@wheel"];
    security.sudo.wheelNeedsPassword = false; # no password is set for the WSL user
  };
}
