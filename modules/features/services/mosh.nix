_: {
  flake.nixosModules.mosh = {
    config,
    lib,
    ...
  }: {
    options.my.mosh.enable = lib.mkEnableOption "mosh server";
    config = lib.mkIf config.my.mosh.enable {
      programs.mosh.enable = true;
    };
  };
}
