{
  flake.nixosModules.tailscale = {
    pkgs,
    vars,
    config,
    lib,
    ...
  }: {
    options.my.tailscale.enable = lib.mkEnableOption "Tailscale client";
    config = lib.mkIf config.my.tailscale.enable {
      environment.systemPackages = [pkgs.tailscale];
      services.tailscale = {
        enable = true;
        openFirewall = true;
        useRoutingFeatures = "client";
        permitCertUid = vars.username;
        extraSetFlags = [
          "--operator=${vars.username}"
          "--ssh"
        ];
      };
    };
  };
}
