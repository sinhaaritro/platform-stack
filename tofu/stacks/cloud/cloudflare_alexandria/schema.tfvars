# -----------------------------------------------------------------------------
# STACK CONFIGURATION - CLOUDFLARE EDGE / DNS (Codename: `alexandria`)
# -----------------------------------------------------------------------------

cloudflare = {
  zones = {
    "strawslabs.com" = {
      plan        = "free"
      dns_records = []
    }

    "aritrosinha.dpdns.org" = {
      plan = "free"
      dns_records = [
        {
          name    = "@"
          type    = "CNAME"
          content = "sinhaaritro.github.io"
          proxied = true
        },
        {
          name    = "www"
          type    = "CNAME"
          content = "aritrosinha.dpdns.org"
          proxied = true
        }
      ]
    }
  }

  tunnels = {
    "homelab-tunnel" = {
      ingress = [
        {
          hostname = "immich-hyperion.strawslabs.com"
          service  = "https://192.168.0.240:443"
          origin_request = {
            origin_server_name = "immich-hyperion.strawslabs.com"
          }
        },
        {
          hostname = "authentik-hyperion.strawslabs.com"
          service  = "https://192.168.0.240:443"
          origin_request = {
            origin_server_name = "authentik-hyperion.strawslabs.com"
          }
        },
        {
          hostname = "obsidian-hyperion.strawslabs.com"
          service  = "https://192.168.0.240:443"
          origin_request = {
            origin_server_name = "obsidian-hyperion.strawslabs.com"
          }
        },
        {
          hostname = "grafana-hyperion.strawslabs.com"
          service  = "https://192.168.0.240:443"
          origin_request = {
            origin_server_name = "grafana-hyperion.strawslabs.com"
          }
        },
        # Penpot public alias — commented out; enable with the Penpot
        # strawslabs Ingress/Certificate and dual-origin config (Penpot 2.21+):
        # {
        #   hostname = "penpot-hyperion.strawslabs.com"
        #   service  = "https://192.168.0.240:443"
        #   origin_request = {
        #     origin_server_name = "penpot-hyperion.strawslabs.com"
        #   }
        # },
        {
          hostname       = "atlas.olympus.aritrosinha.dpdns.org"
          service        = "https://192.168.0.2:8006"
          origin_request = { no_tls_verify = true }
        },
        {
          service = "http_status:404"
        }
      ]
      dns = [
        {
          zone_name = "strawslabs.com"
          hostname  = "immich-hyperion"
          proxied   = true
        },
        {
          zone_name = "strawslabs.com"
          hostname  = "authentik-hyperion"
          proxied   = true
        },
        {
          zone_name = "strawslabs.com"
          hostname  = "obsidian-hyperion"
          proxied   = true
        },
        {
          zone_name = "strawslabs.com"
          hostname  = "grafana-hyperion"
          proxied   = true
        },
        # Penpot public alias DNS — commented out; enable with the tunnel ingress above:
        # {
        #   zone_name = "strawslabs.com"
        #   hostname  = "penpot-hyperion"
        #   proxied   = true
        # },
        {
          zone_name = "aritrosinha.dpdns.org"
          hostname  = "atlas.olympus"
          proxied   = true
        }
      ]
    }
  }

  # Declared intent: no account-level redirect rules.
  # Any deliberate redirect (maintenance page, domain migration) goes here, e.g.:
  #   account_rulesets = [
  #     {
  #       name        = "maintenance-hold"
  #       description = "Temporary hold for maintenance"
  #       rules = [
  #         {
  #           description = "Redirect all traffic during maintenance"
  #           expression  = "(http.host in {\"app.strawslabs.com\"})"
  #           action      = "redirect"
  #           status_code = 302
  #           target_url  = "https://example.com/maintenance"
  #         }
  #       ]
  #     }
  #   ]
  account_rulesets = []
}



