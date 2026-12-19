# Zed via Home Manager (programs.zed-editor); theme and fonts come from the stylix zed target.
# Language tools are on Zed's PATH (extraPackages); `zed` is an alias of nixpkgs' `zeditor`.
{
  flake.nixosModules.zed = {
    config,
    lib,
    pkgs,
    vars,
    ...
  }: let
    inherit (config.stylix.fonts) sizes;
  in {
    options.my.zed.enable = lib.mkEnableOption "Zed editor";
    config = lib.mkIf config.my.zed.enable {
      home-manager.users.${vars.username} = {
        home.packages = [(pkgs.writeShellScriptBin "zed" ''exec zeditor "$@"'')];

        programs.zed-editor = {
          enable = true;
          extraPackages = with pkgs; [nixd pyright rust-analyzer alejandra black nodejs_22];

          userSettings = {
            # stylix converts pt to px; keep the sizes used before the switch
            ui_font_size = lib.mkForce sizes.applications;
            buffer_font_size = lib.mkForce sizes.applications;

            context_servers = {
              mcp-server-memory = {
                enabled = true;
                remote = false;
                settings.memory_file_path = "";
              };
              browser-tools-context-server = {
                enabled = true;
                remote = false;
                settings = {};
              };
              mcp-server-github = {
                enabled = true;
                remote = false;
                settings = {};
              };
            };
            agent_servers.antigravity-acp.type = "registry";

            document_folding_ranges = "on";
            semantic_tokens = "combined";
            cli_default_open_behavior = "new_window";
            telemetry = {
              diagnostics = false;
              metrics = false;
            };
            features.copilot = false;
            vim_mode = false;
            base_keymap = "VSCode";
            auto_update = false; # Nix updates Zed
            auto_install_extensions = {};

            tab_bar = {
              show = true;
              show_nav_history_buttons = true;
            };
            tabs = {
              file_icons = true;
              git_status = true;
            };
            scrollbar = {
              show = "auto";
              cursors = true;
              git_diff = true;
              search_results = true;
              selected_symbol = true;
              diagnostics = true;
            };
            relative_line_numbers = false;
            seed_search_query_from_cursor = "selection";

            terminal = {
              font_size = lib.mkForce sizes.terminal;
              shell.program = "fish";
              toolbar.title = true;
              working_directory = "current_project_directory";
            };
            node = {
              path = "${pkgs.nodejs_22}/bin/node";
              npm_path = "${pkgs.nodejs_22}/bin/npm";
            };

            languages = {
              Nix = {
                format_on_save = "on";
                hard_tabs = true;
                language_servers = ["nixd"];
                formatter.external = {
                  command = "alejandra";
                  arguments = [];
                };
              };
              Python = {
                language_servers = ["pyright"];
                formatter.external = {
                  command = "black";
                  arguments = ["-"];
                };
              };
              Rust.language_servers = ["rust-analyzer"];
            };
            file_types = {
              Dockerfile = ["Dockerfile" "Dockerfile.*"];
              JSON = ["*.json" "*.jsonc"];
            };

            format_on_save = "on";
            formatter = "language_server";
            git = {
              enabled = true;
              autoFetch = true;
              autoFetchInterval = 300;
              git_gutter = "tracked_files";
            };
            project_panel = {
              button = true;
              dock = "left";
              git_status = true;
            };
            outline_panel = {
              button = true;
              dock = "right";
            };
            collaboration_panel.button = false;
            chat_panel.button = false;
            preview_tabs = {
              enabled = true;
              enable_preview_from_file_finder = true;
              enable_preview_from_code_navigation = true;
            };
            indent_guides = {
              enabled = true;
              line_width = 1;
              active_line_width = 1;
              coloring = "indent_aware";
            };
            inlay_hints = {
              enabled = true;
              show_type_hints = true;
              show_parameter_hints = true;
              show_other_hints = true;
            };
            soft_wrap = "none";
            show_whitespaces = "selection";
            remove_trailing_whitespace_on_save = true;
            ensure_final_newline_on_save = true;
            confirm_quit = false;
            restore_on_startup = "last_workspace";
            autosave = "on_focus_change";
            inline_completions.disabled_globs = [".env"];
          };
        };
      };
    };
  };
}
