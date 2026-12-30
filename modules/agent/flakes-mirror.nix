# The BREAK-GLASS deploy route: the GitHub push-mirror of this repo, read with
# this host's own read-only deploy key.
#
# Normally a fast-forward twin of Forgejo main. If Forgejo (or gromit) is down,
# deploys carry on from here, and in a disaster Chris can push to GitHub main to
# drive the fleet. comin's commit selection refuses force-pushed mains and a
# push-mirror is always fast-forward, so this can't fight the origin.
#
# The mirror was public and anonymous until 2026-12-30, when Chris decided to
# take it private. Each key is a GitHub deploy key on ww4/flakes: read-only,
# this one repo, one per host, so one can be revoked without touching the rest
# (GitHub -> ww4/flakes -> Settings -> Deploy keys).
#
# marcus does not import this: it has no sops, and Forgejo is enough for a
# laptop.
{ config, lib, pkgs, ... }:

let
  host = config.networking.hostName;
  secret = config.sops.secrets."flakes-mirror-key";
in
{
  sops.secrets."flakes-mirror-key" = {
    sopsFile = ../../secrets + "/flakes-mirror-${host}.yaml";
    key = "flakes-mirror-key";
    mode = "0400"; # root: comin runs as root
  };

  programs.ssh.knownHosts."github.com".publicKey =
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";

  services.comin.remotes = lib.mkAfter [
    {
      name = "github-mirror";
      url = "git@github.com:ww4/flakes.git";
      auth = {
        username = "git"; # comin's default is "comin", which GitHub refuses
        ssh_deploy_key_path = secret.path;
      };
      branches.main.name = "main";
    }
  ];
}
