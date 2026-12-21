{
  flake.nixosModules.thunar = {
    pkgs,
    lib,
    vars,
    config,
    ...
  }: let
    allFiles = ["directories" "audio-files" "image-files" "other-files" "text-files" "video-files"];

    # Right-click → Blip ▸ Send to <device> (vars.blipDevices) | Send elsewhere…
    blipActions =
      map (d: {
        id = "nix-blip-${d.name}";
        name = "Send to ${d.name}";
        submenu = "Blip";
        description = "Send the selection to ${d.name} with Blip";
        inherit (d) icon;
        command = "blip-send --to ${d.name} %F";
        types = allFiles;
      })
      vars.blipDevices
      ++ [
        {
          id = "nix-blip-elsewhere";
          name = "Send elsewhere…";
          submenu = "Blip";
          description = "Open Blip's send page with the selection";
          icon = "net.blip.Blip";
          command = "blip-send %F";
          types = allFiles;
        }
      ];

    # Thunar custom actions (right-click menu), declared instead of edited in
    # Thunar's GUI. Thunar can't save edits made in its "Configure custom
    # actions" dialog while this file is managed; change them here.
    #   %f = one path, %F = all selected paths
    actions =
      [
        {
          id = "nix-terminal-here";
          name = "Open Terminal Here";
          icon = "utilities-terminal";
          command = "kitty --directory %f";
          types = ["directories"];
        }
        {
          id = "nix-open-zed";
          name = "Open in Zed";
          icon = "dev.zed.Zed";
          command = "zeditor %F";
          types = ["directories" "text-files"];
        }
        {
          id = "nix-copy-path";
          name = "Copy Path";
          icon = "edit-copy";
          command = "wl-copy -- %F";
          types = allFiles;
        }
      ]
      ++ lib.optionals config.my.blip.enable blipActions;

    ucaAction = a: ''
      <action>
      	<icon>${a.icon}</icon>
      	<name>${a.name}</name>
      	<submenu>${a.submenu or ""}</submenu>
      	<unique-id>${a.id}</unique-id>
      	<command>${a.command}</command>
      	<description>${a.description or ""}</description>
      	<range></range>
      	<patterns>*</patterns>
      ${lib.concatMapStrings (t: "	<${t}/>\n") a.types}</action>
    '';
  in {
    options.my.thunar.enable = lib.mkEnableOption "Thunar file manager and custom actions";
    config = lib.mkIf config.my.thunar.enable {
      # ============================================================================
      # FILE MANAGER & SERVICES
      # ============================================================================
      programs.thunar = {
        enable = true;
        plugins = with pkgs; [
          thunar-archive-plugin # Extract here / Compress… via file-roller
          thunar-volman
        ];
      };
      services.gvfs.enable = true;
      # Trash, mounting (flash drives, phones, network)
      # Home Manager's boot-time activation (no user session yet) runs dconf in
      # a throwaway D-Bus session. GIO there loaded gvfs, which spawned
      # gvfsd-fuse on ~/.gvfs; it segfaulted when that session ended and left
      # a dead FUSE mount in $HOME, so Thunar failed to open the home folder
      # ("Failed to open directory alsesd"). dconf needs no gvfs: keep GIO local.
      systemd.services."home-manager-${vars.username}".environment.GIO_USE_VFS = "local";
      services.tumbler.enable = true;
      # Thumbnail generation
      # WebP thumbnails/previews in GTK apps (Thunar, file-roller, pickers).
      programs.gdk-pixbuf.modulePackages = [pkgs.webp-pixbuf-loader];
      # Defaults point at apps that are actually installed (evince/eog/gedit
      # were referenced before but never installed, so "Open" failed).
      xdg.mime = {
        enable = true;
        defaultApplications = let
          images = "swayimg.desktop";
          video = "vlc.desktop";
          archive = "org.gnome.FileRoller.desktop";
          editor = "dev.zed.Zed.desktop";
        in {
          "inode/directory" = ["thunar.desktop"];
          "x-scheme-handler/file" = ["thunar.desktop"];

          "application/pdf" = ["zen-twilight.desktop"];

          "text/plain" = [editor];
          "text/markdown" = [editor];
          "application/json" = [editor];
          "application/x-shellscript" = [editor];

          "image/jpeg" = [images];
          "image/png" = [images];
          "image/gif" = [images];
          "image/webp" = [images];
          "image/bmp" = [images];
          "image/svg+xml" = [images];
          "image/avif" = [images];

          "video/mp4" = [video];
          "video/x-matroska" = [video];
          "video/webm" = [video];
          "video/quicktime" = [video];
          "audio/mpeg" = [video];
          "audio/flac" = [video];
          "audio/ogg" = [video];
          "audio/mp4" = [video];
          "audio/x-wav" = [video];

          "application/zip" = [archive];
          "application/x-7z-compressed" = [archive];
          "application/x-rar" = [archive];
          "application/vnd.rar" = [archive];
          "application/x-tar" = [archive];
          "application/x-compressed-tar" = [archive];
          "application/x-xz-compressed-tar" = [archive];
          "application/x-zstd-compressed-tar" = [archive];
          "application/gzip" = [archive];
        };
      };
      environment = {
        systemPackages = with pkgs; [
          (writeShellScriptBin "xdg-file-manager" ''
            exec ${thunar}/bin/thunar "$@"
          '')
          file-roller # archive backend for thunar-archive-plugin
          ffmpegthumbnailer # video thumbnails (tumbler picks it up)
          wl-clipboard # "Copy Path" action
        ];

        sessionVariables = {
          DEFAULT_FILE_MANAGER = vars.fileManager;
          FILE_MANAGER = vars.fileManager;
        };
      };
      home-manager.users.${vars.username} = {
        xdg.configFile."Thunar/uca.xml" = {
          force = true;
          text = ''
            <?xml version="1.0" encoding="UTF-8"?>
            <actions>
            ${lib.concatMapStrings ucaAction actions}</actions>
          '';
        };
      };
    };
  };
}
