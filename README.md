# traefik-pihole-sync

Docker container that automatically syncs Traefik-enabled container hostnames to Pi-hole v6 DNS. Designed to work with [truenas-traefik-stack](https://github.com/CajuCLC/truenas-traefik-stack).

## What it does

- Watches Docker containers for Traefik labels
- Extracts hostnames from `traefik.http.routers.*.rule` Host() labels
- Registers/removes A records in Pi-hole v6 via its REST API
- Merges Docker-discovered routes with static external services into a single `routes.yml` that Traefik reads
- Resyncs periodically to catch label changes on running containers

## Usage

This container is meant to be used as part of the [truenas-traefik-stack](https://github.com/CajuCLC/truenas-traefik-stack). See that repo for full setup instructions.

Standalone usage:

```yaml
services:
  pihole-dns-sync:
    image: ghcr.io/cajuclc/traefik-pihole-sync:latest
    restart: unless-stopped
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - /path/to/external-services.yml:/etc/traefik/external-services.yml:ro
      - /path/to/routes.yml:/etc/traefik/routes.yml
    environment:
      PIHOLE_URL: http://192.168.1.100
      PIHOLE_PASSWORD: your-pihole-password
      TARGET_IP: 192.168.1.200
      DOMAIN_SUFFIX: local.example.com
      EXTERNAL_SERVICES_FILE: /etc/traefik/external-services.yml
      OUTPUT_FILE: /etc/traefik/routes.yml
```

## Environment Variables

| Variable | Required | Default | Description |
| ---------- | ---------- | --------- | ------------- |
| `PIHOLE_URL` | Yes | — | Pi-hole URL (e.g. `http://192.168.1.100`) |
| `PIHOLE_PASSWORD` | Yes | — | Pi-hole v6 web interface password |
| `TARGET_IP` | Yes | — | IP address for DNS A records (your Docker host) |
| `DOMAIN_SUFFIX` | No | `local.magebr.com` | Default domain suffix for auto-derived hostnames |
| `SYNC_INTERVAL` | No | `60` | Resync interval in seconds |
| `SKIP_TLS_VERIFY` | No | `false` | Skip TLS verification for Pi-hole API |
| `EXTERNAL_SERVICES_FILE` | No | — | Path to static external services YAML (merged into output) |
| `OUTPUT_FILE` | No | — | Path to merged routes file that Traefik reads |

## How hostnames are resolved

The container determines the hostname for each Docker container in this order:

1. `pihole.domain` label (explicit override)
2. Domain extracted from `traefik.http.routers.*.rule` Host() label
3. Docker Compose project name (strips TrueNAS `ix-` prefix)
4. Container name fallback

## How ports are resolved

1. `traefik.http.services.*.loadbalancer.server.port` label (explicit)
2. Docker published port (auto-detected)

## How scheme is resolved

Default is `http`. To use `https`, add the label:

```text
traefik.http.services.APPNAME.loadbalancer.server.scheme = https
```

## Requires

- Pi-hole v6
- Docker socket access
- Traefik (via [truenas-traefik-stack](https://github.com/CajuCLC/truenas-traefik-stack) or standalone)
