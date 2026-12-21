{inputs, ...}: {
  flake.nixosModules.blip = {
    config,
    pkgs,
    vars,
    lib,
    ...
  }: let
    deviceCases = lib.concatMapStringsSep "\n" (d: "${d.name}) peer=(--peer \"${d.peer}\") ;;") vars.blipDevices;
    deviceNames = lib.concatMapStringsSep ", " (d: d.name) vars.blipDevices;

    # `blip-send --to <device> FILE...` → straight to that device (vars.blipDevices)
    # `blip-send FILE...`               → open Blip's send page to pick anyone
    # A running Blip instance receives the request over its UI socket.
    blip-send = pkgs.writeShellApplication {
      name = "blip-send";
      runtimeInputs = [pkgs.libnotify];
      text = ''
        peer=()
        if [ "''${1:-}" = "--to" ]; then
          to="''${2:-}"
          case "$to" in
          ${deviceCases}
            *) echo "blip-send: unknown device '$to' (${deviceNames})" >&2; exit 1 ;;
          esac
          shift 2
        fi
        [ "$#" -gt 0 ] || { echo "usage: blip-send [--to DEVICE] FILE..." >&2; exit 1; }

        files=()
        for f in "$@"; do files+=(--file "$(realpath -- "$f")"); done

        if [ "''${#peer[@]}" -gt 0 ]; then
          if [ "$#" -eq 1 ]; then what="$(basename -- "$1")"; else what="$# items"; fi
          notify-send -a Blip -i net.blip.Blip "Blip" "Sending $what to $to"
        fi
        # `blip` here is the module's managed wrapper from systemPackages.
        exec blip "''${peer[@]}" "''${files[@]}"
      '';
    };
  in {
    imports = [
      inputs.blip.nixosModules.default
    ];
    options.my.blip.enable = lib.mkEnableOption "Blip file sharing (autostart, blip-send)";
    config = lib.mkIf config.my.blip.enable {
      programs.blip.enable = true;
      environment.systemPackages = [blip-send];
      # Thunar's right-click "Blip" submenu lives with the other actions in thunar.nix.
      home-manager.users.${vars.username} = {
        # Blip used to write its own ~/.config/autostart entry pinned to an old
        # store path (blipnet-1.2.3, since garbage-collected), which shadowed
        # the system entry, so Blip silently stopped starting at login. Own the
        # file and mirror the module's managed entry.
        xdg = {
          configFile."autostart/net.blip.Blip.desktop" = {
            text = config.environment.etc."xdg/autostart/net.blip.Blip.desktop".text;
            force = true;
          };
        };
      };
    };
  };
}
