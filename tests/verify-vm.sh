#!/usr/bin/env bash
set -euo pipefail
export RC_ARTIFACTS
RC_ARTIFACTS="$(realpath "${1:?artifact directory required}")"
"${NIX_BIN:-nix}" build --impure --no-link -L --expr '
  let
    project = builtins.getFlake (toString ./.);
    pkgs = project.inputs.nixpkgs.legacyPackages.x86_64-linux;
    artifacts = builtins.path { path = builtins.getEnv "RC_ARTIFACTS"; name = "emr-fixture"; };
  in import ./tests/release-vm.nix { inherit pkgs artifacts; }
' "${@:2}"
