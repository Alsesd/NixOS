# modules/user.nix
{
  flake.nixosModules.user = {
    pkgs,
    vars,
    inputs,
    ...
  }: {
    imports = [inputs.home-manager.nixosModules.home-manager];

    # 1. SYSTEM USER CREATION
    users.users.${vars.username} = {
      isNormalUser = true;
      description = vars.username;
      extraGroups = [
        "networkmanager"
        "wheel"
        "video"
        "input"
        "plugdev"
        "gamemode" # polkit rule lets this group run gamemode helpers without a password
      ];
      shell = pkgs.fish;
    };
    time.timeZone = vars.timeZone;

    # Basic system-wide CLI tools (GUI/user apps live in modules/features/soft/apps.nix)
    environment.systemPackages = with pkgs; [
      git
      wget
      htop
      usbutils
      fuse # libfuse2, needed by AppImages
    ];

    # 2. HOME MANAGER CONFIGURATION
    home-manager = {
      useGlobalPkgs = true;
      useUserPackages = true;
      backupFileExtension = "backup";

      users.${vars.username}.home = {
        inherit (vars) username stateVersion;
        homeDirectory = "/home/${vars.username}";
      };
    };
  };
}
