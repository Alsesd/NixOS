_: {
  flake.nixosModules.niri = {
    inputs,
    pkgs,
    vars,
    config,
    lib,
    ...
  }: let
    colors = config.lib.stylix.colors;
    # niri source comes from the niri-flake input (see `inputs.niri` in flake.nix).
    #
    # niri-flake's own package no longer evaluates against current nixpkgs (it
    # requests the removed `libdisplay-info_0_2`), so build niri-unstable from the
    # nixpkgs derivation instead, swapping in the source pinned by niri-flake.
    niriSrc = inputs.niri.inputs.niri-unstable;
    niriPackage = pkgs.niri.overrideAttrs (_: {
      version = "unstable-${niriSrc.shortRev}";
      src = niriSrc;
      cargoDeps = pkgs.rustPlatform.importCargoLock {
        lockFile = "${niriSrc}/Cargo.lock";
        allowBuiltinFetchGit = true;
      };
      cargoHash = null;
      doCheck = false;
      doInstallCheck = false;
    });
  in {
    options.my.niri.enable = lib.mkEnableOption "niri compositor, portals and config.kdl";
    config = lib.mkIf config.my.niri.enable {
      programs.niri = {
        enable = true;
        package = niriPackage;
      };
      programs.xwayland.enable = true;
      xdg.autostart.enable = true;
      xdg.portal = {
        enable = true;
        extraPortals = with pkgs; [
          xdg-desktop-portal-wlr
        ];
        config = {
          common.default = ["gtk"];
          niri = {
            "org.freedesktop.impl.portal.FileChooser" = ["gtk"];
            "org.freedesktop.impl.portal.Screenshot" = ["wlr"];
            "org.freedesktop.impl.portal.ScreenCast" = ["wlr"];
          };
        };
      };
      environment = {
        systemPackages = with pkgs; [
          xwayland-satellite
          wayland-utils
          wayland-protocols
          wev
          xdg-utils
          xdg-user-dirs

          qt5.qtwayland
          qt6.qtwayland
          gtk3
          gtk4

          libdisplay-info
        ];

        sessionVariables = {
          # --- General Wayland ---
          NIXOS_OZONE_WL = "1";
          ELECTRON_OZONE_PLATFORM_HINT = "auto";
          MOZ_ENABLE_WAYLAND = "1";
          QT_QPA_PLATFORM = "wayland;xcb";

          # --- Desktop Identity ---
          XDG_CURRENT_DESKTOP = "niri";
          XDG_SESSION_TYPE = "wayland";
        };
      };
      home-manager.users.${vars.username} = {
        home.packages = with pkgs; [
          swayimg
          mako
          libnotify
        ];

        xdg.configFile."niri/config.kdl".text = ''

             input {
                 keyboard {
                 numlock
                 xkb {
                 layout "us,ru,ua"
                 options "grp:alt_shift_toggle,compose:rctrl"
                     }
                 }

                 touchpad {
                     tap
                     natural-scroll
                      scroll-method "two-finger"
                 }

                 mouse {
                       accel-speed 0.0
                       accel-profile "flat"
                 }
             }

            output "DP-3" {
                 mode "1920x1080@180.001"
                 position x=0 y=0
                 focus-at-startup
                 variable-refresh-rate on-demand=true
             }
             output "eDP-1" {
                 mode "1920x1080@60.030"
                 position x=-1920 y=0
             }



             layout {
                 gaps 16

                 center-focused-column "never"

                 preset-column-widths {
                     proportion 0.33333
                     proportion 0.5
                     proportion 0.66667
                 }

                     default-column-display "tabbed"

                     tab-indicator {
                         hide-when-single-tab
                     }


                 default-column-width { proportion 0.5; }
                 focus-ring {

                     width 4


                     inactive-color "#${colors.base02}"

                     active-gradient from="#${colors.base0B}" to="#${colors.base0C}" angle=135

                     inactive-gradient from="#${colors.base02}" to="#${colors.base03}" angle=45 relative-to="workspace-view"
                 }


                 shadow {



                     softness 30

                     spread 5

                     offset x=0 y=5

                     color "#0007"
                 }

                 struts {
                 }
             }
             gestures {
                 dnd-edge-view-scroll {
                     trigger-width 30
                     delay-ms 100
                     max-speed 1500
                 }

                 dnd-edge-workspace-switch {
                     trigger-height 50
                     delay-ms 100
                     max-speed 1500
                 }

                 hot-corners {
                     off

                 }
             }

             spawn-at-startup "noctalia"
             spawn-at-startup "set-wallpapers"
             spawn-at-startup "xwayland-satellite" ":0"


             hotkey-overlay {
                 skip-at-startup
             }

          prefer-no-csd

             screenshot-path "~/Pictures/Screenshots/Screenshot from %Y-%m-%d %H-%M-%S.png"


             animations {

             }




             // ───────────────────────── Window rules ─────────────────────────
             // Rules apply top to bottom; later rules override earlier ones.
             // No catch-all "open-floating false": niri floats real dialogs
             // (parent + fixed size) automatically, and that must stay on.

             // ── Global look ──
             window-rule {
                 geometry-corner-radius 12
                 clip-to-geometry true
             }

             // ── Big apps start maximized ──
             window-rule {
                 match app-id="steam" title="^Steam$"
                 match app-id=r#"^zen.*$"#
                 match app-id="dev.zed.Zed"
                 match app-id="kitty"
                 match app-id="antigravity-ide"
                 open-maximized true
             }

             // ── Games: fullscreen + VRR ──
             window-rule {
                 match app-id=r#"^steam_app_.*$"#
                 match app-id=r#"^gamescope.*$"#
                 open-fullscreen true
                 variable-refresh-rate true
             }

             // ── Utility apps: medium centered floating panel ──
             window-rule {
                 match app-id="jamesdsp"
                 match app-id="org.pulseaudio.pavucontrol"
                 match app-id="com.saivert.pwvucontrol"
                 match app-id="nm-connection-editor"
                 match app-id="nwg-look"
                 match app-id="org.gnome.Calculator"
                 match app-id="qalculate-gtk"
                 match app-id="swayimg"
                 open-floating true
                 default-column-width { fixed 820; }
                 default-window-height { fixed 560; }
             }

             // ── Dialogs by title (all apps): rename, properties, confirm, errors ──
             window-rule {
                 match title=r#"(?i)^(confirm|rename|properties|attention|error|warning|question|authenticate|authentication required|preferences|about)\b"#
                 match title=r#"(?i)\b(properties|preferences)$"#
                 exclude app-id=r#"^(zen.*|firefox.*|chromium.*|kitty|dev\.zed\.Zed|antigravity.*|discord|steam)$"#
                 open-floating true
             }

             // ── File pickers (GTK portal / app-native) ──
             window-rule {
                 match app-id=r#"^xdg-desktop-portal-(gtk|gnome|kde)$"#
                 match title=r#"(?i)^(open|save|save as|select|choose|upload|export|import)( (file|files|folder|image|as).*)?$"#
                 exclude app-id=r#"^(zen.*|firefox.*|chromium.*|kitty|dev\.zed\.Zed|antigravity.*|discord|steam)$"#
                 open-floating true
                 default-column-width { fixed 1100; }
                 default-window-height { fixed 700; }
             }

             // ── Polkit agents: centered, always focused ──
             window-rule {
                 match app-id=r#"(?i)polkit"#
                 open-floating true
                 open-focused true
             }

             // ── File operations (copy / move / delete / extract progress) ──
             // Toast-style: bottom-right corner, doesn't steal focus.
             window-rule {
                 match app-id=r#"(?i)^thunar$"# title=r#"(?i)^(file operation progress|copying|moving|deleting|transferring|linking|trashing).*"#
                 match app-id="org.gnome.FileRoller" title=r#"(?i)^(extracting|compressing|adding|deleting|loading).*"#
                 match title=r#"(?i)^(copying|moving|transferring) .*(files?|items?|\d+%).*"#
                 exclude app-id=r#"^(zen.*|firefox.*|chromium.*|kitty|dev\.zed\.Zed|antigravity.*|discord|steam)$"#
                 open-floating true
                 open-focused false
                 default-column-width { fixed 460; }
                 default-floating-position x=24 y=24 relative-to="bottom-right"
             }
             // Thunar "replace file?" etc. stay centered and focused.
             window-rule {
                 match app-id=r#"(?i)^thunar$"# title=r#"(?i)^(confirm|replace|file conflict).*"#
                 open-floating true
                 open-focused true
             }

             // ── Blip: main window tiles, every other Blip window floats ──
             // (transfer requests, send progress, settings, pairing...)
             window-rule {
                 match app-id=r#"^(MainKt|net\.blip\.Blip|[Bb]lip.*)$"#
                 exclude title=r#"^(Blip|BlipNet)$"#
                 open-floating true
                 open-focused true
             }

             // ── Steam auxiliary windows ──
             window-rule {
                 match app-id="steam" title=r#"^(Friends List|Steam Settings|Special Offers|Screenshot Manager|Sign in to Steam|Steam Guard.*|Steam - News.*|Install - .*|Uninstall - .*|.* - Properties|Launching.*|Updating.*)$"#
                 match app-id="steam" title=r#"^notificationtoasts_.*$"#
                 open-floating true
                 open-maximized false
             }
             window-rule {
                 match app-id="steam" title=r#"^notificationtoasts_.*$"#
                 open-focused false
                 default-floating-position x=24 y=24 relative-to="bottom-right"
             }

             // ── Splash / updater squares that used to get stuck in the row ──
             window-rule {
                 match app-id="discord" title=r#"^Discord Updater$"#
                 match title=r#"(?i)^(splash|updater)$"#
                 open-floating true
                 open-focused false
             }

             // ── Picture-in-Picture: small, bottom-right, unfocused ──
             window-rule {
                 match title=r#"^Picture[- ]in[- ][Pp]icture$"#
                 open-floating true
                 open-focused false
                 default-column-width { fixed 480; }
                 default-window-height { fixed 270; }
                 default-floating-position x=32 y=32 relative-to="bottom-right"
             }

             // ── Floating look: soft shadow + accent ring so popups stand out ──
             window-rule {
                 match is-floating=true
                 shadow {
                     on
                     softness 40
                     spread 4
                     offset x=0 y=10
                     color "#00000080"
                 }
                 focus-ring {
                     width 3
                     active-gradient from="#${colors.base0D}" to="#${colors.base0E}" angle=135
                 }
             }

             /-window-rule {
                 match app-id=r#"^org\.keepassxc\.KeePassXC$"#
                 match app-id=r#"^org\.gnome\.World\.Secrets$"#
                 block-out-from "screen-capture"
             }

             binds {

                 Mod+Shift+Slash { show-hotkey-overlay; }

                 Mod+Return hotkey-overlay-title="Open a Terminal: kitty" { spawn "kitty"; }
                 Mod+D hotkey-overlay-title="Run an Application: Launcher" { spawn "noctalia" "msg" "panel-toggle" "launcher"; }

                 Super+Alt+S allow-when-locked=true hotkey-overlay-title=null { spawn-sh "pkill orca || exec orca"; }

                 XF86AudioRaiseVolume allow-when-locked=true { spawn-sh "wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.1+"; }
                 XF86AudioLowerVolume allow-when-locked=true { spawn-sh "wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.1-"; }
                 XF86AudioMute        allow-when-locked=true { spawn-sh "wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle"; }
                 XF86AudioMicMute     allow-when-locked=true { spawn-sh "wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle"; }

                 XF86MonBrightnessUp allow-when-locked=true { spawn "brightnessctl" "--class=backlight" "set" "+10%"; }
                 XF86MonBrightnessDown allow-when-locked=true { spawn "brightnessctl" "--class=backlight" "set" "10%-"; }


                 Mod+O repeat=false { toggle-overview; }
                 Mod+B {spawn "zen-twilight";}
                 Mod+Q repeat=false { close-window; }
                 Mod+E {spawn "kitty" "-e" "yazi";}
                 Mod+Left  { focus-column-left; }
                 Mod+Down  { focus-window-down; }
                 Mod+Up    { focus-window-up; }
                 Mod+Right { focus-column-right; }
                 Mod+H     { focus-column-left; }
                 Mod+J     { focus-window-down; }
                 Mod+K     { focus-window-up; }
                 Mod+L     { focus-column-right; }

                 Mod+Ctrl+Left  { move-column-left; }
                 Mod+Ctrl+Down  { move-window-down; }
                 Mod+Ctrl+Up    { move-window-up; }
                 Mod+Ctrl+Right { move-column-right; }
                 Mod+Ctrl+H     { move-column-left; }
                 Mod+Ctrl+J     { move-window-down; }
                 Mod+Ctrl+K     { move-window-up; }
                 Mod+Ctrl+L     { move-column-right; }


                 Mod+Home { focus-column-first; }
                 Mod+End  { focus-column-last; }
                 Mod+Ctrl+Home { move-column-to-first; }
                 Mod+Ctrl+End  { move-column-to-last; }

                 Mod+Shift+Left  { focus-monitor-left; }
                 Mod+Shift+Down  { focus-monitor-down; }
                 Mod+Shift+Up    { focus-monitor-up; }
                 Mod+Shift+Right { focus-monitor-right; }
                 Mod+Shift+H     { focus-monitor-left; }
                 Mod+Shift+J     { focus-monitor-down; }
                 Mod+Shift+K     { focus-monitor-up; }
                 Mod+Shift+L     { focus-monitor-right; }

                 Mod+Shift+Ctrl+Left  { move-column-to-monitor-left; }
                 Mod+Shift+Ctrl+Down  { move-column-to-monitor-down; }
                 Mod+Shift+Ctrl+Up    { move-column-to-monitor-up; }
                 Mod+Shift+Ctrl+Right { move-column-to-monitor-right; }
                 Mod+Shift+Ctrl+H     { move-column-to-monitor-left; }
                 Mod+Shift+Ctrl+J     { move-column-to-monitor-down; }
                 Mod+Shift+Ctrl+K     { move-column-to-monitor-up; }
                 Mod+Shift+Ctrl+L     { move-column-to-monitor-right; }



                 Mod+Page_Down      { focus-workspace-down; }
                 Mod+Page_Up        { focus-workspace-up; }
                 Mod+U              { focus-workspace-down; }
                 Mod+I              { focus-workspace-up; }
                 Mod+Ctrl+Page_Down { move-column-to-workspace-down; }
                 Mod+Ctrl+Page_Up   { move-column-to-workspace-up; }
                 Mod+Ctrl+U         { move-column-to-workspace-down; }
                 Mod+Ctrl+I         { move-column-to-workspace-up; }


                 Mod+Shift+Page_Down { move-workspace-down; }
                 Mod+Shift+Page_Up   { move-workspace-up; }
                 Mod+Shift+U         { move-workspace-down; }
                 Mod+Shift+I         { move-workspace-up; }

                 Mod+WheelScrollDown      cooldown-ms=150 { focus-workspace-down; }
                 Mod+WheelScrollUp        cooldown-ms=150 { focus-workspace-up; }
                 Mod+Ctrl+WheelScrollDown cooldown-ms=150 { move-column-to-workspace-down; }
                 Mod+Ctrl+WheelScrollUp   cooldown-ms=150 { move-column-to-workspace-up; }

                 Mod+WheelScrollRight      { focus-column-right; }
                 Mod+WheelScrollLeft       { focus-column-left; }
                 Mod+Ctrl+WheelScrollRight { move-column-right; }
                 Mod+Ctrl+WheelScrollLeft  { move-column-left; }

                 Mod+Shift+WheelScrollDown      { focus-column-right; }
                 Mod+Shift+WheelScrollUp        { focus-column-left; }
                 Mod+Ctrl+Shift+WheelScrollDown { move-column-right; }
                 Mod+Ctrl+Shift+WheelScrollUp   { move-column-left; }


                 Mod+1 { focus-workspace 1; }
                 Mod+2 { focus-workspace 2; }
                 Mod+3 { focus-workspace 3; }
                 Mod+4 { focus-workspace 4; }
                 Mod+5 { focus-workspace 5; }
                 Mod+6 { focus-workspace 6; }
                 Mod+7 { focus-workspace 7; }
                 Mod+8 { focus-workspace 8; }
                 Mod+9 { focus-workspace 9; }
                 Mod+Ctrl+1 { move-column-to-workspace 1; }
                 Mod+Ctrl+2 { move-column-to-workspace 2; }
                 Mod+Ctrl+3 { move-column-to-workspace 3; }
                 Mod+Ctrl+4 { move-column-to-workspace 4; }
                 Mod+Ctrl+5 { move-column-to-workspace 5; }
                 Mod+Ctrl+6 { move-column-to-workspace 6; }
                 Mod+Ctrl+7 { move-column-to-workspace 7; }
                 Mod+Ctrl+8 { move-column-to-workspace 8; }
                 Mod+Ctrl+9 { move-column-to-workspace 9; }



                 Mod+KP_Subtract { expel-window-from-column; }
                 Mod+KP_Add { consume-window-into-column; }
                 Mod+Comma  { consume-or-expel-window-left; }
                 Mod+Period { consume-or-expel-window-right; }

                 Mod+R { switch-preset-column-width; }
                 Mod+Shift+R { switch-preset-window-height; }
                 Mod+Ctrl+R { reset-window-height; }
                 Mod+F { maximize-column; }
                 Mod+Shift+F { fullscreen-window; }
                 Mod+Ctrl+F { expand-column-to-available-width; }

                 Mod+C { center-column; }

                 Mod+Ctrl+C { center-visible-columns; }

                 Mod+Minus { set-column-width "-10%"; }
                 Mod+Equal { set-column-width "+10%"; }

                 Mod+Shift+Minus { set-window-height "-10%"; }
                 Mod+Shift+Equal { set-window-height "+10%"; }

                 Mod+V       { toggle-window-floating; }
                 Mod+Shift+V { switch-focus-between-floating-and-tiling; }
                 Mod+W { toggle-column-tabbed-display; }


                 Mod+Ctrl+S { screenshot; }
                 Mod+Shift+S { screenshot-screen; }
                 Alt+Print { screenshot-window; }

                 Mod+Escape allow-inhibiting=false { toggle-keyboard-shortcuts-inhibit; }

                 Mod+Shift+E { quit; }
                 Ctrl+Alt+Delete { quit; }

                 Mod+Shift+P { power-off-monitors; }
             }'';
      };
    };
  };
}
