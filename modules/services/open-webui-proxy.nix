# TLS front door for wallace's Open WebUI (the local-LLM chat at chat.rosemaryacres.com).
# Open WebUI + the llama.cpp backends run on wallace (hosts/wallace/llm.nix); gromit
# is the homelab's reverse proxy, so it terminates HTTPS here and proxies to wallace
# over Tailscale. Auto source-gated to LAN+Tailscale by modules/services/nginx-access.nix.
{ config, lib, pkgs, ... }:
{
  # wallace sleeps when idle. Opening the page, or asking the model something,
  # goes through the gate that wakes it (wallace-wake). Everything else goes
  # straight there and simply fails while it sleeps: a tab left open keeps
  # reconnecting, and health checks poll, and neither should hold wallace awake.
  # Browsers mark a page being opened with Sec-Fetch-Mode: navigate.
  services.nginx.appendHttpConfig = ''
    map "$request_method:$http_sec_fetch_mode:$uri" $wallace_chat {
      default                                         100.66.171.120:3000;
      "~^GET:navigate:"                               127.0.0.1:3014;
      "~^POST:[^:]*:/(api|openai)/.*completions$"     127.0.0.1:3014;
    }
  '';

  services.nginx.virtualHosts."chat.rosemaryacres.com" = {
    forceSSL = true;
    enableACME = true;
    acmeRoot = null;                               # Cloudflare DNS-01 (defaults in nextcloud.nix)
    locations."/" = {
      proxyPass = "http://$wallace_chat";          # wallace Open WebUI on the tailnet
      proxyWebsockets = true;                        # streaming responses + live updates
      extraConfig = ''
        client_max_body_size 1024M;                  # document uploads for RAG
        proxy_connect_timeout 5s;                     # asleep: fail quickly
        proxy_read_timeout 1800s;                     # 32B-on-CPU answers take minutes (async)
        proxy_send_timeout 1800s;
      '';
    };
  };
}
