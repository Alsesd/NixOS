# Everyday user applications and dev CLIs
{
  flake.nixosModules.apps = {
    pkgs,
    vars,
    inputs,
    ...
  }: let
    # Go >= 1.27 refuses cgo archives carrying LLVM bitcode sections
    # ("disallowed LTO section .llvmbc"). nixpkgs' tantivy-go static lib embeds
    # them (rustc embed-bitcode), so strip them before anytype-heart links it.
    anytype-heart = pkgs.anytype-heart.overrideAttrs (old: {
      preBuild =
        old.preBuild
        + ''
          for a in deps/libs/*/libtantivy_go.a; do
            chmod u+w "$a"
            objcopy --remove-section=.llvmbc --remove-section=.llvmcmd "$a"
          done
        '';
    });
    anytype = pkgs.anytype.override {inherit anytype-heart;};
  in {
    home-manager.users.${vars.username}.home.packages = with pkgs; [
      # Browser / communication / media
      inputs.zen-browser.packages.${pkgs.stdenv.hostPlatform.system}.twilight
      discord
      qbittorrent
      vlc

      # Notes / remote access
      anytype # patched, see let-block above
      anydesk

      # Gaming helpers
      protonup-qt
      nvtopPackages.nvidia

      # Dev CLIs
      nodejs_26
      claude-code
      claude-mergetool
      antigravity-cli
    ];
  };
}
