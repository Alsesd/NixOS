# Run with the locked flake's pkgs. Inputs are local CI builds of the pinned EMR commits.
{
  pkgs,
  artifacts,
}: let
  service = name: (import (../modules/features/services + "/${name}.nix") {}).flake.nixosModules.${name};
in
  pkgs.testers.runNixOSTest {
    name = "emr-release";
    nodes.machine = {lib, ...}: {
      imports = map service ["legkyi" "legkyi-backup" "telegram-notify"];
      _module.args.vars.username = "operator";
      users.users.operator.isNormalUser = true;
      my = {
        legkyi.enable = true;
        legkyi-backup.enable = true;
        telegram-notify.enable = true;
      };
      # First boot is deliberately empty. Only the test drives activation.
      systemd.targets.legkyi.wantedBy = lib.mkForce [];
      systemd.services.legkyi.serviceConfig.Restart = lib.mkForce "no";
      environment.systemPackages = [pkgs.sqlite pkgs.curl pkgs.util-linux pkgs.git];
      environment.etc."release".source = artifacts;
      virtualisation = {
        memorySize = 2048;
        diskSize = 3072;
      };
    };
    testScript = builtins.readFile ./release-vm.py;
  }
