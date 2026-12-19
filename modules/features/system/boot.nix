_: {
  flake.nixosModules.boot = {
    pkgs,
    vars,
    config,
    lib,
    ...
  }: {
    options.my.boot.enable = lib.mkEnableOption "bootloader and kernel";
    config = lib.mkIf config.my.boot.enable {
      boot = {
        loader = {
          systemd-boot.enable = true;
          efi.canTouchEfiVariables = true;
        };

        kernelPackages = pkgs."linuxPackages_${vars.kernel}";

        blacklistedKernelModules = [
          "psmouse"
          "rtsx_pci"
          "i2c_nvidia_gpu"
          "ucsi_ccg"
        ];

        kernelParams = [
          "pcie_aspm=off"
          "intel_pstate=active"
        ];

        kernel.sysctl = {
          "fs.inotify.max_user_watches" = 524288;
          "fs.inotify.max_user_instances" = 1024;
        };
      };
    };
  };
}
