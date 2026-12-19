# Telegram push notifications for servers.
#
# Secrets never enter the (public) repo: TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID are lines in an env
# file on the server (services.telegram-notify.envFile; the legkyi module points it at its .env),
# written by `sudo telegram-setup`, which only replaces those two keys. Only those keys are read, the
# file is never sourced. Until they are set every notification is only logged, nothing fails.
#
# Provides:
#   telegram-notify [-s] MESSAGE...   send a message (or stdin); -s = silent (no sound)
#   telegram-setup                    interactive: paste the BotFather token, message the bot, done
#   notify-failure@<unit>.service     OnFailure hook: alert with the unit's last log lines
#   boot / shutdown notices, SSH login alerts (public IPs; tailnet logins are not reported)
_: {
  flake.nixosModules.telegram-notify = {
    config,
    lib,
    pkgs,
    ...
  }: let
    inherit (config.services.telegram-notify) envFile;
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
      runtimeInputs = with pkgs; [curl coreutils gnugrep gnused];
      text = ''
        ${envkey}
        silent=false
        if [ "''${1:-}" = "-s" ]; then silent=true; shift; fi
        if [ "$#" -gt 0 ]; then msg="$*"; else msg="$(cat)"; fi
        msg="[${host}] $msg"
        msg="''${msg:0:4000}"

        if [ ! -r ${envFile} ]; then
          echo "telegram-notify: ${envFile} missing or unreadable, message not sent: $msg" >&2
          exit 0
        fi
        TELEGRAM_BOT_TOKEN="$(envkey TELEGRAM_BOT_TOKEN)"
        TELEGRAM_CHAT_ID="$(envkey TELEGRAM_CHAT_ID)"
        if [ -z "''${TELEGRAM_BOT_TOKEN:-}" ] || [ -z "''${TELEGRAM_CHAT_ID:-}" ]; then
          echo "telegram-notify: TELEGRAM_BOT_TOKEN/TELEGRAM_CHAT_ID not set, message not sent: $msg" >&2
          exit 0
        fi

        # TELEGRAM_EXTRA_CHAT_IDS: more chats (space or comma separated) that get every message too.
        # telegram-setup never touches that key.
        chats="$TELEGRAM_CHAT_ID $(envkey TELEGRAM_EXTRA_CHAT_IDS | tr ',' ' ')"

        # The token goes to curl on stdin (-K -), never on the command line where `ps` would show it.
        sendto() {
          local attempt
          for attempt in 1 2 3 4 5; do
            if printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TELEGRAM_BOT_TOKEN" \
              | curl -K - -fsS -o /dev/null --max-time 15 \
                  --data-urlencode "chat_id=$1" \
                  --data-urlencode "text=$msg" \
                  --data-urlencode "disable_notification=$silent" \
                  --data-urlencode "disable_web_page_preview=true"; then
              return 0
            fi
            sleep $((attempt * 5))
          done
          echo "telegram-notify: giving up on chat $1 after 5 attempts: $msg" >&2
        }
        for c in $chats; do
          sendto "$c"
        done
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
        ${lib.getExe telegram-notify} "❌ Unit $unit failed ($result)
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
          ${lib.getExe telegram-notify} "🔑 SSH login: $user from $ip ($method)"
        done
      '';
    };
  in {
    options = {
      services.telegram-notify.envFile = lib.mkOption {
        type = lib.types.str;
        default = "/etc/telegram-notify.env";
        description = "Env file holding TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID (other lines are ignored and kept).";
      };
      services.telegram-notify.botUnits = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = "Units that poll the bot (getUpdates): telegram-setup pauses them while it looks for the chat, then restarts them.";
      };
      my.telegram-notify.enable = lib.mkEnableOption "Telegram notifications for servers";
    };
    config = lib.mkIf config.my.telegram-notify.enable {
      environment.systemPackages = [telegram-notify telegram-setup];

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
            ExecStart = "${lib.getExe telegram-notify} \"🟢 Booted (kernel %v)\"";
            ExecStop = "${lib.getExe telegram-notify} \"⏹ Shutting down / rebooting\"";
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
