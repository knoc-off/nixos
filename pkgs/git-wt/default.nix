# A fresh worktree has no cargo target/ and no nix-direnv cache, so it starts
# with a cold build and a full dev-shell evaluation. This clones both from the
# checkout you run it in, as btrfs reflinks (near free, CoW).
{
  lib,
  writeShellApplication,
  git,
  coreutils,
  findutils,
  diffutils,
}:
writeShellApplication {
  name = "git-wt";

  runtimeInputs = [
    git
    coreutils
    findutils
    diffutils
  ];

  text = ''
    if [ "$#" -lt 1 ] || [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
      cat <<'EOF'
    usage: git wt <path> [git-worktree-add args...]

    `git worktree add <path> ...`, then clone every ignored target/ and .direnv/
    of the current checkout into the new worktree as reflinks, and
    `direnv allow` each .envrc that is identical to the current checkout's.
    e.g. git wt ~/workspaces/foo -b foo
    EOF
      exit 0
    fi

    path=$1
    shift
    src=$(git rev-parse --show-toplevel)
    git worktree add "$path" "$@"
    dst=$(git -C "$path" rev-parse --show-toplevel)

    # A cached dev shell is only right if the nix inputs match. Compare against
    # the source's working tree: that is what its caches were built from.
    same_nix=0
    if git -C "$src" diff --quiet "$(git -C "$dst" rev-parse HEAD)" -- '*.nix' '*flake.lock' '*.envrc'; then
      same_nix=1
    else
      echo "git-wt: nix files differ from $src, dev shells will re-evaluate" >&2
    fi

    while IFS= read -r -d "" rel; do
      rel=''${rel%/}
      name=''${rel##*/}
      parent=$(dirname "$rel")
      case $name in
        target) [ -d "$dst/$parent" ] || continue ;;
        .direnv) [ "$same_nix" = 1 ] && [ -e "$dst/$parent/.envrc" ] || continue ;;
        *) continue ;;
      esac
      [ -e "$dst/$rel" ] && continue

      echo "git-wt: cloning $rel" >&2
      # reflink=always: on a non-CoW filesystem this would be a full copy of
      # gigabytes, so skip instead.
      if ! cp -a --reflink=always "$src/$rel" "$dst/$rel" 2>/dev/null; then
        rm -rf "''${dst:?}/$rel"
        echo "git-wt: $rel: no reflink support here, skipped" >&2
        continue
      fi
      # -a kept the old mtimes; nix-direnv only trusts a cache newer than the
      # files it watches, which were just checked out.
      if [ "$name" = .direnv ]; then
        find "$dst/$rel" -maxdepth 1 -name '*.rc' -exec touch {} +
      fi
    done < <(git -C "$src" ls-files -z --others --ignored --exclude-standard --directory)

    if command -v direnv >/dev/null; then
      while IFS= read -r -d "" rc; do
        if cmp -s "$src/$rc" "$dst/$rc"; then
          direnv allow "$dst/$rc"
        else
          echo "git-wt: $rc differs from $src, review it and run direnv allow" >&2
        fi
      done < <(git -C "$dst" ls-files -z '*.envrc')
    fi
  '';

  meta = {
    description = "git worktree add that reuses the current checkout's cargo and direnv caches";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "git-wt";
  };
}
