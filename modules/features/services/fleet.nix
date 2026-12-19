# Fleet maintenance from any workstation (desktop `nixos`, laptop `alkologe-wsl`):
# SSH entries + pinned host keys for every NixOS host, and fish helpers.
#
#   deploy <host> [switch|boot|test|build]   build here (offloaded to remote builders), activate on <host>
#   vps-update / vps-boot / vps-build / vps-rollback   shortcuts for vps-emr
#
# Hosts, addresses and keys come from inventory.nix. Root access: by key (vars.sshKeys) or Tailscale SSH.
{
  flake.nixosModules.fleet = {
    inventory,
    vars,
    config,
    lib,
    ...
  }: {
    options.my.fleet.enable = lib.mkEnableOption "SSH hosts, pinned keys and deploy helpers for every host";
    config = lib.mkIf config.my.fleet.enable {
      # pinned host keys of every host in the inventory
      programs.ssh.knownHosts =
        lib.mapAttrs (name: h: {
          hostNames =
            [name (h.sshAddress or h.address)]
            ++ lib.optional (h ? sshPort) "[${h.address}]:${toString h.sshPort}";
          publicKey = h.hostKey;
        })
        inventory.hosts;
      home-manager.users.${vars.username} = {
        # SSH client entries for servers
        programs.ssh = {
          enable = true;
          enableDefaultConfig = false;
          # "<host>" logs in as the user, "<host>-root" as root (used by `deploy`)
          settings =
            lib.concatMapAttrs (name: h: let
              base =
                {
                  HostName = h.sshAddress or h.address;
                  IdentityFile = "~/.ssh/id_ed25519";
                  ServerAliveInterval = 30;
                }
                // lib.optionalAttrs (h ? sshPort) {Port = h.sshPort;};
            in {
              ${name} = base // {User = vars.username;};
              "${name}-root" = base // {User = "root";};
            })
            inventory.hosts;
        };

        programs.fish = let
          flake = "/home/${vars.username}/.config/nixos";
        in {
          shellAliases.vps = "ssh vps-emr";
          functions = {
            deploy = {
              description = "deploy <host> [switch|boot|test|build]: build here, activate on <host>";
              body = ''
                set -l hosts ${lib.concatStringsSep " " (lib.attrNames inventory.hosts)}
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
