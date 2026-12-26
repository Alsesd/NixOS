# Telegram push notifications for servers.
#
# Secrets never enter the (public) repo: TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID are lines in an env
# file on the server (services.telegram-notify.envFile; the legkyi module points it at its .env),
# written by `sudo telegram-setup`, which only replaces those two keys. Only those keys are read, the
# file is never sourced. Until they are set every notification is only logged, nothing fails.
#
# Provides:
#   telegram-notify [-s] [-k KEY] [-b BUTTONS] MESSAGE...   send a message (or stdin)
#       -s  routine news: no sound. With a card (below) it is not sent at all, only listed on the card
#       -k  one message per KEY: a new one replaces the old one instead of piling up
#       -b  inline keyboard (JSON) under the message; default with a card: 🗑 Dismiss
#   telegram-notify -d KEY            the trouble is over: delete the message of KEY
#   telegram-setup                    interactive: paste the BotFather token, message the bot, done
#   notify-failure@<unit>.service     OnFailure hook: alert with the unit's last log lines
#   boot / shutdown notices (a message only after a crash), SSH login alerts (a message only for an address not
#   seen before; tailnet logins are not reported)
#
# The card: a bot (legkyi-monitor) that keeps one live message in the chat sets services.telegram-notify.card. Then
# routine news goes to /var/lib/telegram-notify/feed, which the card shows, and only trouble makes a message.
_: {
  flake.nixosModules.telegram-notify = {
    config,
    lib,
    pkgs,
    ...
  }: let
    inherit (config.services.telegram-notify) envFile card;
    stateDir = "/var/lib/telegram-notify"; # feed, the ids of keyed messages, known SSH addresses (root only)
    host = config.networking.hostName;

    # envkey KEY: the last KEY=value in the env file (quotes, CR and "export" tolerated)
    envkey = ''
      envkey() {
        grep -E "^[[:space:]]*(export[[:space:]]+)?$1=" ${envFile} 2>/dev/null | tail -n1 \
          | cut -d= -f2- | tr -d '\r' | sed -E 's/^[[:space:]]*["'"'"']?//; s/["'"'"']?[[:space:]]*$//' || true
      }
    '';

    telegram-notify = pkgs.writeShellApplication {
      name = "telegram-notify";
      runtimeInputs = with pkgs; [curl coreutils gnugrep gnused jq util-linux];
      text = ''
        ${envkey}
        silent=false key="" done_key="" buttons=""
        while getopts sk:d:b: o; do
          case "$o" in
            s) silent=true ;;
            k) key="$OPTARG" ;;
            d) done_key="$OPTARG" ;;
            b) buttons="$OPTARG" ;;
            *) exit 2 ;;
          esac
        done
        shift $((OPTIND - 1))
        card=${lib.boolToString card}
        state=${stateDir}

        # feed LINE: one line of news for the card; keeps the newest 200
        feed() {
          (
            umask 077
            flock -w 10 9 || exit 1
            printf '%s\t%s\n' "$(date +%s)" "$(head -n1 <<<"$1" | tr '\t' ' ' | cut -c1-300)" >>"$state/feed" || exit 1
            tail -n 200 "$state/feed" >"$state/feed.new" && mv "$state/feed.new" "$state/feed"
          ) 9>"$state/feed.lock"
        }

        msg=""
        if [ -z "$done_key" ]; then
          if [ "$#" -gt 0 ]; then msg="$*"; else msg="$(cat)"; fi
          if $card; then
            # routine news stays off the chat; if the card cannot take it, a silent message is better than nothing
            if feed "$msg" 2>/dev/null && $silent; then exit 0; fi
          fi
          msg="[${host}] $msg"
          msg="''${msg:0:4000}"
        fi

        if [ ! -r ${envFile} ]; then
          echo "telegram-notify: ${envFile} missing or unreadable, message not sent: $msg" >&2
          [ "''${TELEGRAM_REQUIRE_ACK:-}" != 1 ] || exit 1
          exit 0
        fi
        TELEGRAM_BOT_TOKEN="$(envkey TELEGRAM_BOT_TOKEN)"
        TELEGRAM_CHAT_ID="$(envkey TELEGRAM_CHAT_ID)"
        if [ -z "''${TELEGRAM_BOT_TOKEN:-}" ] || [ -z "''${TELEGRAM_CHAT_ID:-}" ]; then
          echo "telegram-notify: TELEGRAM_BOT_TOKEN/TELEGRAM_CHAT_ID not set, message not sent: $msg" >&2
          [ "''${TELEGRAM_REQUIRE_ACK:-}" != 1 ] || exit 1
          exit 0
        fi

        [[ "$TELEGRAM_BOT_TOKEN" =~ ^[0-9]+:[a-zA-Z0-9_-]+$ ]] || exit 1
        [[ "$TELEGRAM_CHAT_ID" =~ ^-?[0-9]+$ ]] || exit 1
        # TELEGRAM_EXTRA_CHAT_IDS: more chats (space or comma separated) that get every message too.
        # telegram-setup never touches that key.
        chats="$TELEGRAM_CHAT_ID $(envkey TELEGRAM_EXTRA_CHAT_IDS | tr ',' ' ')"

        # The token goes to curl on stdin (-K -), never on the command line where `ps` would show it.
        api() {
          local method=$1
          shift
          printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$TELEGRAM_BOT_TOKEN" "$method" | curl -K - -fsS --max-time 15 "$@"
        }
        id_file() { echo "$state/messages/$(tr -c 'A-Za-z0-9._@\n-' _ <<<"$1").$2"; }
        # forget KEY CHAT: delete its message; one too old to delete (48 h) is reduced to a note
        forget() {
          local f id
          f="$(id_file "$1" "$2")"
          [ -s "$f" ] || return 0
          id="$(cat "$f")"
          api deleteMessage --data-urlencode "chat_id=$2" --data "message_id=$id" -o /dev/null 2>/dev/null \
            || api editMessageText --data-urlencode "chat_id=$2" --data "message_id=$id" --data-urlencode "text=✔️ Over" -o /dev/null 2>/dev/null || true
          rm -f "$f"
        }

        if [ -n "$done_key" ]; then
          for c in $chats; do [[ "$c" =~ ^-?[0-9]+$ ]] && forget "$done_key" "$c"; done
          exit 0
        fi

        if [ -z "$buttons" ] && $card; then buttons='{"inline_keyboard":[[{"text":"🗑 Dismiss","callback_data":"dismiss"}]]}'; fi
        extra=()
        [ -n "$buttons" ] && extra=(--data-urlencode "reply_markup=$buttons")
        sendto() {
          local attempt resp id f
          for attempt in 1 2 3 4 5; do
            if resp="$(api sendMessage \
              --data-urlencode "chat_id=$1" \
              --data-urlencode "text=$msg" \
              --data-urlencode "disable_notification=$silent" \
              --data-urlencode "disable_web_page_preview=true" "''${extra[@]}")" && jq -e ' .ok == true and (.result.message_id | type == "number")' <<<"$resp" >/dev/null; then
              if [ -n "$key" ]; then
                forget "$key" "$1"
                id="$(jq -r '.result.message_id // empty' <<<"$resp" 2>/dev/null)" || id=""
                f="$(id_file "$key" "$1")"
                { mkdir -p "$state/messages" && echo "$id" >"$f"; } 2>/dev/null || true
              fi
              return 0
            fi
            sleep $((attempt * 5))
          done
          echo "telegram-notify: giving up on chat $1 after 5 attempts: $msg" >&2
          return 1
        }
        delivered=false
        for c in $chats; do
          [[ "$c" =~ ^-?[0-9]+$ ]] || continue
          if sendto "$c"; then delivered=true; fi
        done
        if [ "''${TELEGRAM_REQUIRE_ACK:-}" = 1 ]; then "$delivered"; fi
        exit 0 # an unreachable Telegram must never fail the unit that called us
      '';
    };

    telegram-setup = pkgs.writeShellApplication {
      name = "telegram-setup";
      runtimeInputs = with pkgs; [curl jq coreutils gnugrep];
      text = ''
        if [ "$(id -u)" -ne 0 ]; then echo "run as root: sudo telegram-setup" >&2; exit 1; fi
        echo "1. In Telegram, open @BotFather, send /newbot, and copy the token it gives you."
        read -r -s -p "2. Paste the bot token here (hidden): " token; echo
        api() { printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$token" "$1" | curl -K - -fsS --max-time 40 "''${@:2}"; }
        name="$(api getMe | jq -r '.result.username')" || { echo "That token was rejected by Telegram." >&2; exit 1; }
        # a running bot would swallow the Start message
        systemctl stop ${lib.escapeShellArgs config.services.telegram-notify.botUnits} 2>/dev/null || true
        # shellcheck disable=SC2317
        trap 'systemctl start ${lib.escapeShellArgs config.services.telegram-notify.botUnits} 2>/dev/null || true' EXIT # back up with the new token, or the old one if setup fails
        echo "3. Now open https://t.me/$name and press Start (or send it any message). Waiting up to 2 minutes..."
        chat=""
        for _ in $(seq 1 4); do
          chat="$(api getUpdates --data timeout=30 | jq -r '[.result[] | (.message // .my_chat_member).chat.id] | last // empty')"
          [ -n "$chat" ] && break
        done
        if [ -z "$chat" ]; then echo "No message reached the bot. Run telegram-setup again." >&2; exit 1; fi
        # replace only the two keys, keep every other line, the owner and the mode
        umask 077
        tmp="$(mktemp ${envFile}.XXXXXX)"
        if [ -f ${envFile} ]; then
          grep -v -E '^[[:space:]]*(export[[:space:]]+)?TELEGRAM_(BOT_TOKEN|CHAT_ID)=' ${envFile} > "$tmp" || true
          [ -s "$tmp" ] && [ -n "$(tail -c1 "$tmp")" ] && echo >> "$tmp"
          chown --reference=${envFile} "$tmp"
          chmod --reference=${envFile} "$tmp"
        fi
        printf 'TELEGRAM_BOT_TOKEN=%s\nTELEGRAM_CHAT_ID=%s\n' "$token" "$chat" >> "$tmp"
        mv "$tmp" ${envFile}
        echo "Saved to ${envFile} (chat id $chat). Sending a test message..."
        ${lib.getExe telegram-notify} "✅ Telegram alerts are set up."
        echo "Done. You should have received the test message."
      '';
    };

    failure-notify = pkgs.writeShellApplication {
      name = "notify-unit-failure";
      runtimeInputs = with pkgs; [systemd coreutils];
      text = ''
        unit="$1"
        result="$(systemctl show -P Result "$unit" || true)"
        logs="$(journalctl -u "$unit" -n 25 --no-pager -o cat 2>/dev/null | tail -c 2500 || true)"
        ${lib.getExe telegram-notify} -k "unit-$unit" "❌ Unit $unit failed ($result)
        $logs"
      '';
    };

    ssh-login-watch = pkgs.writeShellApplication {
      name = "ssh-login-watch";
      runtimeInputs = with pkgs; [systemd coreutils gnugrep];
      text = ''
        # "Accepted publickey for root from 1.2.3.4 port 5555 ssh2: ED25519 SHA256:..."
        declare -A last
        journalctl -f -n 0 -o cat -u sshd.service | while IFS= read -r line; do
          case "$line" in
            Accepted\ *) ;;
            *) continue ;;
          esac
          user="$(grep -oP 'for \K\S+' <<<"$line" || echo '?')"
          ip="$(grep -oP 'from \K\S+' <<<"$line" || echo '?')"
          method="$(grep -oP '^Accepted \K\S+' <<<"$line" || echo '?')"
          # tailnet (100.64.0.0/10, fd7a:115c:a1e0::/48): trusted, deploys log in many times
          if [[ "$ip" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]] || [[ "$ip" == fd7a:115c:a1e0:* ]]; then
            continue
          fi
          now="$(date +%s)"
          key="$user@$ip"
          # the same user from the same address is reported once per 30 minutes (nixos-rebuild opens several sessions)
          if [ -n "''${last[$key]:-}" ] && [ $((now - last[$key])) -lt 1800 ]; then continue; fi
          last[$key]="$now"
          # an address seen before is routine; a new one rings
          known=${stateDir}/ssh-known
          if grep -qxF "$user@$ip" "$known" 2>/dev/null; then
            ${lib.getExe telegram-notify} -s "🔑 SSH login: $user from $ip ($method)"
          else
            echo "$user@$ip" >>"$known"
            ${lib.getExe telegram-notify} "🔑 SSH login from a new address: $user from $ip ($method)"
          fi
        done
      '';
    };
    # A shutdown leaves a mark; a boot that does not find it follows a crash, a power cut or a hard reset.
    boot-notify = pkgs.writeShellApplication {
      name = "telegram-boot-notify";
      runtimeInputs = with pkgs; [coreutils];
      text = ''
        mark=${stateDir}/clean-shutdown
        if [ "$1" = stop ]; then
          touch "$mark"
          ${lib.getExe telegram-notify} -s "⏹ Shutting down / rebooting"
        elif [ -e "$mark" ] || [ ! -e ${stateDir}/booted-before ]; then
          rm -f "$mark"
          touch ${stateDir}/booted-before
          ${lib.getExe telegram-notify} -s "🟢 Booted (kernel $(uname -r))"
        else
          ${lib.getExe telegram-notify} "🟠 Booted after a crash, a power cut or a hard reset (kernel $(uname -r))"
        fi
      '';
    };
  in {
    options = {
      services.telegram-notify = {
        card = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "A bot keeps one live message in the chat and lists the routine news on it, so telegram-notify -s sends nothing.";
        };
        envFile = lib.mkOption {
          type = lib.types.str;
          default = "/etc/telegram-notify.env";
          description = "Env file holding TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID (other lines are ignored and kept).";
        };
        botUnits = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [];
          description = "Units that poll the bot (getUpdates): telegram-setup pauses them while it looks for the chat, then restarts them.";
        };
      };
      my.telegram-notify.enable = lib.mkEnableOption "Telegram notifications for servers";
    };
    config = lib.mkIf config.my.telegram-notify.enable {
      environment.systemPackages = [telegram-notify telegram-setup];

      systemd.tmpfiles.rules = ["d ${stateDir} 0700 root root - -"];
      systemd.services = {
        "notify-failure@" = {
          description = "Telegram alert: %i failed";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${lib.getExe failure-notify} %i";
          };
        };

        # Start: "booted". Stop (it stops before the network goes down): "shutting down".
        # A boot notice without a preceding shutdown notice means a crash or a hard reset.
        telegram-boot-notify = {
          description = "Telegram boot and shutdown notices";
          wantedBy = ["multi-user.target"];
          wants = ["network-online.target"];
          after = ["network-online.target" "nss-lookup.target"];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${lib.getExe boot-notify} start";
            ExecStop = "${lib.getExe boot-notify} stop";
            TimeoutStartSec = "2min";
          };
        };

        ssh-login-notify = {
          description = "Telegram alert on SSH logins from outside the tailnet";
          wantedBy = ["multi-user.target"];
          after = ["network-online.target" "sshd.service"];
          wants = ["network-online.target"];
          serviceConfig = {
            ExecStart = lib.getExe ssh-login-watch;
            Restart = "always";
            RestartSec = "10s";
          };
        };
      };
    };
  };
}
