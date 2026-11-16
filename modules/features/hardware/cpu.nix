{
  flake.nixosModules.cpu = {
    hardware.cpu.intel.updateMicrocode = true;

    boot = {
      kernelModules = ["ec_sys"];
      extraModprobeConfig = ''
        options ec_sys write_support=1
      '';
    };
  };
}
