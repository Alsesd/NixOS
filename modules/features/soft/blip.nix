{inputs, ...}: {
  flake.nixosModules.blip = {
    config,
    pkgs,
    vars,
    lib,
    ...
  }: let
    phone = vars.blipPhone;

    # `blip-send FILE...`        → send straight to the phone (no picker)
    # `blip-send --pick FILE...` → open Blip's recipient picker with the files
    # A running Blip instance receives the request over its UI socket.
    blip-send = pkgs.writeShellApplication {
      name = "blip-send";
      runtimeInputs = [pkgs.libnotify];
      text = ''
        peer=(--peer "${phone.peer}")
        target="${phone.name}"
        if [ "''${1:-}" = "--pick" ]; then
          peer=()
          target=""
          shift
        fi
        [ "$#" -gt 0 ] || { echo "usage: blip-send [--pick] FILE..." >&2; exit 1; }

        files=()
        for f in "$@"; do files+=(--file "$(realpath -- "$f")"); done

        if [ -n "$target" ]; then
          if [ "$#" -eq 1 ]; then what="$(basename -- "$1")"; else what="$# items"; fi
          notify-send -a Blip -i net.blip.Blip "Blip" "Sending $what to $target"
        fi
        # `blip` here is the module's managed wrapper from systemPackages.
        exec blip "''${peer[@]}" "''${files[@]}"
      '';
    };

    sendtoEntry = name: exec: ''
      [Desktop Entry]
      Type=X-Thunar-Sendto
      Name=${name}
      Icon=net.blip.Blip
      Exec=${exec}
    '';
  in {
    imports = [
      inputs.blip.nixosModules.default
    ];
    options.my.blip.enable = lib.mkEnableOption "Blip file sharing and Thunar send-to";
    config = lib.mkIf config.my.blip.enable {
      programs.blip.enable = true;
      environment.systemPackages = [blip-send];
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

          # Thunar right-click → Send To
          dataFile = {
            "Thunar/sendto/blip-phone.desktop".text = sendtoEntry "${phone.name} (Blip)" "blip-send %F";
            "Thunar/sendto/blip-pick.desktop".text = sendtoEntry "Blip…" "blip-send --pick %F";
          };
        };
      };
    };
  };
}
