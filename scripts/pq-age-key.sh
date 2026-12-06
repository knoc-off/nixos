#!/usr/bin/env bash
# Post-quantum age keys for sops-nix (hybrid ML-KEM-768 + X25519).
#
#   pq-age-key.sh          on each host: create /var/lib/sops-nix/key.txt if it
#                          is missing
#   pq-age-key.sh --admin  once, on the laptop: create the admin key (appended
#                          to the sops key file) and an offline recovery key
#
# Either way the public key is committed as pq-pubkeys/<name>.pub on the
# pq-secrets branch and pushed. Run from inside the repo. The current checkout
# is not touched: the commit is made in a temporary worktree of the freshly
# fetched branch.
set -euo pipefail
umask 077

branch=pq-secrets

# Resolved once as the user, so sudo only ever runs a store path. -pq needs
# age >= 1.3, hence the pinned release instead of whatever `nixpkgs` is here.
keygen=$(nix build --no-link --print-out-paths github:nixos/nixpkgs/nixos-26.11#age)/bin/age-keygen

tmp=$(mktemp -d)
trap 'git worktree remove --force "$tmp/wt" 2>/dev/null; rm -rf "$tmp"' EXIT
git fetch -q origin "$branch"
git worktree add -q --detach "$tmp/wt" FETCH_HEAD
# Fail on missing push access now, before any key is created.
git -C "$tmp/wt" push -q --dry-run origin "HEAD:$branch"
pubdir=$tmp/wt/pq-pubkeys
mkdir -p "$pubdir"

if [ "${1:-}" != --admin ]; then
  key=/var/lib/sops-nix/key.txt
  sudo test -e "$key" || sudo sh -c "umask 077; mkdir -p ${key%/*} && $keygen -pq -o $key"
  pub=$(sudo "$keygen" -y "$key")
  case $pub in
    age1pq1*) ;;
    *)
      echo "$key exists but is not a post-quantum key: move it aside and rerun" >&2
      exit 1
      ;;
  esac
  names=$(uname -n)
  echo "$pub" > "$pubdir/$names.pub"
else
  recovery=$HOME/pq-recovery.key
  if [ -e "$pubdir/admin.pub" ] || [ -e "$recovery" ]; then
    echo "an admin key is already published on $branch, or $recovery exists" >&2
    exit 1
  fi
  keys=${SOPS_AGE_KEY_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/sops/age/keys.txt}
  mkdir -p "$(dirname "$keys")"
  # Fail on an unwritable key file now, before anything is published.
  : >> "$keys"
  # Made in $tmp and installed only after the push, so a failed push leaves
  # nothing behind and a rerun starts clean.
  for name in admin recovery; do
    "$keygen" -pq -o "$tmp/$name.key"
    "$keygen" -y -o "$pubdir/$name.pub" "$tmp/$name.key"
  done
  names="admin recovery"
fi

git -C "$tmp/wt" add pq-pubkeys
if git -C "$tmp/wt" diff --cached --quiet; then
  echo "already published: $names"
else
  git -C "$tmp/wt" commit -q -m "pq-pubkeys: $names"
  git -C "$tmp/wt" push -q origin "HEAD:$branch"
  echo "pushed to $branch: $names"
fi

if [ "${1:-}" = --admin ]; then
  # Leading newline: the file may not end with one.
  { echo; cat "$tmp/admin.key"; } >> "$keys"
  mv "$tmp/recovery.key" "$recovery"
  echo "admin key appended to $keys"
  echo "MOVE $recovery OFFLINE (password manager, USB stick), then delete it here."
fi
