{
  flake.nixosModules.cpu = {
    config,
    lib,
    ...
  }: {
    options.my.cpu.enable = lib.mkEnableOption "Intel CPU microcode and tuning";
    config = lib.mkIf config.my.cpu.enable {
      hardware.cpu.intel.updateMicrocode = true;
      boot = {
        kernelModules = ["ec_sys"];
        extraModprobeConfig = ''
          options ec_sys write_support=1
        '';
      };
    };
  };
}
