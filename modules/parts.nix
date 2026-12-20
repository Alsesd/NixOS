{inputs, ...}: {
  config = {
    systems = ["x86_64-linux"];

    perSystem = {
      system,
      pkgs,
      ...
    }: {
      _module.args.pkgs = import inputs.nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };

      # `nix fmt`
      formatter = pkgs.alejandra;

      # `nix flake check`
      checks = {
        statix = pkgs.runCommand "statix" {nativeBuildInputs = [pkgs.statix];} ''
          cd ${inputs.self}
          statix check .
          touch $out
        '';
        deadnix = pkgs.runCommand "deadnix" {nativeBuildInputs = [pkgs.deadnix];} ''
          deadnix --fail ${inputs.self}
          touch $out
        '';
        # same style as `nix fmt`
        alejandra = pkgs.runCommand "alejandra" {nativeBuildInputs = [pkgs.alejandra];} ''
          alejandra --check ${inputs.self}
          touch $out
        '';
      };
    };
  };
}
