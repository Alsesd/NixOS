# git + lazygit for the user, with the shared settings and aliases (desktop and laptop WSL).
{
  flake.nixosModules.git = {
    vars,
    config,
    lib,
    ...
  }: {
    options.my.git.enable = lib.mkEnableOption "git settings, aliases and lazygit";
    config = lib.mkIf config.my.git.enable {
      home-manager.users.${vars.username}.programs = {
        lazygit.enable = true;

        git = {
          enable = true;

          settings = {
            user.name = "Alsesd";
            user.email = "mr.alsesd@gmail.com";

            init.defaultBranch = "main";

            # Keep local history tidy.
            fetch.prune = true;
            fetch.pruneTags = false;
            pull.rebase = true;
            push.autoSetupRemote = true;
            push.followTags = true;

            # Better diffs and conflict handling.
            core.editor = "hx";
            merge.conflictStyle = "zdiff3";
            diff.algorithm = "histogram";
            rerere.enabled = true;

            # Safer defaults.
            help.autocorrect = 0;
            advice.detachedHead = true;

            # Useful aliases for everyday work.
            alias = {
              st = "status -sb";
              lg = "log --oneline --graph --decorate -20";
              graph = "log --all --oneline --graph --decorate";
              br = "branch -vv";
              branches = "branch --sort=-committerdate";
              co = "switch";
              cb = "switch -c";
              unstage = "restore --staged";
              undo = "restore";
              last = "log -1 HEAD --stat";
              changed = "diff --stat";
              staged = "diff --cached";
              amend = "commit --amend";
              wip = "status --short";
              gone = "branch -vv --no-abbrev";
              sync = "!git fetch --prune && git status -sb";
            };
          };
        };

        fish.shellAliases = {
          lg = "lazygit";
          gs = "git st";
          gl = "git lg";
          gbr = "git br";
        };
      };
    };
  };
}
