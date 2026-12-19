# `nix run .#switches`: every switch (my.<name>.enable), what it does, and which hosts have it on.
#   R = on through a role (modules/roles.nix)   H = set in the host's own module   . = off
{
  self,
  lib,
  ...
}: {
  perSystem = {pkgs, ...}: let
    hosts = self.nixosConfigurations;
    names = lib.attrNames hosts;
    first = hosts.${lib.head names};
    switches = lib.filter (n: n != "roles") (lib.attrNames first.options.my);
    pad = w: s: lib.fixedWidthString w " " s;
    padR = w: s: s + lib.concatStrings (lib.genList (_: " ") (lib.max 0 (w - lib.stringLength s)));
    colW = lib.foldl' lib.max 4 (map lib.stringLength names) + 2;
    nameW = lib.foldl' lib.max 6 (map lib.stringLength switches) + 2;

    mark = h: s: let
      opt = hosts.${h}.options.my.${s}.enable;
      inHost = lib.any (d: lib.hasInfix "/hosts/" (toString d.file)) opt.definitionsWithLocations;
    in
      if !hosts.${h}.config.my.${s}.enable
      then "."
      else if inHost
      then "H"
      else "R";

    roleLine = h: "${padR 14 h} roles: ${lib.concatStringsSep ", " (lib.filter (r: hosts.${h}.config.my.roles.${r}.enable) (lib.attrNames hosts.${h}.config.my.roles))}";
    header = padR nameW "switch" + lib.concatMapStrings (h: pad colW h) names + "   description";
    row = s: padR nameW s + lib.concatMapStrings (h: pad colW (mark h s)) names + "   " + lib.removeSuffix "." (lib.removePrefix "Whether to enable " first.options.my.${s}.enable.description);
    table = pkgs.writeText "switches.txt" (lib.concatStringsSep "\n" (
      map roleLine names
      ++ ["" header (lib.concatStrings (lib.genList (_: "-") (lib.stringLength header + 40)))]
      ++ map row switches
      ++ ["" "R = via a role (modules/roles.nix)   H = set in modules/hosts/<host>   . = off"]
    ));
    app = pkgs.writeShellScriptBin "switches" "cat ${table}";
  in {
    packages.switches = app;
    apps.switches = {
      type = "app";
      program = "${app}/bin/switches";
      meta.description = "Show every switch and which hosts have it on";
    };
  };
}
