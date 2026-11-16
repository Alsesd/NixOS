{
  flake.nixosModules.intel-undervolt = {pkgs, ...}: {
    # msr is required by intel-undervolt to write voltage offsets
    boot.kernelModules = ["msr"];

    environment.etc."intel-undervolt.conf".text = ''
      undervolt 0 'CPU' -35
      undervolt 1 'GPU' -35
      undervolt 2 'CPU Cache' -15
      undervolt 3 'System Agency' 0
      undervolt 4 'Analog I/O' 0
      power package 60/28 50
    '';

    systemd.services.intel-undervolt = {
      description = "Intel CPU Undervolt";
      wantedBy = ["multi-user.target"];
      after = ["systemd-modules-load.service"];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.intel-undervolt}/bin/intel-undervolt apply";
      };
    };

    environment.systemPackages = with pkgs; [
      intel-undervolt
      lm_sensors
    ];
  };
}
