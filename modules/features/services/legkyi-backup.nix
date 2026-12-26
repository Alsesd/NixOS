# Off-server backups of Легкий звіт to Cloudflare R2: a self-contained "restore kit" that can rebuild the app anywhere.
#
# Kit (made fresh by legkyi-backup-stage in /var/lib/legkyi-backup/kit):
#   data/reports.db                consistent online copy of the live DB (sqlite .backup, integrity-checked)
#   data/.env, secret.key, vapid.key, .tunnel-*, tunnel/token   settings (tunnel + Telegram tokens), session/push keys
#   app/legkyi, app/BUILD          the program that was live, and its build id
#   backup-config/                 R2 repository + access keys (NOT the restic password: you keep that)
#   RESTORE.md, MANIFEST           how to restore; what is in this kit
#
# Every 5 minutes, when something changed (and at least once an hour), the kit goes to Cloudflare R2 with restic
# (encrypted with YOUR password before it leaves the server, deduplicated); kept: the last 24, 48 hourly, 30 daily, 12 weekly, 24 monthly snapshots. Set up once with `sudo legkyi-backup-setup`.
#   sudo legkyi-backup-snapshots          list snapshots
#   sudo legkyi-backup-fetch [SNAPSHOT]   download a kit (to copy elsewhere, e.g. your desktop)
#
# Every Sunday night legkyi-restore-drill proves that the newest snapshot can really be restored (see below); by hand:
#   sudo legkyi-restore-drill             production is not touched; the result goes to Telegram
#
# Restore: sudo legkyi-restore r2 [SNAPSHOT]  (or a downloaded kit: sudo legkyi-restore /path/to/kit[.tar.gz])
_: {
  flake.nixosModules.legkyi-backup = {
    config,
    lib,
    pkgs,
    ...
  }: let
    app = config.services.legkyi;
    data = app.dataDir;
    conf = "/etc/legkyi-backup"; # password, repository, r2.env (root 0600), written by legkyi-backup-setup
    state = "/var/lib/legkyi-backup";
    kit = "${state}/kit";
    notify = "/run/current-system/sw/bin/telegram-notify";

    restoreDoc = pkgs.writeText "RESTORE.md" ''
      # Легкий звіт restore kit

      This folder is a complete copy of the app: database, settings (.env with the tunnel and Telegram
      tokens), session and push keys, and the program that was running.

      ## Restore from Cloudflare R2 (the VPS, or a new server)

      1. Install NixOS with the `vps-emr` configuration from the NixOS flake (it brings the legkyi
         service, monitoring, bot and backup tools).
      2. `sudo legkyi-backup-setup`: the SAME R2 values (account, bucket, keys) and the SAME restic
         password. It finds the existing repository instead of creating a new one.
      3. `sudo legkyi-backup-snapshots` lists the snapshots; `sudo legkyi-restore r2` takes the latest,
         `sudo legkyi-restore r2 <snapshot-id>` a given one. First provision the exact verified contract-v1 executable.
         Before starting, obtain explicit approval for the recovery point and reconcile later writes.
         Pre-start failures compensate. After startup retain both sets under /var/lib/legkyi-backup/restore.* and reconcile.

      A kit downloaded with `sudo legkyi-backup-fetch` restores the same way: `sudo legkyi-restore /path/to/kit`.

      ## Without NixOS (anywhere, e.g. a laptop for a quick look)

      Put app/legkyi and everything in data/ into one folder and run `./legkyi`
      (Linux x86-64). Turn the tunnel off first, or the public address moves to this copy: delete
      .tunnel-enabled and start it as `TUNNEL_ENABLED=0 TUNNEL_TOKEN= PORT=8099 ./legkyi`.
    '';

    stage = pkgs.writeShellApplication {
      name = "legkyi-backup-stage";
      runtimeInputs = with pkgs; [sqlite coreutils findutils gnugrep util-linux];
      text = ''
        exec 7>/run/legkyi-snapshot.lock
        flock -w 120 7
        [ ! -e ${state}/restore-pending ] || exit 1
        # build a fresh kit in ${kit} (atomic: a new folder, then a rename)
        umask 077
        mkdir -p ${state}
        find ${state} -mindepth 1 -maxdepth 1 -name '.kit.*' -mmin +120 -exec rm -rf {} + # left by a killed run
        new="$(mktemp -d ${state}/.kit.XXXXXX)"
        trap 'rm -rf "$new"' EXIT
        mkdir -p "$new/data" "$new/app" "$new/backup-config"

        sqlite3 ${data}/reports.db ".backup '$new/data/reports.db'"
        check="$(sqlite3 "$new/data/reports.db" 'PRAGMA integrity_check;')"
        if [ "$check" != ok ]; then echo "database copy failed the integrity check: $check" >&2; exit 1; fi

        for f in .env secret.key vapid.key .tunnel-enabled .tunnel-default-applied; do
          [ -e "${data}/$f" ] && cp -p "${data}/$f" "$new/data/$f"
        done
        # a tunnel token saved on the admin page (instead of TUNNEL_TOKEN in .env)
        if [ -e ${data}/tunnel/token ]; then
          mkdir "$new/data/tunnel"
          cp -p ${data}/tunnel/token "$new/data/tunnel/token"
        fi
        build="$(readlink ${data}/app/current || true)"
        if [ -n "$build" ] && [ -x "${data}/app/$build/legkyi" ]; then
          cp -p "${data}/app/$build/legkyi" "$new/app/legkyi"
          echo "$build" > "$new/app/BUILD"
        fi
        for f in repository r2.env; do
          [ -e "${conf}/$f" ] && cp -p "${conf}/$f" "$new/backup-config/$f"
        done
        install -m 0600 ${restoreDoc} "$new/RESTORE.md"
        {
          echo "created: $(date -Is)"
          echo "host: ${config.networking.hostName}"
          echo "build: ''${build:-none}"
          echo "db_sha256: $(sha256sum "$new/data/reports.db" | cut -d' ' -f1)"
          echo "db_bytes: $(stat -c %s "$new/data/reports.db")"
        } > "$new/MANIFEST"

        # Fingerprint the captured bytes, never the earlier due probe.
        {
          sha256sum <"$new/data/reports.db"
          echo "$build"
          for f in .env secret.key vapid.key .tunnel-enabled .tunnel-default-applied tunnel/token; do
            if [ -e "$new/data/$f" ]; then echo "$f"; sha256sum <"$new/data/$f"; fi
          done
          for f in repository r2.env; do
            if [ -e "$new/backup-config/$f" ]; then echo "$f"; sha256sum <"$new/backup-config/$f"; fi
          done
        } >"${state}/uploading"
        rm -rf "${kit}.old"
        [ -d ${kit} ] && mv ${kit} "${kit}.old"
        mv "$new" ${kit}
        trap - EXIT
        rm -rf "${kit}.old"
      '';
    };

    setup = pkgs.writeShellApplication {
      name = "legkyi-backup-setup";
      runtimeInputs = with pkgs; [coreutils restic systemd];
      text = ''
        if [ "$(id -u)" -ne 0 ]; then echo "run as root: sudo legkyi-backup-setup" >&2; exit 1; fi
        cat <<'EOF'
        Cloudflare R2 backup setup. You need (Cloudflare dashboard -> R2):
          - a bucket, e.g. emr-backups
          - an R2 API token with "Object Read & Write" on that bucket: its Access Key ID and Secret Access Key
          - your Account ID (R2 overview page, right side)
        EOF
        read -r -p "Account ID: " account
        read -r -p "Bucket name: " bucket
        read -r -p "Access Key ID: " key_id
        read -r -s -p "Secret Access Key (hidden): " key_secret; echo
        while true; do
          read -r -s -p "Restic encryption password (hidden; KEEP IT, without it nothing can be restored): " pw1; echo
          read -r -s -p "Repeat password: " pw2; echo
          [ -n "$pw1" ] && [ "$pw1" = "$pw2" ] && break
          echo "Empty or not the same, again."
        done
        umask 077
        mkdir -p ${conf}
        printf '%s' "$pw1" > ${conf}/password
        printf 's3:https://%s.r2.cloudflarestorage.com/%s\n' "$account" "$bucket" > ${conf}/repository
        printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\nAWS_DEFAULT_REGION=auto\n' "$key_id" "$key_secret" > ${conf}/r2.env
        chmod 0600 ${conf}/*

        set -a
        # shellcheck disable=SC1091
        . ${conf}/r2.env
        set +a
        export RESTIC_REPOSITORY_FILE=${conf}/repository RESTIC_PASSWORD_FILE=${conf}/password
        if restic cat config >/dev/null 2>&1; then
          echo "Repository exists and the password opens it."
        else
          echo "Creating the encrypted repository..."
          restic init
        fi
        echo "Running the first backup..."
        systemctl start restic-backups-legkyi.service
        restic snapshots --latest 1
        echo "Done: backups now run every 5 minutes when something changed. Store the password somewhere safe (password manager)."
      '';
    };

    restic-env = ''
      set -a
      # shellcheck disable=SC1091
      . ${conf}/r2.env
      set +a
      export RESTIC_REPOSITORY_FILE=${conf}/repository RESTIC_PASSWORD_FILE=${conf}/password
    '';

    snapshots = pkgs.writeShellApplication {
      name = "legkyi-backup-snapshots";
      runtimeInputs = [pkgs.restic];
      text = ''
        if [ "$(id -u)" -ne 0 ]; then exec sudo "$0" "$@"; fi
        ${restic-env}
        restic snapshots "$@"
      '';
    };

    restore = pkgs.writeShellApplication {
      name = "legkyi-restore";
      runtimeInputs = with pkgs; [coreutils diffutils restic gnutar gzip curl gnugrep systemd findutils sqlite util-linux];
      text = ''
        if [ "$(id -u)" -ne 0 ]; then exec sudo "$0" "$@"; fi
        src="''${1:-}"
        if [ -z "$src" ]; then
          echo "usage: legkyi-restore r2 [SNAPSHOT] | legkyi-restore KIT_DIR | legkyi-restore KIT.tar.gz" >&2
          exit 2
        fi
        work="$(mktemp -d /var/tmp/legkyi-restore.XXXXXX)"
        trap 'rm -rf "$work"' EXIT

        if [ "$src" = r2 ]; then
          ${restic-env}
          restic restore "''${2:-latest}" --target "$work/r2" --include ${kit}
          from="$work/r2${kit}"
        elif [ -f "$src" ]; then
          mkdir -p "$work/kit" && tar -C "$work/kit" -xzf "$src"
          from="$work/kit"
        else
          from="$(realpath "$src")"
        fi
        for f in data/reports.db data/secret.key; do
          [ -f "$from/$f" ] || { echo "not a restore kit (no $f) in $from" >&2; exit 1; }
        done
        echo "Restoring from $from:"; cat "$from/MANIFEST" 2>/dev/null || true
        # look before anything is stopped: a damaged kit must not replace the live data
        check="$(sqlite3 "$from/data/reports.db" 'PRAGMA integrity_check;')" || true
        [ "$check" = ok ] || { echo "the kit's database failed its integrity check, nothing was changed: $check" >&2; exit 1; }

        exec 9>/run/legkyi-deploy.lock # shared with legkyi-deploy and legkyi-rollback
        flock -n 9 || { echo "a deploy or rollback is running; try again when it has finished" >&2; exit 1; }

        exec 7>/run/legkyi-snapshot.lock
        flock -w 120 7
        umask 077
        mkdir -p ${state}
        pending=${state}/restore-pending
        [ ! -e "$pending" ] || { echo "Resolve the earlier restore first" >&2; exit 1; }
        invalid="$(find "$from" ! -type d ! -type f -print -quit)"
        [ -z "$invalid" ] || exit 1
        [ -s "$from/data/secret.key" ] && [ -s "$from/app/legkyi" ] || exit 1
        [ "$(sqlite3 -readonly "$from/data/reports.db" 'SELECT min_read,min_write FROM data_compat WHERE id=1')" = '1|1' ] || exit 1
        violations="$(sqlite3 -readonly "$from/data/reports.db" 'PRAGMA foreign_key_check')"
        [ -z "$violations" ] || exit 1
        [ "$(stat -c %d ${state})" = "$(stat -c %d ${data})" ] || exit 1
        [ ! -L ${data}/tunnel ] || exit 1
        # Require a separately reviewed executable. Never execute code supplied by the kit as root.
        cmp "$from/app/legkyi" ${data}/app/current/legkyi || { echo "Provision the matching verified build first" >&2; exit 1; }
        (cd ${data}/app/current && sha256sum -c contract-v1)
        aside="$(mktemp -d ${state}/restore.XXXXXXXX)"
        mkdir -p "$aside"/{new,old}/tunnel
        files=(reports.db reports.db-wal reports.db-shm .env secret.key vapid.key .tunnel-enabled .tunnel-default-applied tunnel/token)
        for f in "''${files[@]}"; do
          case "$f" in reports.db-wal|reports.db-shm) continue ;; esac
          if [ -f "$from/data/$f" ]; then install -m 0600 -o legkyi -g legkyi "$from/data/$f" "$aside/new/$f"; fi
        done
        [ "$(sqlite3 -readonly "$aside/new/reports.db" 'PRAGMA integrity_check')" = ok ] || exit 1
        [ "$(df -B1 --output=avail ${data} | tail -1)" -gt "$(stat -c %s "$aside/new/reports.db")" ] || exit 1
        readlink ${data}/app/current >"$aside/previous-build"
        active=false
        if systemctl is-active --quiet legkyi.service; then active=true; fi
        # shellcheck disable=SC2329 # EXIT trap
        compensate() {
          trap - EXIT INT TERM HUP
          set -e
          if [ -e "$aside/activating" ]; then
            for f in "''${files[@]}"; do
              if [ -e "${data}/$f" ]; then mv -T "${data}/$f" "$aside/new/$f"; fi
            done
          fi
          for f in "''${files[@]}"; do
            if [ -e "$aside/old/$f" ]; then mv -T "$aside/old/$f" "${data}/$f"; fi
          done
          rm -f "$pending"
          if $active; then systemctl start legkyi.service; fi
          rm -rf "$work"
          exit 1
        }
        trap compensate EXIT
        echo "$aside" >"$pending"
        trap 'exit 1' INT TERM HUP
        systemctl stop legkyi.service
        mkdir -p ${data}/tunnel
        for f in "''${files[@]}"; do
          if [ -e "${data}/$f" ]; then mv -T "${data}/$f" "$aside/old/$f"; fi
        done
        touch "$aside/activating"
        for f in "''${files[@]}"; do
          if [ -e "$aside/new/$f" ]; then mv -T "$aside/new/$f" "${data}/$f"; fi
        done
        # From here writes may have been accepted. Never replace them automatically.
        sync -f ${data}
        trap 'rm -rf "$work"' EXIT
        trap - INT TERM HUP
        echo "Original files retained in $aside/old"
        rm "$pending"
        systemctl start legkyi.service
        for _ in $(seq 1 30); do
          sleep 2
          if curl -fsS --max-time 3 http://127.0.0.1:${toString app.port}/healthz 2>/dev/null | grep '"ok"' >/dev/null; then
            echo "Restore done: the app is healthy."
            ${notify} "♻️ Restored from $src ($(grep -m1 created "$from/MANIFEST" 2>/dev/null || true))"
            exit 0
          fi
        done
        echo "The app did not become healthy; previous data is in $aside" >&2
        ${notify} "🚨 Restore from $src: the app is not healthy; previous data kept in $aside"
        exit 1
      '';
    };

    fetch = pkgs.writeShellApplication {
      name = "legkyi-backup-fetch";
      runtimeInputs = with pkgs; [coreutils restic gnutar gzip];
      text = ''
        if [ "$(id -u)" -ne 0 ]; then exec sudo "$0" "$@"; fi
        ${restic-env}
        snap="''${1:-latest}"
        work="$(mktemp -d /var/tmp/legkyi-fetch.XXXXXX)"
        trap 'rm -rf "$work"' EXIT
        restic restore "$snap" --target "$work" --include ${kit}
        out="/root/legkyi-kit-$(date +%Y%m%d-%H%M%S).tar.gz"
        (umask 077 && tar -C "$work${kit}" -czf "$out" .)
        echo "Kit saved: $out"
        echo "Copy it off the server, e.g. from your desktop: scp vps-emr-root:$out ."
        echo "Restore it later with: sudo legkyi-restore $out"
      '';
    };

    # ExecCondition of the backup, run every 5 minutes: 0 = back up, 1 = skip quietly. Skips when the last uploaded kit
    # holds the same database, settings and program and is less than an hour old. Any doubt means a backup.
    due = pkgs.writeShellApplication {
      name = "legkyi-backup-due";
      runtimeInputs = with pkgs; [sqlite coreutils findutils diffutils];
      text = ''
        umask 077
        mkdir -p ${state}
        find ${state} -mindepth 1 -maxdepth 1 -name '.due.*' -mmin +120 -exec rm -rf {} + # left by a killed run
        tmp="$(mktemp -d ${state}/.due.XXXXXX)" || exit 0
        trap 'rm -rf "$tmp"' EXIT
        sqlite3 ${data}/reports.db ".backup '$tmp/reports.db'" || exit 0
        {
          sha256sum <"$tmp/reports.db"
          readlink ${data}/app/current || true
          for f in .env secret.key vapid.key .tunnel-enabled .tunnel-default-applied tunnel/token; do
            if [ -e "${data}/$f" ]; then echo "$f"; sha256sum <"${data}/$f"; fi
          done
          for f in repository r2.env; do
            if [ -e "${conf}/$f" ]; then echo "$f"; sha256sum <"${conf}/$f"; fi
          done
        } >"$tmp/print"
        if cmp -s "$tmp/print" ${state}/uploaded && [ -n "$(find ${state}/offsite-ok -mmin -55 2>/dev/null)" ]; then
          exit 1
        fi
        exit 0
      '';
    };
    uploaded = pkgs.writeShellScript "legkyi-backup-uploaded" ''
      if [ -e ${state}/uploading ]; then ${pkgs.coreutils}/bin/mv ${state}/uploading ${state}/uploaded; fi
      ${pkgs.coreutils}/bin/touch ${state}/offsite-ok
    '';

    # Restore drill: a backup nobody has restored is only a hope. Takes the newest off-site snapshot into a temporary
    # folder, checks the database, starts the program from the kit on it and asks /healthz; then deletes everything.
    # Production is not touched: other port, its data folder hidden, nothing but localhost reachable, and the kit's
    # .env, push key and tunnel token are never given to the program (so no tunnel, no push).
    # restic runs with --no-lock: a drill can never block or fail the hourly backup.
    drillPort = toString (app.port + 10001);
    drill = pkgs.writeShellApplication {
      name = "legkyi-restore-drill";
      runtimeInputs = with pkgs; [coreutils curl findutils gnugrep gnused restic sqlite systemd util-linux];
      text = ''
        if [ "$(id -u)" -ne 0 ]; then exec sudo "$0" "$@"; fi
        exec 9>/run/legkyi-restore-drill.lock
        flock -n 9 || { echo "a restore drill is already running" >&2; exit 1; }

        work="" step="start"
        cleanup() {
          systemctl stop legkyi-drill.service 2>/dev/null || true
          rm -rf /var/lib/legkyi-drill.* # this run's folder and any a killed run left: they hold a copy of the live data
        }
        on_exit() {
          local rc=$?
          cleanup
          [ "$rc" -eq 0 ] || ${notify} "🚨 Restore drill FAILED at: $step. The off-site backup may not be restorable: journalctl -u legkyi-restore-drill"
        }
        trap on_exit EXIT
        cleanup
        work="$(mktemp -d /var/lib/legkyi-drill.XXXXXX)"

        step="free disk space (needs 2 GB)"
        [ "$(df --output=avail -k "$work" | tail -n1)" -gt 2097152 ]

        ${restic-env}
        step="download of the newest snapshot"
        for try in 1 2 3; do # without a lock a prune can remove a file under us: try again
          if restic --no-lock --no-cache restore latest --tag legkyi --host ${config.networking.hostName} --target "$work/r2" --include ${kit}; then break; fi
          [ "$try" -lt 3 ]
          rm -rf "$work/r2"
          sleep 60
        done
        from="$work/r2${kit}"
        step="check of the whole repository (structure, and a tenth of the stored data read back)"
        restic --no-lock --no-cache check --read-data-subset=10%

        step="contents of the kit"
        for f in MANIFEST data/reports.db data/.env data/secret.key app/legkyi app/BUILD; do
          [ -s "$from/$f" ] || { echo "missing or empty in the kit: $f" >&2; exit 1; }
        done
        created="$(sed -n 's/^created: //p' "$from/MANIFEST")"
        age_h=$((($(date +%s) - $(date -d "$created" +%s)) / 3600))
        step="age of the newest snapshot ($age_h h, created $created)"
        [ "$age_h" -le 6 ]

        step="database checksum against the MANIFEST"
        [ "$(sha256sum "$from/data/reports.db" | cut -d' ' -f1)" = "$(sed -n 's/^db_sha256: //p' "$from/MANIFEST")" ]
        step="PRAGMA integrity_check"
        check="$(sqlite3 "$from/data/reports.db" 'PRAGMA integrity_check;')"
        [ "$check" = ok ] || { echo "$check" >&2; exit 1; }
        step="contents of the database"
        users="$(sqlite3 "$from/data/reports.db" 'SELECT count(*) FROM users;')"
        reports="$(sqlite3 "$from/data/reports.db" 'SELECT count(*) FROM reports;')"
        [ "$users" -gt 0 ]

        step="start of the program from the kit"
        run="$work/run"
        mkdir "$run"
        mv "$from/data/reports.db" "$from/data/secret.key" "$run/"
        install -m 0755 "$from/app/legkyi" "$run/legkyi"
        build="$(cat "$from/app/BUILD")"
        size="$(du -h "$run/reports.db" | cut -f1)"
        rm -rf "$work/r2" # the kit's settings and keys are not needed any more
        chmod 0711 "$work"
        chown -R legkyi:legkyi "$run"
        chmod 0700 "$run"
        systemctl reset-failed legkyi-drill.service 2>/dev/null || true
        systemd-run --quiet --unit=legkyi-drill --collect \
          -p User=legkyi -p Group=legkyi -p WorkingDirectory="$run" -p ProtectSystem=strict -p ReadWritePaths="$run" \
          -p InaccessiblePaths=${data} -p InaccessiblePaths=${state} -p ProtectHome=yes -p PrivateTmp=yes \
          -p NoNewPrivileges=yes -p UMask=0077 -p MemoryMax=1G -p RuntimeMaxSec=10min \
          -p IPAddressDeny=any -p IPAddressAllow=localhost \
          -E LEGKYI_DATA_DIR="$run" -E HOST=127.0.0.1 -E PORT=${drillPort} \
          -E TUNNEL_ENABLED=0 -E TUNNEL_TOKEN= -E PUBLIC_URL= -E AUTO_UPDATE=0 -E REMINDER_AT=off \
          "$run/legkyi"
        ok=false
        for _ in $(seq 1 45); do
          sleep 2
          if curl -fsS --max-time 3 http://127.0.0.1:${drillPort}/healthz 2>/dev/null | grep '"ok"' >/dev/null; then ok=true; break; fi
          systemctl is-active --quiet legkyi-drill.service || break
        done
        if ! $ok; then
          journalctl -u legkyi-drill.service -n 30 --no-pager -o cat >&2 || true
          exit 1
        fi

        step="deleting the temporary copy"
        cleanup
        [ ! -e "$work" ]
        touch ${state}/drill-ok
        msg="🧯 Restore drill OK: the snapshot of $created restores. Database $size, integrity ok, $users users, $reports reports; build $build started on it. The copy is deleted."
        echo "$msg"
        ${notify} -s "$msg"
      '';
    };
  in {
    options.my.legkyi-backup.enable = lib.mkEnableOption "hourly restic backup of Legkyi to R2";
    config = lib.mkIf config.my.legkyi-backup.enable {
      environment.systemPackages = [stage setup snapshots fetch restore drill];

      systemd = {
        tmpfiles.rules = [
          "d ${state} 0700 root root - -"
          "R! /var/lib/legkyi-drill.* - - - - -" # at boot: a copy of the data left by a drill that was cut off
        ];
        services = {
          legkyi-restore-drill = {
            description = "Легкий звіт: prove that the newest off-site backup can be restored";
            after = ["network-online.target"];
            wants = ["network-online.target"];
            unitConfig = {
              ConditionPathExists = ["${conf}/password" "${conf}/repository" "${conf}/r2.env"];
              CollectMode = "inactive-or-failed"; # it reports its own failures; the monitor watches drill-ok
            };
            serviceConfig = {
              Type = "oneshot";
              ExecStart = lib.getExe drill;
              TimeoutStartSec = "30min";
              Nice = 10;
              IOSchedulingClass = "idle";
            };
          };
          legkyi-retention = {
            unitConfig.ConditionPathExists = ["${conf}/password" "${conf}/repository" "${conf}/r2.env"];
            serviceConfig = {
              Type = "oneshot";
              TimeoutStartSec = "45min";
            };
            path = [pkgs.restic];
            script = ''
              set -eu
              ${restic-env}
              restic forget --host ${config.networking.hostName} --tag legkyi --keep-last 24 --keep-hourly 48 --keep-daily 30 --keep-weekly 12 --keep-monthly 24 --prune
            '';
          };
          restic-backups-legkyi = {
            # not set up yet: skip quietly instead of failing every time
            unitConfig.ConditionPathExists = ["${conf}/password" "${conf}/repository" "${conf}/r2.env"];
            # no onFailure: with R2 down it would send a message every 5 minutes. The monitor reports the failed unit once
            # and alerts when the last good backup is over 90 minutes old.
            serviceConfig = {
              ExecCondition = lib.getExe due;
              ExecStartPost = ["${uploaded}"];
              TimeoutStartSec = "20min"; # a hung upload must not stop all later ones
            };
          };
        };
        timers = {
          legkyi-restore-drill = {
            wantedBy = ["timers.target"];
            timerConfig = {
              OnCalendar = "Sun *-*-* 04:32:00";
              Persistent = true;
            };
          };
          legkyi-retention = {
            wantedBy = ["timers.target"];
            timerConfig = {
              OnCalendar = "Sat *-*-* 03:13:00";
              Persistent = true;
            };
          };
        };
      };

      services.restic.backups.legkyi = {
        repositoryFile = "${conf}/repository";
        passwordFile = "${conf}/password";
        environmentFile = "${conf}/r2.env";
        initialize = false; # legkyi-backup-setup creates it, with the password you choose
        backupPrepareCommand = lib.getExe stage;
        paths = [kit];
        extraBackupArgs = ["--tag" "legkyi" "--host" config.networking.hostName];
        timerConfig = {
          OnCalendar = "*:0/5";
          RandomizedDelaySec = "30s";
          Persistent = true;
        };
      };
    };
  };
}
