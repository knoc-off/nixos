#!/usr/bin/env bash
# Generates an SSH host key and a post-quantum age key (for sops-nix) for a
# NixOS system. Guides the user through updating .sops.yaml, then runs sops
# updatekeys to re-encrypt secrets for the new key.
#
# Usage:
#   ./scripts/setup-host-key.sh <hostname>
#
# Example:
#   ./scripts/setup-host-key.sh rpi-3a-plus
#
# Both keys are saved to a temp directory. They will be lost on reboot,
# so use them (e.g., inject into an image) before then.

set -euo pipefail

HOSTNAME="${1:?Usage: $0 <hostname>}"
SECRETS_FILE="systems/${HOSTNAME}/secrets.yaml"
SOPS_YAML=".sops.yaml"

# Verify we're in the flake root
if [[ ! -f "$SOPS_YAML" ]]; then
  echo "Error: $SOPS_YAML not found. Run this from the flake root (/etc/nixos)."
  exit 1
fi

# Check secrets file exists
if [[ ! -f "$SECRETS_FILE" ]]; then
  echo "Error: $SECRETS_FILE not found."
  echo "Create the secrets file first, or check the hostname."
  exit 1
fi

# Create temp directory for the key
KEY_DIR=$(mktemp -d)
KEY_PATH="${KEY_DIR}/ssh_host_ed25519_key"
# inject-host-key.sh looks for this name next to the SSH key.
AGE_PATH="${KEY_DIR}/key.txt"

echo "=== Generating keys for '${HOSTNAME}' ==="
echo ""

# Generate the SSH host key
ssh-keygen -t ed25519 -f "$KEY_PATH" -N "" -C "${HOSTNAME} host key" -q
echo "SSH key pair generated."

# Generate the age key. -pq (age >= 1.3): .sops.yaml only takes post-quantum
# recipients, and a key derived from the SSH key would be a classic one.
if ! nix shell nixpkgs#age --command age-keygen -pq -o "$AGE_PATH" 2>/dev/null; then
  echo "Error: age-keygen -pq failed (needs nix, and age >= 1.3 in nixpkgs)."
  rm -rf "$KEY_DIR"
  exit 1
fi
AGE_KEY=$(nix shell nixpkgs#age --command age-keygen -y "$AGE_PATH")

echo ""
echo "================================================"
echo "  Age public key:   ${AGE_KEY}"
echo "  Age private key:  ${AGE_PATH}"
echo "  SSH private key:  ${KEY_PATH}"
echo "  SSH public key:   ${KEY_PATH}.pub"
echo "================================================"
echo ""
echo "ACTION REQUIRED: Update ${SOPS_YAML}"
echo ""
echo "  1. Under 'keys:', add or replace the entry for ${HOSTNAME}:"
echo "       - &${HOSTNAME} ${AGE_KEY}"
echo ""
echo "  2. Under 'creation_rules:', ensure a rule exists:"
echo "       - path_regex: systems/${HOSTNAME}/secrets\.yaml\$"
echo "         key_groups:"
echo "           - age:"
echo "               - *admin"
echo "               - *recovery"
echo "               - *${HOSTNAME}"
echo ""
read -rp "Press Enter when ${SOPS_YAML} is updated (or Ctrl+C to abort)... "

# Verify the age key appears in .sops.yaml
if ! grep -q "$AGE_KEY" "$SOPS_YAML"; then
  echo ""
  echo "Warning: The age key was not found in ${SOPS_YAML}."
  read -rp "Continue anyway? (y/N) " confirm
  if [[ "$confirm" != [yY] ]]; then
    echo "Aborted. Keys are still in: ${KEY_DIR}"
    exit 1
  fi
fi

# Run sops updatekeys
echo ""
echo "Running: sops updatekeys ${SECRETS_FILE}"
if sops updatekeys -y "$SECRETS_FILE"; then
  echo "Secrets re-encrypted successfully."
else
  echo "Error: sops updatekeys failed."
  echo "Keys are still in: ${KEY_DIR}"
  exit 1
fi

echo ""
echo "=== Done ==="
echo ""
echo "SSH private key: ${KEY_PATH}"
echo "Age private key: ${AGE_PATH}"
echo ""
echo "WARNING: The keys are in a temp dir and will be lost on reboot!"
echo "         Use them now (inject into image, copy somewhere safe, etc.)"
echo ""
echo "Next steps:"
echo "  1. Build the image:    nix build .#images.${HOSTNAME}-sdImage"
echo "  2. Inject the key:     sudo ./scripts/inject-host-key.sh ./result/sd-image/*.img.zst ${KEY_PATH}"
echo "  3. Flash to SD card:   sudo dd if=./result/sd-image/*.img of=/dev/sdX bs=4M status=progress"
