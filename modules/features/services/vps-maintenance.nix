# VPS maintenance from a workstation: SSH entries for vps-emr, its pinned host key,
# and fish helpers that build here and activate on the VPS over SSH (as root).
# Used by the desktop (my-machine) and the WSL host (alkologe-wsl).
{
  flake.nixosModules.vps-maintenance = {vars, ...}: {
    # Pinned host key of the VPS (generated on first boot of vps-emr)
    programs.ssh.knownHosts."vps-emr" = {
      hostNames = ["vps-emr" "77.216.242.150"];
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINXnUJXaHrdT0e8tb8MpoO189M/2RjwYBb0bFNQ8MN/D";
    };

    home-manager.users.${vars.username} = {
      # SSH client entries for servers
      programs.ssh = {
        enable = true;
        enableDefaultConfig = false;
        settings = {
          "vps-emr" = {
            HostName = "77.216.242.150";
            User = vars.username;
            IdentityFile = "~/.ssh/id_ed25519";
            ServerAliveInterval = 30;
          };
          "vps-emr-root" = {
            HostName = "77.216.242.150";
            User = "root";
            IdentityFile = "~/.ssh/id_ed25519";
          };
        };
      };

      programs.fish = let
        flake = "/home/${vars.username}/.config/nixos";
      in {
        shellAliases.vps = "ssh vps-emr";
        functions = {
          vps-update = {
            description = "Build vps-emr here and switch the VPS to it";
            body = "nh os switch ${flake} -H vps-emr --target-host vps-emr-root -e none $argv";
          };
          vps-boot = {
            description = "Build vps-emr here and activate it on the VPS's next reboot";
            body = "nh os boot ${flake} -H vps-emr --target-host vps-emr-root -e none $argv";
          };
          vps-build = {
            description = "Build vps-emr here only (check it evaluates and builds; nothing is deployed)";
            body = "nh os build ${flake} -H vps-emr $argv";
          };
          vps-rollback = {
            description = "Switch the VPS back to its previous generation";
            body = "ssh vps-emr-root nixos-rebuild switch --rollback";
          };
        };
      };
    };
  };
}
