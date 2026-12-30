# lock3-agent: an assistant for Chris's Lock3 side business, kept apart from
# the homelab agent. Hermes Agent (Nous Research) in one container.
#
# ⚠️ THIS REPO IS PUBLIC. No client names, addresses or network details here,
# ever. The rules, client pages and procedures are in the PRIVATE repo
# ww4/lock3-agent, checked out by lock3-agent-playbook.service below.
#
# IT STAYS OFF until secrets/lock3-agent-models.yaml holds both real model
# keys. The file ships with placeholders, and the ready check skips the
# container (not a failure, no image pull) while either one is unset.
#
# Command line only, no chat app, no open port:  lock3-agent
#
# What fences it:
#   * Files: /home/lock3 read-write and the playbook read-only. No Docker
#     socket, nothing from /home/claude, no other secret.
#     ⚠️ Every mount SOURCE must sit under a directory the agent can't write.
#     A source inside /home/lock3 could be swapped for a symlink and mounted
#     from anywhere on the host at the next start.
#   * Network: DNS to two public resolvers and HTTPS to public addresses. The
#     LAN, the tailnet (and client sites behind it), other containers and
#     this host are dropped. See lock3-agent-fence.
#   * Rights: no capabilities once it drops from root, no-new-privileges.
#   * Settings: hermes-config.nix is mounted at /etc/hermes, Hermes's managed
#     scope, which wins over anything the agent writes to its own config.
{ config, lib, pkgs, ... }:

let
  id = 1010; # uid and gid; the image remaps its user to this at start
  home = "/home/lock3";
  stateDir = "/var/lib/lock3-agent";
  playbook = "${stateDir}/playbook";
  net = "lock3-agent-net";
  # ⚠️ Not `br-*`: the host firewall opens several ports to every br-+ bridge.
  bridge = "l3agent0";
  resolvers = [ "1.1.1.1" "9.9.9.9" ];
  modelKeys = config.sops.secrets."lock3-agent-models".path;
  unit = "docker-lock3-agent";

  managed = pkgs.runCommand "lock3-agent-hermes-managed" { } ''
    install -Dm444 ${pkgs.writeText "config.yaml" (builtins.toJSON (import ./hermes-config.nix { inherit lib; }))} \
      $out/config.yaml
  '';

  # Its own nftables table, so neither Docker nor the NixOS firewall rewrites
  # it. Prerouting on the bridge sees every packet the container sends, before
  # any NAT, whether it is headed for this host or beyond it.
  fence = pkgs.writeText "lock3-agent.nft" ''
    table inet lock3_agent
    delete table inet lock3_agent
    table inet lock3_agent {
      chain from_agent {
        type filter hook prerouting priority -300; policy accept;
        iifname != "${bridge}" return
        ip daddr { ${lib.concatStringsSep ", " resolvers} } meta l4proto { tcp, udp } th dport 53 accept
        ip daddr {
          0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16,
          172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15,
          224.0.0.0/3
        } counter drop
        ip protocol tcp tcp dport 443 accept
        counter drop
      }
    }
  '';

  ready = pkgs.writeShellApplication {
    name = "lock3-agent-ready";
    runtimeInputs = [ pkgs.gnugrep ];
    text = builtins.readFile ./ready.sh;
  };

  cli = pkgs.writeShellApplication {
    name = "lock3-agent";
    text = ''
      if ! /run/current-system/sw/bin/systemctl is-active --quiet ${unit}; then
        echo "The Lock3 agent is off. Why:" >&2
        /run/current-system/sw/bin/journalctl -u ${unit} -n 3 --no-pager -o cat >&2 || true
        exit 1
      fi
      exec /run/wrappers/bin/sudo ${pkgs.docker}/bin/docker exec -it lock3-agent hermes "$@"
    '';
  };
in
{
  users.groups.lock3.gid = id;
  users.users.lock3 = {
    isSystemUser = true; # nobody logs in as it
    uid = id;
    group = "lock3";
    inherit home;
    createHome = true;
    homeMode = "0700";
    description = "Lock3 agent";
  };

  # Its sessions, memory and drafts exist nowhere else.
  homelab.backup.paths = [ home ];

  sops.secrets."lock3-agent-models" = {
    sopsFile = ../../../secrets/lock3-agent-models.yaml;
    key = "lock3-agent-models";
    mode = "0400"; # root: docker reads it, the agent's user can't
    restartUnits = [ "${unit}.service" ];
  };
  # Read-only Forgejo deploy key for ww4/lock3-agent and nothing else.
  sops.secrets."lock3-agent-playbook-key" = {
    sopsFile = ../../../secrets/lock3-agent-playbook-key.yaml;
    key = "lock3-agent-playbook-key";
    mode = "0400";
  };

  environment.systemPackages = [ cli ];

  systemd.tmpfiles.rules = [ "d ${stateDir} 0700 root root - -" ];

  # Runs as root on purpose: the agent shares uid ${toString id} with files in
  # ${home}, and a git run as that user would obey a .gitconfig it wrote.
  systemd.services.lock3-agent-playbook = {
    description = "Fetch the Lock3 agent's rules and client pages";
    after = [ "network-online.target" "forgejo.service" ];
    wants = [ "network-online.target" ];
    startAt = "*:0/15";
    path = [ pkgs.git pkgs.openssh ];
    environment = {
      HOME = "/var/empty";
      GIT_CONFIG_GLOBAL = "/dev/null";
      GIT_SSH_COMMAND = lib.concatStringsSep " " [
        "ssh -i ${config.sops.secrets."lock3-agent-playbook-key".path}"
        "-o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes"
        "-o UserKnownHostsFile=${pkgs.writeText "known-hosts" ''
          git.rosemaryacres.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAJQQ8WKxwiXDGElk9nL2QT6U4lrIcLQV2Zq4OitMBjV
        ''}"
      ];
    };
    serviceConfig = {
      Type = "oneshot";
      ProtectHome = true;
      ProtectSystem = "strict";
      ReadWritePaths = [ stateDir ];
      PrivateTmp = true;
      NoNewPrivileges = true;
      UMask = "0022"; # the agent's user must be able to read the checkout
    };
    script = ''
      if [ ! -d ${playbook}/.git ]; then
        git clone -q forgejo@git.rosemaryacres.com:ww4/lock3-agent.git ${playbook}
      else
        git -C ${playbook} fetch -q origin main
        git -C ${playbook} reset -q --hard origin/main
      fi
    '';
  };

  systemd.services.lock3-agent-fence = {
    description = "Network fence for the Lock3 agent";
    before = [ "${unit}.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # No ExecStop: a stopped fence should keep fencing.
      ExecStart = "${pkgs.nftables}/bin/nft -f ${fence}";
    };
  };

  systemd.services.lock3-agent-net = {
    description = "Docker network for the Lock3 agent";
    after = [ "docker.service" ];
    requires = [ "docker.service" ];
    path = [ pkgs.docker ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      docker network inspect ${net} >/dev/null 2>&1 || docker network create \
        -o com.docker.network.bridge.name=${bridge} ${net}
    '';
  };

  systemd.services.${unit} = {
    after = [ "lock3-agent-fence.service" "lock3-agent-net.service" ];
    requires = [ "lock3-agent-fence.service" "lock3-agent-net.service" ];
    serviceConfig.ExecCondition = "${lib.getExe ready} ${modelKeys} ${playbook}";
  };

  virtualisation.oci-containers.containers.lock3-agent = {
    # v1.1.2 (2026-12-28), linux/amd64. Bump by reading the release notes and
    # a new digest, then re-check hermes-config.nix against that version.
    image = "docker.io/nousresearch/hermes-agent@sha256:308bac0793647f1280ffd03c3f9c923ff783df005856398ec4d3bd2bf53d4a42";
    # Keeps the container up to `docker exec` into. With no command the image
    # starts the interactive CLI, which has no terminal here and exits.
    cmd = [ "sleep" "infinity" ];
    workdir = "/playbook"; # Hermes reads AGENTS.md from where it starts
    environment = {
      HERMES_UID = toString id;
      HERMES_GID = toString id;
      TZ = "America/New_York";
    };
    environmentFiles = [ modelKeys ];
    volumes = [
      # One folder at two paths: /opt/data is fixed in the image, and the other
      # makes paths mean the same inside and out.
      "${home}:/opt/data"
      "${home}:${home}"
      "${playbook}:/playbook:ro"
      "${playbook}/SOUL.md:/opt/data/SOUL.md:ro"
      "${managed}:/etc/hermes:ro"
    ];
    extraOptions = [
      "--network=${net}"
      # Docker flags, not MemoryMax on the unit: dockerd puts the container in
      # its own scope, so a unit limit constrains nothing. memory-swap equal
      # to memory means no swap; this box is already swapping.
      "--memory=2g"
      "--memory-swap=2g"
      "--cpus=2"
      "--pids-limit=512"
      "--security-opt=no-new-privileges"
      "--cap-drop=ALL"
      # What the image's start-up needs to remap its user and drop from root.
      "--cap-add=CHOWN"
      "--cap-add=DAC_OVERRIDE"
      "--cap-add=FOWNER"
      "--cap-add=KILL"
      "--cap-add=SETGID"
      "--cap-add=SETUID"
    ] ++ map (r: "--dns=${r}") resolvers;
  };
}
