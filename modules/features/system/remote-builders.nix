# Nix remote builders on the tailnet.
#
#   nix-builder      this host serves builds: user `nixremote` over its own sshd on 2222
#                    (Tailscale SSH owns port 22 on the tailnet).
#   remote-builders  this host knows every other builder (ssh alias, pinned key, machine list).
#                    my.remote-builders.auto = true  -> offload automatically (vps-emr): builders
#                                                       first, local build if all are offline;
#                    my.remote-builders.auto = false -> build locally (workstations); ship a build on
#                                                       demand with `offload <command>`.
#
# Client key: /root/.ssh/nixremote on each host (generated there, never committed);
# its public half goes into `clientKeys`.
let
  builders = {
    desktop-builder = {
      hostName = "nixos";
      address = "100.109.108.22";
      hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDKaHlet13G2RExFoRo6kUgNYdNPkAtNZHz12GDLidGz";
      maxJobs = 4;
      speedFactor = 4;
    };
    laptop-builder = {
      hostName = "alkologe-wsl";
      address = "100.92.252.123"; # Windows Tailscale address; WSL uses mirrored networking
      hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPDR6IBbmsR/JGX55tA83u9FbvKqi58uyabuDUZb/LIJ";
      maxJobs = 4;
      speedFactor = 2;
    };
  };

  clientKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKpoSzG05Z2XiqiGGUFagAhTCDGR0PtssJC+g5c9szuH vps-emr nix remote builds"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBNa+6faEoypry4Vjrq/X+y6dYa5FPool0mFfHJ3zjvG nixos nix remote builds"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIdahQlbVcQBX40scJAl+AHOPoX6QF6jVcUGcqEPLErz alkologe-wsl nix remote builds"
  ];
in {
  flake.nixosModules = {
    nix-builder = {
      config,
      lib,
      ...
    }: {
      options.my.nix-builder.enable = lib.mkEnableOption "serve Nix builds to the other hosts (sshd on 2222)";
      config = lib.mkIf config.my.nix-builder.enable {
        services.openssh = {
          enable = true;
          ports = [2222];
          openFirewall = false; # each host opens 2222 where it is reachable
          settings = {
            PasswordAuthentication = false;
            KbdInteractiveAuthentication = false;
            PermitRootLogin = lib.mkDefault "no";
            AllowUsers = ["nixremote"];
          };
        };

        users.users.nixremote = {
          isSystemUser = true;
          group = "nixremote";
          useDefaultShell = true; # nix needs a shell to run `nix-daemon --stdio`
          openssh.authorizedKeys.keys = clientKeys;
        };
        users.groups.nixremote = {};
        nix.settings.trusted-users = ["root" "nixremote"];
      };
    };

    remote-builders = {
      config,
      lib,
      pkgs,
      ...
    }: let
      cfg = config.my.remote-builders;
      others = lib.filterAttrs (_: b: b.hostName != config.networking.hostName) builders;
      features = ["nixos-test" "benchmark" "big-parallel" "kvm"];
      machines =
        lib.mapAttrsToList (name: b: {
          hostName = name;
          sshUser = "nixremote";
          sshKey = "/root/.ssh/nixremote";
          protocol = "ssh-ng";
          system = "x86_64-linux";
          inherit (b) maxJobs speedFactor;
          supportedFeatures = features;
        })
        others;
      # nix machines-file format, for `builders = @/etc/nix/remote-builders`
      machinesFile = lib.concatMapStrings (m: "ssh-ng://${m.sshUser}@${m.hostName} ${m.system} ${m.sshKey} ${toString m.maxJobs} ${toString m.speedFactor} ${lib.concatStringsSep "," m.supportedFeatures} - -\n") machines;
    in {
      options.my.remote-builders = {
        enable = lib.mkEnableOption "know the other builders; offload automatically or with `offload`";
        auto = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Offload builds automatically (true) or only on demand with `offload` (false).";
        };
      };

      config = lib.mkIf cfg.enable {
        programs.ssh = {
          extraConfig = lib.concatStrings (lib.mapAttrsToList (name: b: ''
              Host ${name}
                HostName ${b.address}
                Port 2222
            '')
            others);
          knownHosts =
            lib.mapAttrs (_: b: {
              hostNames = ["[${b.address}]:2222"];
              publicKey = b.hostKey;
            })
            others;
        };

        environment.etc."nix/remote-builders".text = machinesFile;

        nix = {
          distributedBuilds = cfg.auto;
          buildMachines = lib.mkIf cfg.auto machines;
          settings = {
            builders-use-substitutes = true; # builders fetch from caches themselves
            connect-timeout = 5; # skip an offline builder quickly
          };
        };

        # `offload <command>`: run a nix/nh command with every build shipped to the other builders
        # (no local builds; fails if none is reachable). e.g. `offload deploy vps-emr`, `offload nix build ...`
        environment.systemPackages = lib.mkIf (!cfg.auto) [
          (pkgs.writeShellScriptBin "offload" ''
            if [ $# -eq 0 ]; then
              echo "usage: offload <command...>   (builds go to: ${lib.concatStringsSep ", " (lib.attrNames others)})" >&2
              exit 1
            fi
            export NIX_CONFIG="builders = @/etc/nix/remote-builders
            max-jobs = 0''${NIX_CONFIG:+
            $NIX_CONFIG}"
            exec "$@"
          '')
        ];
      };
    };
  };
}
