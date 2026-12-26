# JSON API for a phone/desktop widget: the same live card and controls as the Telegram bot (legkyi-monitor).
# Listens on a root-only unix socket (/run/legkyi-panel/panel.sock); legkyi-panel-serve publishes it on the tailnet with `tailscale serve`
# (HTTPS on the tailnet name, never funnel). tailscaled adds Tailscale-User-Login to every proxied request;
# only logins listed in /var/lib/legkyi-panel/allowed-logins get in, anything else (no header) gets 403.
#   sudo legkyi-panel-allow <login>     let a tailnet user in (the file is read on every request)
#   GET  /api/card                      the home card as JSON (?slideshow=1 adds the Drive folder count)
#   GET  /api/details, /api/problems    the text of the bot's Details / Problems screens
#   POST /api/action {"name", "arg"?, "nonce"?}. Requires membership in both allowed-logins and operators.
#   Resubmit a 409 challenge only after explicit consent. One use, 180 seconds. GET never acts.
# It reads the state the bot reads (health writes it every minute); nothing is duplicated.
_: {
  flake.nixosModules.legkyi-panel = {
    config,
    lib,
    pkgs,
    ...
  }: let
    app = config.services.legkyi;
    monitorState = "/var/lib/legkyi-monitor";
    panelState = "/var/lib/legkyi-panel";
    allowedFile = "${panelState}/allowed-logins";
    socketPath = "/run/legkyi-panel/panel.sock";
    dev = config.my.legkyi-dev.enable or false;
    devRoot = "/var/lib/legkyi-dev";
    devUrl = config.my.legkyi-dev.url or "";

    # The tools it shells out to: legkyi-status / legkyi-payments are the bot's own (on the system path).
    tools = with pkgs; [systemd coreutils gnugrep gnused gawk procps findutils rclone];

    panel = pkgs.writers.writePython3Bin "legkyi-panel" {flakeIgnore = ["E501" "E731" "E741" "W503"];} ''
      import json
      import os
      import re
      import secrets
      import socket
      import socketserver
      import subprocess
      import threading
      import time
      from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
      from urllib.parse import parse_qs, urlparse

      E = os.environ.get
      PORT = int(E("PANEL_PORT", "8300"))
      STATE = E("PANEL_STATE", "${monitorState}")
      ALLOWED = E("PANEL_ALLOWED", "${allowedFile}")
      OPERATORS = E("PANEL_OPERATORS", "${panelState}/operators")
      HOSTS = E("PANEL_HOSTS", "${panelState}/hosts")
      HOST_KEYS = ("name", "kernel", "os", "uptime", "load", "cpus", "mem", "disk", "generations", "generation_count", "reboot_needed")
      APP_CURRENT = E("PANEL_APP_CURRENT", "${app.dataDir}/app/current")
      APP_DIR = E("PANEL_APP_DIR", "${app.dataDir}/app")
      RELEASE_INFO = E("PANEL_RELEASE_INFO", "/var/lib/legkyi-release/info")
      RELEASE_CHANGES = E("PANEL_RELEASE_CHANGES", "/var/lib/legkyi-release/changes")
      FEED = E("PANEL_FEED", "/var/lib/telegram-notify/feed")
      NOTIFY = E("PANEL_NOTIFY", "/run/current-system/sw/bin/telegram-notify")
      DEV_ENABLED = E("PANEL_DEV_ENABLED", "${
        if dev
        then "1"
        else "0"
      }") == "1"
      DEV_ROOT = E("PANEL_DEV_ROOT", "${devRoot}")
      DEV_URL = E("PANEL_DEV_URL", "${devUrl}")
      SLIDE_CONF = E("PANEL_SLIDE_CONF", "${monitorState}/slideshow-rclone.conf")
      SLIDE_DIR = "slideshow:Slideshow"
      DRY = E("PANEL_DRY") == "1"  # tests: actions are only described, nothing is started
      TAG_RE = re.compile(r"^Soup\.V[0-9]+(\.[0-9]+)*$")
      NAME_RE = re.compile(r"^[a-z]+$")
      lock = threading.Lock()
      slide_cache = {"at": 0, "val": None}


      def run(cmd, timeout=30):
          try:
              p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
              return p.returncode, (p.stdout + p.stderr)
          except subprocess.TimeoutExpired:
              return 124, "timed out"
          except OSError as e:
              return 127, str(e)


      def read(path, default=""):
          try:
              with open(path, encoding="utf-8", errors="replace") as f:
                  return f.read()
          except OSError:
              return default


      def kv(path):
          out = {}
          for line in read(path).splitlines():
              if "=" in line:
                  k, v = line.split("=", 1)
                  out[k] = v
          return out


      def now():
          return int(time.time())


      def live_build():
          try:
              return os.readlink(APP_CURRENT)
          except OSError:
              return None


      def previous_build(live):
          # the build listed right after the live one, newest first (as the bot does)
          if not live:
              return None
          try:
              names = sorted([
                  d for d in os.listdir(APP_DIR)
                  if not os.path.islink(os.path.join(APP_DIR, d))
                  and os.path.isfile(os.path.join(APP_DIR, d, "contract-v1"))
              ], reverse=True)
          except OSError:
              return None
          if live in names:
              i = names.index(live)
              return names[i + 1] if i + 1 < len(names) else None
          return None


      def new_release(info):
          latest = info.get("latest", "")
          if latest and info.get("older") != "yes" and info.get("latest_commit") != info.get("live_commit") and TAG_RE.match(latest):
              return latest
          return None


      def muted_until(name):
          try:
              v = int(read(os.path.join(STATE, "mute-" + name)).strip() or 0)
          except ValueError:
              v = 0
          return v if v > now() else None


      def failing_list():
          out = []
          for line in read(os.path.join(STATE, "failing")).splitlines():
              p = line.split("\t", 2)
              if len(p) < 2 or not p[0]:
                  continue
              try:
                  since = int(p[1])
              except ValueError:
                  since = 0
              out.append({"name": p[0], "since": since, "detail": (p[2] if len(p) > 2 else "")[:300], "muted_until": muted_until(p[0])})
          return out


      def health(failing):
          at = ok = 0
          try:
              parts = read(os.path.join(STATE, "summary")).split()
              at, ok = int(parts[0]), int(parts[1])
          except (IndexError, ValueError):
              pass
          if at == 0:
              state = "waiting"
          elif len(parts) != 4 or parts[2] != "complete" or not re.fullmatch(r"[0-9]{1,3}", parts[3]) or int(parts[3]) < 7 or not 0 <= ok <= int(parts[3]):
              state = "unknown"
          elif not 0 <= now() - at <= 600:
              state = "stale"
          elif failing or ok != int(parts[3]):
              state = "problems"
          else:
              state = "ok"
          return {"state": state, "ok_count": ok, "checked_at": at or None}


      def busy_units():
          rc, out = run(["systemctl", "list-units", "--no-legend", "--plain", "--state=activating", "legkyi-deploy@*", "legkyi-rollback.service", "legkyi-dev-up.service"], 10)
          return [l.split()[0] for l in out.splitlines() if l.strip()] if rc == 0 else []


      def dev_state():
          if run(["systemctl", "is-active", "legkyi-dev-up.service"], 10)[1].strip() == "activating":
              return "starting"
          if run(["systemctl", "is-active", "--quiet", "legkyi-dev.service"], 10)[0] == 0:
              return "running"
          return "off"


      def slideshow(force=False):
          if not os.path.exists(SLIDE_CONF) or os.path.getsize(SLIDE_CONF) == 0:
              return None
          if not force and now() - slide_cache["at"] < 120:
              return slide_cache["val"]
          rc, out = run(["rclone", "--config", SLIDE_CONF, "--cache-dir", "/tmp/rclone", "--low-level-retries", "3", "size", "--json", SLIDE_DIR], 60)
          val = None
          if rc == 0:
              try:
                  j = json.loads(out)
                  val = {"count": j["count"], "bytes": j["bytes"]}
              except (ValueError, KeyError):
                  pass
          slide_cache.update(at=now(), val=val)
          return val


      def host_info():
          """fastfetch-like facts about this machine, plus its NixOS generations"""
          h = {"name": socket.gethostname(), "kernel": os.uname().release}
          h["os"] = (read("/run/current-system/nixos-version").strip() or None)
          try:
              h["uptime"] = int(float(read("/proc/uptime").split()[0]))
          except (IndexError, ValueError):
              h["uptime"] = None
          la = read("/proc/loadavg").split()
          h["load"] = [float(x) for x in la[:3]] if len(la) >= 3 else None
          h["cpus"] = os.cpu_count() or 1
          mem = {}
          for line in read("/proc/meminfo").splitlines():
              k, _, v = line.partition(":")
              if v.strip().endswith("kB"):
                  mem[k] = int(v.split()[0]) * 1024
          if mem.get("MemTotal"):
              h["mem"] = {"used": mem["MemTotal"] - mem.get("MemAvailable", 0), "total": mem["MemTotal"]}
          try:
              st = os.statvfs("/")
              h["disk"] = {"used": (st.f_blocks - st.f_bfree) * st.f_frsize, "total": st.f_blocks * st.f_frsize}
          except OSError:
              pass
          cur = os.path.realpath("/run/current-system")
          booted = os.path.realpath("/run/booted-system")
          gens = []
          base = "/nix/var/nix/profiles"
          try:
              names = os.listdir(base)
          except OSError:
              names = []
          for n in names:
              m = re.fullmatch(r"system-(\d+)-link", n)
              if not m:
                  continue
              p = os.path.join(base, n)
              target = os.path.realpath(p)
              try:
                  when = int(os.lstat(p).st_mtime)
              except OSError:
                  continue
              label = read(os.path.join(target, "nixos-version")).strip() or None
              gens.append({"n": int(m.group(1)), "at": when, "version": label, "current": target == cur, "booted": target == booted})
          gens.sort(key=lambda g: g["n"], reverse=True)
          h["generations"] = gens[:8]
          h["generation_count"] = len(gens)
          h["reboot_needed"] = cur != booted and os.path.realpath(os.path.join(cur, "kernel")) != os.path.realpath(os.path.join(booted, "kernel"))
          return h


      def reported_hosts():
          """facts of other machines (the desktop) that legkyi-panel-hosts pulls over SSH every 5 minutes"""
          out = []
          try:
              names = sorted(os.listdir(HOSTS))
          except OSError:
              return out
          for n in names:
              if not n.endswith(".json"):
                  continue
              try:
                  out.append(json.loads(read(os.path.join(HOSTS, n))))
              except ValueError:
                  continue
          return out


      def card(with_slideshow=False):
          failing = failing_list()
          info = kv(RELEASE_INFO)
          live = live_build()
          recent = []
          lines = read(FEED).splitlines()[-6:]
          for line in reversed(lines):
              ts, _, text = line.partition("\t")
              try:
                  recent.append({"ts": int(ts), "text": text[:160]})
              except ValueError:
                  continue
          rc, due = run(["legkyi-payments", "due"], 20)
          res = {
              "now": now(),
              "health": health(failing),
              "failing": failing,
              "app": {"build": live},
              "release": {
                  "new_tag": new_release(info),
                  "latest": info.get("latest") or None,
                  "on_main": info.get("on_main") == "yes" if info.get("on_main") else None,
                  "previous": previous_build(live),
              },
              "dev": None,
              "busy": busy_units(),
              "payments": [l for l in due.splitlines() if l.strip()] if rc == 0 else [],
              "recent": recent,
              "host": host_info(),
              "hosts": reported_hosts(),
          }
          if DEV_ENABLED:
              st = dev_state()
              d = kv(os.path.join(DEV_ROOT, "info"))
              res["dev"] = {"enabled": True, "running": st == "running", "state": st, "url": DEV_URL or None, "ref": d.get("ref") if st == "running" else None, "started": d.get("started") if st == "running" else None}
          if with_slideshow:
              res["slideshow"] = slideshow()
          return res


      def sh_status():
          rc, out = run(["legkyi-status", "\U0001F4CA Status"], 60)
          return "\n".join(out.split("\nHost:")[0].splitlines()) if "\nHost:" in out else out


      def section_vps():
          lines = ["\U0001F5A5 VPS " + socket.gethostname()]
          try:
              s = int(float(read("/proc/uptime").split()[0]))
              lines.append("Up %dd %dh %dm" % (s // 86400, s % 86400 // 3600, s % 3600 // 60))
          except (IndexError, ValueError):
              pass
          lines.append("Load " + " ".join(read("/proc/loadavg").split()[:3]) + " on %d CPUs" % (os.cpu_count() or 1))
          rc, out = run(["free", "-h"], 10)
          for l in out.splitlines():
              p = l.split()
              if l.startswith("Mem:") and len(p) >= 7:
                  lines.append("RAM: %s used / %s (available %s)" % (p[2], p[1], p[6]))
              elif l.startswith("Swap:") and len(p) >= 3:
                  lines.append("Swap: %s / %s" % (p[2], p[1]))
          rc, out = run(["df", "-h", "--output=target,used,size,pcent", "/", "/boot"], 10)
          for l in out.splitlines()[1:]:
              p = l.split()
              if len(p) == 4:
                  lines.append("Disk %s: %s / %s (%s)" % tuple(p))
          rc, out = run(["systemctl", "list-units", "--state=failed", "--no-legend", "--plain"], 10)
          failed = [l.split()[0] for l in out.splitlines() if l.strip()]
          lines.append("Failed units: " + (" ".join(failed) if failed else "none"))
          return "\n".join(lines)


      def details():
          rc, pay = run(["legkyi-payments"], 60)
          return sh_status().rstrip() + "\n\n" + section_vps() + "\n\n" + pay.rstrip()


      def problems():
          out = ["\U0001F4DC Problems"]
          fl = failing_list()
          if fl:
              for f in fl:
                  out.append("%s since %s: %s" % (f["name"], time.strftime("%d.%m %H:%M", time.localtime(f["since"])), f["detail"]))
          else:
              out.append("No failing checks")
          rc, o = run(["systemctl", "list-units", "--state=failed", "--no-legend", "--plain"], 10)
          for u in [l.split()[0] for l in o.splitlines() if l.strip()]:
              out += ["", u + ", last lines:", run(["journalctl", "-u", u, "-n", "5", "-o", "cat", "--no-pager", "-q"], 15)[1].strip()[:800]]
          out += ["", "App warnings, last 24 h (newest 8):"]
          o = run(["journalctl", "-u", "legkyi.service", "-p", "warning", "--since", "-24h", "-n", "8", "-o", "short-iso", "--no-pager", "-q"], 20)[1].strip()
          out.append(o[:1500] if o else "none")
          return "\n".join(out)


      # ---- actions: name -> (needs confirm, question)
      DANGEROUS = {
          "deploy": lambda a: "Deploy %s to production? Staging check and backups first; Automatic reversal requires a verified compatible build." % a,
          "rollback": lambda a: "Roll back to %s?" % (previous_build(live_build()) or "the previous build"),
          "restart_app": lambda a: "Restart the app?",
          "slide_clear": lambda a: "Empty the Drive folder Slideshow? The files go to Drive's trash (deleted for good after 30 days).",
          "dev_down": lambda a: "Stop dev? Its test data stays.",
      }
      NAMES = {"refresh", "dev_up", "dev_down", "mute", "deploy", "rollback", "restart_app", "slide_clear"}


      def systemctl_start(unit, msg, block=True):
          cmd = ["systemctl", "start"] + ([] if block else ["--no-block"]) + [unit]
          if DRY:
              return 200, {"ok": True, "message": "dry run: " + " ".join(cmd)}
          rc, out = run(cmd, 60)
          if rc == 0:
              return 200, {"ok": True, "message": msg}
          return 500, {"ok": False, "message": "It did not start: " + out.strip()[:200]}


      challenges = {}


      def do_action(login, name, arg, nonce):
          if login not in allowed_logins(OPERATORS):
              return 403, {"ok": False, "message": "operator required"}
          if name not in NAMES:
              return 404, {"ok": False, "message": "unknown action"}
          with lock:
              if name == "slide_clear":
                  return 403, {"ok": False, "message": "clear disabled pending owner approval"}
              if name in DANGEROUS:
                  live = live_build()
                  binding = (name, arg, live, previous_build(live), new_release(kv(RELEASE_INFO)))
                  pending = challenges.pop(login, None)
                  if not isinstance(nonce, str) or not pending or pending[0] != binding or time.monotonic() >= pending[1] or nonce != pending[2]:
                      token = secrets.token_urlsafe(32)
                      challenges[login] = (binding, time.monotonic() + 180, token)
                      return 409, {"ok": False, "need_confirm": True, "nonce": token, "question": DANGEROUS[name](arg)}
              if name == "refresh":
                  return systemctl_start("legkyi-monitor.service", "Checked.")
              if name in ("dev_up", "dev_down"):
                  if not DEV_ENABLED:
                      return 400, {"ok": False, "message": "dev is not enabled on this host"}
                  if name == "dev_up":
                      return systemctl_start("legkyi-dev-up.service", "Building dev, a few minutes.", False)
                  return systemctl_start("legkyi-dev-down.service", "Stopping dev.", False)
              if name == "mute":
                  if not arg or not NAME_RE.match(arg):
                      return 400, {"ok": False, "message": "arg must be a check name (lowercase letters)"}
                  if DRY:
                      return 200, {"ok": True, "message": "dry run: mute " + arg}
                  try:
                      with open(os.path.join(STATE, "mute-" + arg), "w", encoding="utf-8") as f:
                          f.write("%d\n" % (now() + 86400))
                  except OSError as e:
                      return 500, {"ok": False, "message": "could not mute: %s" % e}
                  run([NOTIFY, "-d", "check-" + arg], 20)
                  return 200, {"ok": True, "message": "Muted for a day. The card still shows it."}
              if name == "deploy":
                  tag = new_release(kv(RELEASE_INFO))
                  if not arg or arg != tag:
                      return 400, {"ok": False, "message": "that is not the release ready to deploy (now: %s)" % (tag or "none")}
                  return systemctl_start("legkyi-deploy@%s.service" % arg, "Deploying. The card shows how it goes.", False)
              if name == "rollback":
                  if not previous_build(live_build()):
                      return 400, {"ok": False, "message": "there is no previous build"}
                  return systemctl_start("legkyi-rollback.service", "Rolling back. The card shows how it goes.", False)
              if name == "restart_app":
                  if DRY:
                      return 200, {"ok": True, "message": "dry run: restart legkyi.service"}
                  rc, out = run(["systemctl", "restart", "--no-block", "legkyi.service"], 30)
                  if rc == 0:
                      return 200, {"ok": True, "message": "Restarting the app."}
                  return 500, {"ok": False, "message": "The restart did not start: " + out.strip()[:200]}
          return 500, {"ok": False, "message": "unhandled"}


      def allowed_logins(path=ALLOWED):
          out = set()
          for line in read(path).splitlines():
              line = line.strip()
              if line and not line.startswith("#"):
                  out.add(line.lower())
          return out


      class H(BaseHTTPRequestHandler):
          server_version = "legkyi-panel"
          protocol_version = "HTTP/1.1"

          def log_message(self, fmt, *a):
              print("%s %s" % (self.headers.get("Tailscale-User-Login", "-"), fmt % a), flush=True)

          def send(self, code, obj):
              body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
              self.send_response(code)
              self.send_header("Content-Type", "application/json; charset=utf-8")
              self.send_header("Content-Length", str(len(body)))
              self.send_header("Cache-Control", "no-store")
              self.end_headers()
              self.wfile.write(body)

          def authorized(self):
              login = (self.headers.get("Tailscale-User-Login") or "").strip().lower()
              if not login or login not in allowed_logins():
                  self.send(403, {"ok": False, "message": "forbidden"})
                  return False
              return True

          def do_GET(self):
              u = urlparse(self.path)
              if not self.authorized():
                  return
              q = parse_qs(u.query)
              if u.path == "/api/action":
                  return self.send(405, {"ok": False, "message": "use POST"})
              if u.path == "/api/card":
                  return self.send(200, card(bool(q.get("slideshow"))))
              if u.path == "/api/details":
                  return self.send(200, {"text": details()})
              if u.path == "/api/problems":
                  return self.send(200, {"text": problems()})
              self.send(404, {"ok": False, "message": "not found"})

          def do_POST(self):
              u = urlparse(self.path)
              if not self.authorized():
                  return
              if u.path != "/api/action":
                  return self.send(404, {"ok": False, "message": "not found"})
              # a browser page on another site cannot send application/json without a preflight we never answer
              if self.headers.get_content_type() != "application/json":
                  return self.send(415, {"ok": False, "message": "Content-Type must be application/json"})
              try:
                  n = int(self.headers.get("Content-Length") or 0)
                  if not 0 < n <= 8192:
                      raise ValueError
                  j = json.loads(self.rfile.read(n))
                  if not isinstance(j, dict):
                      raise ValueError
              except ValueError:
                  return self.send(400, {"ok": False, "message": "bad JSON"})
              arg = j.get("arg")
              self.act(j.get("name"), arg if isinstance(arg, str) else None, j.get("nonce"))

          def act(self, name, arg, nonce):
              if not isinstance(name, str):
                  return self.send(400, {"ok": False, "message": "name is required"})
              login = self.headers["Tailscale-User-Login"].strip().lower()
              code, obj = do_action(login, name, arg, nonce)
              print(json.dumps({"operator": login, "action": name, "target": arg, "status": code}), flush=True)
              self.send(code, obj)


      class UnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
          daemon_threads = True

          def get_request(self):
              conn, _ = super().get_request()
              return conn, ("unix", 0)


      if __name__ == "__main__":
          sock = E("PANEL_SOCKET", "")
          if sock:
              # only root (tailscaled) can reach the socket, so the Tailscale-User-Login header can be trusted
              if os.path.exists(sock):
                  os.unlink(sock)
              os.umask(0o077)
              srv = UnixHTTPServer(sock, H)
              print("legkyi-panel listening on %s" % sock, flush=True)
          else:
              srv = ThreadingHTTPServer((E("PANEL_BIND", "127.0.0.1"), PORT), H)
              srv.daemon_threads = True
              print("legkyi-panel listening on %s:%d" % (E("PANEL_BIND", "127.0.0.1"), PORT), flush=True)
          srv.serve_forever()
    '';

    allow = pkgs.writeShellApplication {
      name = "legkyi-panel-allow";
      runtimeInputs = with pkgs; [coreutils gnugrep];
      text = ''
        f=${allowedFile}
        if [ "$(id -u)" != 0 ]; then echo "Run it as root: sudo legkyi-panel-allow <tailscale login>" >&2; exit 1; fi
        login="''${1:-}"
        case "$login" in
          "" | *[[:space:]]* | \#*) echo "usage: sudo legkyi-panel-allow <tailscale login, as shown in 'tailscale status'>" >&2; exit 1 ;;
        esac
        install -d -m 0700 "$(dirname "$f")"
        touch "$f"; chmod 0600 "$f"
        if grep -qixF -- "$login" "$f"; then echo "$login is already allowed"; else echo "$login" >>"$f"; echo "allowed: $login"; fi
      '';
    };

    serve = pkgs.writeShellApplication {
      name = "legkyi-panel-serve";
      runtimeInputs = with pkgs; [coreutils gnugrep tailscale];
      text = ''
        # wait (up to 2 min) until tailscaled is logged in
        for _ in $(seq 1 60); do
          tailscale status --json 2>/dev/null | grep '"BackendState": *"Running"' >/dev/null && break
          sleep 2
        done
        # --bg keeps the setting across restarts, so this is idempotent. Without tailnet HTTPS certs it asks to enable
        # them and waits for an answer: cut it off and say what to do, the boot must not fail on this.
        if timeout 30 tailscale serve --bg --https=443 unix:${socketPath}; then
          tailscale serve status || true
        else
          echo "legkyi-panel-serve: 'tailscale serve' did not take effect. Enable MagicDNS and HTTPS Certificates for the tailnet in the Tailscale admin console (DNS page), approve Serve if it prints a link, then: sudo systemctl restart legkyi-panel-serve" >&2
        fi
        exit 0
      '';
    };
    # Pulls facts and NixOS generations of other machines over SSH (read-only commands), for the card's "hosts".
    # Everything runs here on the VPS; the other machine only needs an SSH login (the desktop: the nix build account).
    pull = pkgs.writers.writePython3Bin "legkyi-panel-hosts" {flakeIgnore = ["E501"];} ''
      import json
      import os
      import subprocess
      import sys
      import time

      OUT = "${panelState}/hosts"
      HOSTS = json.loads(sys.argv[1])
      REMOTE = r"""
      hostname; uname -r; echo "$(cat /run/current-system/nixos-version)"; cut -d' ' -f1 /proc/uptime; cut -d' ' -f1-3 /proc/loadavg; nproc
      grep -E '^(MemTotal|MemAvailable):' /proc/meminfo | tr -s ' ' | cut -d' ' -f2 | tr '\n' ' '; echo
      df -B1 --output=used,size / | tail -1
      readlink -f /run/current-system; readlink -f /run/booted-system
      for l in /nix/var/nix/profiles/system-*-link; do t=$(readlink -f "$l"); echo "GEN ${"$"}{l##*/system-} $(stat -c %Y "$l") $t $(cat "$t/nixos-version" 2>/dev/null)"; done
      readlink -f /run/current-system/kernel; readlink -f /run/booted-system/kernel
      """


      def parse(text, name):
          lines = text.splitlines()
          rest = [x for x in lines if not x.startswith("GEN ")]
          gl = [x for x in lines if x.startswith("GEN ")]
          host, kernel, osv, up, load, cpus, mem, disk, cur, booted, kcur, kboot = (rest + [""] * 12)[:12]
          h = {"name": name, "kernel": kernel, "os": osv or None, "uptime": int(float(up or 0)), "load": [float(x) for x in load.split()][:3], "cpus": int(cpus or 1)}
          m = [int(x) * 1024 for x in mem.split()]
          if len(m) == 2:
              h["mem"] = {"used": m[0] - m[1], "total": m[0]}
          d = disk.split()
          if len(d) == 2:
              h["disk"] = {"used": int(d[0]), "total": int(d[1])}
          gens = []
          for x in gl:
              p = x.split()
              if len(p) >= 4 and p[1].endswith("-link"):
                  n = int(p[1][:-5])
                  gens.append({"n": n, "at": int(p[2]), "version": p[4] if len(p) > 4 else None, "current": p[3] == cur, "booted": p[3] == booted})
          gens.sort(key=lambda g: g["n"], reverse=True)
          h["generations"], h["generation_count"] = gens[:8], len(gens)
          h["reboot_needed"] = cur != booted and kcur != kboot
          return h


      for spec in HOSTS:
          cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10"] + (["-i", spec["key"]] if spec.get("key") else []) + [spec["target"], "bash", "-s"]
          try:
              r = subprocess.run(cmd, input=REMOTE, capture_output=True, text=True, timeout=40)
          except subprocess.TimeoutExpired:
              print(spec["name"], "timed out")
              continue
          if r.returncode != 0:
              print(spec["name"], "unreachable:", r.stderr.strip()[-200:])
              continue
          rec = parse(r.stdout, spec["name"])
          rec["received_at"] = int(time.time())
          path = os.path.join(OUT, spec["name"] + ".json")
          with open(path + ".tmp", "w") as fh:
              json.dump(rec, fh)
          os.replace(path + ".tmp", path)
          print(spec["name"], "ok: generation", next((g["n"] for g in rec["generations"] if g["current"]), "?"))
    '';
  in {
    options.my.legkyi-panel.pollHosts = lib.mkOption {
      type = lib.types.listOf (lib.types.attrsOf lib.types.str);
      default = [];
      example = [
        {
          name = "nixos";
          target = "nixremote@nixos-builder";
          key = "/root/.ssh/nixremote";
        }
      ];
      description = "Other machines whose facts and NixOS generations the panel pulls over SSH (name, target, key).";
    };
    options.my.legkyi-panel.enable = lib.mkEnableOption "Legkyi panel: JSON API of the bot's card and controls, on the tailnet through tailscale serve";
    config = lib.mkIf config.my.legkyi-panel.enable {
      assertions = [
        {
          assertion = config.my.legkyi-monitor.enable && config.services.tailscale.enable;
          message = "my.legkyi-panel needs my.legkyi-monitor (the state it shows) and Tailscale.";
        }
      ];
      environment.systemPackages = [allow];
      systemd = {
        timers.legkyi-panel-hosts = lib.mkIf (config.my.legkyi-panel.pollHosts != []) {
          wantedBy = ["timers.target"];
          timerConfig = {
            OnBootSec = "1min";
            OnUnitActiveSec = "5min";
          };
        };
        tmpfiles.rules = [
          "d ${panelState} 0700 root root -"
          "d ${panelState}/hosts 0700 root root -"
          "f ${panelState}/operators 0600 root root -"
          "f ${allowedFile} 0600 root root -"
        ];
        services = {
          legkyi-panel = {
            description = "Легкий звіт panel API (the bot's card and controls as JSON, on the tailnet)";
            wantedBy = ["multi-user.target"];
            after = ["network.target"];
            path = tools ++ ["/run/current-system/sw"];
            environment.LANG = "C.UTF-8";
            environment.PANEL_SOCKET = socketPath;
            serviceConfig = {
              Type = "simple";
              ExecStart = "${panel}/bin/legkyi-panel";
              Restart = "on-failure";
              RestartSec = "5s";
              # root: systemctl start and the 0700 state dir. Everything else is shut.
              ProtectSystem = "strict";
              ProtectHome = true;
              PrivateTmp = true;
              NoNewPrivileges = true;
              ProtectKernelTunables = true;
              ProtectKernelModules = true;
              ProtectControlGroups = true;
              ProtectClock = true;
              LockPersonality = true;
              RestrictRealtime = true;
              RestrictSUIDSGID = true;
              RestrictNamespaces = true;
              SystemCallArchitectures = "native";
              UMask = "0077";
              RuntimeDirectory = "legkyi-panel";
              RuntimeDirectoryMode = "0700";
              ReadOnlyPaths = [app.dataDir panelState];
              # mute writes mute-<check> and asks telegram-notify to drop the alert; rclone refreshes its token in its conf
              ReadWritePaths = [monitorState "-/var/lib/telegram-notify"];
              # it listens on a root-only unix socket (no TCP port); outgoing: Google Drive for the slideshow folder
              RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
            };
          };
          legkyi-panel-hosts = lib.mkIf (config.my.legkyi-panel.pollHosts != []) {
            description = "Pull facts and NixOS generations of other machines for the panel (SSH, read-only)";
            after = ["network-online.target" "tailscaled.service"];
            wants = ["network-online.target"];
            path = [pkgs.openssh];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "${pull}/bin/legkyi-panel-hosts ${lib.escapeShellArg (builtins.toJSON config.my.legkyi-panel.pollHosts)}";
              TimeoutStartSec = "2min";
            };
          };
          legkyi-panel-serve = {
            description = "Publish the panel API on the tailnet (tailscale serve, never funnel)";
            wantedBy = ["multi-user.target"];
            after = ["tailscaled.service" "legkyi-panel.service" "network-online.target"];
            wants = ["tailscaled.service" "network-online.target"];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = "${serve}/bin/legkyi-panel-serve";
              TimeoutStartSec = "4min";
            };
          };
        };
      };
    };
  };
}
