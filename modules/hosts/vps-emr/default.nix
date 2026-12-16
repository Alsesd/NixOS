{
  self,
  inputs,
  ...
}: {
  flake.nixosConfigurations.vps-emr = inputs.nixpkgs.lib.nixosSystem {
    specialArgs = {
      inherit self inputs;
    };
    modules = [
      self.nixosModules.vpsEmrConfiguration
    ];
  };
}
