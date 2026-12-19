# Легкий звіт BETA next to production, started and stopped by hand only (never at boot, never permanent).
#
#   legkyi-beta-up [--ref REF]   build REF (default beta/order-desk) in its own worktree, copy the live database
#                                into a fresh temp folder, scrub it, start the beta on 127.0.0.1:8200
#   legkyi-beta-down             stop it and delete the copy
#   legkyi-beta-status           is it running, which build, since when
#
# Reached through the production tunnel's public hostname beta.<domain> → http://127.0.0.1:8200 (set in the
# Cloudflare dashboard). The beta build itself (config.Beta on the beta branch) listens on 127.0.0.1 only and never
# starts a tunnel. Isolation:
#   - its own system user legkyi-beta: it cannot read /var/lib/legkyi (0700, legkyi)
#   - the data is an sqlite3 .backup of the live database in /var/lib/legkyi-beta.XXXXXX (0700), the only place
#     the beta may write; no .env, secret.key or vapid.key is copied (new ones: prod sessions and push do not work)
#   - in the copy: every session, session device and push subscription is deleted
#   - no Telegram variables, AUTO_UPDATE=0, no PUBLIC_URL
#   - it stops by itself after 8 hours; any stop (down, the timeout, a crash, shutdown) deletes the copy
_: {
  flake.nixosModules.legkyi-beta = {
    config,
    lib,
    pkgs,
    ...
  }: let
    prod = config.services.legkyi;
    port = 8200;
    unit = "legkyi-beta";
    notify = "/run/current-system/sw/bin/telegram-notify";
    state = "/run/legkyi-beta"; # what is running (survives nothing: a reboot forgets it, like the unit)

    # root half: fresh copy, scrub, start the transient unit, wait for /healthz
    start = pkgs.writeShellApplication {
      name = "legkyi-beta-start";
      runtimeInputs = with pkgs; [coreutils curl gnugrep gnused systemd sqlite findutils];
      text = ''
        binary=$1 what=$2
        systemctl stop ${unit}.service 2>/dev/null || true
        systemctl reset-failed ${unit}.service 2>/dev/null || true
        find /var/lib -maxdepth 1 -name 'legkyi-beta.*' -exec rm -rf {} + # leftovers of a crash or reboot
        [ -e ${prod.dataDir}/reports.db ] || { echo "no live database at ${prod.dataDir}/reports.db" >&2; exit 1; }

        st="$(mktemp -d /var/lib/legkyi-beta.XXXXXX)"
        chmod 0700 "$st"
        trap 'rm -rf "$st"' ERR
        sqlite3 ${prod.dataDir}/reports.db ".backup '$st/reports.db'"
        [ "$(sqlite3 "$st/reports.db" 'PRAGMA integrity_check;')" = ok ] || { echo "the copy failed its integrity check" >&2; exit 1; }
        sqlite3 "$st/reports.db" 'DELETE FROM push_subscriptions; DELETE FROM session_devices; DELETE FROM user_sessions;'
        install -m 0755 "$binary" "$st/legkyi"
        chown -R legkyi-beta:legkyi-beta "$st"
        copied="$(date '+%Y-%m-%d %H:%M')"

        # ExecStopPost runs as root (+) on every stop: the copy never outlives the beta
        systemd-run --quiet --unit=${unit} --collect \
          -p Description="Легкий звіт BETA ($what)" \
          -p User=legkyi-beta -p Group=legkyi-beta -p WorkingDirectory="$st" \
          -p RuntimeMaxSec=8h -p ExecStopPost="+${pkgs.coreutils}/bin/rm -rf $st" -p ExecStopPost="+${pkgs.coreutils}/bin/rm -rf ${state}" \
          -p ProtectSystem=strict -p ReadWritePaths="$st" -p ProtectHome=yes -p PrivateTmp=yes -p PrivateDevices=yes \
          -p NoNewPrivileges=yes -p UMask=0077 -p MemoryMax=1G -p TasksMax=256 \
          -E LEGKYI_DATA_DIR="$st" -E HOST=127.0.0.1 -E PORT=${toString port} \
          -E TUNNEL_ENABLED=0 -E TUNNEL_TOKEN= -E PUBLIC_URL= -E AUTO_UPDATE=0 \
          -E TELEGRAM_BOT_TOKEN= -E TELEGRAM_CHAT_ID= -E BETA_COPY_AT="$copied" \
          "$st/legkyi"

        for _ in $(seq 1 45); do
          sleep 2
          if curl -fsS --max-time 3 http://127.0.0.1:${toString port}/healthz 2>/dev/null | grep -q '"ok"'; then
            install -d -m 0755 ${state}
            printf 'ref=%s\nstarted=%s\ncopy=%s\n' "$what" "$(date -Is)" "$copied" >${state}/info
            host="$(sed -n 's|^PUBLIC_URL=https\?://||p' ${prod.dataDir}/.env 2>/dev/null | tr -d '"/' | head -n1)"
            url="http://127.0.0.1:${toString port}"; [ -n "$host" ] && url="https://beta.$host"
            echo "BETA is up: $url (copy of the live data taken at $copied; stops by itself in 8 h; legkyi-beta-down to stop now)"
            ${notify} -s "🧪 Beta up: $what on a copy taken at $copied — $url (auto-stop in 8 h)" || true
            exit 0
          fi
          systemctl is-active --quiet ${unit}.service || break
        done
        journalctl -u ${unit}.service -n 30 --no-pager -o cat >&2 || true
        systemctl stop ${unit}.service 2>/dev/null || true
        echo "the beta did not become healthy (the copy is deleted)" >&2
        exit 1
      '';
    };

    # user half: build the ref in a worktree of its own (never prod's deploy worktree, never your checkout)
    up = pkgs.writeShellApplication {
      name = "legkyi-beta-up";
      runtimeInputs = with pkgs; [go nodejs_22 git openssh bash coreutils];
      text = ''
        src=${lib.escapeShellArg prod.sourceDir}
        ref=beta/order-desk
        while [ $# -gt 0 ]; do
          case "$1" in
            --ref) ref="''${2:?--ref needs a branch or commit}"; shift ;;
            -h|--help) echo "legkyi-beta-up [--ref REF]   (default beta/order-desk)"; exit 0 ;;
            *) echo "unknown option $1" >&2; exit 2 ;;
          esac
          shift
        done
        if [ "$(id -u)" -eq 0 ]; then echo "Run legkyi-beta-up as your user (it builds in $src, sudo only to start)." >&2; exit 1; fi
        git -C "$src" fetch -q --prune origin
        commit="$(git -C "$src" rev-parse --verify -q "origin/$ref^{commit}" || git -C "$src" rev-parse --verify -q "$ref^{commit}")" \
          || { echo "no such branch or commit: $ref" >&2; exit 1; }
        short="$(git -C "$src" rev-parse --short "$commit")"
        wt="$HOME/.cache/legkyi-build/beta-worktree"
        if [ -e "$wt/.git" ]; then
          git -C "$wt" checkout -q --detach -f "$commit"
          git -C "$wt" clean -fdq
        else
          rm -rf "$wt"
          mkdir -p "$(dirname "$wt")"
          git -C "$src" worktree prune
          git -C "$src" worktree add -q --detach "$wt" "$commit"
        fi
        grep -q 'const Beta = true' "$wt/internal/config/beta.go" 2>/dev/null \
          || { echo "$ref ($short) is not a beta build (internal/config/beta.go: const Beta = true): refusing to run it as the beta" >&2; exit 1; }
        echo "== building $ref ($short) in $wt"
        (cd "$wt" && LEGKYI_VERSION="beta-$short" GOTOOLCHAIN=local bash scripts/build.sh)
        sudo ${lib.getExe start} "$wt/dist/legkyi" "$ref@$short"
      '';
    };

    down = pkgs.writeShellApplication {
      name = "legkyi-beta-down";
      runtimeInputs = with pkgs; [coreutils systemd findutils];
      text = ''
        if [ "$(id -u)" -ne 0 ]; then exec sudo "$0" "$@"; fi
        was=false
        systemctl is-active --quiet ${unit}.service && was=true
        systemctl stop ${unit}.service 2>/dev/null || true
        find /var/lib -maxdepth 1 -name 'legkyi-beta.*' -exec rm -rf {} +
        rm -rf ${state}
        if $was; then
          echo "BETA stopped, its copy of the data deleted."
          ${notify} -s "🧪 Beta down (copy deleted)" || true
        else
          echo "BETA was not running (leftovers removed, if any)."
        fi
      '';
    };

    status = pkgs.writeShellApplication {
      name = "legkyi-beta-status";
      runtimeInputs = with pkgs; [coreutils systemd];
      text = ''
        if systemctl is-active --quiet ${unit}.service; then
          echo "BETA running on 127.0.0.1:${toString port}"
          cat ${state}/info 2>/dev/null || true
          systemctl show ${unit}.service -p ActiveEnterTimestamp --value | sed 's/^/since /'
        else
          echo "BETA not running"
        fi
      '';
    };
  in {
    options.my.legkyi-beta.enable = lib.mkEnableOption "Legkyi BETA tooling (legkyi-beta-up/down: by hand, on a temp copy of the live data)";
    config = lib.mkIf config.my.legkyi-beta.enable {
      assertions = [
        {
          assertion = config.my.legkyi.enable;
          message = "my.legkyi-beta needs my.legkyi (it copies the live database and builds from its checkout).";
        }
      ];
      users = {
        users.legkyi-beta = {
          isSystemUser = true;
          group = "legkyi-beta";
          description = "Легкий звіт BETA (temp copy only)";
        };
        groups.legkyi-beta = {};
      };
      environment.systemPackages = [up down status];
    };
  };
}
