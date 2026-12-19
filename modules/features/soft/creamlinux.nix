# modules/features/soft/creamlinux.nix
{
  flake.nixosModules.creamlinux = {
    pkgs,
    inputs,
    config,
    lib,
    ...
  }: let
    # Pinned through flake.lock (update with `nix flake update creamlinux-installer`)
    unwrapped = import inputs.creamlinux-installer {inherit pkgs;};

    creamlinux = pkgs.symlinkJoin {
      name = "creamlinux-installer";
      paths = [unwrapped];
      nativeBuildInputs = [pkgs.makeWrapper];
      postBuild = ''
        for bin in $out/bin/*; do
          wrapProgram "$bin" --set WEBKIT_DISABLE_DMABUF_RENDERER 1
        done
      '';
    };
  in {
    options.my.creamlinux.enable = lib.mkEnableOption "CreamLinux installer";
    config = lib.mkIf config.my.creamlinux.enable {
      environment.systemPackages = [creamlinux];
    };
  };
}
