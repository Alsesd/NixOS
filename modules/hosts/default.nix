# Builds nixosConfigurations.<name> for every host in inventory.nix. Each host gets:
#   - every feature module (each does nothing until its switch `my.<name>.enable` is on)
#   - its roles from the inventory, plus "base"
#   - its own module `host-<name>` (modules/hosts/<name>/)
# Module arguments available everywhere: inputs, self, inventory, host (this host's inventory entry + name).
{
  self,
  inputs,
  lib,
  ...
}: let
  inventory = import ../../inventory.nix;
  features = lib.attrValues (lib.filterAttrs (name: _: !lib.hasPrefix "host-" name) self.nixosModules);

  mkHost = name: host:
    inputs.nixpkgs.lib.nixosSystem {
      specialArgs = {
        inherit self inputs inventory;
        host = host // {inherit name;};
      };
      modules =
        features
        ++ [
          self.nixosModules."host-${name}"
          {
            networking.hostName = name;
            nixpkgs.hostPlatform = lib.mkDefault host.system;
            my.roles = lib.genAttrs (["base"] ++ host.roles) (_: {enable = true;});
          }
        ];
    };
in {
  flake.nixosConfigurations = lib.mapAttrs mkHost inventory.hosts;
}
