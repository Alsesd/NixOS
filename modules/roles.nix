# Roles = named bundles of switches. A host lists its roles in inventory.nix ("base" is implied).
# A role only turns switches on *by default* (lib.mkDefault), so a host can still switch any single
# feature off (`my.steam.enable = false;`) or on (`my.docker.enable = true;`) in its own module.
#
# See every switch and where it is turned on: `nix run .#switches`
{
  flake.nixosModules.roles = {
    config,
    lib,
    ...
  }: let
    roles = {
      base = ["flake-checkout" "remote-builders" "fish" "claude-code" "codex"];
      workstation = ["nh" "nix-builder" "stylix" "fleet" "git" "zed"];
      desktop = [
        "boot"
        "gtk"
        "niri"
        "noctalia"
        "noctalia-greeter"
        "audio"
        "wallpaper"
        "fastfetch"
        "apps"
        "blip"
        "helix"
        "kitty"
        "thunar"
        "mosh"
        "system-tweaks"
        "tailscale"
      ];
      server = ["server-hardening" "tailscale" "telegram-notify"];
      # hosts without a GUI (WSL, VPS): terminal file manager instead of Thunar
      headless = ["yazi"];
    };
  in {
    options.my.roles =
      lib.mapAttrs (name: switches: {
        enable = lib.mkEnableOption "the ${name} role: ${lib.concatStringsSep ", " switches}";
      })
      roles;

    config.my = lib.mkMerge (lib.mapAttrsToList (role: switches:
      lib.mkIf config.my.roles.${role}.enable (lib.genAttrs switches (_: {enable = lib.mkDefault true;})))
    roles);
  };
}
