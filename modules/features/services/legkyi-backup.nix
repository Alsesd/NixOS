# Off-server backups of Легкий звіт to Cloudflare R2: a self-contained "restore kit" that can rebuild the app anywhere.
#
# Kit (made fresh by legkyi-backup-stage in /var/lib/legkyi-backup/kit):
#   data/reports.db                consistent online copy of the live DB (sqlite .backup, integrity-checked)
#   data/.env, secret.key, vapid.key, .tunnel-*   settings (tunnel + Telegram tokens), session/push keys
#   app/legkyi, app/BUILD          the program that was live, and its build id
#   backup-config/                 R2 repository + access keys (NOT the restic password: you keep that)
#   RESTORE.md, MANIFEST           how to restore; what is in this kit
#
# Every hour the kit goes to Cloudflare R2 with restic (encrypted with YOUR password, deduplicated),
# kept 48 hourly, 30 daily, 12 weekly, 24 monthly snapshots. Set up once with `sudo legkyi-backup-setup`.
#   sudo legkyi-backup-snapshots          list snapshots
#   sudo legkyi-backup-fetch [SNAPSHOT]   download a kit (to copy elsewhere, e.g. your desktop)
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
         `sudo legkyi-restore r2 <snapshot-id>` a given one. It stops the app, keeps the current data in
         /var/lib/legkyi/pre-restore-<time>/, puts the kit in place (with its program if the server has
         none; RESTORE_PROGRAM=1 to replace the program too), starts the app and checks /healthz.

      A kit downloaded with `sudo legkyi-backup-fetch` restores the same way: `sudo legkyi-restore /path/to/kit`.

      ## Without NixOS (anywhere, e.g. a laptop for a quick look)

      Put app/legkyi and everything in data/ into one folder and run `./legkyi`
      (Linux x86-64). Turn the tunnel off first, or the public address moves to this copy: delete
      .tunnel-enabled and start it as `TUNNEL_ENABLED=0 TUNNEL_TOKEN= PORT=8099 ./legkyi`.
    '';

    stage = pkgs.writeShellApplication {
      name = "legkyi-backup-stage";
      runtimeInputs = with pkgs; [sqlite coreutils findutils gnugrep];
      text = ''
        # build a fresh kit in ${kit} (atomic: a new folder, then a rename)
        umask 077
        mkdir -p ${state}
        new="$(mktemp -d ${state}/.kit.XXXXXX)"
        trap 'rm -rf "$new"' EXIT
        mkdir -p "$new/data" "$new/app" "$new/backup-config"

        sqlite3 ${data}/reports.db ".backup '$new/data/reports.db'"
        check="$(sqlite3 "$new/data/reports.db" 'PRAGMA integrity_check;')"
        if [ "$check" != ok ]; then echo "database copy failed the integrity check: $check" >&2; exit 1; fi

        for f in .env secret.key vapid.key .tunnel-enabled .tunnel-default-applied; do
          [ -e "${data}/$f" ] && cp -p "${data}/$f" "$new/data/$f"
        done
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
        echo "Done: backups now run every hour. Store the password somewhere safe (password manager)."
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
      runtimeInputs = with pkgs; [coreutils restic gnutar gzip curl gnugrep systemd findutils];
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

        systemctl stop legkyi.service
        ts="$(date +%Y%m%d-%H%M%S)"
        aside=${data}/pre-restore-$ts
        mkdir -p "$aside"
        for f in reports.db reports.db-wal reports.db-shm .env secret.key vapid.key .tunnel-enabled .tunnel-default-applied; do
          [ -e "${data}/$f" ] && mv "${data}/$f" "$aside/"
        done
        cp -a "$from/data/." ${data}/
        echo "Current data kept in $aside"

        if [ -x "$from/app/legkyi" ] && { [ ! -x ${data}/app/current/legkyi ] || [ "''${RESTORE_PROGRAM:-}" = 1 ]; }; then
          id="restored-$(cat "$from/app/BUILD" 2>/dev/null || echo "$ts")"
          install -d -m 0755 ${data}/app "${data}/app/$id"
          install -m 0755 "$from/app/legkyi" "${data}/app/$id/legkyi"
          ln -sfn "$id" ${data}/app/.current.new && mv -T ${data}/app/.current.new ${data}/app/current
          echo "Program installed as build $id"
        fi

        systemctl start legkyi.service # its pre-start gives the files back to the legkyi user
        for _ in $(seq 1 30); do
          sleep 2
          if curl -fsS --max-time 3 http://127.0.0.1:${toString app.port}/healthz 2>/dev/null | grep -q '"ok"'; then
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
  in {
    options.my.legkyi-backup.enable = lib.mkEnableOption "hourly restic backup of Legkyi to R2";
    config = lib.mkIf config.my.legkyi-backup.enable {
      environment.systemPackages = [stage setup snapshots fetch restore];

      systemd = {
        tmpfiles.rules = ["d ${state} 0700 root root - -"];
        services.restic-backups-legkyi = {
          # not set up yet: skip quietly instead of failing every hour
          unitConfig.ConditionPathExists = ["${conf}/password" "${conf}/repository" "${conf}/r2.env"];
          onFailure = ["notify-failure@%n.service"];
          serviceConfig.ExecStartPost = ["${pkgs.coreutils}/bin/touch ${state}/offsite-ok"];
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
        pruneOpts = ["--keep-hourly 48" "--keep-daily 30" "--keep-weekly 12" "--keep-monthly 24"];
        timerConfig = {
          OnCalendar = "hourly";
          RandomizedDelaySec = "5min";
          Persistent = true;
        };
      };
    };
  };
}
