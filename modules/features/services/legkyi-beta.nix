# Легкий звіт BETA next to production, started and stopped by hand only (never at boot, never permanent).
#
#   legkyi-beta-up [--ref REF]   build REF (default beta/order-desk), copy the live database, start the beta
#   legkyi-beta-down             stop it (the copy is deleted)
#   legkyi-beta-status           is it running, which build, since when
#   Telegram bot (owner's chat):  🧪 Beta up · 🛑 Beta down (each asks for a confirmation)
#
# Everything of the beta lives in its own folder /var/lib/legkyi-beta (0755 root):
#   app/legkyi   the beta program (root-owned: the beta cannot modify it)
#   data/        the copy of the live database (0700, user legkyi-beta): created on up, DELETED on every stop
#   info         what is running (ref, started, copy time)
# It is built in its own worktree (~/.cache/legkyi-build/beta-worktree), never prod's deploy worktree or checkout.
#
# Reached through the production tunnel's public hostname beta.<domain> → http://127.0.0.1:8200 (Cloudflare
# dashboard). The beta build itself (config.Beta on the beta branch) listens on 127.0.0.1 only, never starts a
# tunnel and shows a red «БЕТА» bar on every screen. Isolation:
#   - its own system user legkyi-beta: it cannot read /var/lib/legkyi (0700, legkyi); it may write only data/
#   - the data is an sqlite3 .backup of the live database; no .env, secret.key or vapid.key is copied (new ones:
#     prod sessions and push do not work); in the copy every session, session device and push subscription is deleted
#   - no Telegram variables, AUTO_UPDATE=0, no PUBLIC_URL
#   - it stops by itself after 8 hours; any stop (down, the timeout, a crash, shutdown) deletes data/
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
    root = "/var/lib/legkyi-beta";
    notify = "/run/current-system/sw/bin/telegram-notify";

    # runs as root after every stop of the beta unit (systemd sets SERVICE_RESULT): delete the copy, report
    cleanup = pkgs.writeShellApplication {
      name = "legkyi-beta-cleanup";
      runtimeInputs = with pkgs; [coreutils];
      text = ''
        rm -rf ${root}/data ${root}/info
        case "''${SERVICE_RESULT:-success}" in
          success) why="" ;;
          timeout) why=" (8-hour limit reached)" ;;
          *) why=" (it failed: ''${SERVICE_RESULT}, see journalctl -u ${unit})" ;;
        esac
        ${notify} -s "🧪 Beta down$why. Its copy of the data is deleted." || true
      '';
    };

    # root half: program in, fresh copy, scrub, start the transient unit, wait for /healthz
    start = pkgs.writeShellApplication {
      name = "legkyi-beta-start";
      runtimeInputs = with pkgs; [coreutils curl gnugrep gnused systemd sqlite];
      text = ''
        binary=$1 what=$2
        if systemctl is-active --quiet ${unit}.service; then
          SERVICE_RESULT=success systemctl stop ${unit}.service || true
        fi
        systemctl reset-failed ${unit}.service 2>/dev/null || true
        [ -e ${prod.dataDir}/reports.db ] || { echo "no live database at ${prod.dataDir}/reports.db" >&2; exit 1; }

        install -d -m 0755 -o root -g root ${root} ${root}/app
        install -m 0755 -o root -g root "$binary" ${root}/app/legkyi
        rm -rf ${root}/data ${root}/info
        install -d -m 0700 -o legkyi-beta -g legkyi-beta ${root}/data
        trap 'rm -rf ${root}/data' ERR
        sqlite3 ${prod.dataDir}/reports.db ".backup '${root}/data/reports.db'"
        [ "$(sqlite3 ${root}/data/reports.db 'PRAGMA integrity_check;')" = ok ] || { echo "the copy failed its integrity check" >&2; exit 1; }
        sqlite3 ${root}/data/reports.db 'DELETE FROM push_subscriptions; DELETE FROM session_devices; DELETE FROM user_sessions;'
        chown -R legkyi-beta:legkyi-beta ${root}/data
        copied="$(date '+%Y-%m-%d %H:%M')"

        systemd-run --quiet --unit=${unit} --collect \
          -p Description="Легкий звіт BETA ($what)" \
          -p User=legkyi-beta -p Group=legkyi-beta -p WorkingDirectory=${root}/data \
          -p RuntimeMaxSec=8h -p ExecStopPost="+${lib.getExe cleanup}" \
          -p ProtectSystem=strict -p ReadWritePaths=${root}/data -p ProtectHome=yes -p PrivateTmp=yes -p PrivateDevices=yes \
          -p NoNewPrivileges=yes -p UMask=0077 -p MemoryMax=1G -p TasksMax=256 \
          -E LEGKYI_DATA_DIR=${root}/data -E HOST=127.0.0.1 -E PORT=${toString port} \
          -E TUNNEL_ENABLED=0 -E TUNNEL_TOKEN= -E PUBLIC_URL= -E AUTO_UPDATE=0 \
          -E TELEGRAM_BOT_TOKEN= -E TELEGRAM_CHAT_ID= -E BETA_COPY_AT="$copied" \
          ${root}/app/legkyi

        for _ in $(seq 1 45); do
          sleep 2
          if curl -fsS --max-time 3 http://127.0.0.1:${toString port}/healthz 2>/dev/null | grep -q '"ok"'; then
            printf 'ref=%s\nstarted=%s\ncopy=%s\n' "$what" "$(date '+%Y-%m-%d %H:%M')" "$copied" >${root}/info
            host="$(sed -n 's|^PUBLIC_URL=["]*https\?://||p' ${prod.dataDir}/.env 2>/dev/null | tr -d '"/' | head -n1)"
            url="http://127.0.0.1:${toString port}"; [ -n "$host" ] && url="https://beta.$host"
            echo "BETA is up: $url (copy of the live data taken at $copied; stops by itself in 8 h; legkyi-beta-down to stop now)"
            ${notify} -s "🧪 Beta up: $what on a copy taken at $copied — $url (stops by itself in 8 h)" || true
            exit 0
          fi
          systemctl is-active --quiet ${unit}.service || break
        done
        journalctl -u ${unit}.service -n 30 --no-pager -o cat >&2 || true
        systemctl stop ${unit}.service 2>/dev/null || true
        rm -rf ${root}/data
        echo "the beta did not become healthy (the copy is deleted)" >&2
        exit 1
      '';
    };

    # user half: build the ref in its own worktree, then hand the program to legkyi-beta-start
    up = pkgs.writeShellApplication {
      name = "legkyi-beta-up";
      runtimeInputs = with pkgs; [go nodejs_22 curl git openssh bash coreutils gnugrep gnused]; # what scripts/build.sh needs (as legkyi-deploy)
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
        if [ "$(id -u)" -eq 0 ]; then echo "Run legkyi-beta-up as your user (it builds from $src, sudo only to start)." >&2; exit 1; fi
        step="start"
        on_exit() {
          local rc=$?
          [ "$rc" -eq 0 ] || sudo ${notify} "❌ Beta up ($ref) failed at: $step. Production untouched." || true
        }
        trap on_exit EXIT
        step="git fetch"
        git -C "$src" fetch -q --prune origin
        commit="$(git -C "$src" rev-parse --verify -q "origin/$ref^{commit}" || git -C "$src" rev-parse --verify -q "$ref^{commit}")" \
          || { echo "no such branch or commit: $ref" >&2; exit 1; }
        short="$(git -C "$src" rev-parse --short "$commit")"
        step="checkout"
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
        step="beta check"
        grep -q 'const Beta = true' "$wt/internal/config/beta.go" 2>/dev/null \
          || { echo "$ref ($short) is not a beta build (internal/config/beta.go: const Beta = true): refusing to run it as the beta" >&2; exit 1; }
        step="build"
        echo "== building $ref ($short) in $wt"
        (cd "$wt" && LEGKYI_VERSION="beta-$short" GOTOOLCHAIN=local bash scripts/build.sh)
        step="start (copy, scrub, health)"
        sudo ${lib.getExe start} "$wt/dist/legkyi" "$ref@$short"
      '';
    };

    down = pkgs.writeShellApplication {
      name = "legkyi-beta-down";
      runtimeInputs = with pkgs; [coreutils systemd];
      text = ''
        if [ "$(id -u)" -ne 0 ]; then exec sudo "$0" "$@"; fi
        if systemctl is-active --quiet ${unit}.service; then
          systemctl stop ${unit}.service # its ExecStopPost deletes the copy and reports to Telegram
          echo "BETA stopped, its copy of the data deleted."
        else
          rm -rf ${root}/data ${root}/info
          echo "BETA was not running (leftovers removed, if any)."
        fi
      '';
    };

    status = pkgs.writeShellApplication {
      name = "legkyi-beta-status";
      runtimeInputs = with pkgs; [coreutils systemd gnused];
      text = ''
        if systemctl is-active --quiet ${unit}.service; then
          echo "🧪 Beta running on 127.0.0.1:${toString port}"
          sed 's/^ref=/build: /; s/^started=/started: /; s/^copy=/data copied: /' ${root}/info 2>/dev/null || true
          echo "stops by itself 8 h after the start"
        else
          echo "🧪 Beta not running"
        fi
      '';
    };
  in {
    options.my.legkyi-beta.enable = lib.mkEnableOption "Legkyi BETA tooling (legkyi-beta-up/down and bot buttons: by hand, on a copy of the live data)";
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
          home = "${root}/data";
          description = "Легкий звіт BETA (copy of the data only)";
        };
        groups.legkyi-beta = {};
      };
      environment.systemPackages = [up down status];
      systemd = {
        tmpfiles.rules = ["d ${root} 0755 root root - -"];
        services = {
          # the bot's 🧪 Beta up / 🛑 Beta down (owner only, after a confirmation); they report to Telegram themselves
          legkyi-beta-up = {
            description = "Легкий звіт: start the BETA (beta/order-desk) on a copy of the live data";
            after = ["network-online.target"];
            wants = ["network-online.target"];
            environment.HOME = "/home/${prod.deployUser}";
            path = ["/run/wrappers"]; # sudo for the root half
            serviceConfig = {
              Type = "oneshot";
              User = prod.deployUser;
              ExecStart = lib.getExe up;
              TimeoutStartSec = "30min";
            };
          };
          legkyi-beta-down = {
            description = "Легкий звіт: stop the BETA and delete its copy of the data";
            serviceConfig = {
              Type = "oneshot";
              ExecStart = lib.getExe down;
            };
          };
        };
      };
    };
  };
}
