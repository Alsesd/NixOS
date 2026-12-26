# qBittorrent as the desktop user: downloads go to ~/Videos, the web UI is reachable only over Tailscale
{
  flake.nixosModules.qbittorrent = {
    config,
    lib,
    vars,
    ...
  }: let
    cfg = config.my.qbittorrent;
    videos = "${config.users.users.${vars.username}.home}/Videos";
  in {
    options.my.qbittorrent = {
      enable = lib.mkEnableOption "qBittorrent (runs as the user, saves to ~/Videos, web UI on Tailscale only)";
      webuiPort = lib.mkOption {
        type = lib.types.port;
        default = 8090;
        description = "Web UI port, opened on tailscale0 only.";
      };
      trusted = lib.mkOption {
        type = with lib.types; listOf str;
        default = [];
        example = ["100.118.211.29/32"];
        description = "Tailnet addresses (CIDR) that skip the web UI login. Others log in.";
      };
    };

    config = lib.mkIf cfg.enable {
      services.qbittorrent = {
        enable = true;
        user = vars.username;
        group = "users";
        inherit (cfg) webuiPort;
        # copied over qBittorrent.conf at every start: settings made in the UI that are not here reset on restart
        serverConfig = {
          LegalNotice.Accepted = true;
          BitTorrent.Session.DefaultSavePath = videos;
          Preferences.WebUI = {
            AuthSubnetWhitelistEnabled = cfg.trusted != [];
            AuthSubnetWhitelist = lib.concatStringsSep ", " cfg.trusted;
          };
        };
      };
      # the nixpkgs unit has ProtectHome=yes; open just ~/Videos for writing
      systemd.services.qbittorrent.serviceConfig = {
        ProtectHome = lib.mkForce "read-only";
        ReadWritePaths = [videos];
      };
      networking.firewall.interfaces.tailscale0.allowedTCPPorts = [cfg.webuiPort];
    };
  };
}
