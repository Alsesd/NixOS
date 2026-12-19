# Every host keeps its own checkout of this flake at ~/.config/nixos (as on the desktop),
# so `nh`, `deploy`, `my-system` and manual edits work the same everywhere.
#
# If the directory is missing it is cloned on boot/switch: fetch over HTTPS (public repo,
# no key needed), push over SSH (needs the host's key on GitHub). An existing checkout
# is never touched.
{
  flake.nixosModules.flake-checkout = {
    inventory,
    pkgs,
    vars,
    config,
    lib,
    ...
  }: let
    home = "/home/${vars.username}";
    dir = "${home}/.config/nixos";
  in {
    options.my.flake-checkout.enable = lib.mkEnableOption "clone this flake to ~/.config/nixos when missing";
    config = lib.mkIf config.my.flake-checkout.enable {
      systemd.services.flake-checkout = {
        description = "Clone the NixOS flake to ~/.config/nixos if it is missing";
        wantedBy = ["multi-user.target"];
        wants = ["network-online.target"];
        after = ["network-online.target"];
        unitConfig.ConditionPathExists = "!${dir}";
        path = [pkgs.git pkgs.openssh];
        serviceConfig = {
          Type = "oneshot";
          User = vars.username;
          Restart = "on-failure"; # e.g. network not ready yet
          RestartSec = 30;
        };
        script = ''
          mkdir -p ${home}/.config
          git clone --origin Alsesd https://github.com/${inventory.user.repo}.git ${dir}.tmp
          git -C ${dir}.tmp remote set-url --push Alsesd git@github.com:${inventory.user.repo}.git
          mv ${dir}.tmp ${dir}
        '';
        preStart = "rm -rf ${dir}.tmp";
      };
    };
  };
}
