# The one place for facts about the user and the hosts. Everything else reads from here:
#   modules/hosts/default.nix   builds nixosConfigurations.<name> for every host below
#   roles                       which bundles of switches the host gets (modules/roles.nix)
#   address / hostKey           fleet SSH entries and pinned keys, builders (modules/features/...)
#   builder                     this host serves Nix builds; clientKey = its /root/.ssh/nixremote.pub
#   builderClientKey            a host that only uses the builders (no `builder`): its /root/.ssh/nixremote.pub
#   userKey                     the user's SSH key on that host; allowed on the servers (vars.sshKeys)
#   sshAddress / sshPort        how root on this host is reached for `deploy` (default: address, 22)
# Public repo: public keys and tailnet addresses only, never secrets.
{
  user = {
    name = "alsesd";
    timeZone = "Europe/Kyiv";
    git = {
      name = "Alsesd";
      email = "mr.alsesd@gmail.com";
    };
    repo = "Alsesd/NixOS";
  };

  builderPort = 2222; # sshd for nixremote (Tailscale SSH owns 22)

  hosts = {
    nixos = {
      system = "x86_64-linux";
      roles = ["workstation" "desktop"];
      address = "100.109.108.22";
      hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDKaHlet13G2RExFoRo6kUgNYdNPkAtNZHz12GDLidGz";
      userKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIp9bu8kUV3QJ8YTFQljsTR60hxWcTo5UukXdATDpIB1 alsesd@nixos";
      builder = {
        maxJobs = 4;
        speedFactor = 4;
        clientKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBNa+6faEoypry4Vjrq/X+y6dYa5FPool0mFfHJ3zjvG nixos nix remote builds";
      };
    };

    alkologe-wsl = {
      system = "x86_64-linux";
      roles = ["workstation" "headless"];
      address = "100.92.252.123"; # Windows Tailscale client "alkologe"; WSL uses mirrored networking
      hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPDR6IBbmsR/JGX55tA83u9FbvKqi58uyabuDUZb/LIJ";
      userKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFn6l7E6WpBgzXgi1FrZKPHAhY3gSESjPT+4eqbuMBBD alsesd@alkologe-wsl";
      sshPort = 2222; # WSL's own sshd (Tailscale runs on Windows)
      builder = {
        maxJobs = 4;
        speedFactor = 2;
        clientKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIdahQlbVcQBX40scJAl+AHOPoX6QF6jVcUGcqEPLErz alkologe-wsl nix remote builds";
      };
    };

    vps-emr = {
      system = "x86_64-linux";
      roles = ["server" "headless"];
      address = "100.87.78.91";
      publicAddress = "77.216.242.150";
      sshAddress = "77.216.242.150";
      hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINXnUJXaHrdT0e8tb8MpoO189M/2RjwYBb0bFNQ8MN/D";
      builderClientKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKpoSzG05Z2XiqiGGUFagAhTCDGR0PtssJC+g5c9szuH vps-emr nix remote builds";
    };
  };
}
