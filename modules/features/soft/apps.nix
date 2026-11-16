# Everyday user applications and dev CLIs
{
  flake.nixosModules.apps = {
    pkgs,
    vars,
    inputs,
    ...
  }: {
    home-manager.users.${vars.username}.home.packages = with pkgs; [
      # Browser / communication / media
      inputs.zen-browser.packages.${pkgs.stdenv.hostPlatform.system}.twilight
      discord
      qbittorrent
      vlc

      # Notes / remote access
      anytype
      anydesk

      # Gaming helpers
      protonup-qt
      nvtopPackages.nvidia

      # Dev CLIs
      nodejs_26
      claude-code
      claude-mergetool
      antigravity-cli
    ];
  };
}
