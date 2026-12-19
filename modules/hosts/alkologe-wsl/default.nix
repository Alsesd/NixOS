{
  self,
  inputs,
  ...
}: {
  flake.nixosConfigurations.alkologe-wsl = inputs.nixpkgs.lib.nixosSystem {
    specialArgs = {
      inherit self inputs;
    };
    modules = [
      self.nixosModules.alkologeWslConfiguration
    ];
  };
}
