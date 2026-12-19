# Baseline hardening and reliability for an internet-facing server.
# Complements the host's own settings (key-only SSH, fail2ban, firewall); it does not open anything.
_: {
  flake.nixosModules.server-hardening = {
    config,
    lib,
    ...
  }: {
    options.my.server-hardening.enable = lib.mkEnableOption "hardening for internet-facing servers";
    config = lib.mkIf config.my.server-hardening.enable {
      boot.kernel.sysctl = {
        # network: no redirects or source routing, SYN flood protection, log martians
        # (rp_filter is left to the Tailscale module, which needs loose mode)
        "net.ipv4.conf.all.accept_redirects" = 0;
        "net.ipv4.conf.default.accept_redirects" = 0;
        "net.ipv4.conf.all.secure_redirects" = 0;
        "net.ipv4.conf.default.secure_redirects" = 0;
        "net.ipv6.conf.all.accept_redirects" = 0;
        "net.ipv6.conf.default.accept_redirects" = 0;
        "net.ipv4.conf.all.send_redirects" = 0;
        "net.ipv4.conf.default.send_redirects" = 0;
        "net.ipv4.conf.all.accept_source_route" = 0;
        "net.ipv6.conf.all.accept_source_route" = 0;
        "net.ipv4.tcp_syncookies" = 1;
        "net.ipv4.tcp_rfc1337" = 1;
        "net.ipv4.icmp_echo_ignore_broadcasts" = 1;
        "net.ipv4.conf.all.log_martians" = 1;

        # kernel: hide kernel pointers and logs from unprivileged users, no unprivileged eBPF
        "kernel.kptr_restrict" = 2;
        "kernel.dmesg_restrict" = 1;
        "kernel.unprivileged_bpf_disabled" = 1;
        "net.core.bpf_jit_harden" = 2;
        "kernel.sysrq" = 0;
        "fs.protected_fifos" = 2;
        "fs.protected_regular" = 2;
        "fs.suid_dumpable" = 0;

        # cloudflared (QUIC) wants larger UDP buffers
        "net.core.rmem_max" = 7500000;
        "net.core.wmem_max" = 7500000;
      };
      services = {
        openssh.settings = {
          LoginGraceTime = 30;
          MaxStartups = "10:30:60";
          ClientAliveInterval = 300;
          ClientAliveCountMax = 2;
          AllowAgentForwarding = false;
          PermitTunnel = false;
        };

        # repeat offenders: banned from every port for a week after 3 bans within a day
        # (the recidive filter reads fail2ban's own journal, the default backend here)
        fail2ban.jails.recidive.settings = {
          filter = "recidive";
          findtime = "1d";
          bantime = "1w";
          maxretry = 3;
          banaction = "%(banaction_allports)s";
        };

        # persistent, bounded logs
        journald.settings.Journal = {
          Storage = "persistent";
          SystemMaxUse = "1G";
          MaxRetentionSec = "3month";
        };
      };
      security.sudo.execWheelOnly = true;
      # The VPS has no hardware watchdog: the kernel's software one gives systemd (RuntimeWatchdogSec below)
      # a device to ping. If PID 1 stops pinging for 30 s (a hung system), the kernel reboots the machine.
      boot.kernelModules = ["softdog"];
      # do not hang forever on a stuck unit during shutdown/reboot
      systemd.settings.Manager = {
        DefaultTimeoutStopSec = "60s";
        RuntimeWatchdogSec = "30s";
        RebootWatchdogSec = "5min";
      };
      # core dumps of services may contain secrets (session keys, tokens)
      systemd.coredump.settings.Coredump.Storage = "none";
    };
  };
}
