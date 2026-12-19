{
  flake.nixosModules.wallpaper = {
    pkgs,
    vars,
    config,
    lib,
    ...
  }: let
    set-wallpapers = pkgs.writeShellScriptBin "set-wallpapers" ''
      #!/usr/bin/env bash
      set -euo pipefail

      # Kill any existing swaybg instances
      ${pkgs.procps}/bin/pkill swaybg || true
      sleep 0.5

      # Wallpaper path
      WALLPAPER="${vars.wallpaper}"

      # Start single swaybg instance for all outputs
      ${pkgs.swaybg}/bin/swaybg -i "$WALLPAPER" -m fill &

      echo "Wallpaper set with swaybg"
    '';
  in {
    options.my.wallpaper.enable = lib.mkEnableOption "wallpaper service";
    config = lib.mkIf config.my.wallpaper.enable {
      environment.systemPackages = [
        set-wallpapers
        pkgs.swaybg
      ];
    };
  };
}
