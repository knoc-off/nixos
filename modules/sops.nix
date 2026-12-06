# sops-nix scaffolding common to every secret-having host: the module
# import and the host's age key. Each host still sets its own
# `sops.defaultSopsFile = ./secrets.yaml;` and `sops.secrets = {...};` --
# those are genuinely host-local, not shared.
#
# The key is a hybrid post-quantum age key (`age-keygen -pq`, ML-KEM-768 +
# X25519) that exists only on the host; see .sops.yaml for why. It is not
# generated on activation: a host without it fails to decrypt, loudly, and
# systems/README.md covers placing it at install time.
{ inputs, ... }:
{
  nixos =
    { lib, ... }:
    {
      imports = [ inputs.sops-nix.nixosModules.sops ];
      sops.age.keyFile = lib.mkDefault "/var/lib/sops-nix/key.txt";
      # sops-nix would otherwise also import the ssh host key, and an age key
      # derived from it (ssh-to-age) is always classic X25519.
      sops.age.sshKeyPaths = [ ];
    };
}
