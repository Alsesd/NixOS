# A small public, read-only copy of the panel's status card, for the Android widget.
# The widget's requests do not go through Tailscale, so it cannot reach the panel itself. This publishes one
# JSON file with the few facts the widget shows; the panel and its commands stay inside the tailnet.
#
# Every 2 minutes: panel /api/card -> /var/lib/legkyi-public-status/card.json (only the fields listed below)
# -> a static file server on 127.0.0.1 -> the production tunnel's public hostname (Cloudflare dashboard:
# status.<domain> -> http://127.0.0.1:8210). Everything in card.json is readable by anyone.
#   systemctl start legkyi-public-status    refresh it now
_: {
  flake.nixosModules.legkyi-public-status = {
    config,
    lib,
    pkgs,
    ...
  }: let
    cfg = config.my.legkyi-public-status;
    dir = "/var/lib/legkyi-public-status";

    # an allow list: a field that the panel adds later is not published by itself
    filter = pkgs.writeText "public-status.jq" ''
      {
        now,
        busy: (.busy // []),
        health: {state: .health.state, ok_count: .health.ok_count},
        failing: [(.failing // [])[] | {name, muted_until}],
        app: {build: .app.build},
        release: {new_tag: .release.new_tag},
        dev: (if .dev then (.dev | {running, state, ref}) else null end),
        host: (.host | {
          name, uptime, load, cpus, mem, disk, reboot_needed, generation_count,
          os: ((.os // "") | split(".")[:2] | join(".")),
          generations: [(.generations // [])[] | select(.current) | {n, current}]
        })
      }
    '';

    refresh = pkgs.writeShellApplication {
      name = "legkyi-public-status";
      runtimeInputs = with pkgs; [curl jq coreutils config.services.tailscale.package];
      text = ''
        # the panel's own tailnet name and address, asked at run time (the name is not kept in this public repo)
        self="$(tailscale status --json --peers=false)"
        host="$(jq -er '.Self.DNSName | rtrimstr(".")' <<<"$self")"
        ip="$(jq -er '.Self.TailscaleIPs[0]' <<<"$self")"
        curl -fsS --max-time 15 --resolve "$host:443:$ip" "https://$host/api/card" \
          | jq -ce -f ${filter} >${dir}/.card.tmp
        chmod 0644 ${dir}/.card.tmp
        mv ${dir}/.card.tmp ${dir}/card.json
      '';
    };
  in {
    options.my.legkyi-public-status = {
      enable = lib.mkEnableOption "public read-only copy of the panel's status card (for the widget)";
      port = lib.mkOption {
        type = lib.types.port;
        default = 8210;
        description = "Local port of the file server; the tunnel's public hostname points here.";
      };
    };

    config = lib.mkIf cfg.enable {
      users.users.legkyi-public-status = {
        isSystemUser = true;
        group = "legkyi-public-status";
      };
      users.groups.legkyi-public-status = {};

      systemd = {
        tmpfiles.rules = ["d ${dir} 0755 legkyi-public-status legkyi-public-status - -"];

        services.legkyi-public-status = {
          description = "Легкий звіт: public copy of the status card";
          after = ["network-online.target" "tailscaled.service"];
          wants = ["network-online.target"];
          # the panel being down is the monitor's to report; do not add a failed unit on top of it
          unitConfig.CollectMode = "inactive-or-failed";
          serviceConfig = {
            Type = "oneshot";
            User = "legkyi-public-status";
            Group = "legkyi-public-status";
            ExecStart = lib.getExe refresh;
            TimeoutStartSec = "1min";
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ReadWritePaths = [dir];
            ProtectHome = true;
            PrivateTmp = true;
            PrivateDevices = true;
          };
        };
        timers.legkyi-public-status = {
          wantedBy = ["timers.target"];
          timerConfig = {
            OnBootSec = "1min";
            OnUnitInactiveSec = "2min";
          };
        };
      };

      services.static-web-server = {
        enable = true;
        listen = "127.0.0.1:${toString cfg.port}";
        root = dir;
        configuration.general.cache-control-headers = false; # the default lets clients keep the file for an hour
      };
    };
  };
}
