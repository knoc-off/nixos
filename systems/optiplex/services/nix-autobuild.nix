# Weekly (or on-demand) refresh of the flake's lockfile, verified by building
# every per-host toplevel cacheJobs names, and published to the `built`
# branch. See the repo-root discussion in nix-cache.nix for why this exists:
# this is the half that keeps optiplex's cache actually current.
#
# Both architectures are always built, and every `toplevel/*` attr is
# blocking: cacheJobs names nothing else, so a red run means some host would
# fail to switch on this lock.
#
# Deliberately not DynamicUser: the same nix-autobuild-run script is reused
# both by the timer-driven service below and by ad hoc `systemd-run` for
# targeted updates (nix-autobuild-now), and a fixed system user keeps state
# ownership (the git clone, gcroots) consistent between the two call sites
# without re-deriving a DynamicUser's ephemeral uid each time.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    escapeShellArg
    getExe
    getExe'
    mkEnableOption
    mkIf
    mkOption
    types
    ;

  cfg = config.services.nixAutobuild;

  nix = getExe' config.nix.package "nix";

  # GitHub's published ssh-ed25519 host key (see
  # https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints).
  # Getting this wrong only fails closed (git over ssh refuses to connect), so
  # pinning it here -- rather than trusting whatever a first connection sees --
  # is strictly safer than TOFU. Worth reconfirming against GitHub's docs at
  # bootstrap time regardless.
  githubKnownHost = "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";

  # Credential name for each extra deploy key (credential names can't contain "/").
  extraKeyCred = repo: "deploy-key-${lib.replaceStrings [ "/" ] [ "-" ] repo}";

  # GitHub deploy keys are per-repository, and the server accepts the first
  # key offered at auth time and only then rejects the repo -- so listing
  # every key with -i doesn't work. Pick the key from the repo path git
  # passes as the remote command (e.g. "git-upload-pack 'knoc-off/private-inputs.git'").
  # Used by both the autobuild clone and nix fetching git+ssh inputs, since
  # nix runs in-process here and inherits GIT_SSH_COMMAND.
  sshWrapper = pkgs.writeShellScript "nix-autobuild-ssh" ''
    remote_cmd="''${*: -1}"
    repo="''${remote_cmd#* }"
    repo="''${repo//\'/}"
    repo="''${repo#/}"
    repo="''${repo%.git}"
    key="$CREDENTIALS_DIRECTORY/deploy-key"
    case "$repo" in
    ${lib.concatMapStrings (repo: ''
      ${escapeShellArg repo}) key="$CREDENTIALS_DIRECTORY/${extraKeyCred repo}" ;;
    '') (lib.attrNames cfg.extraDeployKeys)}
    esac
    exec ${getExe' pkgs.openssh "ssh"} -i "$key" -o IdentitiesOnly=yes \
      -o UserKnownHostsFile=${escapeShellArg cfg.stateDir}/known_hosts "$@"
  '';

  loadCredentials = [
    "deploy-key:${cfg.deployKeyFile}"
    "ntfy-token:${cfg.ntfyTokenFile}"
  ]
  ++ lib.mapAttrsToList (repo: file: "${extraKeyCred repo}:${file}") cfg.extraDeployKeys;

  runner = pkgs.writeShellApplication {
    name = "nix-autobuild-run";
    runtimeInputs = [
      pkgs.git
      pkgs.openssh
      pkgs.nix-fast-build
      pkgs.nix-eval-jobs
      pkgs.curl
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.jq
    ];
    text = ''
      state_dir=${escapeShellArg cfg.stateDir}
      repo_dir="$state_dir/nixos"
      gcroots_dir="$state_dir/gcroots"
      known_hosts="$state_dir/known_hosts"
      date_stamp=$(date +%Y%m%d-%H%M%S)

      # One directory per run, holding both arches' out-links and result JSONs.
      # nix-fast-build appends "-<attr>" to --out-link, and attrs contain
      # slashes ("toplevel/framework13", "noctalia/bluetooth"), so the link
      # names are neither predictable nor flat. Giving the run its own
      # directory means retention never has to parse them: the whole
      # generation is one rm -rf, and nested attr directories stay contained.
      run_dir="$gcroots_dir/$date_stamp"
      mkdir -p "$run_dir"

      # ProtectHome=true on the systemd service makes /root a read-only empty
      # mount, and this runs as root with no HOME override -- nix then fails
      # trying to create $HOME/.cache/nix/fetcher-locks. Point it at the state
      # dir instead, which is writable and persists between runs either way.
      export HOME="$state_dir"

      # git refuses to commit without an identity, and it will not find one:
      # there is no global config under the redirected HOME, and the fallback
      # from hostname/username is rejected as auto-detected
      # ("root@optiplex.(none)"). Set it in the environment rather than
      # writing a .gitconfig -- the state dir is disposable, and the commits
      # produced here are machine-generated lock bumps, not authored work.
      export GIT_AUTHOR_NAME=${escapeShellArg cfg.committerName}
      export GIT_AUTHOR_EMAIL=${escapeShellArg cfg.committerEmail}
      export GIT_COMMITTER_NAME=${escapeShellArg cfg.committerName}
      export GIT_COMMITTER_EMAIL=${escapeShellArg cfg.committerEmail}

      printf '%s\n' ${escapeShellArg githubKnownHost} > "$known_hosts"

      export GIT_SSH_COMMAND=${sshWrapper}

      notified=""
      notify() {
        local priority="$1" title="$2" message="$3"
        notified=1
        curl -fsS \
          -H "Title: $title" \
          -H "Priority: $priority" \
          -H "Authorization: Bearer $(cat "$CREDENTIALS_DIRECTORY/ntfy-token")" \
          -d "$message" ${escapeShellArg "${cfg.ntfyUrl}/${cfg.ntfyTopic}"} || true
      }

      # errexit means anything outside the build gate (clone, fetch, flake
      # update, push) used to exit without a word: the 2026-10-12 run died on a
      # gitlab 403 in `flake update` and nobody heard about it.
      stage="git fetch"
      on_exit() {
        local rc=$?
        if [ "$rc" -ne 0 ] && [ -z "$notified" ]; then
          notify high "nix-autobuild: ERROR" "aborted (exit $rc) during $stage. See the journal on optiplex."
        fi
      }
      trap on_exit EXIT

      if [ ! -d "$repo_dir/.git" ]; then
        git clone ${escapeShellArg cfg.repoUrl} "$repo_dir"
      fi
      cd "$repo_dir"
      git fetch origin main
      # reset before checkout, not after. A run that dies between `nix flake
      # update` and the commit leaves flake.lock modified; once origin/main
      # moves, `checkout -B` then refuses to overwrite it and every subsequent
      # run aborts here having done nothing, permanently, until someone logs
      # in. Discarding is always right: the working tree is disposable state,
      # rebuilt from origin/main and a fresh `flake update` on every run.
      git reset --hard origin/main
      git checkout -B autobuild-work origin/main
      git clean -fdx

      # No args: update every input. With args: update just those, e.g.
      # `nix-autobuild-now hyprland noctalia`. Same subcommand either way --
      # `nix flake update inputs...` is the current interface (the older
      # `nix flake lock --update-input` form still works but is legacy).
      #
      # --accept-flake-config because flake.nix carries a nixConfig block, and
      # without it nix stops to ask interactively -- which in a Type=oneshot
      # unit with no TTY is a hang, not a failure. Answering the prompt by hand
      # once caches it under $HOME, but that is undeclared state inside a
      # StateDirectory: it vanishes on a state reset and never exists on a
      # fresh host. Nothing is actually granted here, since the substituters
      # and keys that block names are already trusted system-wide in
      # modules/nix.nix.
      #
      # One retry: forge APIs (gitlab, github) hand out the odd 403/5xx, and a
      # failed update writes no lock, so retrying is safe.
      stage="nix flake update"
      ${escapeShellArg nix} flake update --accept-flake-config "$@" \
        || { sleep 60; ${escapeShellArg nix} flake update --accept-flake-config "$@"; }
      stage="build"
      if [ "$#" -eq 0 ]; then
        update_summary="all inputs"
      else
        update_summary="$*"
      fi

      # Both arches run unconditionally. Gating aarch64 on x86 success meant
      # the Pi -- the host least able to build for itself -- was never built at
      # all while any x86 attr was broken. The arches share no build inputs
      # that would make one's failure predictive of the other's.
      #
      # cacheJobs is per-host toplevels only, so nix-fast-build's own exit
      # code already says "every toplevel for this arch succeeded" -- no
      # separate verdict computation needed. Per-attr detail lives in
      # $run_dir/<arch>.json, and the full output in $run_dir/<arch>.log.
      failed_arches=""
      build_arch() {
        local arch="$1"
        # pipefail (writeShellApplication) keeps nix-fast-build's exit code
        # through the tee.
        nix-fast-build \
          --nix ${escapeShellArg nix} \
          --flake ".#cacheJobs.$arch" \
          --systems "$arch" \
          --skip-cached \
          --no-nom \
          --retries 1 \
          --option accept-flake-config true \
          --eval-workers ${toString cfg.evalWorkers} \
          --eval-max-memory-size ${toString cfg.evalMaxMemoryMiB} \
          --out-link "$run_dir/$arch" \
          --result-file "$run_dir/$arch.json" \
          2>&1 | tee "$run_dir/$arch.log" \
          || failed_arches="$failed_arches $arch"
      }

      # What actually broke, for the notification. The result JSON only says
      # "build exited with 1" for a toplevel, so build roots come from the log
      # (the derivations whose own builder failed, not "N dependencies
      # failed"); eval errors keep their last "error:" block (the trace above
      # it is noise), flattened to one line and capped.
      failure_causes() {
        local arch
        for arch in $failed_arches; do
          jq -r '.results[] | select(.success == false and .type == "EVAL")
            | (.error | split("\n") | map(select(test("\\S")) | sub("^\\s+"; ""))) as $l
            | ($l | map(test("^error:")) | rindex(true) // 0) as $i
            | "eval \(.attr): \($l[$i:] | join(" ") | gsub("/nix/store/[a-z0-9]{32}-source/"; "") | .[0:400])"' \
            "$run_dir/$arch.json" || true
          { grep -A1 "^error: Cannot build" "$run_dir/$arch.log" \
            | grep -B1 "Reason: builder failed" \
            | sed -nE "s|^error: Cannot build '/nix/store/[a-z0-9]{32}-(.*)\.drv'.*|build $arch: \1|p"; } || true
        done | sort -u | head -c 3000
      }

      build_arch x86_64-linux
      build_arch aarch64-linux

      # Retention: keep the last N dated run directories. Older ones lose their
      # out-links, so nix.gc reclaims the store paths they alone were pinning;
      # their result JSONs go with them, since they only describe builds we can
      # no longer inspect. The glob only matches dated names, so the
      # `published` symlink set below is never a retention candidate.
      for old_run in $(
        printf '%s\n' "$gcroots_dir"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9] \
          | sort -r \
          | tail -n "+$((${toString cfg.keepGenerations} + 1))"
      ); do
        rm -rf "''${old_run:?}"
      done

      # Publish gate: every per-host toplevel must have succeeded.
      if [ -z "$failed_arches" ]; then
        verdict="all toplevels ok"
        stage="publish"
        git add flake.lock
        # No --allow-empty: `built` should only move when the lock actually
        # changed, so its history stays a log of real bumps and clients can
        # tell "nothing to do" from "a new lock landed" by rev alone.
        if git diff --cached --quiet; then
          notify low "nix-autobuild: no change" \
            "$update_summary produced no lock change; $verdict"
          exit 0
        fi
        git commit -m "autobuild: $date_stamp ($update_summary)"

        # Pin before publishing, not after. These out-links are what keeps the
        # published closure alive across nix.gc, independently of the dated
        # rotation above -- so if the push were to happen first and this were
        # to fail, `built` would name a closure that gc is free to delete.
        # cp -a copies the symlinks themselves, giving `published` its own
        # roots rather than a reference to the run dir that retention rotates.
        rm -rf "''${gcroots_dir:?}/published"
        cp -a --reflink=auto "$run_dir" "$gcroots_dir/published"

        git push --force origin "HEAD:${cfg.branch}"

        notify default "nix-autobuild: published" \
          "updated: $update_summary. $verdict. See $run_dir on optiplex."
      else
        verdict="failed arches:$failed_arches"
        notify high "nix-autobuild: FAILED" \
          "$update_summary not published. $verdict. See $run_dir on optiplex.
      $(failure_causes)"
        exit 1
      fi
    '';
  };
in
{
  options.services.nixAutobuild = {
    enable = mkEnableOption "weekly flake-lock refresh, verified build, and cache publish";

    repoUrl = mkOption {
      type = types.str;
      default = "git@github.com:knoc-off/nixos.git";
      description = "git+ssh remote the autobuild clone tracks and pushes the `built` branch to.";
    };

    branch = mkOption {
      type = types.str;
      default = "built";
      description = "Branch force-pushed with the verified flake.lock after a successful build.";
    };

    stateDir = mkOption {
      type = types.path;
      default = "/var/lib/nix-autobuild";
      description = "Where the working clone, gcroots, and result files live.";
    };

    committerName = mkOption {
      type = types.str;
      default = "nix-autobuild";
      description = "Author and committer name on the generated lock-bump commits.";
    };

    committerEmail = mkOption {
      type = types.str;
      default = "nix-autobuild@localhost";
      description = ''
        Author and committer email on the generated lock-bump commits. Never
        receives mail -- it exists because git will not commit without one.
      '';
    };

    deployKeyFile = mkOption {
      type = types.path;
      description = ''
        Path (sops secret) to an ed25519 private key with push access to
        `repoUrl`. Registered as a GitHub deploy key on knoc-off/nixos. Keys
        for private flake inputs go in `extraDeployKeys`: GitHub refuses to
        register one deploy key on a second repository.
      '';
    };

    extraDeployKeys = mkOption {
      type = types.attrsOf types.path;
      default = { };
      example = {
        "knoc-off/private-inputs" = "/run/secrets/services/nix-autobuild/private-deploy-key";
      };
      description = ''
        Read-only deploy keys for private git+ssh flake inputs, keyed by
        GitHub "owner/repo". Selected per connection by the ssh wrapper.
      '';
    };

    ntfyTokenFile = mkOption {
      type = types.path;
      description = "Path (sops secret) to an ntfy token with write access to ntfyTopic.";
    };

    ntfyUrl = mkOption {
      type = types.str;
      default = "https://ntfy.niko.ink";
      description = "Base URL of the ntfy server (no trailing slash).";
    };

    ntfyTopic = mkOption {
      type = types.str;
      default = "nixbuild";
      description = "ntfy topic for build results.";
    };

    evalWorkers = mkOption {
      type = types.int;
      # nix-fast-build defaults to nproc; on the i5-10500 (12 threads) at the
      # default 4096 MiB/worker that is a 48 GB ceiling against 32 GB of RAM.
      default = 4;
      description = "nix-fast-build --eval-workers.";
    };

    evalMaxMemoryMiB = mkOption {
      type = types.int;
      default = 3072;
      description = "nix-fast-build --eval-max-memory-size, per worker.";
    };

    keepGenerations = mkOption {
      type = types.int;
      default = 8;
      description = "Dated gcroot generations to retain (roughly weeks, at the default weekly schedule).";
    };

    onCalendar = mkOption {
      type = types.str;
      default = "weekly";
      description = "systemd OnCalendar expression for the automatic run.";
    };
  };

  config = mkIf cfg.enable {
    environment.systemPackages = [
      runner
      # Targeted, on-demand version: `nix-autobuild-now hyprland noctalia`.
      # Runs the identical script outside the timer's schedule, as a
      # transient unit so it's still visible to `systemctl status`/journalctl
      # and still gets the LoadCredential secrets -- ad hoc invocation
      # shouldn't mean weaker credential handling than the scheduled one.
      (pkgs.writeShellApplication {
        name = "nix-autobuild-now";
        runtimeInputs = [ pkgs.systemd ];
        text = ''
          exec systemd-run \
            --unit="nix-autobuild-manual-$(date +%s)" \
            --collect --pty --wait --same-dir \
            -p Type=oneshot \
            ${
              lib.concatMapStrings (c: "-p ${escapeShellArg "LoadCredential=${c}"} \\\n") loadCredentials
            }${getExe runner} "$@"
        '';
      })
    ];

    systemd.services.nix-autobuild = {
      description = "Update flake inputs, build cacheJobs, publish to ${cfg.branch}";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = getExe runner;
        StateDirectory = "nix-autobuild";
        LoadCredential = loadCredentials;

        # Runs as root deliberately (see header): it talks to the nix daemon
        # and to git/ssh, neither of which is a privilege gain either way.
        #
        # RestrictNamespaces and ProtectKernelTunables are deliberately absent.
        # root is a trusted-user and NIX_REMOTE is unset, so nix builds
        # in-process inside this unit rather than handing work to nix-daemon --
        # and the build sandbox is itself made of user/mount namespaces. Either
        # setting makes every sandboxed build fail with "this system does not
        # support the kernel namespaces that are required for sandboxing",
        # which is a confusing way to say the service was hardened against its
        # own job. Both were confirmed to break it, and the set kept below
        # confirmed not to, by running an identical trivial derivation under
        # systemd-run with each option toggled.
        NoNewPrivileges = true;
        ProtectHome = true;
        PrivateTmp = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        LockPersonality = true;
      };
    };

    systemd.timers.nix-autobuild = {
      description = "Weekly nix-autobuild run";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.onCalendar;
        Persistent = true;
        RandomizedDelaySec = "1h";
      };
    };
  };
}
