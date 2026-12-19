# Fleet maintenance from any workstation (desktop `nixos`, laptop `alkologe-wsl`):
# SSH entries + pinned host keys for every NixOS host, and fish helpers.
#
#   deploy <host> [switch|boot|test|build]   build here (offloaded to remote builders), activate on <host>
#   vps-update / vps-boot / vps-build / vps-rollback   shortcuts for vps-emr
#
# Root access: vps-emr and alkologe-wsl by key (vars.sshKeys); the desktop through Tailscale SSH.
{
  flake.nixosModules.fleet = {
    vars,
    config,
    lib,
    ...
  }: {
    options.my.fleet.enable = lib.mkEnableOption "SSH hosts, pinned keys and deploy helpers for every host";
    config = lib.mkIf config.my.fleet.enable {
      programs.ssh.knownHosts = {
        # generated on first boot of vps-emr
        "vps-emr" = {
          hostNames = ["vps-emr" "77.216.242.150"];
          publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINXnUJXaHrdT0e8tb8MpoO189M/2RjwYBb0bFNQ8MN/D";
        };
        # desktop: Tailscale SSH on 22 presents the host's own key
        "nixos" = {
          hostNames = ["100.109.108.22"];
          publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDKaHlet13G2RExFoRo6kUgNYdNPkAtNZHz12GDLidGz";
        };
        # laptop WSL: its own sshd on 2222 (same key as laptop-builder)
        "alkologe-wsl" = {
          hostNames = ["[100.92.252.123]:2222"];
          publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPDR6IBbmsR/JGX55tA83u9FbvKqi58uyabuDUZb/LIJ";
        };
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
            "nixos-root" = {
              HostName = "100.109.108.22";
              User = "root";
            };
            "alkologe-wsl-root" = {
              HostName = "100.92.252.123";
              Port = 2222;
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
            deploy = {
              description = "deploy <host> [switch|boot|test|build]: build here, activate on <host>";
              body = ''
                set -l hosts nixos vps-emr alkologe-wsl
                if test (count $argv) -lt 1; or not contains -- $argv[1] $hosts
                  echo "usage: deploy <$(string join '|' $hosts)> [switch|boot|test|build] [nh args...]" >&2
                  return 1
                end
                set -l host $argv[1]
                set -l action switch
                if test (count $argv) -ge 2
                  set action $argv[2]
                end
                set -l rest $argv[3..]
                if test "$action" = build; or test "$host" = (hostname)
                  nh os $action ${flake} -H $host $rest
                else
                  nh os $action ${flake} -H $host --target-host $host-root -e none $rest
                end
              '';
            };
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
  };
}
