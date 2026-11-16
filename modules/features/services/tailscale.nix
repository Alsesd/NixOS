{
  flake.nixosModules.tailscale = {
    pkgs,
    vars,
    ...
  }: {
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
}
