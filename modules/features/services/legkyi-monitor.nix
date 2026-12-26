# Health checks for the Легкий звіт server, with Telegram alerts (needs telegram-notify).
#
# Every minute: the service, /healthz on 127.0.0.1, the Cloudflare Tunnel (cloudflared /ready and the
# public URL from .env), backup freshness, the last restore drill, disk, /boot, memory, failed systemd units; and a
# ping to HEARTBEAT_URL (.env, optional), so an outside service notices when this server is gone.
# A check alerts after 2 failures in a row (no flapping noise), reminds every 6 hours while it stays
# broken, and is deleted on recovery (the card lists the outage with its length). State: /var/lib/legkyi-monitor.
#
# The Telegram bot keeps ONE pinned message in the chat, the card, and edits it: live state, recent news and buttons.
# Only trouble makes a message of its own (an edit makes no sound). There is no daily report: the card is always there.
#   legkyi-status        print the status in the terminal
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
      if [[ -n "$public_url" && ! "$public_url" =~ ^https://[A-Za-z0-9.-]+/?$ ]]; then public_url="https://invalid.invalid"; fi
      public_url="''${public_url%/}"
      backup_every="$(grep -E '^BACKUP_EVERY_MIN=' "$data/.env" 2>/dev/null | tail -n1 | cut -d= -f2- || true)"
      if [[ "$backup_every" =~ ^[0-9]{1,4}$ ]] && (( 10#$backup_every >= 1 && 10#$backup_every <= 1440 )); then
        backup_every=$((10#$backup_every))
      else
        backup_every=60
      fi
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
        failing="" oks=0 complete=false checked=0 expected=7
        if ! $dry; then echo "$now 0 incomplete 0" >"$state/summary.new"; mv "$state/summary.new" "$state/summary"; fi
        flush() {
          local m kind name
          if ! $dry && $complete && [ "$checked" -eq "$expected" ]; then # commit only after all checks
            printf '%s' "$failing" >"$state/failing.new" && mv "$state/failing.new" "$state/failing"
            echo "$now $oks complete $checked" >"$state/summary.new" && mv "$state/summary.new" "$state/summary"
          fi
          for m in "''${queue[@]}"; do
            kind="''${m%%|*}" m="''${m#*|}"
            case "$kind" in
              news) ${notify} -s "$m" || true ;;
              over) ${notify} -d "check-$m" || true ;;
              alert:*) name="''${kind#alert:}"; if TELEGRAM_REQUIRE_ACK=1 ${notify} -k "check-$name" -b "$(alert_buttons "$name")" "$m"; then
                sed -i "s/^alerted=.*/alerted=$now/" "$state/$name"
                echo sent >"$state/delivery-$name"
              else
                echo failed >"$state/delivery-$name"
              fi ;;
              *) ${notify} "$m" || true ;;
            esac
          done
        }
        trap flush EXIT
        # the buttons under an alert; legkyi-bot answers them (check_buttons there draws the same ones)
        alert_buttons() {
          local log='{"text":"📜 Log","callback_data":"log:'"$1"'"}' mute='{"text":"🔕 Mute for a day","callback_data":"mute:'"$1"'"}'
          case "$1" in
            service | app | tunnel | public) echo '{"inline_keyboard":[['"$log"',{"text":"🔁 Restart the app","callback_data":"restart:'"$1"'"}],['"$mute"']]}' ;;
            *) echo '{"inline_keyboard":[['"$log,$mute"']]}' ;;
          esac
        }

        # report NAME OK|FAIL DETAIL
        report() {
          local name=$1 status=$2 detail=$3 f="$state/$1" count=0 since=$now alerted=0 muted=0
          checked=$((checked + 1))
          $verbose && printf '%-14s %-4s %s\n' "$name" "$status" "$detail"
          if $dry; then
            if [ "$status" = OK ]; then echo "✅ $name: $detail"; else echo "❌ $name: $detail"; fi
            return
          fi
          # shellcheck disable=SC1090
          [ -f "$f" ] && . "$f"
          if [ "$status" = OK ]; then
            oks=$((oks + 1))
            if [ "$alerted" -gt 0 ]; then
              queue+=("over|$name" "news|✅ $name recovered after $(dur $((now - since))). $detail")
            fi
            rm -f "$f"
            return
          fi
          [ "$count" -eq 0 ] && since=$now
          count=$((count + 1))
          failing+="$name"$'\t'"$since"$'\t'"$(tr '\n\t' '  ' <<<"$detail")"$'\n'
          muted="$(cat "$state/mute-$name" 2>/dev/null || echo 0)"
          if [ "$count" -ge "$threshold" ] && [ "$muted" -le "$now" ] && { [ "$alerted" -eq 0 ] || [ $((now - alerted)) -ge "$remind" ]; }; then
            if [ "$alerted" -eq 0 ]; then
              queue+=("alert:$name|🚨 $name: $detail")
            else
              queue+=("alert:$name|🚨 still failing for $(dur $((now - since))): $name: $detail")
            fi
            echo queued >"$state/delivery-$name"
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
          expected=$((expected + 2))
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
          queue+=("news|♻️ Watchdog: restarting legkyi ($name failed $count checks in a row)")
          systemctl restart --no-block legkyi.service || queue+=("ring|🚨 Watchdog could not restart legkyi")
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
          expected=$((expected + 1))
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
          expected=$((expected + 2))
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
          else
            report drill FAIL "no successful restore drill yet"
          fi
        fi

        # 8. any failed systemd unit
        failed="$(systemctl list-units --state=failed --no-legend --plain | awk '{print $1}' | paste -sd' ' -)"
        if [ -z "$failed" ]; then report units OK "no failed units"; else report units FAIL "failed units: $failed"; fi

        $dry && exit 0
        complete=true
        # Dead man's switch: an outside service (e.g. healthchecks.io) that alerts when these pings stop, because a
        # server that is down cannot report itself. Optional: a line HEARTBEAT_URL=https://... in the app's .env.
        heartbeat="$(envval HEARTBEAT_URL)"
        if [[ "$heartbeat" =~ ^https://[A-Za-z0-9./_?=%:+-]+$ ]]; then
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
    #   legkyi-payments            print the summary (bot: 📊 Details)
    #   legkyi-payments due        only what is due soon, for the card
    #   legkyi-payments refresh    update the whois and R2 figures
    #   legkyi-payments remind     Telegram: a message for bills 1/0 days ahead, the domain 7/3/1/0 and R2 near the paid tier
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
              1) ${notify} -k "bill-$name" "💳 $name: ''${amount:-payment} due tomorrow ($nd)" ;;
              0) ${notify} -k "bill-$name" "💳 $name: ''${amount:-payment} due TODAY ($nd)" ;;
            esac
          done < <(bills)
          if [ -s "$state/domain-expiry" ]; then
            exp="$(cat "$state/domain-expiry")"; left="$(days_to "$exp")"
            case "$left" in
              7 | 3 | 1 | 0) ${notify} -k domain "🌐 Domain $domain expires $exp (in $left days): renew it at the registrar" ;;
            esac
            [ "$left" -lt 0 ] && ${notify} -k domain "🚨 Domain $domain EXPIRED on $exp"
          fi
          b="$(r2_bytes)"
          [ -n "$b" ] && [ "$b" -gt 8000000000 ] && ${notify} -k r2-size "💾 R2 backups use $((b / 1000000)) MB: close to the 10 GB free tier"
          return 0
        }

        due() {
          local name due every amount nd left
          while IFS='|' read -r name due every amount; do
            name="$(trim "$name")"; due="$(trim "$due")"; every="$(trim "$every")"; amount="$(trim "$amount")"
            nd="$(next_due "$due" "''${every:-0}")"; left="$(days_to "$nd")"
            if [ "$left" -ge 0 ] && [ "$left" -le 7 ]; then echo "💳 $name: ''${amount:-payment} in $left d ($nd)"; fi
          done < <(bills)
          if [ -s "$state/domain-expiry" ]; then
            left="$(days_to "$(cat "$state/domain-expiry")")"
            if [ "$left" -le 30 ]; then echo "🌐 Domain $domain: renew it, $left d left"; fi
          fi
        }

        if [ ! -e "$conf" ] && [ -w "$state" ]; then
          printf '%s\n' "# Bills paid by hand, one per line: name | a due date YYYY-MM-DD | every N months | amount" \
            "# e.g.  Contabo VPS | 2027-01-05 | 1 | €5.50" >"$conf"
        fi
        case "''${1:-report}" in
          refresh) refresh ;;
          remind) remind ;;
          due) due ;;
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
        bans="$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Currently banned/{gsub(/ /,"",$2); print $2}')" || bans="?" # fail2ban down must not blank the whole report
        booted="$(readlink /run/booted-system/kernel)"; current="$(readlink /run/current-system/kernel)"
        reboot=""; [ "$booted" != "$current" ] && reboot=$'\n⚠️ New kernel installed: reboot to use it'

        cat <<EOF
        ''${1:-📊 Status}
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

    # Telegram bot: answers ONLY the configured chats (anything else is ignored and logged).
    # The card is one pinned message that the bot edits: state, news, and the buttons 📊 Details · 📜 Problems ·
    # 🔄 Check now, for the owner's chat also 🚀 Release (deploy, roll back) and 🧪 Dev. Each opens inside the card and
    # closes by itself; what starts something asks for a confirmation, valid 3 minutes. Any text (/start) brings the card
    # down to the bottom of the chat, and the text is deleted. The bot itself is read-only: deploys, rollbacks, restarts
    # and dev run in their own units.
    # 🖼 Slideshow: photos, videos, round videos and files the OWNER sends or forwards are streamed from
    # Telegram straight into the Google Drive folder "Slideshow" (curl | rclone rcat: nothing lands on disk), one
    # subfolder per case. The case is the one set with /case NAME; without it, a forwarded file goes to the folder
    # of the person it was forwarded from, anything else to "Unsorted". A file that reached Drive is deleted from
    # the chat; the card counts what was saved. /slideshow lists the case folders and empties one or all.
    # Bots can download files up to 20 MB only; a bigger file is skipped and the bot says which one.
    dev = config.my.legkyi-dev.enable or false;
    devRoot = "/var/lib/legkyi-dev";
    bot = pkgs.writeShellApplication {
      name = "legkyi-bot";
      runtimeInputs = with pkgs; [curl jq coreutils gnugrep gnused gawk systemd procps findutils fail2ban rclone glibc.bin status payments];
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

        dev_row="${lib.optionalString dev "yes"}" # 🧪 Dev is offered when my.legkyi-dev is on
        reply_to=""   # set for one message: the message id it answers
        pending="" pending_at=0 # the action waiting for a confirmation

        # send TEXT, about files only (everything else is on the card): split on line boundaries into messages below Telegram's 4096-character limit
        send() {
          local dir part quote=()
          [ -n "$reply_to" ] && quote=(--data-urlencode "reply_parameters={\"message_id\":$reply_to,\"allow_sending_without_reply\":true}")
          dir="$(mktemp -d)"
          printf '%s\n' "$1" | split -C 3500 - "$dir/part."
          for part in "$dir"/part.*; do
            api sendMessage --data-urlencode "chat_id=$reply" --data-urlencode "text=$(cat "$part")" \
              --data-urlencode 'reply_markup={"inline_keyboard":[[{"text":"🗑 Dismiss","callback_data":"dismiss"}]]}' --data-urlencode "disable_web_page_preview=true" "''${quote[@]}" -o /dev/null \
              || echo "sendMessage failed" >&2
          done
          rm -rf "$dir"
          reply_to=""
        }

        # --- 🖼 Slideshow (owner only): Telegram media -> Google Drive folder Slideshow/<case>, streamed, no copy on disk
        slide_conf=${slideConf} # rclone remote "slideshow", written by sudo slideshow-setup
        slide_dir="slideshow:Slideshow"
        slide_max=$((20 * 1024 * 1024)) # the Bot API's getFile limit
        slide_warned_at=0 # when the "Drive is not connected" answer was last sent
        slide_case_file=${stateDir}/slide-case # the case set with /case NAME; kept across restarts
        slide_saved_at=0 slide_saved_n=0 slide_saved_to="" # what the card shows about the latest uploads
        slide_folders=() # the case folders as /slideshow last listed them; its buttons point into this list
        slide_clear_target="" # what the pending confirmation empties: a case folder, or nothing for all of Slideshow
        rc() { timeout 150 rclone --config "$slide_conf" --cache-dir /tmp/rclone --low-level-retries 3 "$@"; }
        size_h() { numfmt --to=iec --suffix=B "$1"; }
        slide_ready() {
          [ -s "$slide_conf" ] && return 0
          send "🖼 Google Drive is not connected yet: run sudo slideshow-setup on the server."
          return 1
        }
        # a folder name from free text: one line, no slashes (nor ; and =, which the buttons use), at most 80 characters
        folder_name() {
          local f
          f="$(tr '/\\;=\000-\037' ' ' <<<"$1" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]]+/ /g')"
          printf '%s' "''${f:0:80}"
        }
        slide_case() { cat "$slide_case_file" 2>/dev/null || true; }

        slide_upload() { # MESSAGE_ID FILE_ID SIZE NAME KIND ORIGIN (who it was forwarded from, or empty)
          local msg=$1 fid=$2 size=$3 name=$4 kind=$5 origin=$6 label path ext dest folder
          [[ "$pending" == slide_clear* ]] && pending="" # a confirmation to empty a folder no longer covers what is in it
          label="''${name:-$kind}"
          [ "$size" -gt 0 ] && label="$label, $(size_h "$size")"
          if [ ! -s "$slide_conf" ]; then
            # one warning per batch, not one per forwarded file: at most every 10 minutes
            if [ $(($(date +%s) - slide_warned_at)) -ge 600 ]; then
              slide_warned_at=$(date +%s)
              reply_to=$msg
              send "🖼 Google Drive is not connected yet: run sudo slideshow-setup on the server. Files sent until then are not saved; forward them again afterwards."
            fi
            return 0
          fi
          folder="$(slide_case)"
          [ -n "$folder" ] || folder="$(folder_name "$origin")"
          [ -n "$folder" ] || folder=Unsorted
          if [ "$size" -gt "$slide_max" ]; then
            reply_to=$msg
            send "⏭ Skipped $label: Telegram lets bots download files up to 20 MB only. Put this one in Drive by hand ($folder)."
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
            | rc rcat "$slide_dir/$folder/$dest"; then
            echo "slideshow: uploaded $folder/$dest"
            # it is in Drive now: the chat keeps nothing (a message too old to delete gets a 👍 instead)
            drop "$reply" "$msg" || api setMessageReaction --data-urlencode "chat_id=$reply" --data "message_id=$msg" \
              --data-urlencode 'reaction=[{"type":"emoji","emoji":"👍"}]' -o /dev/null || true
            if [ "$folder" = "$slide_saved_to" ] && [ $(($(date +%s) - slide_saved_at)) -lt 3600 ]; then
              slide_saved_n=$((slide_saved_n + 1))
            else
              slide_saved_n=1 slide_saved_to=$folder
            fi
            slide_saved_at=$(date +%s)
          else
            rc deletefile "$slide_dir/$folder/$dest" </dev/null >/dev/null 2>&1 || true # no half file left behind
            reply_to=$msg
            send "⚠️ Could not put $label in Drive ($folder). Forward it again."
          fi
          reply_to=""
        }

        # slide_list: "FILES BYTES FOLDER" per case folder, most files first; a file outside any folder counts as "(loose)".
        # Fails when Drive cannot be read.
        slide_list() {
          local out
          out="$(rc lsjson -R --files-only "$slide_dir" </dev/null 2>/dev/null)" || return 1
          jq -r 'map({f: (if (.Path | contains("/")) then (.Path | split("/")[0]) else "(loose)" end), b: .Size})
            | group_by(.f) | map("\(length) \(map(.b) | add) \(.[0].f)") | sort_by(split(" ")[0] | tonumber) | reverse | .[]' <<<"$out"
        }
        dev_state() { # running / starting / off, and the info of a running dev
          # a oneshot unit is "activating" while it runs, which is-active --quiet does not count as active
          if [ "$(systemctl is-active legkyi-dev-up.service || true)" = activating ]; then echo starting
          elif systemctl is-active --quiet legkyi-dev.service; then echo running
          else echo off; fi
        }
        dev_info() { sed 's/^ref=/build: /; s/^started=/started: /' ${devRoot}/info 2>/dev/null || true; }
        section_status() {
          legkyi-status "📊 Status" 2>&1 | sed '/^Host:/,$d' # the host part is in section_vps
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

        section_problems() {
          local u failed name since detail
          echo "📜 Problems"
          if [ -s "$state/failing" ]; then
            while IFS=$'\t' read -r name since detail; do
              echo "❌ $name since $(date -d "@$since" '+%d.%m %H:%M'): ''${detail:0:300}"
            done <"$state/failing"
          else
            echo "✅ No failing checks"
          fi
          failed="$(systemctl list-units --state=failed --no-legend --plain | awk '{print $1}')"
          for u in $failed; do
            echo
            echo "❌ $u, last lines:"
            journalctl -u "$u" -n 5 -o cat --no-pager -q 2>&1 | cut -c1-200
          done
          echo
          echo "App warnings, last 24 h (newest 8):"
          journalctl -u legkyi.service -p warning --since -24h -n 8 -o short-iso --no-pager -q 2>&1 | cut -c1-200 || true
          [ -z "$(journalctl -u legkyi.service -p warning --since -24h -n 1 -o cat -q 2>/dev/null)" ] && echo "none"
          echo
          echo "System errors, last 24 h (newest 5; often harmless noise):"
          journalctl -p err --since -24h -n 5 -o short-iso --no-pager -q 2>&1 | cut -c1-200 || true
          [ -z "$(journalctl -p err --since -24h -n 1 -o cat -q 2>/dev/null)" ] && echo "none"
          true
        }

        # --- the card: one pinned message per chat, edited in place. Every screen opens inside it; without a tap it
        # goes back to the home screen, which shows the live state. Nothing else is posted, except answers about files.
        state=${stateDir}
        feed=/var/lib/telegram-notify/feed
        cards="$state/cards"
        mkdir -p "$cards"
        declare -A screen=() screen_until=() shown=() shown_at=()

        # call METHOD ARGS: like api, but prints Telegram's answer also when it refuses
        call() {
          local method=$1
          shift
          printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$token" "$method" | curl -K - -sS --max-time 30 "$@"
        }
        # buttons ROW...: a row is "Label=data;Label=data"
        buttons() {
          printf '%s\n' "$@" | jq -Rnc '{inline_keyboard: [inputs | select(. != "") | split(";") | map(split("=") | {text: .[0], callback_data: .[1]})]}'
        }
        drop() { api deleteMessage --data-urlencode "chat_id=$1" --data "message_id=$2" -o /dev/null 2>/dev/null; }

        # new_card CHAT TEXT BUTTONS: post and pin a card at the bottom of the chat; the old one goes away
        new_card() {
          local c=$1 id old
          old="$(cat "$cards/$c" 2>/dev/null || true)"
          id="$(call sendMessage --data-urlencode "chat_id=$c" --data-urlencode "text=$2" --data-urlencode "reply_markup=$3" \
            --data "disable_notification=true" --data "disable_web_page_preview=true" | jq -r '.result.message_id // empty')" || id=""
          if [ -z "$id" ]; then echo "the card could not be sent to $c" >&2; return 1; fi
          echo "$id" >"$cards/$c"
          api pinChatMessage --data-urlencode "chat_id=$c" --data "message_id=$id" --data "disable_notification=true" -o /dev/null 2>/dev/null || true
          if [ -n "$old" ] && ! drop "$c" "$old"; then # older than 48 h: it cannot be deleted
            api unpinChatMessage --data-urlencode "chat_id=$c" --data "message_id=$old" -o /dev/null 2>/dev/null || true
            api editMessageText --data-urlencode "chat_id=$c" --data "message_id=$old" --data-urlencode "text=⬇️ The card moved down." -o /dev/null 2>/dev/null || true
          fi
        }
        # render CHAT TEXT BUTTONS: put it on the card; nothing is sent when it already says so (the clock moves every 5 min)
        render() {
          local c=$1 text="''${2:0:3800}" kb=$3 id now resp why
          now="$(date +%s)"
          if [ "''${shown[$c]:-}" = "$text$kb" ] && [ $((now - ''${shown_at[$c]:-0})) -lt 300 ]; then return 0; fi
          id="$(cat "$cards/$c" 2>/dev/null || true)"
          local full
          full="$text"$'\n\n'"🕐 $(date '+%d.%m %H:%M')"
          if [ -n "$id" ]; then
            resp="$(call editMessageText --data-urlencode "chat_id=$c" --data "message_id=$id" --data-urlencode "text=$full" \
              --data-urlencode "reply_markup=$kb" --data "disable_web_page_preview=true")" || return 0 # Telegram unreachable: next round
            why="$(jq -r 'if .ok then "" else (.description // "?") end' <<<"$resp" 2>/dev/null || echo "bad answer")"
            case "$why" in
              "" | *"not modified"*) shown[$c]="$text$kb"; shown_at[$c]=$now; return 0 ;;
              *"message to edit not found"* | *"can't be edited"* | *MESSAGE_ID_INVALID*) ;; # deleted by hand: a new one
              *) echo "the card in $c was not updated: $why" >&2; return 0 ;;
            esac
          fi
          if new_card "$c" "$full" "$kb"; then shown[$c]="$text$kb"; shown_at[$c]=$now; fi
        }

        ago() { local s=$1; if [ "$s" -ge 86400 ]; then echo "$((s / 86400)) d"; elif [ "$s" -ge 3600 ]; then echo "$((s / 3600)) h"; else echo "$((s / 60)) min"; fi; }
        release() { sed -n "s/^$1=//p" /var/lib/legkyi-release/info 2>/dev/null || true; }
        # the tag that can be deployed now, or nothing
        new_release() {
          local latest
          latest="$(release latest)"
          if [ -n "$latest" ] && [ "$(release older)" != yes ] && [ "$(release latest_commit)" != "$(release live_commit)" ] \
            && [[ "$latest" =~ ^Soup\.V[0-9]+(\.[0-9]+)*$ ]]; then echo "$latest"; fi
        }
        # work going on now, one line each
        working() {
          systemctl list-units --no-legend --plain --state=activating 'legkyi-deploy@*' legkyi-rollback.service legkyi-dev-up.service 2>/dev/null \
            | awk '{print $1}' | while read -r u; do
              case "$u" in
                legkyi-deploy@*) u="''${u#legkyi-deploy@}"; echo "⏳ Deploying ''${u%.service}: staging check, backups, switch" ;;
                legkyi-rollback*) echo "⏳ Rolling back" ;;
                legkyi-dev-up*) echo "⏳ Building and starting dev" ;;
              esac
            done
        }

        home_text() { # CHAT
          local at=0 ok=0 phase="" checked=0 now n name since detail until new live
          now="$(date +%s)"
          read -r at ok phase checked <"$state/summary" 2>/dev/null || true
          if [ "''${at:-0}" = 0 ]; then
            echo "⏳ Waiting for the first health check"
          elif [ "$phase" != complete ] || [ "$checked" -lt 7 ] || [ "$at" -gt "$now" ]; then
            echo "⚠️ Incomplete health check"
          elif [ $((now - at)) -gt 600 ]; then
            echo "⚠️ The health checks have not run for $(ago $((now - at)))"
          elif [ -s "$state/failing" ]; then
            n="$(wc -l <"$state/failing")"
            echo "🚨 Problems: $n"
          else
            if [ "$ok" = "$checked" ]; then echo "✅ All $ok checks are fine"; else echo "⚠️ Incomplete results"; fi
          fi
          if [ -s "$state/failing" ]; then
            while IFS=$'\t' read -r name since detail; do
              until="$(cat "$state/mute-$name" 2>/dev/null || echo 0)"
              echo "• $name, $(ago $((now - since)))$([ "$until" -gt "$now" ] && echo " 🔕"): ''${detail:0:200}"
            done <"$state/failing"
          fi
          echo
          live="$(readlink ${app.dataDir}/app/current 2>/dev/null || echo none)"
          echo "App: $live"
          new="$(new_release)"
          [ -n "$new" ] && echo "🆕 Ready to deploy: $new"
          if [ -n "$dev_row" ]; then
            if [ "$(dev_state)" = running ]; then echo "🧪 Dev: $(sed -n 's/^ref=//p' ${devRoot}/info 2>/dev/null)"; else echo "🧪 Dev: off"; fi
          fi
          working
          legkyi-payments due 2>/dev/null || true
          if [ "$1" = "$chat" ] && [ "$slide_saved_at" -gt 0 ] && [ $((now - slide_saved_at)) -lt 3600 ]; then
            echo "🖼 Saved to Drive: $slide_saved_n file(s) in $slide_saved_to, last $(ago $((now - slide_saved_at))) ago"
          fi
          if [ -s "$feed" ]; then
            echo
            echo "Recent"
            tail -n 6 "$feed" | tac | awk -F'\t' '{t = $2; if (length(t) > 160) t = substr(t, 1, 160) "…"; print strftime("%d.%m %H:%M", $1) " " t}'
          fi
        }
        home_buttons() { # CHAT
          local new
          if [ "$1" = "$chat" ]; then
            new="$(new_release)"
            buttons "📊 Details=details;📜 Problems=problems" "🚀 Release''${new:+ 🆕}=release''${dev_row:+;🧪 Dev=dev}" "🔄 Check now=refresh"
          else
            buttons "📊 Details=details;📜 Problems=problems" "🔄 Check now=refresh"
          fi
        }

        # open CHAT SCREEN TEXT BUTTONS SECONDS: a screen that stays for a while, then home comes back by itself
        open() {
          screen[$1]=$2
          screen_until[$1]=$(($(date +%s) + $5))
          render "$1" "$3" "$4"
        }
        home() { screen[$1]=home; render "$1" "$(home_text "$1")" "$(home_buttons "$1")"; }

        # ask CHAT ACTION BUTTON TEXT: a confirmation, valid for 3 minutes and only for what it says
        ask() {
          pending=$2 pending_at=$(date +%s)
          open "$1" confirm "$4"$'\n\n'"Valid for 3 minutes." "$(buttons "$3=do:$2" "✖️ Cancel=home")" 180
        }

        show() { # CHAT SCREEN
          local c=$1 new live prev n bytes name
          case "$2" in
            details)
              open "$c" details "⏳ Collecting…" "$(buttons "⬅️ Back=home")" 600
              open "$c" details "$(section_status; echo; section_vps; echo; legkyi-payments 2>&1)" "$(buttons "⬅️ Back=home")" 600
              ;;
            problems)
              open "$c" problems "$(section_problems)" "$(buttons "🔄 Again=problems;⬅️ Back=home")" 600
              ;;
            release)
              open "$c" release "⏳ Looking for a new release…" "$(buttons "⬅️ Back=home")" 180
              timeout 90 systemctl start legkyi-release-info.service 2>/dev/null || true
              new="$(new_release)"
              live="$(readlink ${app.dataDir}/app/current 2>/dev/null || true)"
              prev="$(previous_build "$live")"
              open "$c" release "$(
                echo "🚀 Release"
                echo "Live now: ''${live:-none}$([ "$(release on_main)" = no ] && echo ' (not on main!)')"
                if [ -n "$new" ]; then
                  echo "New: $new"
                  if [ -s /var/lib/legkyi-release/changes ]; then echo; echo "Changes:"; cut -c1-200 /var/lib/legkyi-release/changes; fi
                elif [ -z "$(release latest)" ]; then
                  echo "No Soup tag on main yet: CI tags the next green merge."
                elif [ "$(release older)" = yes ]; then
                  echo "The live build is newer than the newest tag $(release latest)."
                else
                  echo "Nothing newer to deploy."
                fi
                echo
                echo "Previous build: ''${prev:-none}"
              )" "$(buttons "''${new:+🚀 Deploy $new=ask:deploy:$new}" "''${prev:+↩️ Roll back=ask:rollback}" "⬅️ Back=home")" 600
              ;;
            dev)
              case "$(dev_state)" in
                starting) open "$c" dev "🧪 Dev is being built and started." "$(buttons "⬅️ Back=home")" 60 ;;
                running) open "$c" dev "$(echo "🧪 Dev is running"; dev_info; echo; echo "It follows the dev branch by itself and stops after 8 hours. Its test data stays.")" \
                  "$(buttons "🔁 Restart with the newest dev=ask:dev_up" "🛑 Stop=ask:dev_down" "⬅️ Back=home")" 600 ;;
                *) open "$c" dev "🧪 Dev is off. A new commit on the dev branch starts it by itself." "$(buttons "▶️ Start=ask:dev_up" "⬅️ Back=home")" 600 ;;
              esac
              ;;
            slideshow)
              slide_ready || return 0
              local list rows=() i=0 case_now
              if ! list="$(slide_list)"; then
                open "$c" slideshow "⚠️ Could not read the Drive folder Slideshow." "$(buttons "⬅️ Back=home")" 180
                return 0
              fi
              case_now="$(slide_case)"
              # the buttons point into slide_folders by number: a folder name can be longer than a button's 64 bytes
              slide_folders=()
              while read -r n bytes name; do
                [ -n "''${name:-}" ] || continue
                if [ "$i" -lt 6 ] && [ "$name" != "(loose)" ]; then rows+=("🗑 $name=ask:slide_clear:$i"); fi
                slide_folders+=("$name")
                i=$((i + 1))
              done <<<"$list"
              open "$c" slideshow "$(
                echo "🖼 Drive folder Slideshow"
                if [ -n "$case_now" ]; then echo "Case now: $case_now (every file goes there; /case alone ends it)"
                else echo "No case set: a forwarded file goes to the folder of its sender, the rest to Unsorted. /case NAME sets one."; fi
                echo
                if [ -z "$list" ]; then echo "Empty."; fi
                while read -r n bytes name; do
                  [ -n "''${name:-}" ] || continue
                  echo "📁 $name: $n files, $(size_h "$bytes")"
                done <<<"$list"
                echo
                echo "Forward photos, videos, round videos or files to add more (up to 20 MB each)."
              )" "$(if [ -n "$list" ]; then buttons "''${rows[@]}" "🗑 Empty all=ask:slide_clear;⬅️ Back=home"; else buttons "⬅️ Back=home"; fi)" 600
              ;;
            *) home "$c" ;;
          esac
        }

        previous_build() { # LIVE
          [ -n "$1" ] || return 0
          find ${app.dataDir}/app -mindepth 1 -maxdepth 1 -type d -exec test -f '{}/contract-v1' \; -printf '%f\n' | LC_ALL=C sort -r | grep -A1 -x -F "$1" | sed -n 2p || true
        }

        # what a confirmed button starts; prints the short answer shown over the chat
        run() {
          case "$1" in
            deploy:*) systemctl start --no-block "legkyi-deploy@''${1#deploy:}.service" && echo "Deploying. The card shows how it goes." ;;
            rollback) systemctl start --no-block legkyi-rollback.service && echo "Rolling back. The card shows how it goes." ;;
            dev_up) systemctl start --no-block legkyi-dev-up.service && echo "Building dev, a few minutes." ;;
            dev_down) systemctl start --no-block legkyi-dev-down.service && echo "Stopping dev." ;;
            slide_clear)
              if rc delete "$slide_dir" </dev/null >/dev/null 2>&1; then echo "Emptied. The files are in Drive's trash for 30 days."; else echo "Emptying Slideshow failed."; fi
              ;;
            slide_clear:*) # one case folder: it and its files go to Drive's trash
              if [ -n "$slide_clear_target" ] && rc purge "$slide_dir/$slide_clear_target" </dev/null >/dev/null 2>&1; then
                echo "$slide_clear_target emptied. The files are in Drive's trash for 30 days."
              else
                echo "Emptying the folder failed."
              fi
              ;;
          esac
        }

        check_buttons() { # CHECK: the buttons of a health alert, as legkyi-health sends them
          case "$1" in
            service | app | tunnel | public) buttons "📜 Log=log:$1;🔁 Restart the app=restart:$1" "🔕 Mute for a day=mute:$1" ;;
            *) buttons "📜 Log=log:$1;🔕 Mute for a day=mute:$1" ;;
          esac
        }
        check_log() { # CHECK
          local u
          case "$1" in
            units)
              for u in $(systemctl list-units --state=failed --no-legend --plain | awk '{print $1}'); do
                echo "$u:"
                journalctl -u "$u" -n 8 -o cat --no-pager -q 2>&1 | cut -c1-200
              done
              ;;
            offsite | drill) journalctl -u 'legkyi-backup*' -u 'legkyi-restore-drill*' -n 12 -o short-iso --no-pager -q 2>&1 | cut -c1-200 ;;
            bot) journalctl -u legkyi-bot.service -n 12 -o short-iso --no-pager -q 2>&1 | cut -c1-200 ;;
            tunnel | public) # the app runs cloudflared itself and writes its output here, not to the journal
              if [ -s ${app.dataDir}/tunnel/cloudflared.log ]; then
                tail -n 12 ${app.dataDir}/tunnel/cloudflared.log | cut -c1-200
              else
                echo "no cloudflared log yet; the app's log:"
                journalctl -u legkyi.service -n 10 -o short-iso --no-pager -q 2>&1 | cut -c1-200
              fi
              ;;
            disk | boot) df -h / /boot 2>/dev/null || true ;;
            memory) ps -eo rss=,comm= --sort=-rss | head -n 8 | awk '{printf "%6.0f MB  %s\n", $1/1024, $2}' ;;
            *) journalctl -u legkyi.service -n 12 -o short-iso --no-pager -q 2>&1 | cut -c1-200 ;;
          esac
        }

        # press CHAT MESSAGE_ID CALLBACK_ID DATA TEXT: a button. Those of an alert change the alert itself, the rest the card.
        press() {
          local c=$1 mid=$2 cb=$3 data=$4 text=$5 toast="" name action
          answer() { api answerCallbackQuery --data-urlencode "callback_query_id=$cb" --data-urlencode "text=$1" -o /dev/null 2>/dev/null || true; }
          case "$data" in
            release | dev | slideshow | ask:* | do:* | restart:* | 'restart!'* | mute:*)
              if [ "$c" != "$chat" ]; then answer "Only the owner can do this."; return 0; fi
              ;;
          esac
          case "$data" in
            do:*)
              action="''${data#do:}"
              if [ "$pending" = "$action" ] && [ $(($(date +%s) - pending_at)) -le 180 ]; then toast="$(run "$action")" || toast="It did not start; see 📜 Problems."; else toast="That confirmation expired."; fi
              pending=""
              answer "$toast"
              home "$c"
              ;;
            ask:deploy:*)
              answer ""
              name="''${data#ask:deploy:}"
              if [ "$name" != "$(new_release)" ]; then show "$c" release; return 0; fi
              ask "$c" "deploy:$name" "✅ Deploy $name" "🚀 Deploy $name to production?"$'\n'"Staging check and backups first; Automatic reversal requires a verified compatible build."
              ;;
            ask:rollback) answer ""; ask "$c" rollback "✅ Roll back" "↩️ Roll back to $(previous_build "$(readlink ${app.dataDir}/app/current)")?" ;;
            ask:dev_up) answer ""; ask "$c" dev_up "✅ Start dev" "🧪 Build and start the newest dev on test data? It takes a few minutes and touches nothing in production." ;;
            ask:dev_down) answer ""; ask "$c" dev_down "✅ Stop dev" "🛑 Stop dev? Its test data stays." ;;
            ask:slide_clear) answer ""; ask "$c" slide_clear "✅ Empty Slideshow" "🗑 Empty the Drive folder Slideshow, every case in it? The files go to Drive's trash (deleted for good after 30 days)." ;;
            ask:slide_clear:*)
              answer ""
              name="''${data#ask:slide_clear:}"
              if [[ ! "$name" =~ ^[0-9]+$ ]] || [ -z "''${slide_folders[$name]:-}" ]; then show "$c" slideshow; return 0; fi
              slide_clear_target="''${slide_folders[$name]}"
              ask "$c" "slide_clear:$name" "✅ Empty $slide_clear_target" "🗑 Empty the case folder $slide_clear_target? It and its files go to Drive's trash (deleted for good after 30 days)."
              ;;
            refresh)
              answer "Checking…"
              timeout 60 systemctl start legkyi-monitor.service 2>/dev/null || true
              shown[$c]="" # so that the clock moves too
              home "$c"
              ;;
            dismiss) answer ""; drop "$c" "$mid" || answer "Telegram lets me delete messages for 48 hours only." ;;
            log:*)
              answer ""
              name="''${data#log:}"
              api editMessageText --data-urlencode "chat_id=$c" --data "message_id=$mid" \
                --data-urlencode "text=$(sed '/^— log —$/,$d' <<<"$text" | head -c 600)"$'\n'"— log —"$'\n'"$(check_log "$name" | head -c 2800 | iconv -c -f utf-8 -t utf-8)" \
                --data-urlencode "reply_markup=$(check_buttons "$name")" -o /dev/null || true
              ;;
            restart:*)
              # a confirmation like the card's: valid for 3 minutes, so an old alert cannot restart the app days later
              answer "Press ✅ Restart now within 3 minutes."
              name="''${data#restart:}"
              pending="restart:$name" pending_at=$(date +%s)
              api editMessageReplyMarkup --data-urlencode "chat_id=$c" --data "message_id=$mid" \
                --data-urlencode "reply_markup=$(buttons "✅ Restart now=restart!:$name;✖️ Cancel=keep:$name")" -o /dev/null || true
              ;;
            'restart!'*)
              name="''${data#restart!}" name="''${name#:}" # buttons sent before this change carry no name
              name="''${name:-app}"
              if [ "$pending" = "restart:$name" ] && [ $(($(date +%s) - pending_at)) -le 180 ]; then
                if systemctl restart --no-block legkyi.service; then answer "Restarting the app."; else answer "The restart did not start."; fi
              else
                answer "That confirmation expired. Press 🔁 Restart the app again."
              fi
              pending=""
              api editMessageReplyMarkup --data-urlencode "chat_id=$c" --data "message_id=$mid" --data-urlencode "reply_markup=$(check_buttons "$name")" -o /dev/null || true
              ;;
            keep:*)
              answer ""
              [[ "$pending" == restart:* ]] && pending=""
              api editMessageReplyMarkup --data-urlencode "chat_id=$c" --data "message_id=$mid" --data-urlencode "reply_markup=$(check_buttons "''${data#keep:}")" -o /dev/null || true
              ;;
            mute:*)
              name="''${data#mute:}"
              if [[ "$name" =~ ^[a-z]+$ ]]; then
                echo $(($(date +%s) + 86400)) >"$state/mute-$name"
                answer "Muted for a day. The card still shows it."
                /run/current-system/sw/bin/telegram-notify -d "check-$name" || true
                home "$c"
              fi
              ;;
            *) answer ""; show "$c" "$data" ;;
          esac
        }

        # any text: the card comes to the bottom of the chat (/slideshow opens that screen on it) and the text goes away
        handle() { # CHAT MESSAGE_ID TEXT
          local c=$1 old
          drop "$c" "$2" || true
          old="$(cat "$cards/$c" 2>/dev/null || true)"
          if [ -n "$old" ]; then
            new_card "$c" "…" '{"inline_keyboard":[]}' || true
            shown[$c]=""
          fi
          if [[ "$3" == /case* ]] && [ "$c" = "$chat" ]; then
            # /case NAME: every file from now on goes to Slideshow/NAME; /case alone: back to sorting by sender
            local name
            name="''${3#/case}"
            name="''${name#@*[[:space:]]}" # /case@botname NAME
            [[ "$name" == @* ]] && name=""
            name="$(folder_name "$(tr '\036' ' ' <<<"$name")")"
            if [ -n "$name" ]; then printf '%s\n' "$name" >"$slide_case_file"; else rm -f "$slide_case_file"; fi
            [[ "$pending" == slide_clear* ]] && pending=""
            show "$c" slideshow
          elif [[ "$3" == /slideshow* ]] && [ "$c" = "$chat" ]; then show "$c" slideshow; else home "$c"; fi
        }

        # The bot's face, set on every start (so BotFather's /setcommands, /setdescription and /setabouttext are
        # overwritten here; only the picture is BotFather's). Strangers see an infrastructure bot with nothing for them.
        api setMyDescription --data-urlencode "description=$(printf '%s\n' \
          "🛠 Infrastructure bot." \
          "It does nothing for anyone, and it shouldn't bother you." \
          "If you know, you know.")" -o /dev/null || true
        api setMyShortDescription --data-urlencode "short_description=Infrastructure bot. Does nothing for anyone. IYKYK." -o /dev/null || true
        # /start for every chat; /slideshow only in the owner's chat, where it does something
        api setMyCommands --data-urlencode 'commands=[{"command":"start","description":"Bring the card down"}]' -o /dev/null || true
        if scope="$(jq -nc --arg c "$chat" '{type: "chat", chat_id: ($c | tonumber)}' 2>/dev/null)"; then
          api setMyCommands --data-urlencode "scope=$scope" \
            --data-urlencode 'commands=[{"command":"start","description":"Bring the card down"},{"command":"slideshow","description":"Case folders in the Drive folder Slideshow"},{"command":"case","description":"/case NAME: next files go to that folder; /case alone: sort by sender"}]' -o /dev/null || true
        fi
        # the big buttons of the old bot stay on the phone until a message takes them away: once per chat
        for c in $allowed; do
          if [ ! -e "$cards/$c.no-keyboard" ]; then
            if mid="$(api sendMessage --data-urlencode "chat_id=$c" --data-urlencode "text=The buttons are on the card now." \
              --data-urlencode 'reply_markup={"remove_keyboard":true}' --data "disable_notification=true" | jq -r '.result.message_id // empty')" && [ -n "$mid" ]; then
              touch "$cards/$c.no-keyboard"
              drop "$c" "$mid" || true
            fi
          fi
        done

        # start after the newest pending update: commands sent while the bot was down are not replayed
        offset="$(api getUpdates --data offset=-1 --data timeout=0 | jq -r '(.result[-1].update_id // -1) + 1')" || offset=0
        for c in $allowed; do home "$c" || true; done
        echo "legkyi-bot listening (chats:$allowed)"
        systemd-notify --ready --status="listening for chats:$allowed" || true
        while true; do
          systemd-notify WATCHDOG=1 || true # every loop (at most ~70 s apart); a hung bot is restarted
          # the card follows: every half minute, every few seconds while something is being deployed or built
          now="$(date +%s)"
          for c in $allowed; do
            if [ "''${screen[$c]:-home}" = home ] || [ "$now" -gt "''${screen_until[$c]:-0}" ]; then home "$c" || true; fi
          done
          wait=30
          [ -n "$(working)" ] && wait=5
          if ! resp="$(api getUpdates --data "offset=$offset" --data "timeout=$wait" --data-urlencode 'allowed_updates=["message","callback_query"]')"; then
            sleep 5
            continue
          fi
          # fields split on \x1f (not tab: empty fields must survive read): update, chat, message, text, then the
          # file of a photo / video / round video / file / GIF / audio / voice: id, size, name, kind; then a pressed
          # button: its id and data (the text is the message it sits under, line breaks as \x1e); last, who a forwarded
          # message came from (the slideshow's folder when no case is set)
          while IFS=$'\x1f' read -r id from msg text fid fsize fname kind cb data origin; do
            offset=$((id + 1))
            if [ -z "$from" ] || [[ "$allowed" != *" $from "* ]]; then
              echo "ignored a message from chat $from" >&2
              continue
            fi
            reply="$from"
            if [ -n "$cb" ]; then
              echo "button from $from: $data"
              press "$from" "$msg" "$cb" "$data" "$(tr '\036' '\n' <<<"$text")" || true
              continue
            fi
            if [ "$kind" = pinned ]; then # "the bot pinned a message"
              drop "$from" "$msg" || true
              continue
            fi
            if [ -n "$fid" ]; then
              echo "media from $from: $kind ''${fname:-} ($fsize bytes)"
              if [ "$reply" = "$chat" ]; then
                slide_upload "$msg" "$fid" "$fsize" "$fname" "$kind" "$origin"
              else
                send "Only the owner can add files to the slideshow."
              fi
              continue
            fi
            echo "message from $from"
            handle "$from" "$msg" "$text" || true
          done < <(jq -r '
            .result[] | .callback_query as $q | (.message // $q.message // {}) as $m
            | ($m.document // $m.video // $m.video_note // $m.animation // $m.audio // $m.voice // (($m.photo // []) | last) // {}) as $f
            | [ .update_id, ($m.chat.id // ""), ($m.message_id // 0), (($m.text // "") | gsub("\n"; "\u001e") | gsub("[\t\u001f]"; " ")),
                ($f.file_id // ""), ($f.file_size // 0), (($f.file_name // "") | gsub("[/\\\\\t\n\u001f]"; "_")),
                (if $m.video_note then "round_video" elif $m.animation then "animation" elif $m.video then "video"
                 elif $m.photo then "photo" elif $m.audio then "audio" elif $m.voice then "voice"
                 elif $m.document then "file" elif $m.pinned_message then "pinned" else "" end),
                ($q.id // ""), ($q.data // ""),
                (($m.forward_origin // {}) as $o
                 | (if $o.type == "user" then ([$o.sender_user.first_name, $o.sender_user.last_name] | map(select(. != null)) | join(" "))
                    elif $o.type == "hidden_user" then $o.sender_user_name
                    elif $o.type == "chat" then $o.sender_chat.title
                    elif $o.type == "channel" then $o.chat.title
                    else "" end) // "" | gsub("[\t\n\u001e\u001f]"; " ")) ]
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
        Connects the Telegram bot to Google Drive: forwarded media go to the folder "Slideshow", one subfolder per case.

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
          echo "Done: the Drive folder Slideshow is ready. Forward media to the bot: one folder per case (/case NAME), /slideshow lists them."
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
      ReadWritePaths = ["-/var/lib/telegram-notify"]; # telegram-notify: the news for the card, the ids of alerts
    };
  in {
    options.my.legkyi-monitor.enable = lib.mkEnableOption "Legkyi health checks and Telegram alerts";
    config = lib.mkIf config.my.legkyi-monitor.enable {
      environment.systemPackages = [health status payments slideshowSetup];
      services.telegram-notify = {
        botUnits = ["legkyi-bot.service"];
        card = true;
      };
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
          legkyi-payments = {
            wantedBy = ["legkyi.target"];
            partOf = ["legkyi.target"];
            timerConfig = {
              OnCalendar = "*-*-* 08:50:00";
              Persistent = true;
            };
          };
        };
      };
    };
  };
}
