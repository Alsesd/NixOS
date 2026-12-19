# NixOS-WSL on the Windows laptop "alkologe": a small CLI workstation to maintain vps-emr
# (and edit this flake) when the desktop is not at hand.
# Networking comes from Windows, including Tailscale (the Windows client "alkologe"),
# so no tailscale/openssh services run inside WSL.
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

      # modules/
      user

      # modules/features/
      # (explicit path: inside `with`, a bare `vars` would resolve to this module's `vars` argument)
      self.nixosModules.vars

      # modules/features/system/
      nix
      nh

      # modules/features/GUI/
      stylix # theme + fonts for Zed (same as the desktop)

      # modules/features/services/
      vps-maintenance

      # modules/features/shells/
      fish

      # modules/features/soft/
      zed # Linux Zed, shown on the Windows desktop through WSLg
    ];

    wsl = {
      enable = true;
      defaultUser = vars.username;
      startMenuLaunchers = false;
      interop.includePath = false; # keep Windows' PATH out of the Linux shell
    };

    # Lets the Zed installed on Windows run its downloaded remote server here
    # ("Open WSL folder"), and other prebuilt Linux binaries.
    programs.nix-ld.enable = true;

    networking.hostName = "alkologe-wsl";
    nixpkgs.hostPlatform = "x86_64-linux";
    nixpkgs.config.allowUnfree = true;

    environment.systemPackages = with pkgs; [
      claude-code
      tmux
      helix
      lazygit
    ];

    home-manager.users.${vars.username}.programs.git = {
      enable = true;
      settings = {
        user.name = "Alsesd";
        user.email = "mr.alsesd@gmail.com";
        init.defaultBranch = "main";
        pull.rebase = true;
        push.autoSetupRemote = true;
      };
    };

    # Builds for vps-emr run locally here (the desktop builder needs its own key).
    nix.settings.trusted-users = ["root" "@wheel"];
    security.sudo.wheelNeedsPassword = false; # no password is set for the WSL user
  };
}
