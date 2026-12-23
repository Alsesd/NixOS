# Легкий звіт (EasyMourningReport) as a hardened system service.
#
# NixOS owns the service, user and sandbox; the program itself moves at its own pace (no nixos-rebuild per
# release). The road to production is described in the repository's docs/deployment.md:
#   legkyi-deploy --latest         newest Soup.V* tag on origin/main (built in a separate worktree, stamped with the tag)
#   legkyi-deploy --tag TAG        that tag; refused unless it is on origin/main
#   legkyi-deploy --emergency --ref BRANCH   a commit not on main; a daily Telegram reminder until it is merged
#   legkyi-deploy                  the checkout ~/EasyMourningReport as it is (local work, marked -dirty)
#   legkyi-deploy --binary FILE    a program built elsewhere
#   legkyi-rollback [ID]           back to the previous build (or ID); legkyi-builds lists them
# Every deploy: staging check (the new program must start on a copy of the live database), a verified database
# copy (deploy-backups/) and an off-site R2 snapshot, then an atomic switch: app/current is swapped with a rename,
# the service restarts, and if /healthz is not ok within a minute the previous build is put back. Newest 5 builds
# are kept. The Telegram bot offers 🚀 Deploy / ↩️ Rollback to the owner's chat, with a confirmation.
#
# Everything lives in /var/lib/legkyi (0700, user legkyi):
#   app/<id>/legkyi, app/current  the builds (root-owned: the service cannot modify its own program)
#   .env                          settings (TUNNEL_TOKEN, PUBLIC_URL, ...), read from the working directory
#   reports.db (+wal/shm)         the database    secret.key, vapid.key   session / push keys
#   backups/  logs/  tunnel/      verified backups, warnings log, extracted cloudflared
# Logs: journalctl -u legkyi (or legkyi-logs).
_: {
  flake.nixosModules.legkyi = {
    config,
    lib,
    pkgs,
    vars,
    ...
  }: let
    cfg = config.services.legkyi;
    dir = cfg.dataDir;
    notify = "/run/current-system/sw/bin/telegram-notify";

    prestart = pkgs.writeShellApplication {
      name = "legkyi-prestart";
      runtimeInputs = with pkgs; [coreutils findutils];
      text = ''
        # files restored or copied in by hand become the service's again; app/ stays root's
        # (the folder too: a restore copied from a root-owned kit used to leave it root's, and the service could not enter)
        chown legkyi:legkyi ${dir}
        chmod 0700 ${dir}
        find ${dir} -mindepth 1 -path ${dir}/app -prune -o -exec chown -h legkyi:legkyi {} +
        if [ ! -x ${dir}/app/current/legkyi ]; then
          echo "No program deployed in ${dir}/app/current: run legkyi-deploy" >&2
          exit 1
        fi
      '';
    };

    # shared by deploy and rollback (runs as root)
    activate = ''
      app=${dir}/app
      # one deploy, rollback or restore at a time (released when this script ends)
      exec 9>/run/legkyi-deploy.lock
      if ! flock -n 9; then
        echo "Another deploy, rollback or restore is running; try again when it has finished." >&2
        ${notify} "❌ ''${0##*/}: another deploy, rollback or restore is still running; nothing was done"
        exit 1
      fi
      health() {
        for _ in $(seq 1 30); do
          sleep 2
          if systemctl is-active --quiet legkyi.service \
            && curl -fsS --max-time 3 http://127.0.0.1:${toString cfg.port}/healthz 2>/dev/null | grep -q '"ok"'; then
            return 0
          fi
        done
        return 1
      }
      # switch ID: point app/current at ID atomically, restart, verify; put PREV back on failure
      switch() {
        local id=$1 prev
        prev="$(readlink "$app/current" 2>/dev/null || true)"
        ln -sfn "$id" "$app/.current.new" || return 1
        mv -T "$app/.current.new" "$app/current" || return 1
        echo "Restarting legkyi on $id ..."
        # a failed restart job (pre-start failure, or cancelled by another restart) must reach the rollback below
        systemctl restart legkyi.service || true
        if health; then
          echo "OK: $id is live"
          ${notify} -d deploy # an older failure is settled
          ${notify} -s "🚀 Deployed $id (was ''${prev:-none})"
          return 0
        fi
        echo "FAILED: $id did not become healthy" >&2
        journalctl -u legkyi.service -n 30 --no-pager -o cat >&2 || true
        if [ -n "$prev" ] && [ -x "$app/$prev/legkyi" ]; then
          ln -sfn "$prev" "$app/.current.new"
          mv -T "$app/.current.new" "$app/current"
          systemctl restart legkyi.service || true
          if health; then
            echo "Rolled back to $prev" >&2
            ${notify} -k deploy "⚠️ Deploy of $id failed health checks; rolled back to $prev"
          else
            ${notify} -k deploy "🚨 Deploy of $id failed AND rollback to $prev is unhealthy"
          fi
        else
          ${notify} -k deploy "🚨 Deploy of $id failed and there is no previous build"
        fi
        return 1
      }
    '';

    # user half of the deploy: pick the commit, build it in a separate worktree (never touching the checkout you
    # work in), then hand the program to legkyi-install. Any failure is reported to Telegram with its step.
    deploy = pkgs.writeShellApplication {
      name = "legkyi-deploy";
      # sudo comes from PATH: the setuid wrapper in /run/wrappers/bin
      runtimeInputs = with pkgs; [go nodejs_22 curl git openssh bash coreutils gnugrep gnused systemd util-linux];
      text = ''
        src=${lib.escapeShellArg cfg.sourceDir}
        usage="legkyi-deploy [--latest | --tag TAG | --emergency --ref REF | --binary FILE] [--pull]
          --latest            newest Soup.V* tag on origin/main (CI tags green merges)
          --tag TAG           that tag (refused unless it is on origin/main)
          --emergency --ref R a branch or commit not on main (Telegram reminds daily until it is merged)
          --binary FILE       a program built elsewhere
          (none)              the checkout in $src as it is, local changes included (--pull: git pull --ff-only first)"
        binary="" pull=false latest=false tag="" ref="" emergency=false
        while [ $# -gt 0 ]; do
          case "$1" in
            --latest) latest=true ;;
            --tag) tag="''${2:?--tag needs a tag}"; shift ;;
            --ref) ref="''${2:?--ref needs a branch or commit}"; shift ;;
            --emergency) emergency=true ;;
            --pull) pull=true ;;
            --binary) binary="$(realpath "''${2:?--binary needs a file}")"; shift ;;
            -h|--help) echo "$usage"; exit 0 ;;
            *) echo "unknown option $1" >&2; echo "$usage" >&2; exit 2 ;;
          esac
          shift
        done
        if [ -n "$ref" ] && ! $emergency; then echo "--ref deploys a commit that is not on main: add --emergency" >&2; exit 2; fi

        if [ "$(id -u)" -eq 0 ] && [ -z "$binary" ]; then
          echo "Run legkyi-deploy as your user (it builds in $src and uses sudo only to install)." >&2
          exit 1
        fi
        as_root() { if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi; }
        live() { as_root readlink ${dir}/app/current 2>/dev/null || echo none; }
        step="start" what="the checkout" before=""
        on_exit() {
          local rc=$? now state="nothing changed on the server"
          [ "$rc" -eq 0 ] && return
          if [ -n "$before" ]; then
            now="$(live)"
            if [ "$now" = "$before" ]; then state="the build in place is still $now"; else state="the build in place is now $now, before it was $before"; fi
          fi
          as_root ${notify} -k deploy "❌ Deploy of $what failed at: $step ($state)" || true
        }
        trap on_exit EXIT

        commit="" version=""
        if [ -n "$binary" ]; then
          rev="bin-$(sha256sum "$binary" | cut -c1-8)"
          what="$binary"
        elif $latest || [ -n "$tag" ] || [ -n "$ref" ]; then
          step="git fetch"
          git -C "$src" fetch -q --tags --force --prune origin
          if $latest; then
            tag="$(git -C "$src" tag -l 'Soup.V*' --merged origin/main --sort=-v:refname | head -n1)"
            [ -n "$tag" ] || { echo "no Soup.V* tag on origin/main yet: CI tags a green merge (docs/deployment.md)" >&2; exit 1; }
          fi
          if [ -n "$tag" ]; then
            commit="$(git -C "$src" rev-parse --verify -q "refs/tags/$tag^{commit}")" || { echo "no such tag: $tag" >&2; exit 1; }
            version="$tag" what="$tag"
          else
            commit="$(git -C "$src" rev-parse --verify -q "origin/$ref^{commit}" || git -C "$src" rev-parse --verify -q "$ref^{commit}")" \
              || { echo "no such branch or commit: $ref" >&2; exit 1; }
            version="" what="$ref"
          fi
          step="main check"
          if ! git -C "$src" merge-base --is-ancestor "$commit" origin/main; then
            if ! $emergency; then
              echo "$what ($commit) is not on origin/main: merge it first, or use --emergency --ref" >&2
              exit 1
            fi
            as_root ${notify} -k deploy "⚠️ Emergency deploy of $what: it is not on main yet" || true
          fi
          short="$(git -C "$src" rev-parse --short "$commit")"
          if [ -z "$version" ]; then
            # a branch or commit: "main-<sha>" when it is on main, else "emergency-<sha>"
            if git -C "$src" merge-base --is-ancestor "$commit" origin/main; then version="main-$short"; else version="emergency-$short"; fi
            rev="$version"
          else
            rev="$version-$short"
          fi
          step="build (is another deploy building?)"
          mkdir -p "$HOME/.cache/legkyi-build"
          exec 8>"$HOME/.cache/legkyi-build/deploy.lock" # the worktree is shared: one build at a time, held until the install is done
          flock -n 8 || { echo "another legkyi-deploy is still building" >&2; exit 1; }
          step="build"
          wt="$HOME/.cache/legkyi-build/worktree"
          if [ -e "$wt/.git" ]; then
            git -C "$wt" checkout -q --detach -f "$commit"
            git -C "$wt" clean -fdq # keeps ignored files: node_modules, the cloudflared download
          else
            rm -rf "$wt"
            mkdir -p "$(dirname "$wt")"
            git -C "$src" worktree prune
            git -C "$src" worktree add -q --detach "$wt" "$commit"
          fi
          echo "== building $what ($commit) in $wt"
          (cd "$wt" && LEGKYI_VERSION="$version" GOTOOLCHAIN=local bash scripts/build.sh)
          binary="$wt/dist/legkyi"
        else
          step="build"
          git -C "$src" rev-parse --git-dir >/dev/null
          if $pull; then git -C "$src" pull --ff-only; fi
          echo "== building $src"
          (cd "$src" && GOTOOLCHAIN=local bash scripts/build.sh)
          binary="$src/dist/legkyi"
          commit="$(git -C "$src" rev-parse HEAD)"
          rev="$(git -C "$src" rev-parse --short HEAD)"
          [ -n "$(git -C "$src" status --porcelain --untracked-files=no)" ] && rev="$rev-dirty"
          what="the checkout ($rev)"
        fi
        [ -x "$binary" ] || { echo "not an executable: $binary" >&2; exit 1; }
        id="$(date +%Y%m%d-%H%M%S)-$rev"

        before="$(live)"
        step="install (staging check, backups, switch)"
        as_root ${lib.getExe install} "$binary" "$id" "$commit"
      '';
    };

    # root half of the deploy:
    #  1. staging check: the new program starts on a copy of the live database (tunnel, updates off) and must
    #     answer /healthz; it runs any schema change on the copy first
    #  2. backups: a verified copy of the database (deploy-backups/, newest 5) and an off-site R2 snapshot
    #  3. copy in, switch, verify, roll back on failure; keep the newest 5 builds
    install = pkgs.writeShellApplication {
      name = "legkyi-install";
      runtimeInputs = with pkgs; [coreutils curl gnugrep systemd findutils sqlite util-linux];
      text = ''
        ${activate}
        binary=$1 id=$2 commit=''${3:-}

        if [ -z "''${LEGKYI_SKIP_STAGING:-}" ] && [ -e ${dir}/reports.db ]; then
          echo "== staging check"
          # a killed deploy (power loss, SIGKILL) could not delete its copy of the live data: do it now (we hold the lock)
          systemctl stop legkyi-staging.service 2>/dev/null || true
          rm -rf /var/lib/legkyi-staging.*
          st="$(mktemp -d /var/lib/legkyi-staging.XXXXXX)"
          cleanup() { systemctl stop legkyi-staging.service 2>/dev/null || true; rm -rf "$st"; }
          trap cleanup EXIT
          sqlite3 ${dir}/reports.db ".backup '$st/reports.db'"
          install -m 0755 "$binary" "$st/legkyi"
          chown -R legkyi:legkyi "$st"
          systemctl reset-failed legkyi-staging.service 2>/dev/null || true
          systemd-run --quiet --unit=legkyi-staging --collect \
            -p User=legkyi -p Group=legkyi -p WorkingDirectory="$st" -p ProtectSystem=strict -p ReadWritePaths="$st" \
            -p ProtectHome=yes -p PrivateTmp=yes -p NoNewPrivileges=yes -p MemoryMax=1G \
            -E LEGKYI_DATA_DIR="$st" -E HOST=127.0.0.1 -E PORT=${toString (cfg.port + 10000)} \
            -E TUNNEL_ENABLED=0 -E TUNNEL_TOKEN= -E PUBLIC_URL= -E AUTO_UPDATE=0 -E REMINDER_AT=off \
            -p IPAddressDeny=any -p IPAddressAllow=localhost \
            "$st/legkyi"
          ok=false
          for _ in $(seq 1 45); do
            sleep 2
            if curl -fsS --max-time 3 http://127.0.0.1:${toString (cfg.port + 10000)}/healthz 2>/dev/null | grep -q '"ok"'; then ok=true; break; fi
            systemctl is-active --quiet legkyi-staging.service || break
          done
          if ! $ok; then
            journalctl -u legkyi-staging.service -n 30 --no-pager -o cat >&2 || true
            ${notify} -k deploy "❌ Deploy of $id stopped: the staging check failed (it does not start on a copy of the live data). Production untouched."
            exit 1
          fi
          echo "staging: healthy"
          cleanup
          trap - EXIT
        fi

        echo "== backups"
        install -d -m 0700 -o legkyi -g legkyi ${dir}/deploy-backups
        if [ -e ${dir}/reports.db ]; then
          b=${dir}/deploy-backups/before-$id.db
          sqlite3 ${dir}/reports.db ".backup '$b'"
          [ "$(sqlite3 "$b" 'PRAGMA integrity_check;')" = ok ] || { ${notify} -k deploy "❌ Deploy of $id stopped: the pre-deploy database copy failed its integrity check"; exit 1; }
          chown legkyi:legkyi "$b"
          find ${dir}/deploy-backups -maxdepth 1 -name 'before-*.db' -printf '%f\n' | sort -r | tail -n +6 \
            | while read -r old; do rm -f "${dir}/deploy-backups/$old"; done
        fi
        if [ -z "''${LEGKYI_SKIP_OFFSITE:-}" ] && systemctl cat restic-backups-legkyi.service >/dev/null 2>&1 \
          && [ -e /etc/legkyi-backup/repository ]; then
          if ! systemctl start restic-backups-legkyi.service; then
            ${notify} -k deploy "❌ Deploy of $id stopped: the off-site backup before it failed (LEGKYI_SKIP_OFFSITE=1 to deploy anyway)"
            exit 1
          fi
        fi

        install -d -m 0755 -o root -g root "$app" "$app/$id"
        install -m 0755 -o root -g root "$binary" "$app/$id/legkyi"
        printf 'commit=%s\nbuilt=%s\n' "$commit" "$(date -Is)" >"$app/$id/BUILD"
        if ! switch "$id"; then
          # back on the previous build: drop the failed one, or the next rollback would offer it as "previous"
          live="$(readlink "$app/current")"
          [ "$live" = "$id" ] || rm -rf "''${app:?}/$id"
          exit 1
        fi
        # keep the newest 5 builds, never the live one
        live="$(readlink "$app/current")"
        find "$app" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -r | tail -n +6 | while read -r old; do
          [ "$old" = "$live" ] || rm -rf "''${app:?}/$old"
        done
      '';
    };

    # what the bot needs to offer a deploy (runs as the deploy user every 15 min and on demand): newest tag on main,
    # the live build, what changed in between; reminds daily while the live build is not on main
    releaseInfo = pkgs.writeShellApplication {
      name = "legkyi-release-info";
      runtimeInputs = with pkgs; [git openssh coreutils gnugrep gnused];
      text = ''
        src=${lib.escapeShellArg cfg.sourceDir}
        out=/var/lib/legkyi-release
        git -C "$src" fetch -q --tags --force --prune origin
        latest="$(git -C "$src" tag -l 'Soup.V*' --merged origin/main --sort=-v:refname | head -n1)"
        latest_commit=""; [ -n "$latest" ] && latest_commit="$(git -C "$src" rev-parse "refs/tags/$latest^{commit}")"
        live="$(sudo -n readlink ${dir}/app/current 2>/dev/null || true)"
        live_commit="$(sudo -n sed -n 's/^commit=//p' "${dir}/app/$live/BUILD" 2>/dev/null || true)"
        if [ -z "$live_commit" ]; then # builds from before BUILD files: the commit is the last hex part of the id
          h="$(grep -oE '[0-9a-f]{7,40}' <<<"''${live%-dirty}" | tail -n1 || true)"
          [ -n "$h" ] && live_commit="$(git -C "$src" rev-parse --verify -q "$h^{commit}" || true)"
        fi
        on_main=unknown
        if [ -n "$live_commit" ]; then
          if git -C "$src" merge-base --is-ancestor "$live_commit" origin/main; then on_main=yes; else on_main=no; fi
        fi
        changes=""
        if [ -n "$latest_commit" ] && [ -n "$live_commit" ] && [ "$latest_commit" != "$live_commit" ]; then
          changes="$(git -C "$src" log --no-merges --format='• %s' "$live_commit..$latest_commit" | head -n 15)"
        fi
        {
          echo "latest=$latest"
          echo "latest_commit=$latest_commit"
          echo "live=$live"
          echo "live_commit=$live_commit"
          echo "on_main=$on_main"
          older=no # the newest tag is behind the live build (live came from a branch or a later commit)
          [ -n "$latest_commit" ] && [ -n "$live_commit" ] && [ "$latest_commit" != "$live_commit" ] \
            && git -C "$src" merge-base --is-ancestor "$latest_commit" "$live_commit" && older=yes
          echo "older=$older"
        } >"$out/info.tmp"
        printf '%s\n' "$changes" >"$out/changes.tmp"
        mv "$out/info.tmp" "$out/info"
        mv "$out/changes.tmp" "$out/changes"

        # a new release is news once
        if [ -n "$latest_commit" ] && [ "$latest_commit" != "$live_commit" ] && ! grep -qx 'older=yes' "$out/info" \
          && [ "$(cat "$out/announced" 2>/dev/null || true)" != "$latest" ]; then
          sudo -n ${notify} -s "🆕 $latest is ready to deploy" || true
          echo "$latest" >"$out/announced"
        fi

        # a live build that is not on main (an emergency deploy) is a debt: remind once a day
        if [ "$on_main" = no ]; then
          if [ ! -e "$out/reminded" ] || [ $(($(date +%s) - $(stat -c %Y "$out/reminded"))) -gt 79200 ]; then
            sudo -n ${notify} -k not-on-main "⚠️ The live build $live is not on main: open a pull request and merge it, then deploy a tag." || true
            touch "$out/reminded"
          fi
        else
          if [ -e "$out/reminded" ]; then sudo -n ${notify} -d not-on-main || true; fi
          rm -f "$out/reminded"
        fi
      '';
    };

    rollback = pkgs.writeShellApplication {
      name = "legkyi-rollback";
      runtimeInputs = with pkgs; [coreutils curl gnugrep systemd findutils util-linux];
      text = ''
        if [ "$(id -u)" -ne 0 ]; then exec sudo "$0" "$@"; fi
        ${activate}
        live="$(readlink "$app/current")"
        if [ $# -gt 0 ]; then
          target=$1
        else
          target="$(find "$app" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -r | grep -A1 -x -F "$live" | sed -n 2p)"
        fi
        if [ -z "$target" ] || [ ! -x "$app/$target/legkyi" ]; then
          echo "No build to roll back to (live: $live). Builds:" >&2
          ls -1 "$app" >&2
          ${notify} -k deploy "↩️ Rollback: there is no older build to go back to (live: $live)"
          exit 1
        fi
        switch "$target"
      '';
    };

    builds = pkgs.writeShellApplication {
      name = "legkyi-builds";
      runtimeInputs = with pkgs; [coreutils gnugrep];
      text = ''
        live="$(sudo readlink ${dir}/app/current)"
        sudo ls -1r ${dir}/app | grep -v '^current$' | while read -r b; do
          if [ "$b" = "$live" ]; then echo "* $b (live)"; else echo "  $b"; fi
        done
      '';
    };
  in {
    options.services.legkyi = {
      dataDir = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/legkyi";
        description = "Data folder and working directory (0700, owned by the legkyi user).";
      };
      sourceDir = lib.mkOption {
        type = lib.types.str;
        default = "/home/${vars.username}/EasyMourningReport";
        description = "Git checkout that legkyi-deploy builds.";
      };
      deployUser = lib.mkOption {
        type = lib.types.str;
        default = vars.username;
        description = "Owner of sourceDir: builds run as this user (it needs passwordless sudo for the install half).";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 8000;
        description = "Local port; the server only listens on 127.0.0.1, the public way in is the Cloudflare Tunnel.";
      };
    };
    options.my.legkyi.enable = lib.mkEnableOption "Legkyi (EasyMourningReport) service and deploy tooling";
    config = lib.mkIf config.my.legkyi.enable {
      # Telegram alert credentials live in the app's .env (TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID)
      services.telegram-notify.envFile = lib.mkDefault "${dir}/.env";

      users = {
        users.legkyi = {
          isSystemUser = true;
          group = "legkyi";
          home = dir;
          description = "Легкий звіт service";
        };
        groups.legkyi = {};
      };

      environment.systemPackages = [
        deploy
        rollback
        builds
        releaseInfo
        (pkgs.writeShellApplication {
          # root shell (or COMMAND) inside the data folder; ownership goes back to legkyi on the next start
          name = "legkyi-dir";
          text = ''
            if [ "$#" -eq 0 ]; then
              echo "Root shell in ${dir}. Data file edits take effect after: sudo systemctl restart legkyi"
              exec sudo sh -c "cd ${dir} && exec /run/current-system/sw/bin/fish"
            fi
            # shellcheck disable=SC2016 # expanded by the inner sh
            exec sudo sh -c 'cd "$0" && exec "$@"' ${dir} "$@"
          '';
        })
        (pkgs.writeShellApplication {
          name = "legkyi-logs";
          runtimeInputs = [pkgs.systemd];
          text = ''exec journalctl -u legkyi.service -u legkyi-monitor.service "''${@:--f}"'';
        })
      ];

      systemd = {
        tmpfiles.rules = [
          "d ${dir} 0700 legkyi legkyi - -"
          "d ${dir}/app 0755 root root - -"
          "R! /var/lib/legkyi-staging.* - - - - -" # at boot: a staging copy of the live data left by a crash
        ];

        # The whole app as one unit: started at boot; `systemctl restart|stop legkyi.target` acts on the
        # server, the Telegram bot, the health-check and daily-report timers together.
        targets.legkyi = {
          description = "Легкий звіт: server, Telegram bot, monitoring";
          wantedBy = ["multi-user.target"];
          wants = ["network-online.target"];
          after = ["network-online.target"];
        };

        services = {
          legkyi = {
            description = "Легкий звіт (EasyMourningReport)";
            wantedBy = ["legkyi.target"];
            partOf = ["legkyi.target"];
            wants = ["network-online.target"];
            after = ["network-online.target" "nss-lookup.target"];
            onFailure = ["notify-failure@%n.service"];

            environment = {
              LEGKYI_DATA_DIR = dir;
              HOST = "127.0.0.1";
              PORT = toString cfg.port;
              AUTO_UPDATE = "0"; # deploys go through legkyi-deploy only
            };

            # Never give up: back off from 2 s to 2 min between restarts. Downtime alerts come from legkyi-monitor.
            startLimitIntervalSec = 0;

            serviceConfig = {
              Type = "simple";
              User = "legkyi";
              Group = "legkyi";
              WorkingDirectory = dir;
              ExecStartPre = "+${lib.getExe prestart}"; # + = as root
              ExecStart = "${dir}/app/current/legkyi";
              StandardInput = "null";

              Restart = "always";
              RestartSec = "2s";
              RestartSteps = 10;
              RestartMaxDelaySec = "2min";

              # Graceful stop: SIGTERM to the program only; it stops cloudflared itself and takes a final
              # backup. Whatever is left after the timeout is killed.
              KillMode = "mixed";
              TimeoutStopSec = "90s";

              LimitNOFILE = 65536;
              OOMScoreAdjust = -500; # the OOM killer should pick almost anything else first
              MemoryHigh = "2G";
              MemoryMax = "3G";
              TasksMax = 512;

              # ---- sandbox
              UMask = "0077";
              NoNewPrivileges = true;
              CapabilityBoundingSet = "";
              AmbientCapabilities = "";
              ProtectSystem = "strict";
              ReadWritePaths = [dir];
              ReadOnlyPaths = ["${dir}/app"];
              ProtectHome = true;
              PrivateTmp = true;
              PrivateDevices = true;
              PrivateUsers = true;
              ProtectKernelTunables = true;
              ProtectKernelModules = true;
              ProtectKernelLogs = true;
              ProtectControlGroups = true;
              ProtectClock = true;
              ProtectHostname = true;
              ProtectProc = "invisible";
              RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
              RestrictNamespaces = true;
              RestrictRealtime = true;
              RestrictSUIDSGID = true;
              LockPersonality = true;
              MemoryDenyWriteExecute = true;
              RemoveIPC = true;
              SystemCallArchitectures = "native";
              SystemCallFilter = ["@system-service" "~@privileged"];
              SystemCallErrorNumber = "EPERM";
            };
          };

          # the bot's 🚀 Deploy (owner only, after a confirmation): systemctl start legkyi-deploy@Soup.V6.6
          "legkyi-deploy@" = {
            description = "Легкий звіт: deploy tag %i";
            after = ["network-online.target"];
            wants = ["network-online.target"];
            environment.HOME = "/home/${cfg.deployUser}";
            path = ["/run/wrappers"]; # sudo for the root half
            # it reports its own failures; a unit left "failed" would keep the monitor alerting after the next good deploy
            unitConfig.CollectMode = "inactive-or-failed";
            serviceConfig = {
              Type = "oneshot";
              User = cfg.deployUser;
              ExecStart = "${lib.getExe deploy} --tag %i";
              TimeoutStartSec = "40min";
            };
          };
          # the bot's ↩️ Rollback (owner only, after a confirmation): back to the previous build
          legkyi-rollback = {
            description = "Легкий звіт: roll back to the previous build";
            unitConfig.CollectMode = "inactive-or-failed"; # reports its own failures, as legkyi-deploy@
            serviceConfig = {
              Type = "oneshot";
              ExecStart = lib.getExe rollback;
            };
          };
          legkyi-release-info = {
            description = "Легкий звіт: newest release tag vs the live build (for the bot)";
            after = ["network-online.target"];
            wants = ["network-online.target"];
            path = ["/run/wrappers"];
            serviceConfig = {
              Type = "oneshot";
              User = cfg.deployUser;
              StateDirectory = "legkyi-release";
              ExecStart = lib.getExe releaseInfo;
              TimeoutStartSec = "2min";
            };
          };
        };

        timers.legkyi-release-info = {
          wantedBy = ["legkyi.target"];
          partOf = ["legkyi.target"];
          timerConfig = {
            OnBootSec = "5min";
            OnUnitInactiveSec = "15min";
          };
        };
      };
    };
  };
}
