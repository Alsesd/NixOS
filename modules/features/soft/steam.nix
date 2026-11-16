{
  flake.nixosModules.steam = _: {
    programs.steam = {
      enable = true;
      remotePlay.openFirewall = true;
      dedicatedServer.openFirewall = false;
      gamescopeSession.enable = true;
    };

    # Proper gamemode daemon (replaces the bare `gamemode` package)
    programs.gamemode.enable = true;
  };
}
