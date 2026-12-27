#!/bin/bash
# =============================================================================
# test_deploy.sh — Integration test suite for deploy.sh
#
# Scenarios:
#   A) TLD identity:       SERVER_NAME=example.test        (@user:example.test)
#   B) Subdomain identity: SERVER_NAME=matrix.example.test  (@user:matrix.example.test)
#
# Each scenario:
#   1. Runs deploy.sh with pre-set stdin
#   2. Validates all generated config files
#   3. Hits live endpoints via curl (Caddy:443 → 127.0.0.1)
#   4. Tears down the stack and cleans up
#
# Usage:
#   ./test_deploy.sh                       # full suite (config + endpoints)
#   SKIP_INTEGRATION=true ./test_deploy.sh # config-file checks only (no endpoint tests)
#   SKIP_DOCKER=true ./test_deploy.sh      # config-generation checks only (no Docker required)
#
# Requires: bash ≥ 4, openssl, curl, python3
# Requires (unless SKIP_DOCKER=true): docker, docker compose v2
# =============================================================================

set -euo pipefail

# ─── Colors ──────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; MAGENTA='\033[0;35m'
BOLD='\033[1m'; NC='\033[0m'

# ─── Config ───────────────────────────────────────────────────────────────────
SKIP_INTEGRATION="${SKIP_INTEGRATION:-false}"
SKIP_DOCKER="${SKIP_DOCKER:-false}"
COMPOSE_FILE="compose-variants/docker-compose.local.yml"
COMPOSE_CMD="sudo docker compose --project-directory ."

# ─── Counters ─────────────────────────────────────────────────────────────────
TESTS_PASSED=0
TESTS_FAILED=0

# ─── Output helpers ───────────────────────────────────────────────────────────
pass()   { echo -e "  ${GREEN}✓${NC} $1"; TESTS_PASSED=$((TESTS_PASSED + 1)); }
fail()   { echo -e "  ${RED}✗${NC} $1"; TESTS_FAILED=$((TESTS_FAILED + 1)); }
info()   { echo -e "  ${BLUE}ℹ${NC} $1"; }
warn()   { echo -e "  ${YELLOW}⚠${NC} $1"; }
header() { echo -e "\n${BOLD}${CYAN}── $1 ──${NC}"; }
section(){ echo -e "\n${BOLD}${MAGENTA}════ $1 ════${NC}"; }

# ─── Sudo shim for root CI environments that lack sudo ───────────────────────
setup_sudo_shim() {
    if ! command -v sudo &>/dev/null; then
        local d; d=$(mktemp -d)
        printf '#!/bin/sh\nexec "$@"\n' > "$d/sudo"
        chmod +x "$d/sudo"
        export PATH="$d:$PATH"
        info "Created sudo passthrough shim (running as root)"
    fi
}

# ─── Prerequisites ────────────────────────────────────────────────────────────
check_prereqs() {
    header "Prerequisites"
    local ok=true

    for cmd in bash openssl curl; do
        command -v "$cmd" &>/dev/null \
            && pass "$cmd available" \
            || { fail "$cmd not found"; ok=false; }
    done

    if [[ "$SKIP_DOCKER" == "true" ]]; then
        warn "SKIP_DOCKER=true — skipping Docker checks; live scenarios will run config-only"
    else
        sudo docker ps &>/dev/null \
            && pass "Docker daemon reachable" \
            || { fail "Docker not accessible (sudo docker ps failed)"; ok=false; }

        sudo docker compose version &>/dev/null \
            && pass "docker compose v2 available" \
            || { fail "docker compose not available"; ok=false; }
    fi

    [[ -f deploy.sh ]] \
        || { fail "deploy.sh not found — run from repo root"; ok=false; }

    [[ "$ok" == "true" ]] || { echo -e "\n${RED}Prerequisites failed. Aborting.${NC}"; exit 1; }
}

# ─── Stop stack and wipe all data volumes ─────────────────────────────────────
teardown_stack() {
    info "Stopping Docker stack and removing volumes..."
    if sudo docker ps &>/dev/null 2>&1; then
        $COMPOSE_CMD -f "$COMPOSE_FILE" down -v --remove-orphans 2>/dev/null || true
        # `down` skips services of profiles that aren't active (e.g. monitoring)
        sudo docker ps -aq --filter "name=^matrix-" | xargs -r sudo docker rm -f >/dev/null 2>&1 || true
    fi
    sudo rm -rf postgres/data mas/data mas/certs caddy/data caddy/config 2>/dev/null || true
    # Wipe synapse/data fully so no leftover signing keys or log configs confuse the
    # next scenario's `docker run ... generate` step.
    # rm -rf may fail if files are owned by Docker uid 991; mv always works because
    # only write permission on the parent directory (synapse/) is needed.
    rm -rf synapse/data 2>/dev/null || \
        sudo rm -rf synapse/data 2>/dev/null || \
        { mv synapse/data "synapse/data.old.$$" 2>/dev/null || true; }
    mkdir -p synapse/data
}

# ─── Remove all generated config files ────────────────────────────────────────
cleanup_configs() {
    info "Removing generated configs..."
    rm -f .env mas-signing.key authelia_private.pem
    rm -f caddy/Caddyfile caddy/Caddyfile.production
    rm -f docker-compose.caddy.yml docker-compose.authelia.yml
    sudo rm -rf livekit 2>/dev/null || true
    mkdir -p livekit
    rm -f appservices/doublepuppet.yaml appservices/hookshot.yaml appservices/lk-jwt-service.yaml
    rm -f prometheus/prometheus.yml prometheus/rules/synapse.rules.yml
    rm -f grafana/provisioning/datasources/prometheus.yaml
    rm -f grafana/provisioning/dashboards/dashboard.yaml
    rm -f grafana/provisioning/dashboards/json/synapse.json
    rm -f hookshot/config.yaml hookshot/registration.yaml hookshot/passkey.pem
    # These may be root-owned from docker run or previous deploys
    sudo rm -f mas/config/config.yaml 2>/dev/null || true
    sudo rm -f element/config/config.json 2>/dev/null || true
    sudo rm -f fluffychat/config.json 2>/dev/null || true
    sudo rm -f element-call/config.json 2>/dev/null || true
    sudo rm -f authelia/config/configuration.yml authelia/config/users_database.yml 2>/dev/null || true
    sudo rm -f synapse/data/homeserver.yaml synapse/data/homeserver.yaml.bak 2>/dev/null || true
    sudo rm -f synapse/data/metrics.yaml 2>/dev/null || true
}

# ─── Assertions ───────────────────────────────────────────────────────────────
assert_file() {
    local file="$1" label="$2"
    [[ -f "$file" ]] && pass "$label" || fail "$label  (missing: $file)"
}

assert_no_file() {
    local file="$1" label="$2"
    [[ ! -f "$file" ]] && pass "$label" || fail "$label  (unexpectedly present: $file)"
}

assert_contains() {
    local file="$1" pattern="$2" label="$3"
    if grep -qF -- "$pattern" "$file" 2>/dev/null; then
        pass "$label"
    else
        fail "$label  [expected '${pattern}' in ${file}]"
    fi
}

assert_not_contains() {
    local file="$1" pattern="$2" label="$3"
    if grep -qF -- "$pattern" "$file" 2>/dev/null; then
        fail "$label  [unexpected '${pattern}' found in ${file}]"
    else
        pass "$label"
    fi
}

# Regex variant — use when the value may be quoted/unquoted (grep -E)
assert_matches() {
    local file="$1" pattern="$2" label="$3"
    if grep -qE -- "$pattern" "$file" 2>/dev/null; then
        pass "$label"
    else
        fail "$label  [expected /$pattern/ in ${file}]"
    fi
}

# ─── Permission assertions ────────────────────────────────────────────────────
assert_world_readable() {
    local path="$1" desc="$2"
    local mode; mode=$(stat -c '%a' "$path" 2>/dev/null)
    [[ $(( 8#$mode & 7 )) -ge 4 ]] \
        && pass "$desc readable (mode ${mode})" \
        || fail "$desc not world-readable — container UIDs will be locked out (mode ${mode})"
}

assert_world_executable() {
    local path="$1" desc="$2"
    local mode; mode=$(stat -c '%a' "$path" 2>/dev/null)
    [[ $(( 8#$mode & 1 )) -eq 1 ]] \
        && pass "$desc enterable (mode ${mode})" \
        || fail "$desc not world-executable — MAS cannot enter directory (mode ${mode})"
}

assert_not_world_readable() {
    local path="$1" desc="$2"
    local mode; mode=$(stat -c '%a' "$path" 2>/dev/null)
    [[ $(( 8#$mode & 4 )) -eq 0 ]] \
        && pass "$desc not world-readable (mode ${mode})" \
        || fail "$desc is world-readable — secrets exposed (mode ${mode})"
}

assert_owned_by() {
    local path="$1" uid="$2" desc="$3"
    # Ownership is only set correctly when Docker runs (chown to container UIDs happens
    # in deploy.sh post-start); skip the check when running without Docker.
    if ! sudo docker ps &>/dev/null 2>&1; then
        warn "Docker not available — skipping ownership check for $desc"; return
    fi
    local actual; actual=$(stat -c '%u' "$path" 2>/dev/null)
    [[ "$actual" == "$uid" ]] \
        && pass "$desc owned by uid ${uid}" \
        || fail "$desc wrong owner: uid ${actual}, expected ${uid}"
}

# ─── Syntax/parse validators ─────────────────────────────────────────────────
assert_valid_yaml() {
    local file="$1"
    if ! command -v python3 &>/dev/null; then
        warn "python3 not found — skipping YAML validation for ${file}"; return
    fi
    if python3 -c "import sys, yaml; yaml.safe_load(open(sys.argv[1]))" "$file" 2>/dev/null; then
        pass "valid YAML: ${file}"
    else
        fail "invalid YAML: ${file}"
    fi
}

assert_valid_json() {
    local file="$1"
    if python3 -m json.tool "$file" > /dev/null 2>&1; then
        pass "valid JSON: ${file}"
    else
        fail "invalid JSON: ${file}"
    fi
}

assert_valid_caddyfile() {
    local file="$1"
    if ! sudo docker ps &>/dev/null 2>&1; then
        warn "Docker not available — skipping Caddyfile validation for ${file}"; return
    fi
    local dir; dir=$(dirname "$file")
    local base; base=$(basename "$file")
    local out
    if out=$(sudo docker run --rm -v "$(pwd)/${dir}:/etc/caddy:ro" caddy:2-alpine \
                 caddy validate --config "/etc/caddy/${base}" 2>&1); then
        pass "Caddyfile syntax valid: ${file}"
    else
        fail "Caddyfile syntax error: ${file}"
        echo "$out" | grep -i "error\|Error" | head -5 | while read -r line; do
            info "  $line"
        done
    fi
}

# ─── Config-file assertions (no Docker needed) ────────────────────────────────
assert_configs() {
    local server_name="$1"
    local open_reg="${2:-false}"   # "true" when open registration was chosen
    local skip_start="${3:-false}" # "true" when deploy ran with SKIP_START=true (no chown)
    local matrix_domain="matrix.example.test"

    header "Config assertions  (SERVER_NAME=${server_name})"

    # .env
    assert_file ".env" ".env generated"
    assert_contains ".env" "SERVER_NAME=${server_name}"          ".env → SERVER_NAME"
    assert_contains ".env" "MATRIX_DOMAIN=${matrix_domain}"      ".env → MATRIX_DOMAIN"
    assert_not_world_readable ".env"                             ".env"

    # Permissions — container UIDs must be able to read/write their data (regression: issue #21)
    assert_world_executable "mas/config"             "mas/config/ dir"
    assert_world_readable   "mas/config/config.yaml" "mas/config/config.yaml"
    if [[ "$skip_start" != "true" ]]; then
        assert_owned_by "mas/data"     "65532"   "mas/data/"
        assert_owned_by "synapse/data" "991"     "synapse/data/"
    else
        warn "Skipping ownership checks (SKIP_START mode — chown not run)"
    fi

    # MAS config
    assert_file "mas/config/config.yaml" "mas/config/config.yaml generated"
    assert_contains "mas/config/config.yaml" \
        "homeserver: '${server_name}'"                           "MAS → homeserver"
    assert_contains "mas/config/config.yaml" \
        "name: adminapi"                                         "MAS → adminapi listener present"

    # Element Web config (heredoc format has spaces: `"key": "value"`)
    assert_file "element/config/config.json" "element/config/config.json generated"
    assert_contains "element/config/config.json" \
        "\"server_name\": \"${server_name}\""                    "Element → server_name"
    assert_contains "element/config/config.json" \
        "\"default_server_name\": \"${server_name}\""            "Element → default_server_name"
    assert_contains "element/config/config.json" \
        "\"base_url\": \"https://${matrix_domain}\""             "Element → base_url stays matrix domain"

    # Synapse homeserver.yaml
    assert_file "synapse/data/homeserver.yaml" "synapse/data/homeserver.yaml generated"
    # Synapse may quote the value: `server_name: "example.test"` or `server_name: example.test`
    assert_matches "synapse/data/homeserver.yaml" \
        "^server_name: \"?${server_name//./\\.}\"?" "Synapse → server_name"
    assert_contains "synapse/data/homeserver.yaml" \
        "app_service_config_files:"                          "Synapse → app_service_config_files present"
    assert_contains "synapse/data/homeserver.yaml" \
        "/appservices/doublepuppet.yaml"                     "Synapse → doublepuppet.yaml registered"

    # Double-puppeting appservice
    assert_file "appservices/doublepuppet.yaml" "appservices/doublepuppet.yaml generated"
    assert_contains "appservices/doublepuppet.yaml" \
        "id: doublepuppet"                                   "doublepuppet.yaml → id"
    assert_contains "appservices/doublepuppet.yaml" \
        "url: null"                                          "doublepuppet.yaml → url null"
    assert_contains "appservices/doublepuppet.yaml" \
        "as_token:"                                          "doublepuppet.yaml → as_token present"
    assert_contains "appservices/doublepuppet.yaml" \
        "@.*:${server_name}"                                 "doublepuppet.yaml → user regex matches server_name"

    # Caddyfile (JSON blobs are compact, no spaces around ':')
    assert_file "caddy/Caddyfile" "caddy/Caddyfile generated"
    assert_contains "caddy/Caddyfile" \
        "\"server_name\":\"${server_name}\""                     "Caddyfile JSON → server_name"
    assert_contains "caddy/Caddyfile" \
        "\"default_server_name\":\"${server_name}\""             "Caddyfile JSON → default_server_name"
    assert_contains "caddy/Caddyfile" \
        "\"base_url\":\"https://${matrix_domain}\""              "Caddyfile JSON → base_url stays matrix domain"

    if [[ "$server_name" != "$matrix_domain" ]]; then
        # TLD mode: identity domain block must be present
        assert_contains "caddy/Caddyfile" \
            "# Identity Domain (well-known delegation)"          "Caddyfile → identity domain block present"
        assert_contains "caddy/Caddyfile" \
            "${server_name}:443 {"                               "Caddyfile → ${server_name}:443 block"
        assert_contains "caddy/Caddyfile" \
            "\"m.server\":\"${matrix_domain}:443\""              "Caddyfile → m.server delegates to matrix domain"
    else
        # Subdomain mode: no identity domain block
        assert_not_contains "caddy/Caddyfile" \
            "# Identity Domain (well-known delegation)"          "Caddyfile → no identity block in subdomain mode"
    fi

    # ── MAS config correctness ───────────────────────────────────────────────
    local auth_domain="auth.example.test"
    assert_contains "mas/config/config.yaml" \
        "public_base: 'https://${auth_domain}/'"             "MAS → public_base uses auth domain"
    assert_contains "mas/config/config.yaml" \
        "issuer: 'https://${auth_domain}/'"                  "MAS → issuer uses auth domain"
    assert_contains "mas/config/config.yaml" \
        "endpoint: 'http://synapse:8008'"                    "MAS → synapse endpoint correct"
    assert_contains "mas/config/config.yaml" \
        "algorithm: argon2id"                                "MAS → argon2id scheme present"
    assert_contains "mas/config/config.yaml" \
        "minimum_complexity: 3"                              "MAS → minimum_complexity set"
    assert_contains "mas/config/config.yaml" \
        "password_registration_email_required: false"        "MAS → email not required for registration"
    assert_contains "mas/config/config.yaml" \
        "password_change_allowed: true"                      "MAS → password change allowed"
    if [[ "$open_reg" == "true" ]]; then
        assert_contains "mas/config/config.yaml" \
            "password_registration_enabled: true"            "MAS → password_registration_enabled true"
    else
        assert_contains "mas/config/config.yaml" \
            "password_registration_enabled: false"           "MAS → password_registration_enabled false"
    fi
    # policy.data.registration.enabled is not a MAS policy key (registration is
    # account.password_registration_enabled); the Synapse client is an msc3861 leftover
    assert_not_contains "mas/config/config.yaml" \
        "policy:"                                            "MAS → no undocumented policy.data.registration block"
    assert_not_contains "mas/config/config.yaml" \
        "0000000000000000000SYNAPSE"                         "MAS → no msc3861-era Synapse client"

    # ── Synapse config correctness ───────────────────────────────────────────
    assert_contains "synapse/data/homeserver.yaml" \
        "endpoint: 'http://mas:8080'"                        "Synapse → MAS endpoint correct"
    assert_contains "synapse/data/homeserver.yaml" \
        "enable_registration: false"                         "Synapse → registration disabled"
    assert_contains "synapse/data/homeserver.yaml" \
        "allow_public_rooms_without_auth: false"             "Synapse → public rooms not public"
    assert_contains "synapse/data/homeserver.yaml" \
        "allow_public_rooms_over_federation: false"          "Synapse → public rooms not over federation"
    assert_contains "synapse/data/homeserver.yaml" \
        "enable_authenticated_media: true"                   "Synapse → authenticated media enabled"

    # ── Caddyfile security ───────────────────────────────────────────────────
    assert_contains "caddy/Caddyfile" \
        "/config.element.example.test.json"                 "Caddyfile → Element config domain-namespaced path"
    assert_contains "caddy/Caddyfile" \
        "admin localhost:2019"                               "Caddyfile → admin API localhost only"
    assert_contains "caddy/Caddyfile" \
        "header_up X-Forwarded-Host"                        "Caddyfile → MAS proxy forwards X-Forwarded-Host"
    assert_contains "caddy/Caddyfile" \
        "/_synapse/admin"                                   "Caddyfile → synapse admin route present"
    assert_contains "caddy/Caddyfile" \
        'Access-Control-Allow-Origin "https://admin.example.test"' \
                                                            "Caddyfile → synapse admin CORS header for Ketesa"
    assert_not_contains "caddy/Caddyfile" \
        'respond "Forbidden" 403'                           "Caddyfile → admin API not blocked with 403"
    assert_contains "caddy/Caddyfile" \
        "/_matrix/client/v3/register"                       "Caddyfile → register proxied to MAS"

    # ── Well-known completeness ──────────────────────────────────────────────
    assert_contains "caddy/Caddyfile" \
        '"m.authentication"'                                "Caddyfile → well-known includes m.authentication"
    assert_contains "caddy/Caddyfile" \
        "\"issuer\":\"https://${auth_domain}/\""            "Caddyfile → well-known m.authentication.issuer correct"

    # ── MAS FluffyChat client (always registered — native app users benefit even without self-hosting) ─
    assert_contains "mas/config/config.yaml" \
        "im.fluffychat://login"                             "MAS → FluffyChat native redirect URI registered"

    # ── Syntax/parse validation ──────────────────────────────────────────────
    assert_valid_yaml  "mas/config/config.yaml"
    assert_valid_yaml  "synapse/data/homeserver.yaml"
    assert_valid_yaml  "appservices/doublepuppet.yaml"
    assert_valid_json  "element/config/config.json"
    assert_valid_caddyfile "caddy/Caddyfile"
    [[ -s mas-signing.key ]] && pass "mas-signing.key non-empty" || fail "mas-signing.key is empty"
}

# ─── Curl an HTTPS endpoint, routing *.example.test → 127.0.0.1 ─────────────
curl_local() {
    local domain="$1" path="$2"
    local -a args=(-sf --max-time 15 --resolve "${domain}:443:127.0.0.1")
    if [[ -f mas/certs/caddy-ca.crt ]]; then
        args+=(--cacert mas/certs/caddy-ca.crt)
    else
        args+=(-k)
    fi
    curl "${args[@]}" "https://${domain}${path}" 2>/dev/null || true
}

# Returns only the HTTP status code (does not fail on non-2xx)
curl_local_status() {
    local domain="$1" path="$2"
    local -a args=(-s --max-time 15 --resolve "${domain}:443:127.0.0.1" -o /dev/null -w "%{http_code}")
    if [[ -f mas/certs/caddy-ca.crt ]]; then
        args+=(--cacert mas/certs/caddy-ca.crt)
    else
        args+=(-k)
    fi
    curl "${args[@]}" "https://${domain}${path}" 2>/dev/null || echo "000"
}

# POST JSON and return only the HTTP status code
# Returns response headers for a request with a custom Origin header
curl_local_cors() {
    local domain="$1" path="$2" origin="$3"
    local -a args=(-sI --max-time 15 --resolve "${domain}:443:127.0.0.1"
                   -H "Origin: ${origin}" -H "Access-Control-Request-Method: GET")
    if [[ -f mas/certs/caddy-ca.crt ]]; then
        args+=(--cacert mas/certs/caddy-ca.crt)
    else
        args+=(-k)
    fi
    curl "${args[@]}" "https://${domain}${path}" 2>/dev/null || true
}

curl_local_post_status() {
    local domain="$1" path="$2" data="${3:-{\}}"
    local -a args=(-s --max-time 15 --resolve "${domain}:443:127.0.0.1" -o /dev/null -w "%{http_code}"
                   -X POST -H "Content-Type: application/json" -d "$data")
    if [[ -f mas/certs/caddy-ca.crt ]]; then
        args+=(--cacert mas/certs/caddy-ca.crt)
    else
        args+=(-k)
    fi
    curl "${args[@]}" "https://${domain}${path}" 2>/dev/null || echo "000"
}

# ─── Copy Caddy CA to MAS and restart MAS ────────────────────────────────────
# deploy.sh only waits 5s for the PKI file — not reliable. Use Caddy's admin
# API (localhost:2019) instead, which returns the CA cert as soon as Caddy is up.
setup_mas_ca() {
    local ca_dst="mas/certs/caddy-ca.crt"
    local waited=0
    info "Fetching Caddy CA via admin API (up to 60s)..."
    while (( waited < 60 )); do
        local resp; resp=$(curl -sf --max-time 5 http://localhost:2019/pki/ca/local 2>/dev/null || echo "")
        if echo "$resp" | grep -q '"root_certificate"'; then
            # Extract PEM from JSON: value uses literal \n; strip key/quotes, unescape newlines
            echo "$resp" \
                | grep -o '"root_certificate":"[^"]*"' \
                | sed 's/"root_certificate":"//; s/"$//' \
                | sed 's/\\n/\n/g' \
                | sudo tee "$ca_dst" > /dev/null
            info "Caddy CA fetched → restarting MAS..."
            $COMPOSE_CMD -f "$COMPOSE_FILE" restart mas 2>/dev/null || true
            sleep 10
            return 0
        fi
        sleep 3; waited=$((waited + 3))
    done
    warn "Caddy admin API did not return CA after 60s — MAS OIDC test will fail"
}

# ─── Live endpoint assertions ─────────────────────────────────────────────────
assert_endpoints() {
    local server_name="$1"
    local open_reg="${2:-false}"   # "true" when open registration was chosen
    local matrix_domain="matrix.example.test"
    local admin_domain="admin.example.test"

    header "Endpoint tests  (SERVER_NAME=${server_name})"
    info "Allowing 20s for full service initialization..."
    sleep 20

    # Dump MAS logs upfront so crash reasons are visible in test output
    info "=== MAS logs (last 30 lines) ==="
    $COMPOSE_CMD -f "$COMPOSE_FILE" logs mas --tail=30 2>/dev/null || true
    info "=== end MAS logs ==="

    setup_mas_ca

    # Synapse /health
    local health; health=$(curl_local "$matrix_domain" "/health")
    [[ "$health" == "OK" ]] \
        && pass "Synapse /health → OK" \
        || fail "Synapse /health (got: '${health:-no response}')"

    # .well-known/matrix/client on matrix domain
    local wk; wk=$(curl_local "$matrix_domain" "/.well-known/matrix/client")
    echo "$wk" | grep -q '"m.homeserver"' \
        && pass "${matrix_domain} → .well-known/matrix/client responds" \
        || fail "${matrix_domain} → .well-known/matrix/client (got: '${wk:-no response}')"
    echo "$wk" | grep -q "https://${matrix_domain}" \
        && pass ".well-known base_url = https://${matrix_domain}" \
        || fail ".well-known base_url wrong (got: '${wk:-}')"

    if [[ "$server_name" != "$matrix_domain" ]]; then
        # TLD mode: identity domain must serve well-known

        local wk_id; wk_id=$(curl_local "$server_name" "/.well-known/matrix/client")
        echo "$wk_id" | grep -q '"m.homeserver"' \
            && pass "${server_name} → .well-known/matrix/client responds" \
            || fail "${server_name} → .well-known/matrix/client (got: '${wk_id:-no response}')"

        local wk_srv; wk_srv=$(curl_local "$server_name" "/.well-known/matrix/server")
        echo "$wk_srv" | grep -q '"m.server"' \
            && pass "${server_name} → .well-known/matrix/server responds" \
            || fail "${server_name} → .well-known/matrix/server (got: '${wk_srv:-no response}')"
        echo "$wk_srv" | grep -q "$matrix_domain" \
            && pass ".well-known/matrix/server delegates to ${matrix_domain}" \
            || fail ".well-known/matrix/server missing ${matrix_domain} (got: '${wk_srv:-}')"
    fi

    # MAS OIDC discovery
    local auth_domain="auth.example.test"
    local oidc; oidc=$(curl_local "$auth_domain" "/.well-known/openid-configuration")
    echo "$oidc" | grep -q '"issuer"' \
        && pass "MAS OIDC discovery responds" \
        || fail "MAS OIDC discovery (got: '${oidc:-no response}')"
    local oidc_cors; oidc_cors=$(curl_local_cors "$auth_domain" "/.well-known/openid-configuration" "https://element.example.test")
    echo "$oidc_cors" | grep -qi "access-control-allow-origin:" \
        && pass "MAS OIDC discovery CORS header returned" \
        || fail "MAS OIDC discovery missing CORS header — OIDC login will break for web clients"
    # issuer and authorization_endpoint must use the public auth domain, not an internal hostname
    # (regression test for issue #16 — missing X-Forwarded-Host caused silent OAuth2 breakage)
    echo "$oidc" | grep -q "\"issuer\":\"https://${auth_domain}/\"" \
        && pass "MAS OIDC issuer = https://${auth_domain}/" \
        || fail "MAS OIDC issuer wrong — check X-Forwarded-Host forwarding (got: '${oidc:-}')"
    echo "$oidc" | grep -q "\"authorization_endpoint\":\"https://${auth_domain}/" \
        && pass "MAS OIDC authorization_endpoint on ${auth_domain}" \
        || fail "MAS OIDC authorization_endpoint wrong — login button will silently fail (got: '${oidc:-}')"

    # .well-known must include m.authentication so clients find MAS
    echo "$wk" | grep -q '"m.authentication"' \
        && pass ".well-known includes m.authentication" \
        || fail ".well-known missing m.authentication (got: '${wk:-}')"
    echo "$wk" | grep -q "\"issuer\":\"https://${auth_domain}/\"" \
        && pass ".well-known m.authentication.issuer = https://${auth_domain}/" \
        || fail ".well-known m.authentication.issuer wrong (got: '${wk:-}')"

    # Synapse /_matrix/client/versions (confirms Synapse is up and routing works)
    local versions; versions=$(curl_local "$matrix_domain" "/_matrix/client/versions")
    echo "$versions" | grep -q '"versions"' \
        && pass "Synapse /_matrix/client/versions responds" \
        || fail "Synapse /_matrix/client/versions (got: '${versions:-no response}')"
    local matrix_cors; matrix_cors=$(curl_local_cors "$matrix_domain" "/_matrix/client/versions" "https://element.example.test")
    echo "$matrix_cors" | grep -qi "access-control-allow-origin:" \
        && pass "/_matrix/client/versions CORS header returned" \
        || fail "/_matrix/client/versions missing CORS header — web clients will break"

    # Login compat endpoint must be proxied to MAS (not return Synapse 404)
    local login; login=$(curl_local "$matrix_domain" "/_matrix/client/v3/login")
    echo "$login" | grep -qE '"flows"|"type"' \
        && pass "/_matrix/client/v3/login proxied to MAS" \
        || fail "/_matrix/client/v3/login not proxied to MAS (got: '${login:-no response}')"
    local login_cors; login_cors=$(curl_local_cors "$matrix_domain" "/_matrix/client/v3/login" "https://element.example.test")
    echo "$login_cors" | grep -qi "access-control-allow-origin:" \
        && pass "/_matrix/client/v3/login CORS header returned" \
        || fail "/_matrix/client/v3/login missing CORS header — login flow will break for web clients"

    # Synapse admin API must reach Synapse (server_version returns 200 unauthenticated)
    local admin_code; admin_code=$(curl_local_status "$matrix_domain" "/_synapse/admin/v1/server_version")
    [[ "$admin_code" == "200" ]] \
        && pass "/_synapse/admin proxied to Synapse (200)" \
        || fail "/_synapse/admin not reaching Synapse (HTTP ${admin_code})"

    # CORS header must be returned for admin domain origin (regression test for issue #22)
    local admin_cors; admin_cors=$(curl_local_cors "$matrix_domain" "/_synapse/admin/v1/server_version" "https://${admin_domain}")
    echo "$admin_cors" | grep -qi "access-control-allow-origin:.*${admin_domain}" \
        && pass "/_synapse/admin CORS header returned for admin origin" \
        || fail "/_synapse/admin missing CORS header in HTTP response (issue #22 regression)"

    # Element Web
    local elem; elem=$(curl_local "element.example.test" "/")
    echo "$elem" | grep -qi "element" \
        && pass "Element Web root serves HTML" \
        || fail "Element Web root (no Element content in response)"

    # Registration endpoint — must be proxied to MAS (not left to Synapse which always 403s)
    # MAS delegates registration to its OIDC flow and 404s the legacy CS API /register endpoint.
    # Both open and closed return 404; open registration is validated via config assertions instead.
    local reg_code; reg_code=$(curl_local_post_status "$matrix_domain" "/_matrix/client/v3/register" '{"kind":"user"}')
    if [[ "$open_reg" == "true" ]]; then
        [[ "$reg_code" != "403" ]] \
            && pass "/_matrix/client/v3/register open → MAS handles it (non-403, got ${reg_code})" \
            || fail "/_matrix/client/v3/register should not be 403 when open (got 403 — wrong proxy or Synapse handling this)"
    else
        # MAS returns 403 or 404 for legacy /register when registration is closed
        [[ "$reg_code" == "403" || "$reg_code" == "404" ]] \
            && pass "/_matrix/client/v3/register closed → rejected (got ${reg_code})" \
            || fail "/_matrix/client/v3/register should be 403/404 when closed (got HTTP ${reg_code})"
    fi
}

# ─── Quickstart config assertions ────────────────────────────────────────────
assert_quickstart_configs() {
    local domain="$1"
    local skip_start="${2:-false}" # "true" when quickstart ran with SKIP_START=true
    local matrix_domain="matrix.${domain}"
    local auth_domain="auth.${domain}"

    header "Quickstart config assertions  (domain=${domain})"

    assert_file ".env"                        ".env generated"
    assert_contains ".env" "DOMAIN=${domain}" ".env → DOMAIN"
    assert_contains ".env" "MATRIX_DOMAIN=${matrix_domain}" ".env → MATRIX_DOMAIN"
    assert_not_world_readable ".env"          ".env"

    # Permissions — container UIDs must be able to read/write their data (regression: issue #21)
    assert_world_executable "mas/config"             "mas/config/ dir"
    assert_world_readable   "mas/config/config.yaml" "mas/config/config.yaml"
    if [[ "$skip_start" != "true" ]]; then
        assert_owned_by "mas/data"     "65532"   "mas/data/"
        assert_owned_by "synapse/data" "991"     "synapse/data/"
    else
        warn "Skipping ownership checks (SKIP_START mode — chown not run)"
    fi

    assert_file "mas/config/config.yaml"      "mas/config/config.yaml generated"
    assert_contains "mas/config/config.yaml"  "homeserver: '${matrix_domain}'"       "MAS → homeserver"
    assert_contains "mas/config/config.yaml"  "name: adminapi"                        "MAS → adminapi listener"
    assert_contains "mas/config/config.yaml"  "public_base: 'https://${auth_domain}/'" "MAS → public_base"
    assert_contains "mas/config/config.yaml"  "issuer: 'https://${auth_domain}/'"     "MAS → issuer"
    assert_contains "mas/config/config.yaml"  "algorithm: argon2id"                              "MAS → argon2id scheme present"
    assert_contains "mas/config/config.yaml"  "minimum_complexity: 3"                            "MAS → minimum_complexity set"
    assert_contains "mas/config/config.yaml"  "password_registration_email_required: false"      "MAS → email not required"
    assert_contains "mas/config/config.yaml"  "password_registration_enabled: false"             "MAS → password_registration_enabled false"
    assert_not_contains "mas/config/config.yaml" "policy:"                                       "MAS → no undocumented policy.data.registration block"
    assert_not_contains "mas/config/config.yaml" "0000000000000000000SYNAPSE"                    "MAS → no msc3861-era Synapse client"

    assert_file "element/config/config.json"  "element/config/config.json generated"

    assert_file "synapse/data/homeserver.yaml" "synapse/data/homeserver.yaml generated"
    assert_contains "synapse/data/homeserver.yaml" "enable_registration: false"                  "Synapse → registration disabled"
    assert_contains "synapse/data/homeserver.yaml" "allow_guest_access: false"                   "Synapse → guest access disabled"
    assert_contains "synapse/data/homeserver.yaml" "allow_public_rooms_without_auth: false"      "Synapse → public rooms blocked"
    assert_contains "synapse/data/homeserver.yaml" "allow_public_rooms_over_federation: false"   "Synapse → public rooms over federation blocked"
    assert_contains "synapse/data/homeserver.yaml" "enable_authenticated_media: true"            "Synapse → authenticated media enabled"

    assert_file "caddy/Caddyfile"             "caddy/Caddyfile generated"
    assert_contains     "caddy/Caddyfile" "admin localhost:2019"       "Caddyfile → admin API localhost only"
    assert_contains     "caddy/Caddyfile" "/_synapse/admin"            "Caddyfile → synapse admin route present"
    assert_contains     "caddy/Caddyfile" "Access-Control-Allow-Origin \"https://admin.${domain}\"" \
                                                                       "Caddyfile → synapse admin CORS header for Ketesa"
    assert_not_contains "caddy/Caddyfile" 'respond "Forbidden" 403'   "Caddyfile → admin API not blocked with 403"
    assert_contains     "caddy/Caddyfile" "header_up X-Forwarded-Host" "Caddyfile → MAS proxy forwards X-Forwarded-Host"
    assert_contains     "caddy/Caddyfile" "handle /account/"           "Caddyfile → /account/ uses handle (preserves prefix)"
    assert_not_contains "caddy/Caddyfile" "handle_path /account/"      "Caddyfile → /account/ not handle_path"
    assert_contains     "caddy/Caddyfile" "/_matrix/client/v3/register" "Caddyfile → register proxied to MAS"

    # FluffyChat config (quickstart always generates it)
    assert_file "fluffychat/config.json"          "fluffychat/config.json generated"
    assert_valid_json  "fluffychat/config.json"
    assert_contains "fluffychat/config.json"      "\"defaultHomeserver\": \"matrix.${domain}\"" "FluffyChat config → defaultHomeserver (camelCase key)"
    assert_contains "fluffychat/config.json"      "\"presetHomeserver\": \"matrix.${domain}\""  "FluffyChat config → presetHomeserver locks the homeserver"
    assert_not_contains "fluffychat/config.json"  "default_homeserver"       "FluffyChat config → no ignored snake_case keys"
    assert_contains "caddy/Caddyfile"             "reverse_proxy fluffychat:80" "Caddyfile → FluffyChat reverse_proxy"
    assert_contains "mas/config/config.yaml"      "im.fluffychat://login"    "MAS → FluffyChat native redirect URI registered"

    # Monitoring (quickstart always enables it)
    assert_file "prometheus/prometheus.yml"       "prometheus/prometheus.yml generated"
    assert_contains "prometheus/prometheus.yml"   "synapse:9000"             "Prometheus → scrapes Synapse metrics endpoint"
    assert_file "grafana/provisioning/datasources/prometheus.yaml" "Grafana datasource provisioning generated"
    assert_file "grafana/provisioning/dashboards/dashboard.yaml"   "Grafana dashboard provisioning generated"
    assert_contains "caddy/Caddyfile"             "reverse_proxy grafana:3000" "Caddyfile → Grafana reverse_proxy"
    assert_file "synapse/data/metrics.yaml"       "synapse/data/metrics.yaml generated"
    assert_contains "synapse/data/metrics.yaml"   "enable_metrics: true"     "Synapse metrics.yaml → enable_metrics"
    assert_not_contains "synapse/data/metrics.yaml" "listeners:"             "Synapse metrics.yaml → no competing listeners key (would clobber homeserver.yaml's)"
    assert_contains "synapse/data/homeserver.yaml" "type: metrics"           "Synapse homeserver.yaml → metrics listener merged in"
    assert_contains "synapse/data/homeserver.yaml" "port: 8008"              "Synapse homeserver.yaml → client listener still present"
    assert_valid_yaml "prometheus/prometheus.yml"
    assert_valid_yaml "synapse/data/metrics.yaml"

    # Syntax/parse validation
    assert_valid_yaml  "mas/config/config.yaml"
    assert_valid_yaml  "synapse/data/homeserver.yaml"
    assert_valid_json  "element/config/config.json"
    assert_valid_caddyfile "caddy/Caddyfile"
    [[ -s mas-signing.key ]] && pass "mas-signing.key non-empty" || fail "mas-signing.key is empty"
}

# ─── Run one full scenario ────────────────────────────────────────────────────
run_scenario() {
    local name="$1"
    local sn_choice="$2"       # "1" = TLD, "2" = subdomain
    local expected_sn="$3"
    local reg_choice="${4:-n}" # "y" = open registration, "n" = closed (default)

    local open_reg="false"
    [[ "$reg_choice" == "y" ]] && open_reg="true"

    section "$name"
    teardown_stack
    cleanup_configs

    info "Running deploy.sh (piped stdin)"

    # Stdin answers in prompt order:
    #   [1] Deployment type:                1  (local)
    #   [2] SSO provider choice:            (empty → 1=None)
    #   [3] Enable Element Call?            n
    #   [4] Enable FluffyChat?              n
    #   [5] Enable monitoring?              n
    #   [6] Enable hookshot?                n
    #   [7] Allow open registration?        $reg_choice
    #   [8] Custom Docker registry prefix:  (empty → default)
    #   [9] Use hardened images?            n
    #  [10] SERVER_NAME choice:             $sn_choice  (1=TLD, 2=subdomain)
    #  [11] Press Enter to continue:        (empty)
    if ! sudo docker ps &>/dev/null 2>&1; then
        warn "Docker not available — running config-only for: $name"
        printf '%s\n' "1" "" "n" "n" "n" "n" "$reg_choice" "" "n" "$sn_choice" "" \
            | SKIP_START=true bash deploy.sh
        assert_configs "$expected_sn" "$open_reg" "true"
        warn "Skipping endpoint tests (Docker not available)"
        return
    fi

    printf '%s\n' "1" "" "n" "n" "n" "n" "$reg_choice" "" "n" "$sn_choice" "" \
        | bash deploy.sh

    assert_configs "$expected_sn" "$open_reg"

    if [[ "$SKIP_INTEGRATION" == "true" ]]; then
        warn "Skipping endpoint tests (SKIP_INTEGRATION=true)"
    else
        assert_endpoints "$expected_sn" "$open_reg"
    fi
}

# ─── Summary ──────────────────────────────────────────────────────────────────
print_summary() {
    echo ""
    echo -e "${BOLD}${CYAN}══════════════════════════════════════${NC}"
    echo -e "${BOLD}  Results: ${GREEN}${TESTS_PASSED} passed${NC}${BOLD}, ${RED}${TESTS_FAILED} failed${NC}"
    echo -e "${BOLD}${CYAN}══════════════════════════════════════${NC}"
    echo ""
    if (( TESTS_FAILED > 0 )); then
        echo -e "${RED}✗ Test suite FAILED${NC}"
        exit 1
    else
        echo -e "${GREEN}✓ All tests PASSED${NC}"
    fi
}

# ─── Cleanup on exit (INT, TERM, or normal exit) ──────────────────────────────
cleanup_on_exit() {
    echo ""
    section "Cleanup"
    teardown_stack
    cleanup_configs
    info "Done."
}
trap cleanup_on_exit EXIT

# ─── Main ─────────────────────────────────────────────────────────────────────
cd "$(dirname "$(realpath "$0")")"  # ensure we're in the repo root
setup_sudo_shim
check_prereqs

# ─── Static file sanity checks (no Docker needed) ────────────────────────────
section "Static · docker-compose.yml integrity"
assert_contains "docker-compose.yml" 'ketesa'            "docker-compose.yml → ketesa service present"
assert_contains "docker-compose.yml" 'fluffychat'        "docker-compose.yml → fluffychat service present"
assert_contains "docker-compose.yml" 'mautrix-discord'   "docker-compose.yml → discord bridge present"
assert_contains "docker-compose.yml" 'mautrix-slack'     "docker-compose.yml → slack bridge present"
assert_contains "docker-compose.yml" 'hookshot'          "docker-compose.yml → hookshot service present"
assert_contains "docker-compose.yml" 'prometheus'        "docker-compose.yml → prometheus service present"
assert_contains "docker-compose.yml" 'grafana'           "docker-compose.yml → grafana service present"
assert_contains "docker-compose.yml" 'synapse-auto-compressor' "docker-compose.yml → auto-compressor service present"

section "Static · upstream compatibility"
for _cf in docker-compose.yml compose-variants/docker-compose.local.yml; do
    # mautrix :latest follows the development branch — bridges must be pinned to releases
    assert_not_contains "$_cf" 'dock.mau.dev/mautrix/telegram:latest' "$_cf → telegram bridge pinned"
    assert_not_contains "$_cf" 'dock.mau.dev/mautrix/whatsapp:latest' "$_cf → whatsapp bridge pinned"
    assert_not_contains "$_cf" 'dock.mau.dev/mautrix/signal:latest'   "$_cf → signal bridge pinned"
    assert_not_contains "$_cf" 'dock.mau.dev/mautrix/discord:latest'  "$_cf → discord bridge pinned"
    assert_not_contains "$_cf" 'dock.mau.dev/mautrix/slack:latest'    "$_cf → slack bridge pinned"
    # synapse_auto_compressor exits after each run — must loop with a pause, short flags only
    assert_contains "$_cf" 'sleep "$$COMPRESSOR_INTERVAL"'            "$_cf → auto-compressor runs on an interval"
    assert_contains "$_cf" 'synapse_auto_compressor -p "$$COMPRESSOR_DB_URL" -c 500 -n 100' \
                                                                       "$_cf → auto-compressor uses short flags"
    assert_not_contains "$_cf" '--db-url'                             "$_cf → no unsupported long compressor flags"
    # lk-jwt-service v0.11+ only runs as an application service of one homeserver
    assert_contains "$_cf" 'LIVEKIT_HS_SERVER_NAME=${SERVER_NAME:-${MATRIX_DOMAIN}}' \
                                                                       "$_cf → lk-jwt homeserver is the server name"
    assert_contains "$_cf" 'LIVEKIT_AS_TOKEN=${LK_JWT_AS_TOKEN:-}'    "$_cf → lk-jwt appservice token"
    assert_not_contains "$_cf" 'LIVEKIT_FULL_ACCESS_HOMESERVERS'      "$_cf → no removed LIVEKIT_FULL_ACCESS_HOMESERVERS"
    assert_not_contains "$_cf" 'matrix-hookshot:latest'               "$_cf → hookshot pinned (:latest is a development build)"
    assert_contains "$_cf" './element-call/config.json:/app/config.json:ro' \
                                                                       "$_cf → Element Call config.json mounted"
    assert_contains "$_cf" 'command: ["/data/config.yaml", "/data/registration.yaml"]' \
                                                                       "$_cf → hookshot reads the generated .yaml files"
    # AUTHELIA_* env vars override config keys; AUTHELIA_JWT_SECRET maps to a deprecated key
    assert_not_contains "$_cf" 'AUTHELIA_JWT_SECRET'                  "$_cf → no deprecated AUTHELIA_JWT_SECRET env"
    assert_contains "$_cf" 'GF_SECURITY_ADMIN_PASSWORD: ${GRAFANA_ADMIN_PASSWORD:-admin}' \
                                                                       "$_cf → Grafana admin password from .env"
done
for _cf in docker-compose.yml compose-variants/docker-compose.local.yml; do
    # Without a profile, `up -d` starts bridges that were never set up
    for _b in telegram whatsapp signal discord slack; do
        grep -A2 "^  mautrix-${_b}:" "$_cf" | grep -qx "      - ${_b}" \
            && pass "$_cf → ${_b} bridge has its own profile" \
            || fail "$_cf → ${_b} bridge has no profile"
    done
done
assert_not_contains "compose-variants/docker-compose.authelia.yml" 'AUTHELIA_JWT_SECRET' \
                                                                       "docker-compose.authelia.yml → no deprecated AUTHELIA_JWT_SECRET env"
assert_contains "synapse_auto_compressor/Dockerfile" 'FROM rust:1-slim-trixie AS builder' \
                                                                       "compressor Dockerfile → builder on trixie"
assert_contains "synapse_auto_compressor/Dockerfile" 'FROM debian:trixie-slim' \
                                                                       "compressor Dockerfile → runtime on trixie (same glibc)"
assert_not_contains "templates/docker-compose.yml" 'matrix-authentication-service:0.13' \
                                                                       "templates → MAS not pinned to pre-0.20 release"

# Scenario A — TLD identity:       @user:example.test
run_scenario \
    "A · TLD identity  (@user:example.test)" \
    "1" \
    "example.test"

# Scenario B — Subdomain identity: @user:matrix.example.test
run_scenario \
    "B · Subdomain identity  (@user:matrix.example.test)" \
    "2" \
    "matrix.example.test"

# Scenario P — production Caddyfile generation (config only, no Let's Encrypt)
section "P · Production Caddyfile  (config only)"
teardown_stack
cleanup_configs
info "Running deploy.sh production mode (piped stdin, SKIP_START=true)"
# Stdin answers in prompt order:
#   [1] Deployment type:               3  (production distributed)
#   [2] SSO provider choice:           (empty → 1=None)
#   [3] Enable Element Call?           n
#   [4] Enable FluffyChat?             n
#   [5] Enable monitoring?             n
#   [6] Enable hookshot?               n
#   [7] Allow open registration?       n  (default: closed)
#   [8] Custom Docker registry prefix: (empty)
#   [9] Use hardened images?           n
#  [10] Base domain:                   example.com
#  [11] Matrix subdomain:              (empty → matrix)
#  [12] Element subdomain:             (empty → element)
#  [13] Admin subdomain:               (empty → admin)
#  [14] Auth subdomain:                (empty → auth)   ← no FluffyChat/monitoring/hookshot subdomains since disabled
#  [15] Authelia subdomain:            (empty → authelia)
#  [16] SERVER_NAME choice:            1  (TLD: @user:example.com)
#  [17] Matrix server address:         (empty → 10.0.1.10)
#  [18] Authelia server address:       (empty → 10.0.1.20)
#  [19] Let's Encrypt email:           (empty → admin@example.com)
printf '%s\n' "3" "" "n" "n" "n" "n" "n" "" "n" "example.com" "" "" "" "" "" "1" "" "" "" \
    | SKIP_START=true bash deploy.sh 2>&1 | tee /tmp/deploy_output_p.log

header "Production Caddyfile assertions"
# Regression test: distributed mode used to unconditionally claim Authelia
# was generated/deployed regardless of SSO choice (blank password, files
# that were never written). With SSO=None, none of that should appear.
assert_not_contains "/tmp/deploy_output_p.log" "Deploy Authelia on your SSO machine" \
                                                                        "Summary → no Authelia deploy step when SSO=None"
assert_not_contains "/tmp/deploy_output_p.log" "Authelia config: authelia/config/configuration.yml" \
                                                                        "Summary → no false Authelia config claim when SSO=None"
assert_not_contains "/tmp/deploy_output_p.log" "Authelia Login Credentials" \
                                                                        "Summary → no Authelia credentials block when SSO=None"
assert_file "caddy/Caddyfile.production"                              "caddy/Caddyfile.production generated"
assert_not_contains "caddy/Caddyfile.production" "authelia.example.com" \
                                                                       "Caddyfile.production → no Authelia vhost when SSO=None"
assert_file "docker-compose.caddy.yml"                                "docker-compose.caddy.yml copied to project root"
assert_no_file "docker-compose.authelia.yml"                          "docker-compose.authelia.yml not copied when SSO=None"
assert_contains     "caddy/Caddyfile.production" "admin localhost:2019"        "Caddyfile.production → admin API localhost only"
assert_contains     "caddy/Caddyfile.production" "/_synapse/admin"             "Caddyfile.production → synapse admin route present"
assert_contains     "caddy/Caddyfile.production" 'Access-Control-Allow-Origin "https://admin.example.com"' \
                                                                              "Caddyfile.production → synapse admin CORS header for Ketesa"
assert_not_contains "caddy/Caddyfile.production" 'respond "Forbidden" 403'   "Caddyfile.production → admin API not blocked with 403"
assert_contains     "caddy/Caddyfile.production" "header_up X-Forwarded-Host"  "Caddyfile.production → MAS proxy forwards X-Forwarded-Host"
assert_contains     "caddy/Caddyfile.production" "handle /account/"            "Caddyfile.production → /account/ uses handle (preserves prefix)"
assert_not_contains "caddy/Caddyfile.production" "handle_path /account/"       "Caddyfile.production → /account/ not handle_path"
assert_contains     "caddy/Caddyfile.production" '"m.authentication"'              "Caddyfile.production → well-known includes m.authentication"
assert_contains     "caddy/Caddyfile.production" "Access-Control-Allow-Origin"    "Caddyfile.production → well-known has CORS header"
assert_contains     "caddy/Caddyfile.production" "/_matrix/client/v3/register"    "Caddyfile.production → register proxied to MAS"
assert_valid_caddyfile "caddy/Caddyfile.production"

# Scenario PD — production distributed with Authelia (config only)
# Regression test: the distributed-mode summary was written as if Authelia
# were always selected, regardless of the actual SSO choice. This scenario
# is the one case where that content should legitimately appear.
section "PD · Production distributed + Authelia  (config only)"
teardown_stack
cleanup_configs
info "Running deploy.sh production distributed + Authelia (piped stdin, SKIP_START=true)"
# Same prompt order as Scenario P, with SSO provider choice = 2 (Authelia).
# The open-registration prompt is skipped when Authelia is enabled, so
# there's one fewer answer than Scenario P's list.
printf '%s\n' "3" "2" "n" "n" "n" "n" "" "n" "example.com" "" "" "" "" "" "1" "" "" "" \
    | SKIP_START=true bash deploy.sh 2>&1 | tee /tmp/deploy_output_pd.log

header "Production distributed + Authelia assertions"
assert_file "caddy/Caddyfile.production"                                    "caddy/Caddyfile.production generated"
assert_contains "caddy/Caddyfile.production" "authelia.example.com {"       "Caddyfile.production → Authelia domain block present"
assert_contains "caddy/Caddyfile.production" "reverse_proxy 10.0.1.20:9091" "Caddyfile.production → Authelia proxied to backend IP"
assert_valid_caddyfile "caddy/Caddyfile.production"
assert_file "docker-compose.caddy.yml"                                      "docker-compose.caddy.yml copied to project root"
assert_file "docker-compose.authelia.yml"                                   "docker-compose.authelia.yml copied to project root"
assert_contains "/tmp/deploy_output_pd.log" "Deploy Authelia on your SSO machine" \
                                                                "Summary → Authelia deploy step present"
assert_contains "/tmp/deploy_output_pd.log" "Authelia Login Credentials" \
                                                                "Summary → Authelia credentials block present"
assert_matches "/tmp/deploy_output_pd.log" "Password:     [A-Za-z0-9]{20,}" \
                                                                "Summary → Authelia password is non-empty"
assert_contains "/tmp/deploy_output_pd.log" "Authelia:     https://authelia.example.com" \
                                                                "Summary → Authelia listed in Access URLs"

# Scenario Q — quickstart.sh config generation (registration closed, default)
section "Q · quickstart.sh  (single-machine, config only)"
teardown_stack
cleanup_configs
info "Running quickstart.sh (piped stdin, SKIP_START=true)"
# Stdin answers in prompt order:
#   [1] Domain:                    example.test
#   [2] Let's Encrypt email:       test@example.test
#   [3] Enable Element Call?       n
#   [4] Allow open registration?   n  (default: closed)
printf '%s\n' "example.test" "test@example.test" "n" "n" \
    | SKIP_START=true bash quickstart.sh
assert_quickstart_configs "example.test" "true"
if [[ "$SKIP_INTEGRATION" != "true" ]]; then
    warn "Quickstart endpoint tests skipped (stack not started in SKIP_START mode)"
fi

# Scenario Q2 — quickstart.sh with open registration enabled
section "Q2 · quickstart.sh open registration  (config only)"
teardown_stack
cleanup_configs
info "Running quickstart.sh with open registration=y (piped stdin, SKIP_START=true)"
printf '%s\n' "example.test" "test@example.test" "n" "y" \
    | SKIP_START=true bash quickstart.sh
header "Quickstart open registration assertions"
assert_file "mas/config/config.yaml" "mas/config/config.yaml generated"
assert_contains "mas/config/config.yaml" \
    "password_registration_email_required: false"  "MAS → email not required (quickstart open reg)"
assert_contains "mas/config/config.yaml" \
    "password_registration_enabled: true"          "MAS → password_registration_enabled true (quickstart)"
if [[ "$SKIP_INTEGRATION" != "true" ]]; then
    warn "Quickstart endpoint tests skipped (stack not started in SKIP_START mode)"
fi

# Scenario Q3 — quickstart.sh with Element Call, then re-runs over an existing homeserver.yaml
section "Q3 · quickstart.sh Element Call  (config only)"
teardown_stack
cleanup_configs
info "Running quickstart.sh with Element Call=y (piped stdin, SKIP_START=true)"
printf '%s\n' "example.test" "test@example.test" "y" "n" \
    | SKIP_START=true bash quickstart.sh
header "Quickstart Element Call assertions"
assert_matches ".env" "^COMPOSE_PROFILES=single-machine,fluffychat,monitoring,element-call$" "Quickstart → profiles written to .env"
# setup-bridges.sh extends the list: existing entries kept, no duplicates
( source ./setup-bridges.sh; enable_profiles .env whatsapp signal; enable_profiles .env signal ) >/dev/null
assert_matches ".env" "^COMPOSE_PROFILES=single-machine,fluffychat,monitoring,element-call,whatsapp,signal$" "setup-bridges → adds bridge profiles once"
assert_valid_yaml "synapse/data/homeserver.yaml"
assert_valid_yaml "appservices/lk-jwt-service.yaml"
assert_valid_yaml "livekit/livekit.yaml"
assert_contains "synapse/data/homeserver.yaml" "  - /appservices/lk-jwt-service.yaml" "Quickstart → lk-jwt-service registered"
assert_contains "synapse/data/homeserver.yaml" "- type: m.livekit"                    "Quickstart → stable m.livekit transport"
assert_contains "appservices/lk-jwt-service.yaml" \
    "as_token: \"$(grep '^LK_JWT_AS_TOKEN=' .env | cut -d= -f2)\""                    "Quickstart → registration token matches .env"
assert_contains "livekit/livekit.yaml" "http://lk-jwt-service:8080/sfu_webhook"       "Quickstart → LiveKit webhook"

# Re-run with a bridge registered: the list must keep it and not duplicate lk-jwt-service
sed -i '/^app_service_config_files:/a\  - /bridges/signal/config/registration.yaml' synapse/data/homeserver.yaml
printf '%s\n' "example.test" "test@example.test" "y" "n" "y" \
    | SKIP_START=true bash quickstart.sh >/dev/null
[[ "$(grep -c 'lk-jwt-service.yaml' synapse/data/homeserver.yaml)" == "1" ]] \
    && pass "Quickstart re-run → lk-jwt-service registered once" \
    || fail "Quickstart re-run → lk-jwt-service registration duplicated or missing"
assert_contains "synapse/data/homeserver.yaml" "/bridges/signal/config/registration.yaml" "Quickstart re-run → bridge registration kept"
assert_valid_yaml "synapse/data/homeserver.yaml"

# Re-run without Element Call and without bridges: no empty list left behind
sed -i '/bridges\/signal/d' synapse/data/homeserver.yaml
printf '%s\n' "example.test" "test@example.test" "n" "n" "y" \
    | SKIP_START=true bash quickstart.sh >/dev/null
assert_not_contains "synapse/data/homeserver.yaml" "app_service_config_files"         "Quickstart without Element Call → registration list removed"
assert_no_file "appservices/lk-jwt-service.yaml"                                      "Quickstart without Element Call → registration file removed"

# Scenario R — open registration enabled (config only, no Docker)
section "R · Open registration enabled  (config only)"
teardown_stack
cleanup_configs
info "Running deploy.sh with open registration=y (piped stdin, SKIP_START=true)"
# Stdin answers in prompt order:
#   [1] Deployment type:                1  (local)
#   [2] SSO provider choice:            (empty → 1=None)
#   [3] Enable Element Call?            n
#   [4] Enable FluffyChat?              n
#   [5] Enable monitoring?              n
#   [6] Enable hookshot?                n
#   [7] Allow open registration?        y  ← testing the enabled path
#   [8] Custom Docker registry prefix:  (empty)
#   [9] Use hardened images?            n
#  [10] SERVER_NAME choice:             1  (TLD)
#  [11] Press Enter to continue:        (empty)
printf '%s\n' "1" "" "n" "n" "n" "n" "y" "" "n" "1" "" \
    | SKIP_START=true bash deploy.sh
assert_configs "example.test" "true" "true"

# Scenario E — Element Call enabled (config only, validates livekit.yaml + no participant_limit)
section "E · Element Call enabled  (config only)"
teardown_stack
cleanup_configs
info "Running deploy.sh with Element Call=y (piped stdin, SKIP_START=true)"
# Stdin answers in prompt order:
#   [1] Deployment type:                1  (local)
#   [2] SSO provider choice:            (empty → 1=None)
#   [3] Enable Element Call?            y  ← testing Element Call path
#   [4] Enable FluffyChat?              n
#   [5] Enable monitoring?              n
#   [6] Enable hookshot?                n
#   [7] Allow open registration?        n
#   [8] Custom Docker registry prefix:  (empty)
#   [9] Use hardened images?            n
#  [10] SERVER_NAME choice:             1  (TLD)
#  [11] Press Enter to continue:        (empty)
printf '%s\n' "1" "" "y" "n" "n" "n" "n" "" "n" "1" "" \
    | SKIP_START=true bash deploy.sh
header "Element Call config assertions"
assert_matches ".env" "^COMPOSE_PROFILES=element-call$"                   ".env → only the Element Call profile enabled"
assert_file "livekit/livekit.yaml"                                        "livekit/livekit.yaml generated"
assert_contains     "livekit/livekit.yaml"     "auto_create: false"       "LiveKit → room.auto_create: false"
assert_not_contains "element/config/config.json" "participant_limit"      "Element config → no participant_limit"
assert_contains     "element/config/config.json" "element_call"           "Element config → element_call block present"
# Element Call v0.24+: transports via Synapse's /rtc/transports (MSC4143), no default server config
assert_contains     "synapse/data/homeserver.yaml" "msc4143_enabled: true"   "Synapse → MSC4143 /rtc/transports enabled"
assert_contains     "synapse/data/homeserver.yaml" "matrix_rtc:"             "Synapse → matrix_rtc block present"
assert_contains     "synapse/data/homeserver.yaml" \
    "livekit_service_url: https://rtc.example.test/livekit/jwt"              "Synapse → matrix_rtc LiveKit transport"
assert_contains     "synapse/data/homeserver.yaml" "- type: m.livekit"       "Synapse → stable m.livekit transport"
assert_contains     "synapse/data/homeserver.yaml" \
    "url: wss://rtc.example.test/livekit/sfu"                                "Synapse → transport url matches LIVEKIT_URL"
assert_contains     "synapse/data/homeserver.yaml" "advertise_msc4195_stable: true" "Synapse → stable LiveKit endpoints advertised"
assert_contains     "synapse/data/homeserver.yaml" "msc4502_enabled: true"   "Synapse → MSC4502 enabled for lk-jwt-service"
assert_contains     "synapse/data/homeserver.yaml" "msc4512_enabled: true"   "Synapse → MSC4512 enabled for lk-jwt-service"
assert_not_contains "synapse/data/homeserver.yaml" "msc4222_enabled"         "Synapse → no removed msc4222 flag"
assert_contains     "synapse/data/homeserver.yaml" "  - /appservices/lk-jwt-service.yaml" "Synapse → lk-jwt-service registered"
assert_valid_yaml   "synapse/data/homeserver.yaml"
assert_file "appservices/lk-jwt-service.yaml"                             "appservices/lk-jwt-service.yaml generated"
assert_valid_yaml   "appservices/lk-jwt-service.yaml"
assert_matches ".env" "^LK_JWT_AS_TOKEN=[0-9a-f]{64}$"                    ".env → LK_JWT_AS_TOKEN generated"
assert_contains     "appservices/lk-jwt-service.yaml" \
    "as_token: \"$(grep '^LK_JWT_AS_TOKEN=' .env | cut -d= -f2)\""        "lk-jwt-service registration → as_token matches .env"
assert_contains     "appservices/lk-jwt-service.yaml" \
    "hs_token: \"$(grep '^LK_JWT_HS_TOKEN=' .env | cut -d= -f2)\""        "lk-jwt-service registration → hs_token matches .env"
assert_contains     "livekit/livekit.yaml" "http://lk-jwt-service:8080/sfu_webhook" "LiveKit → webhook to lk-jwt-service"
assert_contains     "synapse/data/homeserver.yaml" "max_event_delay_duration: 24h" "Synapse → delayed events enabled"
assert_not_contains "synapse/data/homeserver.yaml" "msc3266_enabled"         "Synapse → no removed msc3266 flag"
assert_not_contains "synapse/data/homeserver.yaml" "msc4140_enabled"         "Synapse → no non-existent msc4140 flag"
assert_file "element-call/config.json"                                    "element-call/config.json generated"
assert_valid_json   "element-call/config.json"
assert_contains     "element-call/config.json" "\"server_name\": \"example.test\"" "Element Call config → server name"
assert_contains     "element-call/config.json" \
    "\"livekit_service_url\": \"https://rtc.example.test/livekit/jwt\""   "Element Call config → LiveKit JWT service"
# Issue #20: LIVEKIT_SECRET must be pure hex (go-jose requires it; base64 causes JWT signing errors)
assert_matches ".env" "^LIVEKIT_SECRET=[0-9a-f]{64}$"                    ".env → LIVEKIT_SECRET is 64-char hex"
assert_valid_yaml "livekit/livekit.yaml"

# Scenario EL — Element Call + hookshot with live stack. lk-jwt-service v0.11+ exits
# unless it is wired up as a Synapse application service, which config checks can't show.
section "EL · Element Call and hookshot  (live)"
teardown_stack
cleanup_configs
if ! sudo docker ps &>/dev/null 2>&1; then
    warn "Docker not available — skipping Scenario EL (requires live stack)"
else
    info "Running deploy.sh with Element Call=y, hookshot=y (piped stdin)"
    # Same prompt order as Scenario E, with hookshot (answer 6) enabled
    printf '%s\n' "1" "" "y" "n" "n" "y" "n" "" "n" "1" "" \
        | bash deploy.sh

    if [[ "$SKIP_INTEGRATION" == "true" ]]; then
        warn "Skipping live Element Call checks (SKIP_INTEGRATION=true)"
    else
        header "Element Call live checks"
        # Runs curl in the Synapse container; prints the body, then the status on its own line
        _el_curl() { sudo docker exec matrix-synapse curl -s --max-time 20 -w '\n%{http_code}' "$@" 2>/dev/null || true; }

        _el_health=""
        for _el_try in $(seq 1 24); do
            _el_health=$(_el_curl http://localhost:8008/health)
            [[ "$_el_health" == OK* ]] && break
            sleep 5
        done
        [[ "$_el_health" == OK* ]] \
            && pass "Synapse healthy with the lk-jwt-service registration loaded" \
            || fail "Synapse not healthy with Element Call enabled (got: '${_el_health}')"

        _el_jwt=$(_el_curl http://lk-jwt-service:8080/healthz | tail -1)
        [[ "$_el_jwt" == "200" ]] \
            && pass "lk-jwt-service running (/healthz → 200)" \
            || { fail "lk-jwt-service not running (/healthz → ${_el_jwt})"; sudo docker logs --tail 5 matrix-lk-jwt 2>&1 || true; }
        for _el_c in matrix-lk-jwt matrix-livekit matrix-element-call matrix-hookshot; do
            _el_state=$(sudo docker inspect -f '{{.State.Status}} restarts={{.RestartCount}}' "$_el_c" 2>/dev/null || true)
            [[ "$_el_state" == "running restarts=0" ]] \
                && pass "${_el_c} running without restarts" \
                || fail "${_el_c} state: ${_el_state:-missing}"
        done

        # Real user token, to go through Synapse the way a client does
        sudo docker exec matrix-mas mas-cli manage register-user --yes \
            --password 'Rtc-Test-Pw-4711' rtctest >/dev/null 2>&1 || true
        _el_token=$(sudo docker exec matrix-mas mas-cli manage issue-compatibility-token rtctest 2>&1 \
            | grep -oE 'mct_[A-Za-z0-9_]+' | head -1 || true)
        [[ -n "$_el_token" ]] && pass "MAS issued a test user token" || fail "MAS did not issue a test user token"
        _el_auth=(-H "Authorization: Bearer ${_el_token}")

        _el_transports=$(_el_curl "${_el_auth[@]}" http://localhost:8008/_matrix/client/v1/rtc/transports)
        echo "$_el_transports" | grep -q '"m.livekit"' \
            && pass "Synapse /v1/rtc/transports advertises m.livekit" \
            || fail "Synapse /v1/rtc/transports lacks m.livekit (got: '${_el_transports}')"

        _el_room=$(_el_curl "${_el_auth[@]}" -X POST -d '{}' http://localhost:8008/_matrix/client/v3/createRoom \
            | grep -oE '![^"]+' | head -1 || true)
        [[ -n "$_el_room" ]] && pass "Test room created" || fail "Could not create a test room"
        # Full chain: Synapse proxies to lk-jwt-service, which checks room membership
        # via Synapse, creates the room on the LiveKit SFU and signs a token
        _el_jwt=$(_el_curl "${_el_auth[@]}" -X POST -H 'Content-Type: application/json' \
            -d "{\"room_id\":\"${_el_room}\",\"slot_id\":\"m.call#room\",\"url\":\"wss://rtc.example.test/livekit/sfu\",\"member_id\":\"test\"}" \
            http://localhost:8008/_matrix/client/v1/rtc/livekit/get_token)
        [[ "$(echo "$_el_jwt" | tail -1)" == "200" ]] && echo "$_el_jwt" | grep -q 'eyJ' \
            && pass "LiveKit token issued through Synapse → lk-jwt-service → LiveKit" \
            || { fail "No LiveKit token issued (got: '${_el_jwt}')"; sudo docker logs --tail 15 matrix-lk-jwt 2>&1 || true; }
        _el_out=$(_el_curl "${_el_auth[@]}" -X POST -H 'Content-Type: application/json' \
            -d '{"room_id":"!notjoined:example.test","slot_id":"m.call#room","url":"wss://rtc.example.test/livekit/sfu","member_id":"test"}' \
            http://localhost:8008/_matrix/client/v1/rtc/livekit/get_token | tail -1)
        [[ "$_el_out" =~ ^4 ]] \
            && pass "Token refused for a room the user is not in (HTTP ${_el_out})" \
            || fail "Token request for a foreign room was not refused (HTTP ${_el_out})"

        header "Hookshot live checks"
        # Generic webhooks are only routed under /webhook/<id> (hookshot 7.7.0 dropped /)
        _el_hook=$(_el_curl -X POST -H 'Content-Type: application/json' -d '{"text":"x"}' http://hookshot:9000/webhook/unknown-id)
        echo "$_el_hook" | grep -qi 'webhook\|hook not found' \
            && pass "hookshot routes /webhook/<id> to the generic webhook handler" \
            || fail "hookshot does not handle /webhook/<id> (got: '${_el_hook}')"
    fi
fi

# Scenario X — deploy.sh must not delete an existing deployment without confirmation
section "X · Existing data is kept unless deletion is confirmed"
teardown_stack
cleanup_configs
if ! sudo docker ps &>/dev/null 2>&1; then
    warn "Docker not available — skipping Scenario X (config-only mode never deletes data)"
else
    mkdir -p postgres/data
    echo keep > postgres/data/marker
    echo "OLD=1" > .env
    # First answer is the deployment type (1 = local), the next one the confirmation:
    # declined, "y" (not enough), the answers of an unattended fresh install, end of input
    for _x_in in '1\nn\n' '1\ny\n' '1\n\ny\ny\n' '1\n'; do
        _x_rc=0
        # shellcheck disable=SC2059
        printf "$_x_in" | bash deploy.sh >/tmp/deploy_output_x.log 2>&1 || _x_rc=$?
        [[ "$_x_rc" == "1" ]] && grep -q "nothing was changed" /tmp/deploy_output_x.log \
            && pass "deploy.sh aborts on existing data (input: '${_x_in}')" \
            || fail "deploy.sh did not abort on existing data (input: '${_x_in}', exit ${_x_rc})"
        assert_contains "postgres/data/marker" "keep"  "  database directory untouched"
        assert_contains ".env" "OLD=1"                 "  .env untouched"
    done
    # Confirmed: the old database goes (input ends there, so nothing is deployed)
    printf '1\ndelete\n' | bash deploy.sh >/tmp/deploy_output_x.log 2>&1 || true
    assert_no_file "postgres/data/marker" "deploy.sh deletes existing data after typing 'delete'"
fi

# Scenario C — open registration enabled with live stack (endpoint tests)
run_scenario \
    "C · Open registration  (@user:example.test, live)" \
    "1" \
    "example.test" \
    "y"

# Scenario M — monitoring enabled with live stack (regression: metrics.yaml must not
# clobber the port-8008 listener in homeserver.yaml when Synapse merges both YAMLs)
section "M · Monitoring enabled  (port-8008 listener collision check)"
teardown_stack
cleanup_configs
info "Running deploy.sh with monitoring=y (piped stdin)"
# Stdin answers in prompt order:
#   [1] Deployment type:                1  (local)
#   [2] SSO provider choice:            (empty → 1=None)
#   [3] Enable Element Call?            n
#   [4] Enable FluffyChat?              n
#   [5] Enable monitoring?              y  ← generates metrics.yaml alongside homeserver.yaml
#   [6] Enable hookshot?                n
#   [7] Allow open registration?        n
#   [8] Custom Docker registry prefix:  (empty)
#   [9] Use hardened images?            n
#  [10] SERVER_NAME choice:             1  (TLD)
#  [11] Press Enter to continue:        (empty)
if ! sudo docker ps &>/dev/null 2>&1; then
    warn "Docker not available — skipping Scenario M (requires live stack)"
else
    printf '%s\n' "1" "" "n" "n" "y" "n" "n" "" "n" "1" "" \
        | bash deploy.sh

    assert_file "synapse/data/metrics.yaml" "synapse/data/metrics.yaml present alongside homeserver.yaml"

    if [[ "$SKIP_INTEGRATION" == "true" ]]; then
        warn "Skipping port-8008 live check (SKIP_INTEGRATION=true)"
    else
        info "Waiting up to 120s for Synapse to start with metrics.yaml present..."

        # Hit port 8008 directly inside the container — this is what the metrics.yaml
        # listeners-key collision kills. Going through Caddy (443) would mask the failure
        # because Caddy health-checks its upstreams lazily.
        _m_health="FAILED"
        for _m_try in $(seq 1 24); do
            _m_health=$(sudo docker exec matrix-synapse \
                curl -sf --max-time 10 http://localhost:8008/health 2>/dev/null || echo "FAILED")
            [[ "$_m_health" == "OK" ]] && break
            sleep 5
        done
        [[ "$_m_health" == "OK" ]] \
            && pass "Synapse port 8008 reachable with metrics.yaml present (no listener collision)" \
            || fail "Synapse port 8008 unreachable — metrics.yaml listeners key clobbered homeserver.yaml listener (got: '${_m_health}')"

        # Also confirm the metrics listener on port 9000 is up
        _m_metrics="000"
        for _m_try in $(seq 1 6); do
            _m_metrics=$(sudo docker exec matrix-synapse \
                curl -s --max-time 10 -o /dev/null -w "%{http_code}" http://localhost:9000/metrics 2>/dev/null || true)
            [[ "$_m_metrics" == "200" ]] && break
            sleep 5
        done
        [[ "$_m_metrics" == "200" ]] \
            && pass "Synapse metrics port 9000 responds (HTTP ${_m_metrics})" \
            || fail "Synapse metrics port 9000 not responding (HTTP ${_m_metrics})"
    fi
fi

# Scenario PS — production single-server (config only)
section "PS · Production single-server  (config only)"
teardown_stack
cleanup_configs
info "Running deploy.sh production single-server mode (piped stdin, SKIP_START=true)"
# Stdin answers in prompt order:
#   [1] Deployment type:               2  (production single-server)
#   [2] SSO provider choice:           (empty → 1=None)
#   [3] Enable Element Call?           n
#   [4] Enable FluffyChat?             n
#   [5] Enable monitoring?             n
#   [6] Enable hookshot?               n
#   [7] Allow open registration?       n
#   [8] Custom Docker registry prefix: (empty)
#   [9] Use hardened images?           n
#  [10] Base domain:                   example.com
#  [11] Matrix subdomain:              (empty → matrix)
#  [12] Element subdomain:             (empty → element)
#  [13] Admin subdomain:               (empty → admin)
#  [14] Auth subdomain:                (empty → auth)   ← no FluffyChat/monitoring/hookshot subdomains since disabled
#  [15] Authelia subdomain:            (empty → authelia)
#  [16] SERVER_NAME choice:            1  (TLD: @user:example.com)
#  [17] Let's Encrypt email:           (empty → admin@example.com)  ← no server IP prompts
printf '%s\n' "2" "" "n" "n" "n" "n" "n" "" "n" "example.com" "" "" "" "" "" "1" "" \
    | SKIP_START=true bash deploy.sh

header "Production single-server Caddyfile assertions"
assert_file "caddy/Caddyfile"                                              "caddy/Caddyfile generated (single-server)"
assert_not_contains "caddy/Caddyfile" "tls internal"                       "Caddyfile → no tls internal (Let's Encrypt)"
assert_contains "caddy/Caddyfile" "email "                                 "Caddyfile → Let's Encrypt email present"
assert_contains "caddy/Caddyfile" "admin localhost:2019"                   "Caddyfile → admin API localhost only"
assert_contains "caddy/Caddyfile" "matrix.example.com {"                   "Caddyfile → matrix domain block (no :443)"
assert_contains "caddy/Caddyfile" "/_synapse/admin"                        "Caddyfile → synapse admin route present"
assert_contains "caddy/Caddyfile" 'Access-Control-Allow-Origin "https://admin.example.com"' \
                                                                           "Caddyfile → synapse admin CORS header for Ketesa"
assert_not_contains "caddy/Caddyfile" 'respond "Forbidden" 403'           "Caddyfile → admin API not blocked with 403"
assert_contains "caddy/Caddyfile" "header_up X-Forwarded-Host"             "Caddyfile → MAS proxy forwards X-Forwarded-Host"
assert_contains "caddy/Caddyfile" '"m.authentication"'                     "Caddyfile → well-known includes m.authentication"
assert_contains "caddy/Caddyfile" "/_matrix/client/v3/register"            "Caddyfile → register proxied to MAS"
assert_not_contains "caddy/Caddyfile.production" "Production Caddyfile"    "caddy/Caddyfile.production not generated in single-server mode"

# Scenario PSA — production single-server with Authelia (config only)
# Regression test for issue #33: the single-server Caddyfile generator had no
# Authelia vhost at all, so Authelia was unreachable through Caddy even though
# the container itself started fine.
section "PSA · Production single-server + Authelia  (config only)"
teardown_stack
cleanup_configs
info "Running deploy.sh production single-server + Authelia (piped stdin, SKIP_START=true)"
# Same prompt order as Scenario PS, with SSO provider choice = 2 (Authelia).
# Note: the open-registration prompt is skipped entirely when Authelia is
# enabled (SSO provider controls user provisioning), so it has no answer here.
printf '%s\n' "2" "2" "n" "n" "n" "n" "" "n" "example.com" "" "" "" "" "" "1" "" \
    | SKIP_START=true bash deploy.sh 2>&1 | tee /tmp/deploy_output_psa.log

header "Production single-server + Authelia Caddyfile assertions"
assert_file "caddy/Caddyfile"                                              "caddy/Caddyfile generated (single-server, Authelia)"
assert_contains "caddy/Caddyfile" "authelia.example.com {"                 "Caddyfile → Authelia domain block present"
assert_contains "caddy/Caddyfile" "reverse_proxy authelia:9091"            "Caddyfile → Authelia proxied to authelia:9091"
assert_valid_caddyfile "caddy/Caddyfile"
# Regression test: the single-server summary never listed Authelia in its
# Access Points or DNS bullets, or printed its admin credentials, even
# though the Caddyfile vhost (fixed above) expects DNS to be pointed at it.
assert_contains "/tmp/deploy_output_psa.log" "Authelia:     https://authelia.example.com" \
                                                                "Summary → Authelia listed in Access Points"
assert_contains "/tmp/deploy_output_psa.log" "authelia.example.com" \
                                                                "Summary → Authelia domain listed in DNS records"
assert_contains "/tmp/deploy_output_psa.log" "Authelia Login Credentials" \
                                                                "Summary → Authelia credentials printed"

# Scenario S — custom OIDC provider (config only)
section "S · Custom OIDC provider  (config only)"
teardown_stack
cleanup_configs
info "Running deploy.sh with custom OIDC=3 (piped stdin, SKIP_START=true)"
# Stdin answers in prompt order:
#   [1] Deployment type:                1  (local)
#   [2] SSO provider choice:            3  (custom OIDC)
#   [3] OIDC issuer URL:                https://auth.example.test/app/o/matrix/
#   [4] OIDC client ID:                 test-client-id
#   [5] OIDC client secret:             test-client-secret
#   [6] Enable Element Call?            n
#   [7] Enable FluffyChat?              n
#   [8] Enable monitoring?              n
#   [9] Enable hookshot?                n
#  [10] Custom Docker registry prefix:  (empty)
#  [11] Use hardened images?            n
#  [12] SERVER_NAME choice:             1  (TLD)
#  [13] Press Enter to continue:        (empty)
printf '%s\n' "1" "3" "https://auth.example.test/app/o/matrix/" "test-client-id" "test-client-secret" "n" "n" "n" "n" "" "n" "1" "" \
    | SKIP_START=true bash deploy.sh 2>&1 | tee /tmp/deploy_output_s.log
header "Custom OIDC config assertions"
# Regression test: the final summary used to lump custom OIDC in with plain
# password auth (wrong Next Steps text, no callback URL, no Important Notes
# mention) — it should now get its own correct messaging.
assert_contains "/tmp/deploy_output_s.log" "upstream/callback/01HQW90Z35CMXFJWQPHC3BGZGQ" \
                                                                "Summary → OIDC callback URL printed"
assert_contains "/tmp/deploy_output_s.log" "redirected through MAS to your OIDC provider" \
                                                                "Summary → Next Steps describe OIDC flow, not password registration"
assert_not_contains "/tmp/deploy_output_s.log" "Register a new account with your email and password" \
                                                                "Summary → no password-registration text when using custom OIDC"
assert_file "mas/config/config.yaml"                              "mas/config/config.yaml generated"
assert_contains "mas/config/config.yaml" \
    "issuer: 'https://auth.example.test/app/o/matrix/'"         "MAS → custom OIDC issuer present"
assert_contains "mas/config/config.yaml" \
    "client_id: 'test-client-id'"                               "MAS → custom OIDC client_id present"
assert_contains "mas/config/config.yaml" \
    "client_secret: 'test-client-secret'"                       "MAS → custom OIDC client_secret present"
assert_contains "mas/config/config.yaml" \
    "upstream_oauth2:"                                          "MAS → upstream_oauth2 block present"
assert_contains "mas/config/config.yaml" \
    "preferred_username"                                        "MAS → localpart template uses preferred_username"
assert_contains "mas/config/config.yaml" \
    "passwords:"                                                "MAS → passwords block present"
assert_not_contains "mas/config/config.yaml" \
    "enabled: true"                                             "MAS → passwords not enabled (SSO handles auth)"
assert_not_contains "mas/config/config.yaml" \
    "authelia"                                                  "MAS → no Authelia config when using custom OIDC"
assert_file ".env"                                              ".env generated"
assert_contains ".env" "OIDC_ISSUER_URL=https://auth.example.test/app/o/matrix/" ".env → OIDC_ISSUER_URL set"
assert_contains ".env" "OIDC_CLIENT_ID=test-client-id"          ".env → OIDC_CLIENT_ID set"

# Scenario AL — Authelia SSO enabled (local, config only)
section "AL · Authelia SSO  (local, config only)"
teardown_stack
cleanup_configs
info "Running deploy.sh with Authelia SSO (piped stdin, SKIP_START=true)"
# Stdin answers in prompt order:
#   [1] Deployment type:               1  (local)
#   [2] SSO provider choice:           2  (Authelia)
#   [3] Enable Element Call?           n
#   [4] Enable FluffyChat?             n
#   [5] Enable monitoring?             n
#   [6] Enable hookshot?               n
#   [7] Custom Docker registry prefix: (empty)
#   [8] Use hardened images?           n
#   [9] SERVER_NAME choice:            1  (TLD: @user:example.test)
#  [10] Press Enter to continue:       (empty)
printf '%s\n' "1" "2" "n" "n" "n" "n" "" "n" "1" "" \
    | SKIP_START=true bash deploy.sh
header "Authelia config assertions"
assert_file "authelia/config/configuration.yml"   "authelia/config/configuration.yml generated"
assert_file "authelia/config/users_database.yml"  "authelia/config/users_database.yml generated"
assert_valid_yaml "authelia/config/configuration.yml"
assert_valid_yaml "authelia/config/users_database.yml"
[[ -s authelia_private.pem ]] && pass "authelia_private.pem non-empty" || fail "authelia_private.pem is empty"
assert_contains "authelia/config/configuration.yml" "jwt_secret:"    "Authelia config → jwt_secret present"
assert_contains "authelia/config/configuration.yml" "hmac_secret:"   "Authelia config → hmac_secret present"
assert_contains "authelia/config/users_database.yml" "users:"        "Authelia users db → users block present"
assert_contains "authelia/config/users_database.yml" "admin"         "Authelia users db → admin user present"
assert_not_contains "authelia/config/configuration.yml" "matrix.localhost" "Authelia config → no hardcoded matrix.localhost ACL"
assert_contains "authelia/config/configuration.yml" "- 'matrix.example.test'" "Authelia config → ACL uses MATRIX_DOMAIN"

# Scenario H — hookshot + FluffyChat + monitoring (config only)
section "H · Hookshot, FluffyChat, monitoring  (config only)"
teardown_stack
cleanup_configs
info "Running deploy.sh with FluffyChat, monitoring and hookshot (piped stdin, SKIP_START=true)"
# Stdin answers in prompt order:
#   [1] Deployment type:                1  (local)
#   [2] SSO provider choice:            (empty → 1=None)
#   [3] Enable Element Call?            n
#   [4] Enable FluffyChat?              y
#   [5] Enable monitoring?              y
#   [6] Enable hookshot?                y
#   [7] Allow open registration?        n
#   [8] Custom Docker registry prefix:  (empty)
#   [9] Use hardened images?            n
#  [10] SERVER_NAME choice:             1  (TLD)
#  [11] Press Enter to continue:        (empty)
printf '%s\n' "1" "" "n" "y" "y" "y" "n" "" "n" "1" "" \
    | SKIP_START=true bash deploy.sh
header "Hookshot / FluffyChat / Grafana assertions"
assert_matches ".env" "^COMPOSE_PROFILES=fluffychat,monitoring,hookshot$"   ".env → chosen profiles enabled"
assert_file "hookshot/registration.yaml"                                    "hookshot/registration.yaml generated"
assert_valid_yaml "hookshot/registration.yaml"
assert_valid_yaml "hookshot/config.yaml"
assert_file "hookshot/passkey.pem"                                          "hookshot/passkey.pem generated (required to start)"
assert_contains "hookshot/config.yaml" "passFile: /data/passkey.pem"        "Hookshot → passFile points at the mounted key"
assert_contains     "hookshot/registration.yaml" "receive_ephemeral: true"  "Hookshot registration → receive_ephemeral (hookshot 7.4.3+)"
assert_not_contains "hookshot/registration.yaml" "push_ephemeral"           "Hookshot registration → no legacy push_ephemeral flags"
assert_contains "synapse/data/homeserver.yaml" "/appservices/hookshot.yaml" "Synapse → hookshot registration loaded"
assert_contains "hookshot/config.yaml" "urlPrefix: https://hooks.example.test/webhook/" "Hookshot → generic webhook URLs use /webhook/ (7.7.0+)"
assert_not_contains "synapse/data/homeserver.yaml" "lk-jwt-service"         "Synapse → no lk-jwt-service registration without Element Call"
assert_file "fluffychat/config.json"                                        "fluffychat/config.json generated"
assert_valid_json "fluffychat/config.json"
assert_contains     "fluffychat/config.json" '"defaultHomeserver": "matrix.example.test"' "FluffyChat config → defaultHomeserver (camelCase key)"
assert_contains     "fluffychat/config.json" '"presetHomeserver": "matrix.example.test"'  "FluffyChat config → presetHomeserver"
assert_not_contains "fluffychat/config.json" "homeserver_list"              "FluffyChat config → no ignored snake_case keys"
assert_matches ".env" "^GRAFANA_ADMIN_PASSWORD=.{16,}$"                     ".env → Grafana admin password generated"
# Regression: the metrics listener was anchored on a client-listener line whose
# layout `synapse generate` changed, so it was silently never added
assert_contains "synapse/data/homeserver.yaml" "type: metrics   # ess-deploy:metrics-listener" \
                                                                            "Synapse → metrics listener added (generator YAML layout)"
assert_valid_yaml "synapse/data/homeserver.yaml"
if python3 -c "import sys, yaml; d = yaml.safe_load(open(sys.argv[1])); sys.exit(0 if sorted(l['port'] for l in d['listeners']) == [8008, 9000] else 1)" \
        synapse/data/homeserver.yaml 2>/dev/null; then
    pass "Synapse → listeners are exactly 8008 (client) + 9000 (metrics)"
else
    fail "Synapse → listeners are not exactly 8008 + 9000"
fi

# Scenario BR — bridge configuration against real default configs (needs Docker)
section "BR · setup-bridges.sh bridge configuration"
if [[ "$SKIP_DOCKER" == "true" ]] || ! sudo docker ps &>/dev/null 2>&1; then
    warn "Docker not available — skipping Scenario BR (needs bridge images to generate default configs)"
else
    # Inside the repo: bind mounts must resolve on the Docker host (also under dind)
    _br_dir=$(mktemp -d "$PWD/.bridge-test.XXXXXX")
    _br_ok=true
    declare -A _br_images=(
        [telegram]="dock.mau.dev/mautrix/telegram:v26.12"
        [whatsapp]="dock.mau.dev/mautrix/whatsapp:v26.12"
        [signal]="dock.mau.dev/mautrix/signal:v26.12"
        [slack]="dock.mau.dev/mautrix/slack:v26.12"
        [discord]="dock.mau.dev/mautrix/discord:v0.7.8"
    )
    # Defaults must match the compose file, so a version bump updates both
    for _b in "${!_br_images[@]}"; do
        assert_contains "docker-compose.yml" "${_br_images[$_b]}" "docker-compose.yml → ${_b} bridge default image ${_br_images[$_b]}"
    done
    for _b in "${!_br_images[@]}"; do
        mkdir -p "$_br_dir/$_b"
        # First start writes the default config.yaml and exits
        # Run as the current user so the generated files are readable without sudo
        sudo docker run --rm --user "$(id -u):$(id -g)" -v "$_br_dir/$_b:/data" \
            "${_br_images[$_b]}" >/dev/null 2>&1 || true
        if [[ -f "$_br_dir/$_b/config.yaml" ]]; then
            cp "$_br_dir/$_b/config.yaml" "$_br_dir/$_b.yaml"
        else
            fail "${_b}: bridge image did not generate a default config"
            _br_ok=false
        fi
    done
    if [[ "$_br_ok" == "true" ]]; then
        (
            SUDO=""
            # shellcheck source=setup-bridges.sh
            source ./setup-bridges.sh
            SERVER_NAME=example.test MATRIX_DOMAIN=matrix.example.test POSTGRES_PASSWORD=pgpass
            DOUBLEPUPPET_AS_TOKEN=dptoken TELEGRAM_API_ID=424242 TELEGRAM_API_HASH=tghash
            configure_telegram   "$_br_dir/telegram.yaml"
            configure_megabridge "$_br_dir/whatsapp.yaml" whatsapp 29318
            configure_megabridge "$_br_dir/signal.yaml"   signal   29328
            configure_megabridge "$_br_dir/slack.yaml"    slack    29335
            configure_discord    "$_br_dir/discord.yaml"
        )
        declare -A _br_ports=([telegram]=29317 [whatsapp]=29318 [signal]=29328 [slack]=29335 [discord]=29334)
        for _b in "${!_br_images[@]}"; do
            _f="$_br_dir/$_b.yaml"
            assert_valid_yaml "$_f"
            assert_contains "$_f" "    address: http://synapse:8008"                 "${_b} → homeserver address"
            assert_contains "$_f" "    domain: example.test"                         "${_b} → homeserver domain is the server name"
            assert_contains "$_f" "    address: http://mautrix-${_b}:${_br_ports[$_b]}" "${_b} → bridge address"
            assert_contains "$_f" "postgres://synapse:pgpass@postgres/${_b}?sslmode=disable" "${_b} → database URI"
            assert_contains "$_f" "        \"example.test\": admin"                "${_b} → server admin permission"
            assert_not_contains "$_f" "\"@admin:example.com\": admin"               "${_b} → placeholder permission removed"
            assert_contains "$_f" "        example.test: as_token:dptoken"           "${_b} → double puppet secret"
            assert_not_contains "$_f" "as_token:foobar"                              "${_b} → double puppet placeholder replaced"
            assert_not_contains "$_f" ": foobar"                                     "${_b} → legacy shared secret placeholder replaced"
            assert_not_contains "$_f" "hostname: 127.0.0.1"                          "${_b} → listens on all interfaces"
        done
        assert_contains "$_br_dir/telegram.yaml" "    api_id: 424242"                "telegram → api_id set"
        assert_contains "$_br_dir/telegram.yaml" "    api_hash: tghash"              "telegram → api_hash set"
        assert_not_contains "$_br_dir/discord.yaml" "example.com: https://example.com" "discord → placeholder double puppet server map removed"
        for _b in "${!_br_images[@]}"; do
            # The bridge itself must accept the config: a second start writes registration.yaml
            cp "$_br_dir/$_b.yaml" "$_br_dir/$_b/config.yaml"
            sudo docker run --rm --user "$(id -u):$(id -g)" -v "$_br_dir/$_b:/data" \
                "${_br_images[$_b]}" >/dev/null 2>&1 || true
            [[ -f "$_br_dir/$_b/registration.yaml" ]] \
                && pass "${_b} → bridge accepts config and generates registration.yaml" \
                || fail "${_b} → bridge rejected the configured config.yaml"
        done
    fi
    rm -rf "$_br_dir" 2>/dev/null || sudo rm -rf "$_br_dir"
fi

trap - EXIT
cleanup_on_exit
print_summary
