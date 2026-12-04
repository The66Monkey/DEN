#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/lib/core.sh"
source "$ROOT/lib/deploy.sh"
DEPLOY_DIR="$(mktemp -d)"
trap 'rm -rf "$DEPLOY_DIR"' EXIT
read_settings "$ROOT/config/example.env"
DESEC_TOKEN=abcdefghijklmnopqrstuvwxyz12
write_environment "$DEPLOY_DIR"
write_routes
cp "$ROOT/templates/compose.yml" "$DEPLOY_DIR/compose.yml"
if [[ -n "${COMPOSE_BIN:-}" ]]; then
    "$COMPOSE_BIN" --env-file "$DEPLOY_DIR/.env" -f "$DEPLOY_DIR/compose.yml" config --format json > "$DEPLOY_DIR/rendered.json"
else
    compose config --format json > "$DEPLOY_DIR/rendered.json"
fi
jq -e '
    .name == "den" and
    (.services | length == 12) and
    (.services.homepage.ports == null) and
    (any(.services.homepage.volumes[]; .target == "/usr/share/nginx/html" and .read_only == true and .bind.selinux == "z")) and
    ([.services | to_entries[] | select(.value.ports != null) | .key] == ["traefik"]) and
    ([.services.traefik.ports[].published] == ["80", "443"]) and
    (all(.services.traefik.ports[]; .host_ip == "192.168.1.10")) and
    (.networks.home.ipam.config[0].ip_range == "172.30.44.128/25") and
    (.networks.home.ipam.config[0].gateway == "172.30.44.1") and
    (.services.traefik.networks.home.ipv4_address == "172.30.44.2") and
    (.services.traefik.command | index("--providers.file.filename=/etc/traefik/routes.yml") != null) and
    (any(.services.traefik.volumes[]; .target == "/etc/traefik/routes.yml" and .read_only == true)) and
    (any(.services.traefik.volumes[]; .target == "/etc/traefik/cockpit" and .read_only == true)) and
    (all(.services[]; .restart == "unless-stopped")) and
    (all(.services[]; .healthcheck != null)) and
    (all(.services[]; (.image | test(":(latest|release|stable)$") | not))) and
    (all(.services[]; .image | test("@sha256:[a-f0-9]{64}$"))) and
    (.services["immich-server"].image | split("@")[0] | endswith(":v3.3.5")) and
    (.services.nextcloud.environment.TRUSTED_PROXIES == "172.30.44.2") and
    (.services.forgejo.environment.FORGEJO__server__SSH_DOMAIN == "git.home.example.net") and
    (.services.forgejo.environment.FORGEJO__server__DISABLE_SSH == "true") and
    (.services.forgejo.ports == null) and
    (all(.services[] | .volumes[]?; (.source | contains("docker.sock") | not))) and
    (all(.services[] | .volumes[]?; .type == "bind")) and
    (all(.services[] | .volumes[]? | select(.source | startswith("/srv/den/")); .bind.selinux == "z"))
' "$DEPLOY_DIR/rendered.json" >/dev/null
jq -e '
    (.http.routers | length == 7) and
    (all(.http.routers | to_entries[] | select(.key != "home-lan-ip");
        .value.tls.certResolver == "home" and .value.middlewares[0] == "private")) and
    (.http.routers["home-lan-ip"].rule == "Host(`192.168.1.10`)") and
    (.http.routers["home-lan-ip"].service == "home") and
    (.http.routers["home-lan-ip"].middlewares == ["private", "headers"]) and
    (.http.routers["home-lan-ip"].tls == {}) and
    (.http.middlewares.private.ipAllowList.sourceRange == ["192.168.1.0/24", "10.44.0.0/24"]) and
    (.http.routers.photos.rule == "Host(`photos.home.example.net`)") and
    (.http.routers.home.rule == "Host(`home.home.example.net`)") and
    (.http.routers.home.middlewares == ["private", "headers"]) and
    (.http.services.home.loadBalancer.servers[0].url == "http://homepage:80")
' "$DEPLOY_DIR/routes.json" >/dev/null
jq -e '.services.navidrome == null' "$DEPLOY_DIR/rendered.json" >/dev/null
jq -e '.http.routers.music == null and .http.services.music == null' "$DEPLOY_DIR/routes.json" >/dev/null
mkdir -p "$DEPLOY_DIR/templates"
cp "$ROOT/templates/compose.dns.yml" "$DEPLOY_DIR/templates/"
if [[ -n "${COMPOSE_BIN:-}" ]]; then
    "$COMPOSE_BIN" --env-file "$DEPLOY_DIR/.env" -f "$DEPLOY_DIR/compose.yml" \
        -f "$DEPLOY_DIR/templates/compose.dns.yml" config --format json > "$DEPLOY_DIR/dns.json"
else
    ACME_CHALLENGE=dns-desec compose config --format json > "$DEPLOY_DIR/dns.json"
fi
jq -e '
    (.services.traefik.command | index("--certificatesresolvers.home.acme.dnschallenge.provider=desec") != null) and
    (all(.services.traefik.command[]; contains("httpchallenge") | not)) and
    (.services.traefik.environment.DESEC_TOKEN_FILE == "/run/secrets/desec-token") and
    (.services.traefik.environment.DESEC_PROPAGATION_TIMEOUT == "600") and
    (.services.traefik.command | index("--certificatesresolvers.home.acme.dnschallenge.propagation.requireallrns=true") != null) and
    (.services.traefik.environment.DESEC_TOKEN == null) and
    ([.services.traefik.volumes[] | select(.target == "/run/secrets/desec-token")] |
        length == 1 and .[0].read_only == true and .[0].bind.selinux == "z" and
        (.[0].source | endswith("/private/desec-token"))) and
    ([.services.traefik.ports[].published] == ["80", "443"])
' "$DEPLOY_DIR/dns.json" >/dev/null
DYNU_DEPLOY_DIR="$DEPLOY_DIR/dynu"
DNS_PROVIDER=dynu
ACME_CHALLENGE=dns
DYNU_USERNAME=dynu-user
DYNU_PASSWORD=dynu-password
DYNU_API_KEY=dynu-api-key
write_environment "$DYNU_DEPLOY_DIR"
DEPLOY_DIR="$DYNU_DEPLOY_DIR" write_routes
jq -e '
    all(.http.routers | to_entries[] | select(.key != "home-lan-ip");
        .value.tls.domains == [{main: "*.home.example.net"}])
' "$DYNU_DEPLOY_DIR/routes.json" >/dev/null
DEPLOY_DIR="$DYNU_DEPLOY_DIR" ACME_CHALLENGE=http write_routes
jq -e '
    all(.http.routers | to_entries[] | select(.key != "home-lan-ip");
        .value.tls.domains == null)
' "$DYNU_DEPLOY_DIR/routes.json" >/dev/null
cp "$ROOT/templates/compose.yml" "$DYNU_DEPLOY_DIR/compose.yml"
mkdir -p "$DYNU_DEPLOY_DIR/templates"
cp "$ROOT/templates/compose.dns-dynu.yml" "$DYNU_DEPLOY_DIR/templates/"
if [[ -n "${COMPOSE_BIN:-}" ]]; then
    "$COMPOSE_BIN" --env-file "$DYNU_DEPLOY_DIR/.env" -f "$DYNU_DEPLOY_DIR/compose.yml" \
        -f "$DYNU_DEPLOY_DIR/templates/compose.dns-dynu.yml" config --format json > "$DYNU_DEPLOY_DIR/dns.json"
else
    DEPLOY_DIR="$DYNU_DEPLOY_DIR" compose config --format json > "$DYNU_DEPLOY_DIR/dns.json"
fi
jq -e '
    (.services.traefik.command | index("--certificatesresolvers.home.acme.dnschallenge.provider=dynu") != null) and
    (.services.traefik.command | index("--providers.file.filename=/etc/traefik/routes.yml") != null) and
    (.services.traefik.command | index("--entrypoints.websecure.address=:443") != null) and
    (all(.services.traefik.command[]; contains("httpchallenge") | not)) and
    (.services.traefik.environment.DYNU_API_KEY_FILE == "/run/secrets/dynu-api-key") and
    (.services.traefik.environment.DYNU_PROPAGATION_TIMEOUT == "600") and
    (.services.traefik.environment.DESEC_TOKEN_FILE == null) and
    ([.services.traefik.volumes[] | select(.target == "/run/secrets/dynu-api-key")] |
        length == 1 and .[0].read_only == true and .[0].bind.selinux == "z" and
        (.[0].source | endswith("/private/dynu-api-key")))
' "$DYNU_DEPLOY_DIR/dns.json" >/dev/null
jq -s -e '
    (.[0].services.traefik.command | map(select(contains("dnschallenge.provider=") | not))) ==
    (.[1].services.traefik.command | map(select(contains("dnschallenge.provider=") | not)))
' "$DEPLOY_DIR/dns.json" "$DYNU_DEPLOY_DIR/dns.json" >/dev/null
jq -s -e '
    (.[0].services.traefik.command | map(select(contains("httpchallenge") | not))) ==
    (.[1].services.traefik.command | map(select(contains("dnschallenge") | not)))
' "$DEPLOY_DIR/rendered.json" "$DEPLOY_DIR/dns.json" >/dev/null
DNS_PROVIDER=desec
ACME_CHALLENGE=http
mkdir -p "$DEPLOY_DIR/private"
cat > "$DEPLOY_DIR/private/compose-custom.yml" <<'EOF'
services:
  forgejo:
    environment:
      FORGEJO__server__DISABLE_SSH: 'false'
EOF
if [[ -n "${COMPOSE_BIN:-}" ]]; then
    "$COMPOSE_BIN" --env-file "$DEPLOY_DIR/.env" -f "$DEPLOY_DIR/compose.yml" \
        -f "$DEPLOY_DIR/templates/compose.dns.yml" \
        -f "$DEPLOY_DIR/private/compose-custom.yml" config --format json > "$DEPLOY_DIR/ssh.json"
else
    ACME_CHALLENGE=dns-desec compose config --format json > "$DEPLOY_DIR/ssh.json"
fi
jq -e '
    (.services.forgejo.environment.FORGEJO__server__DISABLE_SSH == "false") and
    (.services.forgejo.environment.FORGEJO__server__SSH_DOMAIN == "git.home.example.net") and
    (.services.forgejo.ports == null) and
    ([.services | to_entries[] | select(.value.ports != null) | .key] == ["traefik"])
' "$DEPLOY_DIR/ssh.json" >/dev/null
# The operator override must still apply after replacing generated Compose.
cp "$ROOT/templates/compose.yml" "$DEPLOY_DIR/compose.yml"
if [[ -n "${COMPOSE_BIN:-}" ]]; then
    "$COMPOSE_BIN" --env-file "$DEPLOY_DIR/.env" -f "$DEPLOY_DIR/compose.yml" \
        -f "$DEPLOY_DIR/templates/compose.dns.yml" \
        -f "$DEPLOY_DIR/private/compose-custom.yml" config --format json > "$DEPLOY_DIR/ssh-regenerated.json"
else
    ACME_CHALLENGE=dns-desec compose config --format json > "$DEPLOY_DIR/ssh-regenerated.json"
fi
cmp "$DEPLOY_DIR/ssh.json" "$DEPLOY_DIR/ssh-regenerated.json"
mkdir "$DEPLOY_DIR/gpu-fixture"
ln -s /dev/null "$DEPLOY_DIR/gpu-fixture/renderD128"
ln -s /dev/zero "$DEPLOY_DIR/gpu-fixture/renderD129"
write_jellyfin_gpu_config "$DEPLOY_DIR/gpu-fixture"
# Keep the generated fixture instead of detecting this test runner's GPUs.
write_jellyfin_gpu_config() { :; }
cat >> "$DEPLOY_DIR/private/compose-custom.yml" <<EOF
  jellyfin:
    devices:
      - source: /dev/zero
        target: $DEPLOY_DIR/gpu-fixture/renderD128
        permissions: rw
    group_add: ['777']
EOF
render_gpu_compose() {
    if [[ -n "${COMPOSE_BIN:-}" ]]; then
        "$COMPOSE_BIN" --env-file "$DEPLOY_DIR/.env" -f "$DEPLOY_DIR/compose.yml" \
            -f "$DEPLOY_DIR/private/compose.jellyfin-gpu.yml" \
            -f "$DEPLOY_DIR/private/compose-custom.yml" config --format json
    else
        compose config --format json
    fi
}
render_gpu_compose > "$DEPLOY_DIR/gpu.json"
jq -e --arg dri "$DEPLOY_DIR/gpu-fixture" --arg group "$(stat -Lc %g /dev/null)" '
    .services.jellyfin as $j |
    ($j.devices | length == 2) and
    (any($j.devices[]; .target == ($dri + "/renderD128") and .source == "/dev/zero" and .permissions == "rw")) and
    (any($j.devices[]; .target == ($dri + "/renderD129") and .source == ($dri + "/renderD129"))) and
    ($j.group_add | index($group) != null and index("777") != null) and
    ($j.user == "1000:1000") and ($j.privileged != true) and
    (any($j.volumes[]; .target == "/media" and .read_only == true)) and
    (.services.forgejo.environment.FORGEJO__server__DISABLE_SSH == "false")
' "$DEPLOY_DIR/gpu.json" >/dev/null
cat > "$DEPLOY_DIR/private/compose-custom.yml" <<'EOF'
services:
  jellyfin:
    devices: !reset []
    group_add: !reset []
EOF
render_gpu_compose > "$DEPLOY_DIR/gpu-disabled.json"
jq -e '
    (.services.jellyfin.devices // [] | length == 0) and
    (.services.jellyfin.group_add // [] | length == 0)
' "$DEPLOY_DIR/gpu-disabled.json" >/dev/null
write_jellyfin_gpu_config() { return 1; }
if compose config --quiet >/dev/null 2>&1; then fail 'Compose continued after failed GPU detection.'; fi
printf 'Compose, storage, routing and private-access checks passed.\n'