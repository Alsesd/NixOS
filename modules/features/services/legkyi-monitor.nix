# Health checks for the Легкий звіт server, with Telegram alerts (needs telegram-notify).
#
# Every minute: the service, /healthz on 127.0.0.1, the Cloudflare Tunnel (cloudflared /ready and the
# public URL from .env), backup freshness, the last restore drill, disk, /boot, memory, failed systemd units; and a
# ping to HEARTBEAT_URL (.env, optional), so an outside service notices when this server is gone.
# A check alerts after 2 failures in a row (no flapping noise), reminds every 6 hours while it stays
# broken, and reports the recovery with the outage length. State: /var/lib/legkyi-monitor.
#
# Every day at 09:00: a short status report (silent notification).
#   legkyi-status        print the same report in the terminal
#   legkyi-health -v     run the checks once and print every result
_: {
  flake.nixosModules.legkyi-monitor = {
    config,
    lib,
    pkgs,
    ...
  }: let
    app = config.services.legkyi;
    notify = "/run/current-system/sw/bin/telegram-notify";
    stateDir = "/var/lib/legkyi-monitor";

    common = ''
      data=${lib.escapeShellArg app.dataDir}
      envval() { grep -E "^[[:space:]]*$1=" "$data/.env" 2>/dev/null | tail -n1 | cut -d= -f2- | tr -d '\r"'"'"' ' || true; }
      public_url="$(envval PUBLIC_URL)"
      public_url="''${public_url%/}"
      backup_every="$(envval BACKUP_EVERY_MIN)"
      backup_every="''${backup_every:-60}"
      newest_backup_age_min() {
        local f
        f="$(find "$data/backups" -maxdepth 1 -type f -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -n1 | cut -d' ' -f1)"
        [ -n "$f" ] || { echo 999999; return; }
        echo $(( ($(date +%s) - ''${f%.*}) / 60 ))
      }
    '';

    health = pkgs.writeShellApplication {
      name = "legkyi-health";
      runtimeInputs = with pkgs; [curl coreutils gnugrep gnused findutils systemd procps gawk];
      text = ''
        ${common}
        # -v: print every result too; -n: print only (live check for the bot), no alerts, no state
        verbose=false dry=false
        case "''${1:-}" in
          -v) verbose=true ;;
          -n) dry=true ;;
        esac
        state=${stateDir}
        $dry || mkdir -p "$state"
        threshold=2
        remind=$((6 * 3600))
        now="$(date +%s)"

        dur() { local s=$1; if [ "$s" -ge 3600 ]; then echo "$((s / 3600))h $((s % 3600 / 60))m"; else echo "$((s / 60))m $((s % 60))s"; fi; }

        # Alerts are sent at the very end: with Telegram unreachable one message can take minutes of retries, and the
        # watchdog below and the state of the other checks must not wait for that (or be lost to the unit's timeout).
        # On EXIT, so that a check that ends the script early cannot swallow alerts already recorded as sent.
        queue=()
        flush() { local m; for m in "''${queue[@]}"; do ${notify} "$m"; done; }
        trap flush EXIT

        # report NAME OK|FAIL DETAIL
        report() {
          local name=$1 status=$2 detail=$3 f="$state/$1" count=0 since=$now alerted=0
          $verbose && printf '%-14s %-4s %s\n' "$name" "$status" "$detail"
          if $dry; then
            if [ "$status" = OK ]; then echo "✅ $name: $detail"; else echo "❌ $name: $detail"; fi
            return
          fi
          # shellcheck disable=SC1090
          [ -f "$f" ] && . "$f"
          if [ "$status" = OK ]; then
            if [ "$alerted" -gt 0 ]; then
              queue+=("✅ $name recovered after $(dur $((now - since))). $detail")
            fi
            rm -f "$f"
            return
          fi
          [ "$count" -eq 0 ] && since=$now
          count=$((count + 1))
          if [ "$count" -ge "$threshold" ] && { [ "$alerted" -eq 0 ] || [ $((now - alerted)) -ge "$remind" ]; }; then
            if [ "$alerted" -eq 0 ]; then
              queue+=("🚨 $name: $detail")
            else
              queue+=("🚨 still failing for $(dur $((now - since))): $name: $detail")
            fi
            alerted=$now
          fi
          printf 'count=%s\nsince=%s\nalerted=%s\n' "$count" "$since" "$alerted" > "$f.tmp"
          mv "$f.tmp" "$f"
        }

        # 1. service
        if systemctl is-active --quiet legkyi.service; then
          report service OK "legkyi.service is active"
        else
          report service FAIL "legkyi.service is $(systemctl is-active legkyi.service || true)"
        fi

        # 2. local health endpoint (database ping)
        if out="$(curl -fsS --max-time 5 http://127.0.0.1:${toString app.port}/healthz 2>&1)" && grep -q '"ok"' <<<"$out"; then
          report app OK "/healthz ok"
        else
          report app FAIL "/healthz on 127.0.0.1:${toString app.port} failed: ''${out:0:200}"
        fi

        # 3. tunnel: the connector, then the public URL end to end
        if [ -n "$public_url" ]; then
          if out="$(curl -fsS --max-time 5 http://127.0.0.1:20241/ready 2>&1)"; then
            report tunnel OK "cloudflared ready: $out"
          else
            report tunnel FAIL "cloudflared is not connected to Cloudflare: ''${out:0:200}"
          fi
          code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "$public_url/healthz" 2>&1 || true)"
          if [ "$code" = 200 ]; then
            report public OK "$public_url reachable"
          else
            report public FAIL "$public_url/healthz answered '$code'"
          fi
        fi

        # watchdog / auto-heal: the program does not talk to systemd, so a hung but "active" process is
        # caught here. Restart after 3 failed /healthz checks in a row, or 5 without a tunnel connection;
        # at most once per 15 minutes, never while systemd is already (re)starting it.
        heal() {
          local name=$1 after=$2 count=0 last=0
          $dry && return 0
          [ -f "$state/$name" ] || return 0
          # shellcheck disable=SC1090
          count="$(. "$state/$name"; echo "$count")"
          [ "$count" -ge "$after" ] || return 0
          [ -f "$state/.healed" ] && last="$(cat "$state/.healed")"
          [ $((now - last)) -ge 900 ] || return 0
          case "$(systemctl is-active legkyi.service || true)" in activating | deactivating | reloading) return 0 ;; esac
          echo "$now" > "$state/.healed"
          queue+=("♻️ Watchdog: restarting legkyi ($name failed $count checks in a row)")
          systemctl restart --no-block legkyi.service || queue+=("🚨 Watchdog could not restart legkyi")
        }
        heal app 3
        if [ -n "$public_url" ]; then heal tunnel 5; fi

        # 4. backups. The program checks every BACKUP_EVERY_MIN minutes but copies only when data changed,
        # so a quiet day leaves an old newest backup: that is fine. Fail on a logged backup failure, on no
        # backup at all, or after 48 h without one (reports close at midnight, so days are never all quiet).
        age="$(newest_backup_age_min)"
        bfail="$(journalctl -u legkyi.service --since "-$((backup_every * 3))min" -o cat --no-pager -q 2>/dev/null | grep -ci 'backup failed' || true)"
        if [ "$bfail" -gt 0 ]; then
          report backup FAIL "backup failed $bfail time(s) in the last $((backup_every * 3)) min (see the app log)"
        elif [ "$age" -ge 999999 ]; then
          report backup FAIL "no backups in $data/backups"
        elif [ "$age" -gt 2880 ]; then
          report backup FAIL "newest backup is $((age / 60)) h old: no change in 48 h is unusual"
        elif [ "$age" -le $((backup_every * 2 + 30)) ]; then
          report backup OK "newest backup is $age min old"
        else
          report backup OK "newest backup is $((age / 60)) h old: no data changes since (no failures)"
        fi

        # 5. disk
        use="$(df --output=pcent "$data" | tail -n1 | tr -dc 0-9)"
        if [ "$use" -lt 85 ]; then report disk OK "$use% used"; else report disk FAIL "disk $use% full"; fi
        # /boot is its own small partition: when it is full, no new system can be installed
        if [ -d /boot ] && [ "$(stat -c %d /boot)" != "$(stat -c %d /)" ]; then
          use="$(df --output=pcent /boot | tail -n1 | tr -dc 0-9)"
          if [ "$use" -lt 85 ]; then report boot OK "/boot $use% used"; else report boot FAIL "/boot $use% full: old system generations need cleaning"; fi
        fi

        # 6. memory
        avail="$(awk '/MemAvailable/{a=$2} /MemTotal/{t=$2} END{print int(a*100/t)}' /proc/meminfo)"
        if [ "$avail" -ge 10 ]; then report memory OK "$avail% available"; else report memory FAIL "only $avail% RAM available"; fi

        # 7. the Telegram bot (its own systemd watchdog restarts it if it hangs)
        if systemctl is-active --quiet legkyi-bot.service; then
          report bot OK "legkyi-bot.service is active"
        else
          report bot FAIL "legkyi-bot.service is $(systemctl is-active legkyi-bot.service || true)"
        fi

        # 9. off-site backup to R2 (once legkyi-backup-setup has run): every 5 minutes when something changed, at least hourly; alert after 90 minutes
        if [ -e /etc/legkyi-backup/repository ]; then
          if [ -e /var/lib/legkyi-backup/offsite-ok ]; then
            r2age=$(( (now - $(stat -c %Y /var/lib/legkyi-backup/offsite-ok)) / 60 ))
            if [ "$r2age" -le 90 ]; then report offsite OK "R2 backup $r2age min ago"; else report offsite FAIL "last R2 backup $r2age min ago"; fi
          else
            report offsite FAIL "no successful R2 backup yet"
          fi
          # the weekly restore drill (legkyi-restore-drill): alert when two in a row did not succeed
          if [ -e /var/lib/legkyi-backup/drill-ok ]; then
            drill=$(( (now - $(stat -c %Y /var/lib/legkyi-backup/drill-ok)) / 86400 ))
            if [ "$drill" -le 15 ]; then report drill OK "backup restore proven $drill d ago"; else report drill FAIL "the last successful restore drill was $drill d ago"; fi
          fi
        fi

        # 8. any failed systemd unit
        failed="$(systemctl list-units --state=failed --no-legend --plain | awk '{print $1}' | paste -sd' ' -)"
        if [ -z "$failed" ]; then report units OK "no failed units"; else report units FAIL "failed units: $failed"; fi

        $dry && exit 0
        # Dead man's switch: an outside service (e.g. healthchecks.io) that alerts when these pings stop, because a
        # server that is down cannot report itself. Optional: a line HEARTBEAT_URL=https://... in the app's .env.
        heartbeat="$(envval HEARTBEAT_URL)"
        if [ -n "$heartbeat" ]; then # on stdin: the address is a secret
          printf 'url = "%s"\n' "$heartbeat" | curl -K - -fsS -o /dev/null --max-time 10 || echo "heartbeat ping failed" >&2
        fi
      '';
    };

    # uptime from the kernel: `uptime -p` is not in every uptime (coreutils' has no -p)
    upHuman = ''
      up_human() {
        local s d h m
        s="$(cut -d. -f1 /proc/uptime)"
        d=$((s / 86400)); h=$((s % 86400 / 3600)); m=$((s % 3600 / 60))
        if [ "$d" -gt 0 ]; then echo "''${d}d ''${h}h ''${m}m"; elif [ "$h" -gt 0 ]; then echo "''${h}h ''${m}m"; else echo "''${m}m"; fi
      }
      up_since() { date -d "@$(($(date +%s) - $(cut -d. -f1 /proc/uptime)))" '+%F %R'; }
    '';

    # Payments and running costs. Bills you pay by hand live in ${stateDir}/payments.conf (edit as root, no
    # rebuild): one line per bill, "name | a due date YYYY-MM-DD | every N months | amount". The next due date
    # is worked out from that date, so it never needs updating while the bill stays the same.
    # The domain's expiry comes from whois, the R2 usage from restic (refreshed daily, cached).
    #   legkyi-payments            print the summary (bot: 💳 Payments)
    #   legkyi-payments refresh    update the whois and R2 figures
    #   legkyi-payments remind     Telegram reminders: bills 7/3/1/0 days ahead, domain 30/14/7/3/1/0, R2 near paid tier
    payments = pkgs.writeShellApplication {
      name = "legkyi-payments";
      runtimeInputs = with pkgs; [coreutils gnugrep gnused gawk whois restic];
      text = ''
        ${common}
        state=${stateDir}
        conf="$state/payments.conf"
        domain="''${public_url#*://}"; domain="''${domain%%/*}"
        # registrable name: the last three labels for two-level zones like pp.ua / com.ua, else the last two
        case "$domain" in
          *.*.ua) domain="$(awk -F. '{print $(NF-2)"."$(NF-1)"."$NF}' <<<"$domain")" ;;
          *.*.*) domain="$(awk -F. '{print $(NF-1)"."$NF}' <<<"$domain")" ;;
        esac
        today="$(date +%F)"
        days_to() { echo $(( ($(date -d "$1" +%s) - $(date -d "$today" +%s)) / 86400 )); }
        # DATE + N months, the day clamped to the month's end (Jan 31 + 1 month = Feb 28)
        add_months() {
          local y m d last
          IFS=- read -r y m d <<<"$1"
          m=$((10#$m - 1 + $2)); y=$((y + m / 12)); m=$((m % 12 + 1))
          last="$(date -d "$(printf '%04d-%02d-01' "$y" "$m") +1 month -1 day" +%d)"
          [ "$((10#$d))" -gt "$((10#$last))" ] && d=$last
          printf '%04d-%02d-%02d\n' "$y" "$m" "$((10#$d))"
        }
        next_due() {
          local due=$1 every=$2 k=0 n
          [ "$every" -gt 0 ] || { echo "$due"; return; }
          n="$due"
          while [ "$n" \< "$today" ]; do k=$((k + 1)); n="$(add_months "$due" $((k * every)))"; done
          echo "$n"
        }
        bills() { [ -r "$conf" ] && sed -E 's/#.*//; /^[[:space:]]*$/d' "$conf"; }
        trim() { sed -E 's/^[[:space:]]+|[[:space:]]+$//g' <<<"$1"; }

        refresh() {
          local exp
          exp="$(whois "$domain" 2>/dev/null | grep -iE '^[[:space:]]*(expiration date|registry expiry date|expires|paid-till):' | head -n1 | cut -d: -f2- | sed -E 's/^[[:space:]]+//')"
          if [ -n "$exp" ] && date -d "$exp" +%F >"$state/domain-expiry.tmp" 2>/dev/null; then
            mv "$state/domain-expiry.tmp" "$state/domain-expiry"
          else
            rm -f "$state/domain-expiry.tmp"; echo "whois: no expiry date for $domain" >&2
          fi
          if [ -r /etc/legkyi-backup/repository ]; then
            set -a
            # shellcheck disable=SC1091 # written by legkyi-backup-setup
            . /etc/legkyi-backup/r2.env
            set +a
            restic --no-lock --no-cache -r "$(cat /etc/legkyi-backup/repository)" -p /etc/legkyi-backup/password \
              stats --mode raw-data --json 2>/dev/null | grep -oE '"(total_size|snapshots_count)":[0-9]+' | tr -d '"' >"$state/r2.tmp" || true
            if [ -s "$state/r2.tmp" ]; then
              mv "$state/r2.tmp" "$state/r2"
            else
              rm -f "$state/r2.tmp"
              echo "restic stats failed" >&2
            fi
          fi
        }

        r2_bytes() { sed -n 's/^total_size://p' "$state/r2" 2>/dev/null; }

        report() {
          local name due every amount nd left exp b
          echo "💳 Payments and costs"
          if [ -z "$(bills)" ]; then
            echo "VPS (Contabo): not set. Add it: sudo nano $conf"
            echo "   line format: Contabo VPS | 2027-01-05 | 1 | €5.50"
          fi
          while IFS='|' read -r name due every amount; do
            name="$(trim "$name")"; due="$(trim "$due")"; every="$(trim "$every")"; amount="$(trim "$amount")"
            nd="$(next_due "$due" "''${every:-0}")"; left="$(days_to "$nd")"
            echo "$name: next $nd (in $left d) · ''${amount:-?}$([ "''${every:-0}" -gt 0 ] && echo " every $every mo")"
          done < <(bills)
          if [ -s "$state/domain-expiry" ]; then
            exp="$(cat "$state/domain-expiry")"
            echo "Domain $domain: renew before $exp (in $(days_to "$exp") d) · free"
          else
            echo "Domain $domain: expiry unknown (whois not checked yet)"
          fi
          b="$(r2_bytes)"
          if [ -n "$b" ]; then
            awk -v b="$b" -v n="$(sed -n 's/^snapshots_count://p' "$state/r2")" 'BEGIN {
              gb = b / 1e9; cost = (gb > 10 ? (gb - 10) * 0.015 : 0)
              printf "Cloudflare R2: %.1f MB in %d snapshots (free up to 10 GB) · ~$%.2f/mo\n", b / 1e6, n, cost }'
          else
            echo "Cloudflare R2: usage not checked yet"
          fi
          echo "Contabo backups: none paid (R2 only)"
        }

        remind() {
          local name due every amount nd left exp b
          while IFS='|' read -r name due every amount; do
            name="$(trim "$name")"; due="$(trim "$due")"; every="$(trim "$every")"; amount="$(trim "$amount")"
            nd="$(next_due "$due" "''${every:-0}")"; left="$(days_to "$nd")"
            case "$left" in
              7 | 3 | 1) ${notify} "💳 $name: ''${amount:-payment} due $nd (in $left days)" ;;
              0) ${notify} "💳 $name: ''${amount:-payment} due TODAY ($nd)" ;;
            esac
          done < <(bills)
          if [ -s "$state/domain-expiry" ]; then
            exp="$(cat "$state/domain-expiry")"; left="$(days_to "$exp")"
            case "$left" in
              30 | 14 | 7 | 3 | 1 | 0) ${notify} "🌐 Domain $domain expires $exp (in $left days): renew it at the registrar" ;;
            esac
            [ "$left" -lt 0 ] && ${notify} "🚨 Domain $domain EXPIRED on $exp"
          fi
          b="$(r2_bytes)"
          [ -n "$b" ] && [ "$b" -gt 8000000000 ] && ${notify} "💾 R2 backups use $((b / 1000000)) MB: close to the 10 GB free tier"
          return 0
        }

        if [ ! -e "$conf" ] && [ -w "$state" ]; then
          printf '%s\n' "# Bills paid by hand, one per line: name | a due date YYYY-MM-DD | every N months | amount" \
            "# e.g.  Contabo VPS | 2027-01-05 | 1 | €5.50" >"$conf"
        fi
        case "''${1:-report}" in
          refresh) refresh ;;
          remind) remind ;;
          *) report ;;
        esac
      '';
    };

    status = pkgs.writeShellApplication {
      name = "legkyi-status";
      runtimeInputs = with pkgs; [curl coreutils gnugrep findutils systemd procps gawk fail2ban];
      text = ''
        ${common}
        ${upHuman}
        svc="$(systemctl is-active legkyi.service || true)"
        started="$(systemctl show -P ActiveEnterTimestamp legkyi.service)"
        health="$(curl -fsS --max-time 5 http://127.0.0.1:${toString app.port}/healthz 2>/dev/null || echo FAIL)"
        public="-"
        [ -n "$public_url" ] && public="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "$public_url/healthz" 2>/dev/null || echo FAIL)"
        db="$(du -ch "$data"/reports.db* 2>/dev/null | tail -n1 | cut -f1)"
        nbackups="$(find "$data/backups" -maxdepth 1 -type f 2>/dev/null | wc -l)"
        warn="$(journalctl -u legkyi.service -p warning --since -24h -o cat --no-pager 2>/dev/null | wc -l)"
        build="$(readlink "$data/app/current" 2>/dev/null || echo none)"
        failed="$(systemctl list-units --state=failed --no-legend --plain | awk '{print $1}' | paste -sd' ' -)"
        ago() { if [ -e "$1" ]; then echo "$(( ($(date +%s) - $(stat -c %Y "$1")) / 60 )) min ago"; else echo never; fi; }
        r2="not set up"; [ -e /etc/legkyi-backup/repository ] && r2="$(ago /var/lib/legkyi-backup/offsite-ok)"
        bans="$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Currently banned/{gsub(/ /,"",$2); print $2}')"
        booted="$(readlink /run/booted-system/kernel)"; current="$(readlink /run/current-system/kernel)"
        reboot=""; [ "$booted" != "$current" ] && reboot=$'\n⚠️ New kernel installed: reboot to use it'

        cat <<EOF
        ''${1:-📊 Daily status}
        App: $svc since $started
        Health: $health · public: $public
        Build: $build
        DB: $db · backups: $nbackups, newest $(newest_backup_age_min) min ago
        App warnings (24h): $warn
        Off-site: last R2 backup $r2
        Host: up $(up_human) · load $(cut -d' ' -f1-3 /proc/loadavg)
        RAM: $(free -h | awk '/Mem:/{print $3" / "$2}') · disk: $(df -h --output=used,size,pcent "$data" | tail -n1 | xargs)
        SSH bans now: ''${bans:-0} · failed units: ''${failed:-none}$reboot
        EOF
      '';
    };

    # Interactive Telegram bot: answers ONLY the configured chat (anything else is ignored and logged).
    # Buttons: 🩺 Full check · 📊 Status · ✅ Health · 📜 Errors · 🖥 VPS · ⚙️ System errors · 💳 Payments,
    # and for the owner's chat only 🚀 Deploy · ↩️ Rollback (each asks for a confirmation, valid 3 minutes).
    # (also /check /status /health /errors /vps /syserrors). Full check leaves out the system errors.
    # Read-only, except the owner's Deploy/Rollback, which start the legkyi-deploy@ / legkyi-rollback units.
    # 🖼 Slideshow: photos, videos, round videos and files the OWNER sends or forwards are streamed from
    # Telegram straight into the Google Drive folder "Slideshow" (curl | rclone rcat: nothing lands on disk).
    # Drive is only a drop-off: /slideshow shows what is there, /slideshow_clear empties it (asks to confirm).
    # Bots can download files up to 20 MB only; a bigger file is skipped and the bot says which one.
    dev = config.my.legkyi-dev.enable or false;
    devRoot = "/var/lib/legkyi-dev";
    bot = pkgs.writeShellApplication {
      name = "legkyi-bot";
      runtimeInputs = with pkgs; [curl jq coreutils gnugrep gnused gawk systemd procps findutils fail2ban rclone health status payments];
      text = ''
        ${upHuman}
        envfile=${config.services.telegram-notify.envFile}
        envkey() {
          grep -E "^[[:space:]]*(export[[:space:]]+)?$1=" "$envfile" 2>/dev/null | tail -n1 \
            | cut -d= -f2- | tr -d '\r' | sed -E 's/^[[:space:]]*["'"'"']?//; s/["'"'"']?[[:space:]]*$//' || true
        }
        token="$(envkey TELEGRAM_BOT_TOKEN)"
        chat="$(envkey TELEGRAM_CHAT_ID)"
        # chats the bot answers: the owner's plus TELEGRAM_EXTRA_CHAT_IDS (space or comma separated)
        allowed=" $chat $(envkey TELEGRAM_EXTRA_CHAT_IDS | tr ',' ' ') "
        reply="$chat" # the chat that sent the command being handled
        if [ -z "$token" ] || [ -z "$chat" ]; then
          echo "TELEGRAM_BOT_TOKEN/TELEGRAM_CHAT_ID not set in $envfile; checking again in 5 minutes" >&2
          systemd-notify --ready --status="not configured: run sudo telegram-setup" || true
          for _ in 1 2 3 4 5 6 7 8 9 10; do
            sleep 30
            systemd-notify WATCHDOG=1 || true
          done
          exit 1
        fi

        # the token reaches curl on stdin, never on the command line
        api() {
          local method=$1
          shift
          printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$token" "$method" | curl -K - -fsS --max-time 70 "$@"
        }

        keyboard='{"keyboard":[[{"text":"🩺 Full check"}],[{"text":"📊 Status"},{"text":"✅ Health"}],[{"text":"📜 Errors"},{"text":"🖥 VPS"}],[{"text":"⚙️ System errors"},{"text":"💳 Payments"}]],"resize_keyboard":true,"is_persistent":true}'
        # the owner's chat also gets the deploy controls (and 🧪 Dev up · 🛑 Dev down when my.legkyi-dev is on)
        dev_row='${lib.optionalString dev '',[{"text":"🧪 Dev up"},{"text":"🛑 Dev down"}]''}'
        owner_keyboard='{"keyboard":[[{"text":"🩺 Full check"}],[{"text":"📊 Status"},{"text":"✅ Health"}],[{"text":"📜 Errors"},{"text":"🖥 VPS"}],[{"text":"⚙️ System errors"},{"text":"💳 Payments"}],[{"text":"🚀 Deploy"},{"text":"↩️ Rollback"}]'"$dev_row"'],"resize_keyboard":true,"is_persistent":true}'
        confirm_kb="" # set for one message: a confirmation keyboard
        reply_to=""   # set for one message: the message id it answers
        pending="" pending_arg="" pending_at=0

        # send TEXT: split on line boundaries into messages below Telegram's 4096-character limit
        send() {
          local dir part kb="$keyboard" quote=()
          [ "$reply" = "$chat" ] && kb="$owner_keyboard"
          [ -n "$confirm_kb" ] && kb="$confirm_kb"
          [ -n "$reply_to" ] && quote=(--data-urlencode "reply_parameters={\"message_id\":$reply_to,\"allow_sending_without_reply\":true}")
          dir="$(mktemp -d)"
          printf '%s\n' "$1" | split -C 3500 - "$dir/part."
          for part in "$dir"/part.*; do
            api sendMessage --data-urlencode "chat_id=$reply" --data-urlencode "text=$(cat "$part")" \
              --data-urlencode "reply_markup=$kb" --data-urlencode "disable_web_page_preview=true" "''${quote[@]}" -o /dev/null \
              || echo "sendMessage failed" >&2
          done
          rm -rf "$dir"
          confirm_kb=""
          reply_to=""
        }

        # --- 🖼 Slideshow (owner only): Telegram media -> Google Drive folder Slideshow, streamed, no copy on disk
        slide_conf=${slideConf} # rclone remote "slideshow", written by sudo slideshow-setup
        slide_dir="slideshow:Slideshow"
        slide_max=$((20 * 1024 * 1024)) # the Bot API's getFile limit
        rc() { timeout 150 rclone --config "$slide_conf" --cache-dir /tmp/rclone --low-level-retries 3 "$@"; }
        size_h() { numfmt --to=iec --suffix=B "$1"; }
        slide_ready() {
          [ -s "$slide_conf" ] && return 0
          send "🖼 Google Drive is not connected yet: run sudo slideshow-setup on the server."
          return 1
        }

        slide_upload() { # MESSAGE_ID FILE_ID SIZE NAME KIND
          local msg=$1 fid=$2 size=$3 name=$4 kind=$5 label path ext dest
          [ "$pending" = slide_clear ] && pending="" # a confirmation to empty the folder no longer covers what is in it
          label="''${name:-$kind}"
          [ "$size" -gt 0 ] && label="$label, $(size_h "$size")"
          reply_to=$msg
          slide_ready || return 0
          if [ "$size" -gt "$slide_max" ]; then
            reply_to=$msg
            send "⏭ Skipped $label: Telegram lets bots download files up to 20 MB only. Put this one in Drive by hand."
            return 0
          fi
          path="$(api getFile --data-urlencode "file_id=$fid" | jq -r '.result.file_path // empty')" || path=""
          if [ -z "$path" ]; then
            reply_to=$msg
            send "⏭ Skipped $label: Telegram did not hand it over (bots can download files up to 20 MB only)."
            return 0
          fi
          ext=""
          [[ "$path" == *.* ]] && ext=".''${path##*.}"
          dest="$(date +%Y%m%d-%H%M%S)_''${msg}_''${name:-$kind$ext}" # time + message id: names sort in the order sent
          systemd-notify WATCHDOG=1 || true
          if printf 'url = "https://api.telegram.org/file/bot%s/%s"\n' "$token" "$path" | curl -K - -fsS --max-time 120 \
            | rc rcat "$slide_dir/$dest"; then
            echo "slideshow: uploaded $dest"
            api setMessageReaction --data-urlencode "chat_id=$reply" --data "message_id=$msg" \
              --data-urlencode 'reaction=[{"type":"emoji","emoji":"👍"}]' -o /dev/null || true
          else
            rc deletefile "$slide_dir/$dest" </dev/null >/dev/null 2>&1 || true # no half file left behind
            reply_to=$msg
            send "⚠️ Could not put $label in Drive. Forward it again."
          fi
          reply_to=""
        }

        slide_count() { # prints "FILES BYTES", or nothing when Drive cannot be read
          rc size --json "$slide_dir" </dev/null 2>/dev/null | jq -r '"\(.count) \(.bytes)"' || true
        }
        show_slideshow() {
          local n bytes
          slide_ready || return 0
          read -r n bytes <<<"$(slide_count)" || true
          if [ -z "''${n:-}" ]; then
            send "⚠️ Could not read the Drive folder Slideshow."
          else
            send "🖼 Drive folder Slideshow: $n files, $(size_h "$bytes"). Forward photos, videos, round videos or files to add more (up to 20 MB each); /slideshow_clear empties it."
          fi
        }
        offer_slide_clear() {
          local n bytes
          slide_ready || return 0
          read -r n bytes <<<"$(slide_count)" || true
          if [ -z "''${n:-}" ]; then
            send "⚠️ Could not read the Drive folder Slideshow."
          elif [ "$n" = 0 ]; then
            send "🖼 The Drive folder Slideshow is already empty."
          else
            ask slide_clear "$n" "✅ Empty Slideshow" "🗑 Empty the Drive folder Slideshow: $n files, $(size_h "$bytes")? They go to Drive's trash (deleted for good after 30 days). Confirm within 3 minutes."
          fi
        }

        # --- deploy controls (owner only); the work runs in systemd units, which report to Telegram themselves
        ask() { # ask ACTION ARG BUTTON TEXT: offer a confirmation button that is valid for 3 minutes
          pending=$1 pending_arg=$2 pending_at=$(date +%s)
          confirm_kb="$(jq -cn --arg b "$3" '{keyboard: [[{text: $b}], [{text: "✖️ Cancel"}]], resize_keyboard: true, one_time_keyboard: true}')"
          send "$4"
        }
        confirmed() { [ "$pending" = "$1" ] && [ $(($(date +%s) - pending_at)) -le 180 ]; }
        offer_deploy() {
          local info=/var/lib/legkyi-release/info latest live live_commit latest_commit on_main
          timeout 90 systemctl start legkyi-release-info.service 2>/dev/null || true
          val() { sed -n "s/^$1=//p" "$info" 2>/dev/null; }
          latest="$(val latest)" latest_commit="$(val latest_commit)" live="$(val live)" live_commit="$(val live_commit)" on_main="$(val on_main)"
          if [ -z "$latest" ]; then
            send "🚀 No Soup tag on main yet: CI tags the next green merge (docs/deployment.md)."
          elif [ "$(val older)" = yes ]; then
            send "🚀 The live build ($live) is newer than the newest tag $latest: nothing to deploy."
          elif [ "$latest_commit" = "$live_commit" ]; then
            send "🚀 $latest is already live ($live). Nothing to deploy."
          elif ! [[ "$latest" =~ ^Soup\.V[0-9]+(\.[0-9]+)*$ ]]; then
            send "🚀 The newest tag '$latest' has an unexpected name; deploy it by hand: legkyi-deploy --tag"
          else
            ask deploy "$latest" "✅ Deploy $latest" "$(
              echo "🚀 Deploy $latest?"
              echo "Live now: ''${live:-none}$([ "$on_main" = no ] && echo ' (not on main!)')"
              if [ -s /var/lib/legkyi-release/changes ]; then echo; echo "Changes:"; cat /var/lib/legkyi-release/changes; fi
              echo
              echo "Staging check and backups first; automatic rollback if it fails. Confirm within 3 minutes."
            )"
          fi
        }
        offer_rollback() {
          local app=${app.dataDir}/app live prev
          live="$(readlink "$app/current" 2>/dev/null || true)"
          prev="$(find "$app" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -r | grep -A1 -x -F "$live" | sed -n 2p || true)"
          if [ -z "$prev" ]; then
            send "↩️ No older build to go back to (live: ''${live:-none})."
          else
            ask rollback "$prev" "✅ Roll back to $prev" "↩️ Roll back from $live to $prev? Confirm within 3 minutes."
          fi
        }

        dev_state() { # running / starting / off, and the info of a running dev
          # a oneshot unit is "activating" while it runs, which is-active --quiet does not count as active
          if [ "$(systemctl is-active legkyi-dev-up.service || true)" = activating ]; then echo starting
          elif systemctl is-active --quiet legkyi-dev.service; then echo running
          else echo off; fi
        }
        dev_info() { sed 's/^ref=/build: /; s/^started=/started: /' ${devRoot}/info 2>/dev/null || true; }
        offer_dev_up() {
          case "$(dev_state)" in
            starting) send "🧪 Dev is being built and started already. I will report when it is up." ;;
            running)
              ask dev_up restart "✅ Restart dev" "$(
                echo "🧪 Dev is running:"
                dev_info
                echo
                echo "Restart it with the newest dev branch? Its test data stays. Confirm within 3 minutes."
              )"
              ;;
            *) ask dev_up start "✅ Start dev" "🧪 Start dev (the newest dev branch) on its test data? It is built first (a few minutes), runs at most 8 hours and touches nothing in production. Confirm within 3 minutes." ;;
          esac
        }
        offer_dev_down() {
          if [ "$(dev_state)" = off ]; then
            send "🧪 Dev is not running."
          else
            ask dev_down stop "✅ Stop dev" "$(
              echo "🛑 Stop dev?"
              dev_info
              echo
              echo "Its test data stays. Confirm within 3 minutes."
            )"
          fi
        }

        section_health() {
          echo "🩺 Health check (live)"
          legkyi-health -n 2>&1
        }

        section_status() {
          legkyi-status "📊 Status" 2>&1
        }

        section_vps() {
          echo "🖥 VPS $(hostname)"
          echo "Up $(up_human) · since $(up_since)"
          echo "Load $(cut -d' ' -f1-3 /proc/loadavg) on $(nproc) CPUs"
          free -h | awk '/Mem:/{print "RAM: "$3" used / "$2" (available "$7")"} /Swap:/{print "Swap: "$3" / "$2}'
          df -h --output=target,used,size,pcent / /boot | tail -n +2 | awk '{print "Disk "$1": "$2" / "$3" ("$4")"}'
          echo "System: $(readlink /nix/var/nix/profiles/system) · kernel $(uname -r)"
          [ "$(readlink /run/booted-system/kernel)" != "$(readlink /run/current-system/kernel)" ] && echo "⚠️ New kernel installed: reboot to use it"
          echo "SSH bans: $(fail2ban-client status sshd 2>/dev/null | awk -F: '/Currently banned/{gsub(/ /,"",$2); print $2}') now, $(fail2ban-client status recidive 2>/dev/null | awk -F: '/Currently banned/{gsub(/ /,"",$2); print $2}') week-long"
          echo
          echo "Top memory:"
          ps -eo rss=,comm= --sort=-rss | head -n 5 | awk '{printf "  %6.0f MB  %s\n", $1/1024, $2}'
          echo
          failed="$(systemctl list-units --state=failed --no-legend --plain | awk '{print $1}' | paste -sd' ' -)"
          echo "Failed units: ''${failed:-none}"
        }

        section_errors() {
          echo "📜 App warnings and errors, last 24 h (newest 20):"
          journalctl -u legkyi.service -p warning --since -24h -n 20 -o short-iso --no-pager -q 2>&1 | cut -c1-300 || true
          [ -z "$(journalctl -u legkyi.service -p warning --since -24h -n 1 -o cat -q 2>/dev/null)" ] && echo "  none"
          echo
          echo "legkyi.log (last 10 lines):"
          tail -n 10 ${app.dataDir}/logs/legkyi.log 2>/dev/null | cut -c1-300 || echo "  (empty)"
        }

        # system-wide errors: technical, often harmless noise, so a separate button and not part of Full check
        section_syserrors() {
          echo "⚙️ System errors, last 24 h (newest 15):"
          journalctl -p err --since -24h -n 15 -o short-iso --no-pager -q 2>&1 | cut -c1-300 || true
          [ -z "$(journalctl -p err --since -24h -n 1 -o cat -q 2>/dev/null)" ] && echo "  none"
          failed="$(systemctl list-units --state=failed --no-legend --plain | awk '{print $1}' | paste -sd' ' -)"
          if [ -n "$failed" ]; then
            echo
            for u in $failed; do
              echo "❌ $u, last lines:"
              journalctl -u "$u" -n 8 -o cat --no-pager -q 2>&1 | cut -c1-300
            done
          fi
        }

        handle() {
          api sendChatAction --data-urlencode "chat_id=$reply" --data "action=typing" -o /dev/null || true
          case "$1" in
            "🩺 Full check" | /check*) send "$(section_health; echo; section_status; echo; section_vps)"; send "$(section_errors)" ;;
            "📊 Status" | /status*) send "$(section_status)" ;;
            "✅ Health" | /health*) send "$(section_health)" ;;
            "📜 Errors" | /errors* | /logs*) send "$(section_errors)" ;;
            "🖥 VPS" | /vps*) send "$(section_vps)" ;;
            "⚙️ System errors" | /syserrors*) send "$(section_syserrors)" ;;
            "💳 Payments" | /payments*) send "$(legkyi-payments 2>&1)" ;;
            "🚀 Deploy" | /deploy* | "↩️ Rollback" | /rollback* | "✅ Deploy "* | "✅ Roll back to "* | "✖️ Cancel" \
              | "🧪 Dev up" | /devup* | "🛑 Dev down" | /devdown* | "✅ Start dev" | "✅ Restart dev" | "✅ Stop dev" \
              | /slideshow* | "✅ Empty Slideshow")
              if [ "$reply" != "$chat" ]; then
                send "Only the owner can deploy, roll back, run dev or use the slideshow."
                return
              fi
              case "$1" in
                "🧪 Dev up" | /devup* | "🛑 Dev down" | /devdown* | "✅ Start dev" | "✅ Restart dev" | "✅ Stop dev")
                  if [ -z "$dev_row" ]; then
                    send "Dev is not set up on this server (my.legkyi-dev)."
                    return
                  fi
                  ;;
              esac
              case "$1" in
                "🧪 Dev up" | /devup*) offer_dev_up ;;
                "🛑 Dev down" | /devdown*) offer_dev_down ;;
                "✅ Start dev" | "✅ Restart dev")
                  pending_was=$pending
                  pending=""
                  if [ "$pending_was" = dev_up ] && [ $(($(date +%s) - pending_at)) -le 180 ]; then
                    systemctl start --no-block legkyi-dev-up.service
                    send "🧪 Building and starting dev (a few minutes). I will report when it is up."
                  else
                    send "That confirmation expired. Press 🧪 Dev up again."
                  fi
                  ;;
                "✅ Stop dev")
                  pending_was=$pending
                  pending=""
                  if [ "$pending_was" = dev_down ] && [ $(($(date +%s) - pending_at)) -le 180 ]; then
                    systemctl start --no-block legkyi-dev-down.service
                    send "🛑 Stopping dev. I will confirm when it is down."
                  else
                    send "That confirmation expired. Press 🛑 Dev down again."
                  fi
                  ;;
                /slideshow_clear* | /slideshowclear*) offer_slide_clear ;;
                /slideshow*) show_slideshow ;;
                "✅ Empty Slideshow")
                  if confirmed slide_clear; then
                    pending=""
                    if out="$(rc delete "$slide_dir" </dev/null 2>&1)"; then
                      send "🗑 Emptied the Drive folder Slideshow ($pending_arg files moved to Drive's trash)."
                    else
                      send "⚠️ Emptying Slideshow failed: $(tail -n 3 <<<"$out")"
                    fi
                  else
                    pending=""
                    send "That confirmation expired (or new files arrived). Send /slideshow_clear again."
                  fi
                  ;;
                "🚀 Deploy" | /deploy*) offer_deploy ;;
                "↩️ Rollback" | /rollback*) offer_rollback ;;
                "✅ Deploy "*)
                  if confirmed deploy && [ "$1" = "✅ Deploy $pending_arg" ]; then
                    pending=""
                    systemctl start --no-block "legkyi-deploy@$pending_arg.service"
                    send "🚀 Deploying $pending_arg: staging check, backups, switch. I will report the result (a few minutes)."
                  else
                    pending=""
                    send "That confirmation expired. Press 🚀 Deploy again."
                  fi
                  ;;
                "✅ Roll back to "*)
                  if confirmed rollback && [ "$1" = "✅ Roll back to $pending_arg" ]; then
                    pending=""
                    systemctl start --no-block legkyi-rollback.service
                    send "↩️ Rolling back to $pending_arg. I will report the result."
                  else
                    pending=""
                    send "That confirmation expired. Press ↩️ Rollback again."
                  fi
                  ;;
                *)
                  pending=""
                  send "Cancelled."
                  ;;
              esac
              ;;
            /start* | /help* | /menu*)
              owner_help=""
              [ "$reply" = "$chat" ] && owner_help="; 🚀 Deploy = install the newest Soup release (asks to confirm); ↩️ Rollback = back to the previous build; forward photos, videos, round videos or files (up to 20 MB) = they go to the Google Drive folder Slideshow, /slideshow = what is there, /slideshow_clear = empty it (asks to confirm)${lib.optionalString dev "; 🧪 Dev up / 🛑 Dev down = start or stop the dev build (test data) at dev.<domain> (asks to confirm)"}"
              send "Легкий звіт server bot. Press a button: 🩺 Full check = everything; ✅ Health = live checks; 📊 Status = app summary; 📜 Errors = recent app warnings and errors; 🖥 VPS = server resources; ⚙️ System errors = system-wide errors (often harmless noise); 💳 Payments = upcoming payments and running costs$owner_help."
              ;;
            *) send "Unknown command. Use the buttons below." ;;
          esac
        }

        api setMyCommands --data-urlencode 'commands=[{"command":"check","description":"Full check: health, status, VPS, errors"},{"command":"health","description":"Live health checks"},{"command":"status","description":"App status"},{"command":"errors","description":"Recent warnings and errors"},{"command":"vps","description":"Server resources"},{"command":"syserrors","description":"System-wide errors and failed services"},{"command":"payments","description":"Upcoming payments and running costs"},{"command":"deploy","description":"Deploy the newest release (owner)"},{"command":"rollback","description":"Back to the previous build (owner)"},{"command":"slideshow","description":"Files waiting in the Drive folder Slideshow (owner)"},{"command":"slideshow_clear","description":"Empty the Drive folder Slideshow (owner)"}${lib.optionalString dev '',{"command":"devup","description":"Start dev on test data (owner)"},{"command":"devdown","description":"Stop dev (owner)"}''}]' -o /dev/null || true

        # start after the newest pending update: commands sent while the bot was down are not replayed
        offset="$(api getUpdates --data offset=-1 --data timeout=0 | jq -r '(.result[-1].update_id // -1) + 1')" || offset=0
        echo "legkyi-bot listening (chats:$allowed)"
        systemd-notify --ready --status="listening for chats:$allowed" || true
        while true; do
          systemd-notify WATCHDOG=1 || true # every loop (at most ~70 s apart); a hung bot is restarted
          if ! resp="$(api getUpdates --data "offset=$offset" --data timeout=50 --data-urlencode 'allowed_updates=["message"]')"; then
            sleep 5
            continue
          fi
          # fields split on \x1f (not tab: empty fields must survive read): update, chat, message, text, then the
          # file of a photo / video / round video / file / GIF / audio / voice: id, size, name, kind
          while IFS=$'\x1f' read -r id from msg text fid fsize fname kind; do
            offset=$((id + 1))
            if [ -z "$from" ] || [[ "$allowed" != *" $from "* ]]; then
              echo "ignored a message from chat $from" >&2
              continue
            fi
            reply="$from"
            if [ -n "$fid" ]; then
              echo "media from $from: $kind ''${fname:-} ($fsize bytes)"
              if [ "$reply" = "$chat" ]; then
                slide_upload "$msg" "$fid" "$fsize" "$fname" "$kind"
              else
                send "Only the owner can add files to the slideshow."
              fi
              continue
            fi
            echo "command from $from: $text"
            handle "$text"
          done < <(jq -r '
            .result[] | .message as $m
            | ($m.document // $m.video // $m.video_note // $m.animation // $m.audio // $m.voice // (($m.photo // []) | last) // {}) as $f
            | [ .update_id, ($m.chat.id // ""), ($m.message_id // 0), (($m.text // "") | gsub("[\t\n\u001f]"; " ")),
                ($f.file_id // ""), ($f.file_size // 0), (($f.file_name // "") | gsub("[/\\\\\t\n\u001f]"; "_")),
                (if $m.video_note then "round_video" elif $m.animation then "animation" elif $m.video then "video"
                 elif $m.photo then "photo" elif $m.audio then "audio" elif $m.voice then "voice"
                 elif $m.document then "file" else "" end) ]
            | map(tostring) | join("\u001f")' <<<"$resp")
        done
      '';
    };

    # rclone remote "slideshow" (Google Drive, scope drive.file) for the bot's 🖼 Slideshow; in the bot's
    # writable state dir because rclone writes refreshed tokens back into it
    slideConf = "/var/lib/legkyi-monitor/slideshow-rclone.conf";
    slideshowSetup = pkgs.writeShellApplication {
      name = "slideshow-setup";
      runtimeInputs = with pkgs; [rclone coreutils systemd];
      text = ''
        conf=${slideConf}
        if [ "$(id -u)" != 0 ]; then
          echo "Run it as root: sudo slideshow-setup" >&2
          exit 1
        fi
        cat <<'EOF'
        Connects the Telegram bot to Google Drive: forwarded media go to the folder "Slideshow".

        1. On a computer with a browser run:
             nix run nixpkgs#rclone -- authorize drive eyJzY29wZSI6ImRyaXZlLmZpbGUifQ
           (scope drive.file: the server can only see the files it uploads itself, nothing else in your Drive)
        2. Sign in with the Google account that should get the files and allow access.
        3. Paste here the token line it prints (it starts with {"access_token").
        EOF
        read -r -p "token: " tok
        case "$tok" in
          \{*refresh_token*\}) ;;
          *)
            echo "That does not look like an rclone token; nothing changed." >&2
            exit 1
            ;;
        esac
        install -d -m 0700 "$(dirname "$conf")"
        umask 077
        printf '[slideshow]\ntype = drive\nscope = drive.file\ntoken = %s\n' "$tok" >"$conf.new"
        if rclone --config "$conf.new" mkdir slideshow:Slideshow && rclone --config "$conf.new" lsf slideshow:Slideshow >/dev/null; then
          mv -f "$conf.new" "$conf"
          echo "Done: the Drive folder Slideshow is ready. Forward media to the bot; /slideshow_clear empties the folder."
        else
          rm -f "$conf.new"
          echo "Google Drive did not accept the token; nothing changed. Run slideshow-setup again." >&2
          exit 1
        fi
      '';
    };

    sandbox = {
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      ReadOnlyPaths = [app.dataDir];
      StateDirectory = "legkyi-monitor";
      StateDirectoryMode = "0700";
    };
  in {
    options.my.legkyi-monitor.enable = lib.mkEnableOption "Legkyi health checks and Telegram alerts";
    config = lib.mkIf config.my.legkyi-monitor.enable {
      environment.systemPackages = [health status payments slideshowSetup];
      services.telegram-notify.botUnits = ["legkyi-bot.service"];
      systemd = {
        services = {
          legkyi-bot = {
            description = "Легкий звіт Telegram bot (on-demand status, health and error logs)";
            # part of the app (legkyi.target) but not bound to legkyi.service: it must keep answering when the app is down
            wantedBy = ["legkyi.target"];
            partOf = ["legkyi.target"];
            wants = ["network-online.target"];
            after = ["network-online.target" "legkyi.service"];
            onFailure = ["notify-failure@%n.service"];
            environment.LANG = "C.UTF-8";
            startLimitIntervalSec = 0;
            serviceConfig =
              sandbox
              // {
                Type = "notify";
                NotifyAccess = "all"; # pings come from systemd-notify, a child of the script
                WatchdogSec = "3min";
                TimeoutStartSec = "2min";
                ExecStart = lib.getExe bot;
                Restart = "always";
                RestartSec = "10s";
              };
          };
          legkyi-monitor = {
            description = "Легкий звіт health checks";
            partOf = ["legkyi.target"];
            after = ["network-online.target"];
            wants = ["network-online.target"];
            onFailure = ["notify-failure@%n.service"];
            serviceConfig =
              sandbox
              // {
                Type = "oneshot";
                ExecStart = lib.getExe health;
                TimeoutStartSec = "15min"; # the checks take under a minute; the rest is for Telegram retries
              };
          };
          legkyi-daily-report = {
            description = "Легкий звіт daily status report";
            partOf = ["legkyi.target"];
            after = ["network-online.target"];
            wants = ["network-online.target"];
            onFailure = ["notify-failure@%n.service"];
            script = "{ ${lib.getExe status}; echo; ${lib.getExe payments}; } | ${notify} -s";
            serviceConfig = sandbox // {Type = "oneshot";};
          };
          legkyi-payments = {
            description = "Легкий звіт payments: refresh the whois and R2 figures, send due-date reminders";
            partOf = ["legkyi.target"];
            after = ["network-online.target"];
            wants = ["network-online.target"];
            onFailure = ["notify-failure@%n.service"];
            script = "${lib.getExe payments} refresh || true; ${lib.getExe payments} remind";
            serviceConfig =
              sandbox
              // {
                Type = "oneshot";
                TimeoutStartSec = "5min";
              };
          };
        };

        timers = {
          legkyi-monitor = {
            wantedBy = ["legkyi.target"];
            partOf = ["legkyi.target"];
            timerConfig = {
              OnBootSec = "3min";
              OnUnitInactiveSec = "1min";
              AccuracySec = "10s";
            };
          };
          legkyi-daily-report = {
            wantedBy = ["legkyi.target"];
            partOf = ["legkyi.target"];
            timerConfig = {
              OnCalendar = "*-*-* 09:00:00";
              Persistent = true;
            };
          };
          legkyi-payments = {
            wantedBy = ["legkyi.target"];
            partOf = ["legkyi.target"];
            timerConfig = {
              OnCalendar = "*-*-* 08:50:00"; # before the 09:00 report, which includes the summary
              Persistent = true;
            };
          };
        };
      };
    };
  };
}
