{
  flake.nixosModules.steam = {
    config,
    lib,
    ...
  }: {
    options.my.steam.enable = lib.mkEnableOption "Steam and gamemode";
    config = lib.mkIf config.my.steam.enable {
      programs.steam = {
        enable = true;
        remotePlay.openFirewall = true;
        dedicatedServer.openFirewall = false;
        gamescopeSession.enable = true;
      };
      # Proper gamemode daemon (replaces the bare `gamemode` package)
      programs.gamemode.enable = true;
    };
  };
}
