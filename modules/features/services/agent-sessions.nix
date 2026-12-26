# One persistent Claude session (Remote Control) and one Codex session, each in its own tmux
# server, started at boot without a login and resumed after a reboot.
#   tmux -L claude attach      tmux -L codex attach
# Logins and the trust answer for ~/agents are state in the user's home, not configuration.
{
  flake.nixosModules.agent-sessions = {
    pkgs,
    vars,
    config,
    lib,
    ...
  }: let
    tmux = lib.getExe pkgs.tmux;

    # Keeps one agent alive inside its tmux pane; resumes the last session when possible.
    agentLoop = pkgs.writeShellScript "agent-loop" ''
      # the user's own tools: the agents run commands on this host
      export PATH="/etc/profiles/per-user/$USER/bin:/run/wrappers/bin:/run/current-system/sw/bin:$PATH"
      export CLAUDE_CODE_CERT_STORE=system
      while true; do
        start=$(date +%s)
        case "$1" in
          claude) claude remote-control --continue || claude remote-control ;;
          codex) codex resume --last || codex ;;
        esac
        # back off if it died fast (not logged in, no network yet)
        if (( $(date +%s) - start < 30 )); then sleep 20; else sleep 3; fi
        echo "[agent-loop] $1 exited at $(date), restarting..."
      done
    '';

    session = agent: directory: {
      description = "Persistent ${agent} session in tmux (attach: tmux -L ${agent} attach)";
      wantedBy = ["default.target"];
      unitConfig.ConditionUser = vars.username;
      restartIfChanged = false; # a deploy must not kill a running session
      serviceConfig = {
        Type = "forking";
        ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p ${directory}";
        ExecStart = "${tmux} -L ${agent} new-session -d -s ${agent} -c ${directory} -x 220 -y 50 ${agentLoop} ${agent}";
        ExecStop = "${tmux} -L ${agent} kill-server";
        Restart = "always";
        RestartSec = 10;
      };
    };
  in {
    options.my.agent-sessions.enable = lib.mkEnableOption "persistent Claude and Codex sessions in tmux";
    config = lib.mkIf config.my.agent-sessions.enable {
      my = {
        claude-code.enable = true;
        codex.enable = true;
      };
      environment.systemPackages = [pkgs.tmux];
      users.users.${vars.username}.linger = true; # user units start at boot, without a login
      systemd.user.services = {
        # not the home itself: trust for a directory below it is saved after one "y"
        claude-agent = session "claude" "%h/agents";
        codex-agent = session "codex" "%h";
      };
    };
  };
}
