{ self, ... }: {
  home = { config, pkgs, ... }: {
    # `git wt`: worktree add that reuses cargo target/ and direnv caches.
    home.packages = [ self.packages.${pkgs.stdenv.hostPlatform.system}.git-wt ];

    home.shellAliases = {
      g = "git";
    };
    programs.git = {
      enable = true;

      settings = {
        advice.detachedHead = false;
        init.defaultBranch = "main";
        pull.fastforward = true;
        push.autoSetupRemote = true;
        core.excludesfile = "~/.gitignore";
        rerere.enabled = true;

        alias = {
          ca = "commit --amend";
          caa = "commit --all --amend";
          c = "commit";

          # wide, not split 2 panel
          diffw = "!git -c delta.side-by-side=false diff";

          s = "status --short --branch";

          pf = "push --force-with-lease";
          p = "push";
          a = "add";
          d = ''!f() { ref=""; flags=(); files=(); for a in "$@"; do if [ -z "$ref" ] && echo "$a" | grep -qE '^[0-9]+$'; then ref="HEAD~$a"; else case "$a" in -*) flags+=("$a");; *) files+=("$a");; esac; fi; done; if [ -n "$ref" ]; then git diff "''${flags[@]}" "$ref" -- "''${files[@]}"; else git diff "''${flags[@]}" -- "''${files[@]}"; fi; }; f'';
          r = "!f() { git rebase -i HEAD~\${1:-0} --; }; f";
          l = "!f() { git log --oneline --graph --decorate -\${1:-10}; }; f";

          co = "checkout";
          br = "branch";
          unstage = "reset HEAD --";
          last = "log -1 HEAD";

          # list last 10 branches checked out.
          lb = "!git reflog | grep -o 'checkout: moving from .* to .*' | sed 's/checkout: moving from .* to //' | awk '!seen[$0]++' | head -10";

          # See changes since branching off of main branch
          ch = "diff --merge-base origin/HEAD";

          changes =
            let
              changesScript = pkgs.writeShellScriptBin "git-changes" ''
                echo "=== Repository Overview ===";
                echo "";
                ${pkgs.git}/bin/git status --short --branch;
                echo "";

                # Find merge base with main/origin/main
                current_branch=$(${pkgs.git}/bin/git branch --show-current);
                merge_base="";
                if ${pkgs.git}/bin/git show-ref --verify --quiet refs/remotes/origin/main; then
                  merge_base=$(${pkgs.git}/bin/git merge-base HEAD origin/main 2>/dev/null);
                elif ${pkgs.git}/bin/git show-ref --verify --quiet refs/heads/main; then
                  merge_base=$(${pkgs.git}/bin/git merge-base HEAD main 2>/dev/null);
                fi;

                if [ -n "$merge_base" ] && [ "$current_branch" != "main" ]; then
                  commit_count=$(${pkgs.git}/bin/git rev-list --count $merge_base..HEAD);
                  if [ "$commit_count" -gt 0 ]; then
                    echo "=== Changes Since Split From Main ($commit_count commits) ===";
                    echo "";
                    ${pkgs.git}/bin/git log --graph --pretty=format:"%h - %ad - %an: %s" --date=short --stat --color=always $merge_base..HEAD | sed "s/^/ /";
                  else
                    echo "=== No Changes Since Split From Main ===";
                  fi;
                else
                  echo "=== Recent Changes (last ''${1:-10} commits) ===";
                  echo "";
                  ${pkgs.git}/bin/git log --graph --pretty=format:"%h - %ad - %an: %s" --date=short --stat --color=always -''${1:-10} | sed "s/^/ /";
                fi;

                echo "";
                if [ -n "$(${pkgs.git}/bin/git status --porcelain)" ]; then
                  echo "=== Uncommitted Changes ===";
                  echo "";
                  ${pkgs.git}/bin/git status --short | sed "s/^/  /";
                  echo "";
                fi;
                echo "=== Branch Information ===";
                echo "Current: $(${pkgs.git}/bin/git branch --show-current)";
                echo "Tracking: $(${pkgs.git}/bin/git rev-parse --abbrev-ref --symbolic-full-name @{u} 2>/dev/null || echo 'No upstream')";
                if [ -n "$merge_base" ] && [ "$current_branch" != "main" ]; then
                  echo "Merge base: $(${pkgs.git}/bin/git log --oneline -1 $merge_base)";
                fi;
                echo "";
              '';
            in
            "!${changesScript}/bin/git-changes";
        };
      };
      signing = {
        format = "ssh";
        key = "${config.home.homeDirectory}/.ssh/id_ed25519_signing.pub";
        signByDefault = true;
      };
    };

    programs.delta = {
      enable = true;
      enableGitIntegration = true;
      options = {
        navigate = true; # Use n/N to jump between files Amazing

        file-regex = "^(?!.*lock$).*"; # maybe?

        pager = "less -RF --mouse";

        # Display
        side-by-side = true;
        line-numbers = true;

        syntax-theme = "Visual Studio Dark+";

        file-style = "bold yellow ul";
        file-decoration-style = "none";

        hunk-header-decoration-style = "blue box";
        hunk-header-file-style = "red";
        hunk-header-line-number-style = "#067a00";
        hunk-header-style = "file line-number syntax";

        whitespace-error-style = "22 reverse";
      };
    };
  };
}
