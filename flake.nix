{
  description = "gromit — NixOS homelab server (KDE Plasma desktop), Home Manager + flakes";

  inputs = {
    # Pinned to nixos-26.05 stable (2026-08-15) — nixos-unstable rolled to 26.11
    # which dropped x86_64-darwin support, and nixpkgs's own module-eval touches
    # darwin option types even for a linux-only flake. Stable release still
    # supports darwin AND ships a very recent claude-code + other packages, so
    # for this box the tradeoff of "slightly less bleeding-edge" is worth it.
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";

    # VS Code remote server support. Pinned via flake.lock instead of a
    # fetchTarball against a moving branch (which broke on every upstream push).
    vscode-server = {
      url = "github:nix-community/nixos-vscode-server";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Home Manager — release branch matching the nixos-26.05 nixpkgs pin above.
    # It tracked master from the nixpkgs-unstable era; after the 26.05 move a
    # `nix flake update` would have pulled an HM expecting newer nixpkgs than
    # ours (version-mismatch warnings, then option breakage).
    # Wired in via modules/home-manager.nix; user-level config lives in ./home.
    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # comin — GitOps applier: pulls this repo and rebuilds when `main` advances
    # (i.e. when a reviewed PR is merged). See modules/agent/.
    comin.url = "github:nlewo/comin";

    # homelab-modules — the PUBLIC, option-driven module library split out of
    # this flake (2026-09 modularization). Implementations live there; the
    # personal values they read live in modules/homelab-values.nix here.
    # ⚠️ Fetched anonymously at build time (comin builds as root, no forge
    # credentials) — the repo must stay publicly readable or deploys stop.
    homelab-modules.url = "git+https://git.rosemaryacres.com/ww4/homelab-modules.git";

    # agent-modules — the scoped-agent harness (guard, hooks, managed settings),
    # extracted so gromit and the Broadlinc agent host share ONE definition
    # instead of divergent copies of a security backstop. Its `nix flake check`
    # runs a 56-case adversarial matrix against the fully rendered guard.
    agent-modules.url = "github:ww4-bot/agent-modules";
    agent-modules.inputs.nixpkgs.follows = "nixpkgs";

    # sops-nix — secrets encrypted in this repo, decrypted at activation with
    # gromit's SSH host key. See modules/sops.nix and ./.sops.yaml.
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Declarative disk partitioning — used by the wallace host's install.
    disko = {
      url = "git+https://github.com/nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # nixos-unstable — ONLY for the silverbullet package (imported as plain
    # pkgs in modules/services/silverbullet.nix, no module eval, so the
    # 26.11-dropped-darwin eval problem that pushed this flake to 26.05 stable
    # does not apply). Stable is frozen at silverbullet 2.6.1 (April 2026);
    # 2.7–2.9 carry the mobile sync/offline/indexing fixes Chris needs on his
    # phone. Bump with `nix flake update nixpkgs-silverbullet`.
    nixpkgs-silverbullet.url = "github:nixos/nixpkgs/nixos-unstable";

    # CURRENT nixos-26.05 — ONLY for php (CVE-2026-109618/109619; see
    # modules/php-security-pin.nix). Same release branch as the main pin above,
    # just current rather than our Aug-14 rev, so php 8.4.27 comes PREBUILT from
    # cache.nixos.org with the security release's own oom_* regression tests
    # passing. Rebuilding 8.4.27 against our own pinned deps instead fails three
    # of those tests. Imported as plain pkgs, no module eval.
    # Bump with `nix flake update nixpkgs-php`.
    nixpkgs-php.url = "github:nixos/nixpkgs/nixos-26.05";

    # nixos-26.11 — ONLY for the home-assistant package (modules/services/
    # home-assistant.nix). 26.05 ships HA 2026.5, whose map draws CARTO tiles
    # that CARTO now watermarks "API KEY REQUIRED" without a key; HA 2026.9+
    # serves OpenStreetMap tiles itself (map_tiles), no key. Imported as plain
    # pkgs, no module eval (the NixOS module still comes from the main pin).
    # Drop this input when the main pin moves to 26.11.
    # Bump with `nix flake update nixpkgs-hass`.
    nixpkgs-hass.url = "github:nixos/nixpkgs/nixos-26.11";

    # Pinned 25.05 nixpkgs — ONLY for the T480 fingerprint flake below. Its
    # python-validity daemon predates the nixpkgs Python "pyproject" change and
    # won't build against unstable's stricter Python builder. Building that one
    # self-contained daemon against 25.05 (where it's known-good) and injecting
    # it into marcus's otherwise-unstable system is the least-invasive fix.
    nixpkgs-2505.url = "github:nixos/nixpkgs/nixos-25.05";

    # ThinkPad T480 fingerprint reader (06cb:009a) — used only by the marcus
    # host. The upstream flake is a nixpkgs fork that adds the sensor's package +
    # module; pin its 25.05 release branch and point it at nixpkgs-2505 (NOT our
    # unstable nixpkgs) so python-validity builds.
    nixos-06cb-009a-fingerprint-sensor = {
      url = "github:ahbnr/nixos-06cb-009a-fingerprint-sensor?ref=25.05";
      inputs.nixpkgs.follows = "nixpkgs-2505";
    };
  };

  outputs = { self, nixpkgs, nixpkgs-2505, nixpkgs-silverbullet, nixpkgs-php, nixpkgs-hass, vscode-server, home-manager, comin, homelab-modules, agent-modules, sops-nix, disko, nixos-06cb-009a-fingerprint-sensor }:
    let
      system = "x86_64-linux";
      lib = nixpkgs.lib;
    in {
      nixosConfigurations = {
        # gromit — the storage + services host (the original box). Holds the
        # mergerfs media/backup pools and all data-resident services.
        gromit = lib.nixosSystem {
          inherit system;
          # nixpkgs-silverbullet: consumed only by modules/services/silverbullet.nix.
          # nixpkgs-php: consumed only by modules/php-security-pin.nix (CVE-2026-109618).
          # nixpkgs-hass: consumed only by modules/services/home-assistant.nix.
          # homelab-modules: the public library — configuration.nix imports from it.
          # agent-modules is in specialArgs so modules/agent/skills.nix can call
          # its lib.mkSkills. nixosModules.agent is passed separately below.
          specialArgs = { inherit nixpkgs-silverbullet nixpkgs-php nixpkgs-hass homelab-modules agent-modules; };
          modules = [
            ./configuration.nix
            vscode-server.nixosModules.default
            home-manager.nixosModules.home-manager
            comin.nixosModules.comin
            agent-modules.nixosModules.agent
            agent-modules.nixosModules.secret-put
            sops-nix.nixosModules.sops
          ];
        };

        # wallace — the compute node (Ryzen 9 5900X / RX 580), dual-boot with
        # Windows. Bootstrap config for now; heavy CPU/GPU loads land here per
        # the wallace/gromit split. No media pool yet — drives stay on gromit.
        wallace = lib.nixosSystem {
          inherit system;
          specialArgs = { inherit agent-modules; };
          modules = [
            disko.nixosModules.disko
            comin.nixosModules.comin
            agent-modules.nixosModules.agent
            ./hosts/wallace/disko.nix
            ./hosts/wallace/hardware-configuration.nix
            ./hosts/wallace/configuration.nix
            ./hosts/wallace/gaming.nix # Steam, streamed with Remote Play
            ./hosts/wallace/house-radio.nix # gromit's netradio on wallace's own speakers
            ./modules/agent/comin.nix   # GitOps applier — builds nixosConfigurations.wallace
            ./modules/agent/flakes-mirror.nix
            # sops on wallace, added 2026-11-02 for the homelab-watch heartbeat
            # key. wallace decrypts with its OWN SSH host key (modules/sops.nix
            # is host-agnostic), and is a recipient of exactly one secret — see
            # the scoped creation rule in .sops.yaml.
            sops-nix.nixosModules.sops
            ./modules/sops.nix
            ./modules/agent/homelab-watch-secret.nix
            ./modules/services/homelab-heartbeat.nix
            # secret-put: the one sanctioned way to hand a secret to a host.
            # Separate from nixosModules.agent on purpose, so importing it does
            # not drag the guard onto a host that should not have it.
            agent-modules.nixosModules.secret-put
          ];
        };

        # shaun — the kitchen PC: ThinkCentre M920z all-in-one, touchscreen,
        # GNOME. Joined 2026-12-13 from a stock NixOS 26.11 install (was
        # Windows 11). Applies `main` via comin; the agent reaches it over SSH
        # from gromit with the scoped login in hosts/shaun/agent-access.nix.
        shaun = lib.nixosSystem {
          inherit system;
          modules = [
            comin.nixosModules.comin
            ./hosts/shaun/hardware-configuration.nix
            ./hosts/shaun/configuration.nix
            ./modules/agent/comin.nix   # GitOps applier — builds nixosConfigurations.shaun
            ./modules/agent/flakes-mirror.nix
            # Home Wi-Fi from sops: system-wide, no keyring (2026-12-13).
            sops-nix.nixosModules.sops
            ./modules/sops.nix
            ./modules/wifi-home.nix
          ];
        };

        # marcus — ThinkPad T480 laptop (chris + mary), intermittently online.
        # KDE Plasma 6 + Hyprland; T480 fingerprint unlock. Joined the fleet
        # 2026-06-24 (was its own nixpkgs-25.05 flake); now rides unstable and
        # applies `main` via comin whenever it's online. The fingerprint module
        # is wired only here. home-manager + the agent modules are imported from
        # ./hosts/marcus/configuration.nix.
        marcus = lib.nixosSystem {
          inherit system;
          modules = [
            comin.nixosModules.comin
            agent-modules.nixosModules.agent
            home-manager.nixosModules.home-manager
            nixos-06cb-009a-fingerprint-sensor.nixosModules."06cb-009a-fingerprint-sensor"
            ./hosts/marcus/configuration.nix
          ];
        };
      };
    };

}
