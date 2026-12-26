# Легкий звіт DEV next to production: started by hand or, with autoUpdate, by every new commit on the dev branch
# (never at boot, never permanent: it stops by itself after 8 hours).
# It runs on TEST DATA ONLY: its own database of invented data, never the live one or a copy of it.
#
#   legkyi-dev-up [--ref REF]   build REF (default dev) and start it on the test database
#   legkyi-dev-down             stop it (the test data stays)
#   legkyi-dev-reset            stop it and delete the test database (the next up creates fresh test data)
#   legkyi-dev-status           is it running, which build, since when
#   legkyi-dev-watch            (timer, every 5 minutes) a new commit on dev: build and start it, each commit once
#   Telegram bot (owner's chat):  🧪 Dev on the card: start, restart, stop (each asks for a confirmation)
#
# Everything of dev lives in its own folder /var/lib/legkyi-dev (0755 root):
#   app/legkyi   the dev program (root-owned: dev cannot modify it)
#   test-data/   the test database (0700, user legkyi-dev): created empty once, kept between runs
#   info         what is running (ref, started)
# Build scripts run from a tracked archive in a separate transient systemd service.
#
# Reached through the production tunnel's public hostname dev.<domain> → http://127.0.0.1:8200 (Cloudflare
# dashboard). The dev build itself (config.Dev on the dev branch) listens on 127.0.0.1 only, never starts a
# tunnel and shows a red «DEV» bar on every screen. Test data: started with LEGKYI_TEST_DATA=1, the program turns its
# empty database into a marked test database (test users, places, cars, goods, orders) and lets anyone sign in as a
# test user without a password — only on such a marked database. Isolation from production:
#   - nothing of production is read or copied: no database, no .env, no keys
#   - its own system user legkyi-dev, and production's data folder is made inaccessible to the service on top of that
#     (InaccessiblePaths); it may write only test-data/
#   - no Telegram variables, AUTO_UPDATE=0, no PUBLIC_URL, no tunnel
#   - it stops by itself after 8 hours (the test data stays)
_: {
  flake.nixosModules.legkyi-dev = {
    config,
    lib,
    pkgs,
    ...
  }: let
    cfg = config.my.legkyi-dev;
    prod = config.services.legkyi;
    port = 8200;
    unit = "legkyi-dev";
    root = "/var/lib/legkyi-dev";
    data = "${root}/test-data";
    notify = "/run/current-system/sw/bin/telegram-notify";
    url =
      if cfg.url != ""
      then cfg.url
      else "http://127.0.0.1:${toString port}";

    # runs as root after every stop of the dev unit (systemd sets SERVICE_RESULT): report; the test data stays
    cleanup = pkgs.writeShellApplication {
      name = "legkyi-dev-cleanup";
      runtimeInputs = with pkgs; [coreutils];
      text = ''
        rm -f ${root}/info
        [ -e ${root}/restarting ] && exit 0 # a newer build takes over: "Dev up" is the news
        case "''${SERVICE_RESULT:-success}" in
          success) why="" ;;
          timeout) why=" (8-hour limit reached)" ;;
          *) why=" (it failed: ''${SERVICE_RESULT}, see journalctl -u ${unit})" ;;
        esac
        ${notify} -s "🧪 Dev down$why. The test data is kept." || true
      '';
    };

    # root half: program in, test database folder, start the transient unit, wait for /healthz
    start = pkgs.writeShellApplication {
      name = "legkyi-dev-start";
      runtimeInputs = with pkgs; [coreutils curl findutils gnugrep systemd];
      text = ''
        what=$1
        [[ "$what" =~ ^[A-Za-z0-9_./@-]+$ ]] || exit 2
        binary="$(mktemp)"
        trap 'rm -f "$binary"' EXIT
        head -c 256M >"$binary"
        [ -s "$binary" ] || exit 1
        if systemctl is-active --quiet ${unit}.service; then
          touch ${root}/restarting
          systemctl stop ${unit}.service || true
          rm -f ${root}/restarting
        fi
        systemctl reset-failed ${unit}.service 2>/dev/null || true

        install -d -m 0755 -o root -g root ${root} ${root}/app
        install -m 0755 -o root -g root "$binary" ${root}/app/legkyi
        # The old layout kept a copy of the live database in data/: never again, remove it.
        rm -rf ${root}/data
        rm -f ${root}/info
        fresh=""
        if [ ! -e ${data}/reports.db ]; then
          fresh=" (fresh test data)"
          install -d -m 0700 -o legkyi-dev -g legkyi-dev ${data}
          find ${data} -mindepth 1 -delete
          date '+%Y-%m-%d %H:%M' >${root}/test-data-since
        fi
        chown -R legkyi-dev:legkyi-dev ${data}

        systemd-run --quiet --unit=${unit} --collect \
          -p Description="Легкий звіт DEV ($what, test data)" \
          -p User=legkyi-dev -p Group=legkyi-dev -p WorkingDirectory=${data} \
          -p RuntimeMaxSec=8h -p ExecStopPost="+${lib.getExe cleanup}" \
          -p ProtectSystem=strict -p ReadWritePaths=${data} -p InaccessiblePaths=-${prod.dataDir} \
          -p ProtectHome=yes -p PrivateTmp=yes -p PrivateDevices=yes \
          -p NoNewPrivileges=yes -p UMask=0077 -p MemoryMax=1G -p TasksMax=256 \
          -E LEGKYI_DATA_DIR=${data} -E LEGKYI_TEST_DATA=1 -E HOST=127.0.0.1 -E PORT=${toString port} \
          -E TUNNEL_ENABLED=0 -E TUNNEL_TOKEN= -E PUBLIC_URL= -E AUTO_UPDATE=0 \
          -E TELEGRAM_BOT_TOKEN= -E TELEGRAM_CHAT_ID= \
          ${root}/app/legkyi

        for _ in $(seq 1 45); do
          sleep 2
          if curl -fsS --max-time 3 http://127.0.0.1:${toString port}/healthz 2>/dev/null | grep '"test_data":"1"' >/dev/null; then
            printf 'ref=%s\nstarted=%s\n' "$what" "$(date '+%Y-%m-%d %H:%M')" >${root}/info
            echo "DEV is up: ${url} on test data$fresh (stops by itself in 8 h; legkyi-dev-down to stop now)"
            ${notify} -d dev-up || true
            ${notify} -s "🧪 Dev up: $what on test data$fresh — ${url} (stops by itself in 8 h)" || true
            exit 0
          fi
          systemctl is-active --quiet ${unit}.service || break
        done
        journalctl -u ${unit}.service -n 30 --no-pager -o cat >&2 || true
        systemctl stop ${unit}.service 2>/dev/null || true
        echo "dev did not become healthy on test data (is $what a dev build with test mode?)" >&2
        exit 1
      '';
    };

    # user half: build the ref in its own worktree, then hand the program to legkyi-dev-start
    up = pkgs.writeShellApplication {
      name = "legkyi-dev-up";
      runtimeInputs = with pkgs; [go nodejs_22 curl git openssh bash coreutils gnugrep gnused]; # what scripts/build.sh needs (as legkyi-deploy)
      text = ''
        src=${lib.escapeShellArg prod.sourceDir}
        ref=dev
        while [ $# -gt 0 ]; do
          case "$1" in
            --ref) ref="''${2:?--ref needs a branch or commit}"; shift ;;
            -h|--help) echo "legkyi-dev-up [--ref REF]   (default dev)"; exit 0 ;;
            *) echo "unknown option $1" >&2; exit 2 ;;
          esac
          shift
        done
        if [ "$(id -u)" -eq 0 ]; then echo "Run legkyi-dev-up as your user (it builds from $src, sudo only to start)." >&2; exit 1; fi
        step="start"
        on_exit() {
          local rc=$?
          [ "$rc" -eq 0 ] || sudo ${notify} -k dev-up "❌ Dev up ($ref) failed at: $step. Production untouched." || true
        }
        trap on_exit EXIT
        step="git fetch"
        git -C "$src" fetch -q --prune origin
        commit="$(git -C "$src" rev-parse --verify -q "origin/$ref^{commit}" || git -C "$src" rev-parse --verify -q "$ref^{commit}")" \
          || { echo "no such branch or commit: $ref" >&2; exit 1; }
        short="$(git -C "$src" rev-parse --short "$commit")"
        step="dev check"
        git -C "$src" show "$commit:internal/config/dev.go" | grep 'const Dev = true' >/dev/null || exit 1
        step="isolated build"
        binary="$(mktemp)"
        # shellcheck disable=SC2024 # stdout belongs to the caller, never root
        git -C "$src" archive "$commit" | sudo "$(readlink -f /run/current-system/sw/bin/legkyi-isolated-build)" "$commit" "dev-$short" >"$binary"
        chmod 0700 "$binary"
        step="start (test data, health)"
        # shellcheck disable=SC2024 # the caller opens the artifact, never root
        sudo ${lib.getExe start} "$ref@$short" <"$binary"
        rm -f "$binary"
      '';
    };

    # A new commit on dev starts legkyi-dev-up, each commit once (a build that fails is not tried again and again).
    watch = pkgs.writeShellApplication {
      name = "legkyi-dev-watch";
      runtimeInputs = with pkgs; [git openssh coreutils systemd];
      text = ''
        src=${lib.escapeShellArg prod.sourceDir}
        seen=/var/lib/legkyi-dev-watch/seen
        # wait for a running dev build or production deploy: the next round picks the commit up
        busy="$(systemctl list-units --no-legend --plain --state=activating 'legkyi-dev-up.service' 'legkyi-deploy@*' 'legkyi-rollback.service')"
        [ -z "$busy" ] || exit 0
        git -C "$src" fetch -q origin +refs/heads/dev:refs/remotes/origin/dev
        commit="$(git -C "$src" rev-parse --verify -q refs/remotes/origin/dev)"
        [ "$(cat "$seen" 2>/dev/null || true)" != "$commit" ] || exit 0
        echo "$commit" >"$seen"
        echo "new commit on dev: $commit"
        /run/wrappers/bin/sudo -n ${pkgs.systemd}/bin/systemctl start --no-block legkyi-dev-up.service
      '';
    };

    down = pkgs.writeShellApplication {
      name = "legkyi-dev-down";
      runtimeInputs = with pkgs; [coreutils systemd];
      text = ''
        if [ "$(id -u)" -ne 0 ]; then exec sudo "$0" "$@"; fi
        if systemctl is-active --quiet ${unit}.service; then
          systemctl stop ${unit}.service # its ExecStopPost reports to Telegram
          echo "DEV stopped. The test data is kept (legkyi-dev-reset deletes it)."
        else
          rm -f ${root}/info
          echo "DEV was not running."
        fi
      '';
    };

    reset = pkgs.writeShellApplication {
      name = "legkyi-dev-reset";
      runtimeInputs = with pkgs; [coreutils findutils systemd];
      text = ''
        if [ "$(id -u)" -ne 0 ]; then exec sudo "$0" "$@"; fi
        if systemctl is-active --quiet ${unit}.service; then
          systemctl stop ${unit}.service
        fi
        find ${data} -mindepth 1 -delete 2>/dev/null || true
        rm -f ${root}/info ${root}/test-data-since
        echo "DEV stopped and its test data deleted. The next legkyi-dev-up creates fresh test data."
      '';
    };

    status = pkgs.writeShellApplication {
      name = "legkyi-dev-status";
      runtimeInputs = with pkgs; [coreutils systemd gnused];
      text = ''
        if systemctl is-active --quiet ${unit}.service; then
          echo "🧪 Dev running on 127.0.0.1:${toString port} — ${url}"
          sed 's/^ref=/build: /; s/^started=/started: /' ${root}/info 2>/dev/null || true
          echo "stops by itself 8 h after the start"
        else
          echo "🧪 Dev not running"
        fi
        if [ -e ${root}/test-data-since ]; then
          echo "test data since: $(cat ${root}/test-data-since) (legkyi-dev-reset starts it over)"
        else
          echo "test data: none yet (the next legkyi-dev-up creates it)"
        fi
      '';
    };
  in {
    options.my.legkyi-dev = {
      enable = lib.mkEnableOption "Legkyi DEV tooling (legkyi-dev-up/down/reset and bot buttons: by hand, on test data only)";
      autoUpdate = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Build and start dev on every new commit of the dev branch (it still stops by itself after 8 hours).";
      };
      url = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "The dev's public address, for the messages (the tunnel hostname dev.<domain>). Empty: the local port.";
      };
    };
    config = lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = config.my.legkyi.enable;
          message = "my.legkyi-dev needs my.legkyi (it builds from its checkout and is reached through its tunnel).";
        }
      ];
      security.sudo.extraRules = [
        {
          users = [prod.deployUser];
          commands =
            map (command: {
              inherit command;
              options = ["NOPASSWD"];
            }) [
              (lib.getExe start)
              "${pkgs.systemd}/bin/systemctl start --no-block legkyi-dev-up.service"
            ];
        }
      ];
      users = {
        users.legkyi-dev = {
          isSystemUser = true;
          group = "legkyi-dev";
          home = data;
          description = "Легкий звіт DEV (test data only)";
        };
        groups.legkyi-dev = {};
      };
      environment.systemPackages = [up down reset status];
      systemd = {
        tmpfiles.rules = ["d ${root} 0755 root root - -"];
        services = {
          # the bot's 🧪 Dev up / 🛑 Dev down (owner only, after a confirmation); they report to Telegram themselves
          legkyi-dev-up = {
            description = "Легкий звіт: start the DEV (dev) on test data";
            after = ["network-online.target"];
            wants = ["network-online.target"];
            environment.HOME = "/home/${prod.deployUser}";
            path = ["/run/wrappers"]; # sudo for the root half
            unitConfig.CollectMode = "inactive-or-failed"; # reports its own failures; no lasting "failed units" alert
            serviceConfig = {
              Type = "oneshot";
              User = prod.deployUser;
              ExecStart = lib.getExe up;
              TimeoutStartSec = "30min";
            };
          };
          legkyi-dev-watch = lib.mkIf cfg.autoUpdate {
            description = "Легкий звіт: start the DEV when the dev branch has a new commit";
            after = ["network-online.target"];
            wants = ["network-online.target"];
            environment.HOME = "/home/${prod.deployUser}";
            serviceConfig = {
              Type = "oneshot";
              User = prod.deployUser;
              StateDirectory = "legkyi-dev-watch";
              ExecStart = lib.getExe watch;
              TimeoutStartSec = "2min";
            };
          };
          legkyi-dev-down = {
            description = "Легкий звіт: stop the DEV (its test data stays)";
            serviceConfig = {
              Type = "oneshot";
              ExecStart = lib.getExe down;
            };
          };
        };
        timers.legkyi-dev-watch = lib.mkIf cfg.autoUpdate {
          wantedBy = ["timers.target"];
          timerConfig = {
            OnBootSec = "10min";
            OnUnitInactiveSec = "5min";
          };
        };
      };
    };
  };
}
