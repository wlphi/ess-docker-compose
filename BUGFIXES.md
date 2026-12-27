# Matrix Stack Bugfixes & Lessons Learned

This document captures all the critical issues encountered during deployment and their solutions. These are things that are **not clearly documented** in the official documentation.

## Table of Contents
1. [Cookie Domain on Public Suffix List](#1-cookie-domain-on-public-suffix-list)
2. [MAS Missing Assets Resource](#2-mas-missing-assets-resource)
3. [MAS Not Fetching Userinfo](#3-mas-not-fetching-userinfo)
4. [SSL Certificate Trust Issues](#4-ssl-certificate-trust-issues)
5. [Authelia Redirect URI Configuration](#5-authelia-redirect-uri-configuration)
6. [Claims Template Compatibility](#6-claims-template-compatibility)
7. [MAS Database Caching](#7-mas-database-caching)
8. [MAS Discovery URL for Internal Communication](#8-mas-discovery-url-for-internal-communication)
9. [PostgreSQL Data Persistence Across Deployments](#9-postgresql-data-persistence-across-deployments)
10. [DNS Resolution and TLS Certificate Trust Issues](#10-dns-resolution-and-tls-certificate-trust-issues)
11. [FluffyChat Cross-Signing Setup with MAS](#11-fluffychat-cross-signing-setup-with-mas)
12. [Upstream Breaking Changes (October 2026)](#12-upstream-breaking-changes-october-2026)
13. [Upstream Breaking Changes (December 2026)](#13-upstream-breaking-changes-december-2026)

---

## 1. Cookie Domain on Public Suffix List

### Problem
Authelia rejects cookie domains that are on the [Public Suffix List](https://publicsuffix.org/), including:
- `.localhost`
- `.local`
- `.localdev`

### Error Message
```
level=error msg="Configuration: session: domain config #1 (domain '.localhost'): option 'domain' is not a valid cookie domain: the domain is part of the special public suffix list"
```

### Solution
Use a fake TLD that's not on the public suffix list, such as:
- `example.test` (recommended for local development)
- `example.internal`
- `example.dev` (but be aware `.dev` requires HTTPS)

### Configuration
```yaml
# authelia/config/configuration.yml
session:
  cookies:
    - domain: 'example.test'  # Not .example.test for subdomains!
      authelia_url: 'https://authelia.example.test'
```

### Why Not Documented
The official Authelia docs mention the public suffix list but don't clearly list which common development TLDs are affected.

---

## 2. MAS Missing Assets Resource

### Problem
MAS serves HTML pages but CSS/JS assets return 404, causing unstyled pages.

### Error Message
```
WARN http.server.response GET-22 - "GET /assets/shared-CVCHz34K.css HTTP/1.1" 404 Not Found
WARN http.server.response GET-23 - "GET /assets/templates-CyDybuwN.css HTTP/1.1" 404 Not Found
```

### Root Cause
The MAS HTTP listener configuration is missing the `assets` resource.

### Solution
Add the `assets` resource to the MAS configuration:

```yaml
# mas/config/config.yaml
http:
  listeners:
    - name: web
      resources:
        - name: discovery
        - name: human
        - name: oauth
        - name: compat
        - name: graphql
          playground: true
        - name: assets    # ← Critical: This is required!
        - name: adminapi  # ← Required for Element Admin panel
      binds:
        - address: '[::]:8080'
```

### Verification
Test asset availability:
```bash
curl -I https://auth.example.test/assets/shared-CVCHz34K.css
# Should return: HTTP/2 200
```

### Why Not Documented
The MAS documentation mentions the assets resource but doesn't emphasize it's **mandatory** for proper UI rendering. Many configuration examples omit it.

### Assets Location
- Container path: `/usr/local/share/mas-cli/assets/`
- This path is automatically configured by MAS

---

## 3. MAS Not Fetching Userinfo

### Problem
Templates render to empty strings even though claims are configured correctly.

### Error Message
```
ERROR mas_handlers::upstream_oauth2::link:131 POST-102 - Template "{{ user.preferred_username }}" rendered to an empty string
```

### Root Cause
MAS defaults to reading claims **only from the ID token**, not from the userinfo endpoint. Authelia provides most user claims via userinfo, not in the ID token.

### Solution
Enable userinfo fetching in MAS upstream OAuth2 provider configuration:

```yaml
# mas/config/config.yaml
upstream_oauth2:
  providers:
    - id: '01HQW90Z35CMXFJWQPHC3BGZGQ'
      issuer: 'https://authelia.example.test'
      client_id: 'mas-client'
      client_secret: 'your-secret'
      scope: 'openid profile email offline_access'
      token_endpoint_auth_method: 'client_secret_basic'
      fetch_userinfo: true    # ← Critical: Must be enabled!
      claims_imports:
        localpart:
          action: force
          template: '{{ user.preferred_username }}'
```

### Why Not Documented
The MAS documentation doesn't clearly state that `fetch_userinfo` defaults to `false` and that most OIDC providers (including Authelia) serve user claims via userinfo, not in the ID token.

### Testing
Check the database to verify the setting:
```sql
SELECT upstream_oauth_provider_id, fetch_userinfo FROM upstream_oauth_providers;
```
Should show `t` (true).

---

## 4. SSL Certificate Trust Issues

### Problem
MAS cannot fetch Authelia's OIDC metadata when using self-signed certificates behind Caddy.

### Error Message
```
ERROR mas_handlers::upstream_oauth2::cache - Failed to fetch provider metadata issuer=https://authelia.example.test error=invalid peer certificate: UnknownIssuer
```

### Root Cause
MAS doesn't trust Caddy's self-signed CA certificate.

### Solution (Local Development)
1. Extract Caddy's CA certificate:
```bash
docker compose exec caddy cat /data/caddy/pki/authorities/local/root.crt > mas/certs/caddy-ca.crt
```

2. Mount the certificate in the MAS container:
```yaml
# docker-compose.local.yml
services:
  mas:
    environment:
      SSL_CERT_FILE: /certs/caddy-ca.crt
    volumes:
      - ./mas/certs:/certs:ro
```

3. Restart MAS to apply:
```bash
docker compose restart mas
```

### Solution (Production with Let's Encrypt)
Not needed - production deployments use Let's Encrypt certificates which are already trusted.

### Alternative (Local Development)
Use internal HTTP endpoint with `discovery_url`:
```yaml
upstream_oauth2:
  providers:
    - issuer: 'https://authelia.example.test'
      discovery_url: 'http://authelia:9091/.well-known/openid-configuration'
```
**Note:** This only works if the Authelia OIDC issuer accepts HTTP for discovery.

### Why Not Documented
The MAS documentation doesn't mention the `SSL_CERT_FILE` environment variable or how to handle self-signed certificates in development.

---

## 5. Authelia Redirect URI Configuration

### Problem
OAuth flow fails with redirect URI mismatch error.

### Error Message
```
Fehler: invalid_request
Beschreibung: The 'redirect_uri' parameter does not match any of the OAuth 2.0 Client's pre-registered 'redirect_uris'.
```

### Root Cause
Authelia requires the exact redirect URI to be pre-registered, but MAS generates different callback URIs depending on context:
- Standard: `https://auth.example.test/callback`
- OAuth2: `https://auth.example.test/oauth2/callback`
- Upstream provider: `https://auth.example.test/upstream/callback/{provider_id}`

The provider ID in the database may differ from the config file ID.

### Solution
Add ALL possible redirect URIs to Authelia client configuration:

```yaml
# authelia/config/configuration.yml
identity_providers:
  oidc:
    clients:
      - client_id: 'mas-client'
        redirect_uris:
          - 'https://auth.example.test/callback'
          - 'https://auth.example.test/oauth2/callback'
          - 'https://auth.example.test/upstream/callback/01HQW90Z35CMXFJWQPHC3BGZGQ'  # Config file ID
          - 'https://auth.example.test/upstream/callback/018df890-7c65-653a-f972-f68b06b87e17'  # Database ID
```

### Finding the Provider ID
```sql
-- Connect to MAS database
docker compose exec postgres psql -U synapse -d mas

-- Get provider ID
SELECT upstream_oauth_provider_id FROM upstream_oauth_providers;
```

### Why Not Documented
Neither MAS nor Authelia documentation clearly explains that MAS may generate different provider IDs between config and database, or that the upstream callback pattern requires the provider ID.

---

## 6. Claims Template Compatibility

### Problem
Claims templates render to empty strings when using Authelia as the upstream provider.

### Root Cause
Authelia provides different claims than expected. Testing revealed:
- `{{ user.name }}` — not provided by Authelia
- `{{ user.preferred_username }}` — works (contains username)
- `{{ user.email }}` — works

### Solution
Use `preferred_username` for localpart and displayname:

```yaml
# mas/config/config.yaml
upstream_oauth2:
  providers:
    - claims_imports:
        localpart:
          action: force
          template: '{{ user.preferred_username }}'  # ← Use this
        displayname:
          action: suggest
          template: '{{ user.preferred_username }}'  # ← Not {{ user.name }}
        email:
          action: force
          template: '{{ user.email }}'
          set_email_verification: always
```

### Testing Claims
To discover available claims, temporarily enable debug logging in MAS or check Authelia's userinfo endpoint:
```bash
curl -H "Authorization: Bearer YOUR_TOKEN" https://authelia.example.test/api/oidc/userinfo
```

### Why Not Documented
The MAS documentation uses `{{ user.name }}` in examples, but this claim is not standardized in OIDC and many providers (including Authelia) don't provide it.

---

## 7. MAS Database Caching

### Problem
After updating MAS configuration, changes to upstream OAuth2 providers don't take effect even after restart.

### Root Cause
MAS caches provider configuration in PostgreSQL. Changes to `config.yaml` are only synced when:
- MAS starts for the first time
- The provider doesn't exist in the database
- Explicit sync is forced

### Solution
Delete the provider from the database to force a re-sync:

```sql
-- Connect to MAS database
docker compose exec postgres psql -U synapse -d mas

-- Find provider ID
SELECT upstream_oauth_provider_id FROM upstream_oauth_providers;

-- Delete provider (CASCADE deletes related records)
DELETE FROM upstream_oauth_authorization_sessions WHERE upstream_oauth_provider_id = 'provider-id-here';
DELETE FROM upstream_oauth_links WHERE upstream_oauth_provider_id = 'provider-id-here';
DELETE FROM upstream_oauth_providers WHERE upstream_oauth_provider_id = 'provider-id-here';

-- Exit and restart MAS
\q
docker compose restart mas
```

### Verification
Check that the provider was re-created:
```bash
docker compose logs mas | grep "Adding provider"
# Should show: INFO mas_cli::sync:198 Adding provider provider.id=...
```

### Why Not Documented
The MAS documentation doesn't clearly explain that provider configuration is cached in the database and must be manually deleted to apply config changes.

### Alternative
Use MAS CLI to force sync (if available):
```bash
docker compose exec mas mas-cli config sync
```

---

## 8. MAS Discovery URL for Internal Communication

### Problem
When MAS and Authelia are in the same Docker network, MAS tries to fetch OIDC metadata over HTTPS through the external reverse proxy, adding unnecessary latency and SSL complexity.

### Solution
Use `discovery_url` to specify an internal HTTP endpoint:

```yaml
# mas/config/config.yaml
upstream_oauth2:
  providers:
    - id: '01HQW90Z35CMXFJWQPHC3BGZGQ'
      issuer: 'https://authelia.example.test'  # Public issuer URL
      discovery_url: 'http://authelia:9091/.well-known/openid-configuration'  # Internal discovery
      client_id: 'mas-client'
```

### Benefits
- Faster metadata fetching (internal network)
- No SSL certificate trust issues
- Reduces external traffic through reverse proxy

### Requirements
- Authelia must be accessible via Docker network (`authelia:9091`)
- The `issuer` claim in the discovery document must match the public `issuer` URL

### Why Not Documented
The MAS documentation mentions `discovery_url` but doesn't emphasize its use for internal communication or bypassing SSL issues in development.

---

## 9. PostgreSQL Data Persistence Across Deployments

### Severity
**CRITICAL** - Causes complete deployment failure

### Problem
PostgreSQL data directories persist between deployments, even after cleanup attempts. When you re-run `deploy.sh`, it generates NEW passwords in `.env`, but PostgreSQL continues using the OLD password from when the data directory was first initialized. This causes authentication failures for all services (MAS, Synapse, Authelia).

**Symptoms:**
```
Error: could not connect to the database
Caused by:
    0: error returned from database: password authentication failed for user "synapse"
```

### Root Cause
1. PostgreSQL only initializes the database on first run (when `postgres/data` is empty)
2. Once initialized, PostgreSQL ignores the `POSTGRES_PASSWORD` environment variable
3. User passwords are stored in PostgreSQL's internal authentication system
4. Even if you delete `.env` and configs, the `postgres/data` directory may survive
5. New deployment generates new passwords, but PostgreSQL still expects old passwords

### Detection
Check the timestamps:
```bash
# Check when PostgreSQL data was created
ls -la postgres/data/

# Check when current .env was generated
head -2 .env

# If postgres/data is OLDER than .env, you have a mismatch!
```

### Solution 1: Clean Slate (new installations only — deletes all accounts and messages)
```bash
# Stop all services
docker compose down

# Delete all data directories
sudo rm -rf postgres/data synapse/data mas/data mas/certs caddy/data caddy/config

# Re-run deployment
./quickstart.sh   # or ./deploy.sh
```

### Solution 2: Manual Password Update (existing servers — preserves data)
```bash
# Get the new password from .env
source .env

# Connect to PostgreSQL
docker compose exec postgres psql -U synapse

# Update the password
ALTER USER synapse WITH PASSWORD 'new_password_from_env';
\q

# Restart all services
docker compose restart
```

### Prevention
Both `quickstart.sh` and `deploy.sh` detect existing data directories, and only wipe `postgres/data` after you confirm.

### Why This Happens
- Docker volumes and bind mounts persist even after `docker compose down`
- `sudo` operations (used to fix permissions) may leave directories owned by root
- Partial cleanup (e.g., deleting `.env` but not `postgres/data`) creates inconsistencies
- PostgreSQL's security model treats the initial password as authoritative

### Impact on All Deployment Variants
This issue affects:
- Local deployment (fixed with data directory check)
- Production deployment (fixed with data directory check)
- With Authelia (affected)
- Without Authelia (affected)

All deployment modes now include the pre-flight check to prevent this issue.

### Official Documentation Gap
PostgreSQL documentation explains initialization behavior, but doesn't emphasize:
- The persistence of data across container recreations
- The implications for scripted deployments that generate dynamic passwords
- The need to either preserve passwords OR ensure clean data directories

---

## 10. DNS Resolution and TLS Certificate Trust Issues

### Severity
**CRITICAL** - Prevents authentication and causes complete login failure

### Problem
Two related issues prevent proper HTTPS communication:

1. **IPv6 DNS Priority**: System DNS resolver returns IPv6 addresses for `*.example.test` domains instead of using `/etc/hosts` IPv4 (127.0.0.1) entries. This causes connections to route to external IPs instead of localhost.

2. **Missing CA Certificate Trust**: Synapse container cannot validate HTTPS connections to MAS because:
   - Caddy uses self-signed certificates (local CA)
   - Synapse doesn't have the Caddy CA certificate mounted
   - Synapse doesn't have `SSL_CERT_FILE` environment variable set
   - Synapse can't resolve domain names to reach Caddy from within Docker network

### Root Cause
**DNS Resolution Issue:**
- `/etc/hosts` only contained IPv4 (127.0.0.1) entries
- System prefers IPv6 when available
- DNS lookups for `*.example.test` return public IPv6 addresses
- Connections timeout or fail when reaching external IPs

**Certificate Trust Issue:**
- With MSC3861 enabled, Synapse must connect to MAS over HTTPS
- MAS issuer URL is `https://auth.example.test/`
- Synapse needs to fetch OIDC discovery metadata from MAS
- Without CA certificate trust, Synapse gets `SSL routines::tlsv1 alert internal error`

**Docker Network Resolution:**
- Containers use host's DNS resolver by default
- Domain names resolve to external IPs from inside containers
- Containers need `extra_hosts` to route domains back to host machine
- Host machine forwards to Caddy via published port 443

### Symptoms
- User cannot log in via Element
- Synapse logs show no auth-related errors (because issue happens during HTTPS connection)
- MAS logs show no connection attempts from Synapse
- Testing from host with `curl https://matrix.example.test/` hangs/times out
- Testing with `curl --resolve matrix.example.test:443:127.0.0.1` works fine
- Testing from Synapse container: `curl https://auth.example.test/` fails with SSL error
- `getent hosts matrix.example.test` returns IPv6 address instead of 127.0.0.1

### Detection
```bash
# Check DNS resolution (should return 127.0.0.1 or ::1, not external IP)
getent hosts matrix.example.test

# Test from host (should work)
curl -k https://matrix.example.test/_matrix/client/versions

# Test from Synapse container (should work after fix)
docker exec matrix-synapse curl -sS https://auth.example.test/.well-known/openid-configuration

# Check if CA cert is mounted
docker exec matrix-synapse ls -la /certs/

# Check SSL_CERT_FILE environment variable
docker exec matrix-synapse env | grep SSL_CERT_FILE
```

### Solution Applied

**1. Fix /etc/hosts (Host Machine)**
Added IPv6 localhost entries alongside IPv4:
```bash
# /etc/hosts
127.0.0.1  matrix.example.test element.example.test auth.example.test authelia.example.test
::1  matrix.example.test element.example.test auth.example.test authelia.example.test
```

**2. Mount Caddy CA Certificate in Synapse**
```yaml
# docker-compose.local.yml - synapse service
volumes:
  - ./synapse/data:/data
  - ./mas/certs:/certs:ro  # Mount CA certificate directory
environment:
  SYNAPSE_CONFIG_PATH: /data/homeserver.yaml
  SSL_CERT_FILE: /certs/caddy-ca.crt  # Trust Caddy's self-signed CA
```

**3. Configure Domain Resolution in Synapse**
```yaml
# docker-compose.local.yml - synapse service
extra_hosts:
  - "auth.example.test:host-gateway"
  - "matrix.example.test:host-gateway"
```

This allows Synapse to:
- Resolve `auth.example.test` to the host machine
- Connect via host's port 443 (forwarded to Caddy)
- Trust the connection using the mounted CA certificate

### Impact on All Deployment Variants
This issue affects:
- Local deployment (fixed with IPv6 hosts entries and Synapse CA config)
- Production deployment (would need same fixes - IPv6 handled by real DNS, CA certs handled by Let's Encrypt)
- With Authelia (affected - Synapse needs to reach MAS)
- Without Authelia (affected - Synapse still needs to reach MAS)

### Why This Happens
1. **Local Development Environment**: Uses self-signed certificates requiring explicit trust
2. **Docker Networking**: Containers don't automatically use host's `/etc/hosts` file
3. **MSC3861 Architecture**: Synapse MUST be able to reach MAS via HTTPS (issuer URL) to validate tokens
4. **IPv6 Priority**: Modern systems prefer IPv6 over IPv4 when both protocols are available

### Production Deployment Notes
In production with real DNS and Let's Encrypt certificates:
- IPv6 DNS resolution works correctly (points to your actual server)
- Let's Encrypt certificates are trusted by default
- `extra_hosts` not needed (real DNS works)
- `SSL_CERT_FILE` not needed (system trusts Let's Encrypt CA)

This issue is specific to local development with:
- Self-signed certificates
- `/etc/hosts`-based DNS
- Docker networking

### Official Documentation Gap
Neither Matrix/Synapse nor Caddy documentation clearly explains:
- The requirement for Synapse to trust the CA when using MSC3861
- The need to configure DNS resolution from containers to host
- The IPv6 priority behavior with `/etc/hosts`
- The TLS requirements for MSC3861 delegated authentication

---

## 11. FluffyChat Cross-Signing Setup with MAS

### Severity
**MODERATE** — Confusing UX, but workaround exists

### Problem
When logging into FluffyChat with MAS authentication, attempting to set up encryption or chat backup redirects users to:
```
https://auth.example.com/account/?action=org.matrix.cross_signing_reset
```
Users are told to "click the continue button" on this page, but **no continue button exists** — the page only shows the account overview.

### Root Cause
A gap between specification and implementation:
1. **MSC4312** (merged Nov 2025) defines the `org.matrix.cross_signing_reset` account management action
2. **MAS v1.15.0** advertises this action in its `account_management_actions_supported` capabilities
3. **FluffyChat** sees this capability and tries to use it
4. **However**, MAS does not yet have the UI implemented for handling this action

### Symptoms
- FluffyChat prompts "Reset cryptographic identity?" or "Activate chat backup"
- Clicking opens MAS account page in browser with no continue button
- Cross-signing cannot be set up through FluffyChat

### Verification
```bash
curl -s "https://auth.example.com/.well-known/openid-configuration" | jq '.account_management_actions_supported'
```
Will include `"org.matrix.cross_signing_reset"` even though the UI is not implemented.

### Solution: Set Up Cross-Signing via Element First

**Step 1 — Set up cross-signing in Element:**
1. Open Element Web (`https://element.example.com`)
2. Avatar → All Settings → Security & Privacy → Set up Secure Backup
3. Generate a Security Key and **save it somewhere safe**
4. Complete the setup

**Step 2 — Use the same key in FluffyChat:**
1. FluffyChat → Settings → Security → Chat Backup
2. Enter the security key/passphrase from Step 1

### Alternative: Reset Cross-Signing via Database

If cross-signing is in a broken state (empty secret storage):

```bash
docker compose exec postgres psql -U synapse -d synapse
```
```sql
BEGIN;
DELETE FROM e2e_cross_signing_keys WHERE user_id = '@username:example.com';
DELETE FROM e2e_cross_signing_signatures WHERE user_id = '@username:example.com';
DELETE FROM account_data WHERE user_id = '@username:example.com'
  AND account_data_type IN (
    'm.cross_signing.master',
    'm.cross_signing.self_signing',
    'm.cross_signing.user_signing',
    'm.megolm_backup.v1'
  );
COMMIT;
```

After reset, log out and back in to FluffyChat — it will prompt to set up encryption fresh.

### Future Resolution
Track at:
- [MSC4312](https://github.com/matrix-org/matrix-spec-proposals/pull/4312)
- [MAS Issue #1942](https://github.com/matrix-org/matrix-authentication-service/issues/1942)

---

## 12. Upstream Breaking Changes (October 2026)

Changes in bundled projects that silently broke parts of this stack. All are handled by `deploy.sh`, `quickstart.sh` and `setup-bridges.sh` as of v1.9.0; the notes below are for existing deployments and manual setups.

### mautrix-telegram is now a Go megabridge
mautrix-telegram v26.04 (2026-04-16) replaced the Python bridge with the Go bridgev2 implementation, which uses the same config layout as WhatsApp/Signal (`network:`, top-level `database:`, `double_puppet.secrets`, top-level `encryption:`). The old `setup-bridges.sh` edits targeted Python placeholders, matched nothing, and left a fresh Telegram config with example values.

v26.10 (2026-10-16) also removed the Python → Go database migration: existing Python installs must run v26.04–v26.09 once before upgrading. See [BRIDGE_SETUP_GUIDE.md](BRIDGE_SETUP_GUIDE.md#upgrading-from-the-python-telegram-bridge).

### mautrix `:latest` follows the development branch
mautrix publishes `:latest` from the main branch, not from releases. The bridge images are now pinned to release tags (`v26.10`, Discord `v0.7.7`). Existing `.env` files from older `deploy.sh` runs still contain `*_IMAGE=...:latest` — update them by hand. Don't re-run `deploy.sh` for this: it deletes the database.

### Bridge domain must be the server name
`setup-bridges.sh` used `MATRIX_DOMAIN` (the API host, e.g. `matrix.example.com`) as `homeserver.domain`, for permissions and for the double puppet secret. With short Matrix IDs (`@user:example.com`, the `deploy.sh` default) bridges rejected every user. It now uses `SERVER_NAME`.

The same applied to lk-jwt-service: `LIVEKIT_FULL_ACCESS_HOMESERVERS` must list the **server name**, since lk-jwt-service matches it against the user's Matrix ID. (Superseded by v0.11.0, see [section 13](#13-upstream-breaking-changes-december-2026).)

### FluffyChat ignores snake_case config keys
FluffyChat's `config.json` uses camelCase keys (`defaultHomeserver`, `presetHomeserver`). The `default_homeserver` / `homeserver_list` keys written previously were ignored, so FluffyChat defaulted to matrix.org. `presetHomeserver` (FluffyChat 2.5+) locks the web app to this server.

### Hookshot registration: `receive_ephemeral`
matrix-hookshot 7.4.3 requires the `receive_ephemeral: true` registration field instead of the legacy `de.sorunome.msc2409.push_ephemeral` / `push_ephemeral` flags. Fix existing deployments by editing `hookshot/registration.yaml` and `appservices/hookshot.yaml`, then restarting Synapse and hookshot.

### Element Call: no `.well-known` discovery, no default server
Element Call v0.24.0 (2026-08-18) removed `.well-known` transport discovery and its built-in default server config. Standalone Element Call now needs:

- Synapse to advertise the LiveKit transport at `GET /_matrix/client/unstable/org.matrix.msc4143/rtc/transports`:
  ```yaml
  experimental_features:
    msc4143_enabled: true

  matrix_rtc:
    transports:
      - type: livekit
        livekit_service_url: https://rtc.example.com/livekit/jwt
  ```
- A `config.json` with `default_server_config`, mounted at `/app/config.json` (`element-call/config.json`).

Embedded calls from Element Web and Element X still fall back to `org.matrix.msc4143.rtc_foci` in `.well-known/matrix/client`, which is kept. Synapse 1.161 added a newer `url` transport field (SFU WebSocket URL), but clients that support it expect lk-jwt-service to run as an appservice (unstable MSC4195/MSC4502/MSC4512), so this stack lists only `livekit_service_url`.

### Synapse metrics listener was never added
Current `synapse generate` writes the client listener in a different YAML layout (`    - compress: false` instead of `        compress: false`). The metrics listener was inserted after that line, so on real deployments it was silently skipped and Prometheus had nothing to scrape on port 9000 (config-only tests used a hand-written stub in the old layout and still passed). The listener is now inserted directly under `listeners:`. On an existing deployment, add it manually (re-running `deploy.sh` or `quickstart.sh` deletes the database):

```yaml
listeners:
  - type: metrics
    port: 9000
    bind_addresses: ['0.0.0.0']
    resources: []
  # ... existing client listener ...
```

### Removed Synapse experimental flags
`msc3266_enabled` (stabilised, flag removed in 1.153) and `msc4140_enabled` (never a flag — delayed events are enabled by `max_event_delay_duration`) are not read by Synapse and were dropped. `msc4222_enabled` is kept until Synapse 1.164 (which stabilises MSC4222 and removes the flag) is released. Synapse ignores unknown experimental flags, so leftover entries are harmless.

### MAS leftovers from the msc3861 era
Since Synapse 1.157 removed `experimental_features.msc3861`, the stable `matrix_authentication_service` section (MAS 0.20+) is the only integration. It authenticates with `matrix.secret`, so the `0000000000000000000SYNAPSE` client in the MAS config is no longer needed. `policy.data.registration.enabled` was never a MAS policy key; registration is controlled by `account.password_registration_enabled`.

---

## 13. Upstream Breaking Changes (December 2026)

Handled by `deploy.sh`, `quickstart.sh` and `setup-bridges.sh`; the steps below are for existing deployments and manual setups.

### lk-jwt-service only runs as an application service

lk-jwt-service v0.11.0 (2026-12-09) removed standalone mode and `LIVEKIT_FULL_ACCESS_HOMESERVERS`. With the old configuration the container restarts forever and calls fail:

```
The app service token(s) (LIVEKIT_AS_TOKEN/LIVEKIT_HS_TOKEN or LIVEKIT_AS_REGISTRATION_FILE) and LIVEKIT_HS_SERVER_NAME must be set.
```

To migrate (needs Synapse 1.167 or later):

1. Update `docker-compose.yml`, then add two tokens to `.env`, each generated with `openssl rand -hex 32`:
   ```bash
   LK_JWT_AS_TOKEN=<token 1>
   LK_JWT_HS_TOKEN=<token 2>
   ```
2. Create `appservices/lk-jwt-service.yaml` with the same tokens:
   ```yaml
   id: lk-jwt-service
   url: null
   as_token: "<token 1>"
   hs_token: "<token 2>"
   sender_localpart: _lk_jwt_service

   namespaces:
     users:
       - regex: ".*"
         exclusive: false

   io.element.msc4502.scopes: ["urn:matrix:client:io.element.msc4502:rooms:is_joined"]
   io.element.msc4512.proxy_prefix: "rtc/livekit"
   io.element.msc4512.proxy_url: "http://lk-jwt-service:8080"
   ```
3. In `homeserver.yaml`, add `- /appservices/lk-jwt-service.yaml` to `app_service_config_files`, and update `experimental_features` and `matrix_rtc` as shown in [SETUP.md](SETUP.md#synapsedatahomeserveryaml).
4. Add the webhook to `livekit/livekit.yaml`, so that participants who drop off don't linger in calls:
   ```yaml
   webhook:
     api_key: livekit-key
     urls:
       - http://lk-jwt-service:8080/sfu_webhook
   ```
5. Update Synapse (see [Updating images](#updating-images)) and restart it, `livekit` and `lk-jwt-service`.

To postpone the migration, set `LK_JWT_IMAGE=ghcr.io/element-hq/lk-jwt-service:0.10.1` and keep the old `docker-compose.yml`.

**Behaviour change:** users of other homeservers can no longer publish audio or video on your SFU by default, only watch and listen. They publish on their own server's SFU. To let users without one use yours, set `LIVEKIT_REMOTE_CAN_PUBLISH_HOMESERVERS` on `lk-jwt-service` to a comma-separated list of server names (or `*`).

### Optional services are selected in `.env`

The bridges had no Compose profile, so `docker compose up -d` also started bridges that were never set up, and they restarted in a loop. Each bridge now has its own profile, and the active profiles are listed in `.env` instead of being passed as `--profile` flags.

**Existing deployments must add this line to `.env`** after updating `docker-compose.yml`. Without it, `up -d` and `pull` skip your bridges. List only what you use:

```bash
COMPOSE_PROFILES=single-machine,fluffychat,monitoring,element-call,whatsapp,signal
```

Available: `single-machine`, `authelia`, `element-call`, `fluffychat`, `monitoring`, `hookshot`, `telegram`, `whatsapp`, `signal`, `discord`, `slack`. Then drop the `--profile` flags from your own commands and scripts, since flags replace this list. Don't re-run `setup-bridges.sh` just for this: it resets the bridge configs. Unconfigured bridges that are already running can be removed with `docker compose rm -sf mautrix-slack` (or the matching name).

### Synapse: `m.livekit` transport, `msc4222_enabled` removed

Synapse 1.165 deprecated the `livekit` transport type in favour of `m.livekit`. Both are listed for now, since older clients only know `livekit`. Synapse 1.164 stabilised MSC4222 and removed `msc4222_enabled`; leftover entries are harmless.

### Hookshot never started

The hookshot image reads `/data/config.yml` and `/data/registration.yml`, but `deploy.sh` writes `.yaml` files, and it did not generate the token encryption key hookshot requires. The container restarted forever with `ENOENT`. The compose files now pass the right paths. Existing deployments also need the key:

```bash
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out hookshot/passkey.pem
```

and `passFile: /data/passkey.pem` at the top level of `hookshot/config.yaml`.

### Hookshot 7.7.0: no payloads on `/`

GitHub, GitLab and Jira webhooks sent to the bare root URL are rejected. Use `/github/webhook`, `/gitlab/webhook` or `/jira/webhook`. Generic webhook URLs without `/webhook/` still work but are deprecated; set `generic.urlPrefix` to `https://hooks.example.com/webhook/`. Hookshot is now pinned to a release, because its `:latest` tag is built from the main branch.

### Empty federation whitelist blocks federation

`templates/homeserver.yaml` contained `federation_domain_whitelist: []` with the comment "Empty = allow all". Synapse treats an empty list as **deny all**. If you started from that template, remove the line to federate. `deploy.sh` and `quickstart.sh` never set it.

---

## Configuration Changes Checklist

When making changes to the stack, follow this checklist to avoid common issues:

### Changing Domains
- [ ] Update Authelia cookie domain (no leading dot!)
- [ ] Update all service URLs in MAS config
- [ ] Update Authelia OIDC client redirect URIs
- [ ] Update Element Web config.json
- [ ] Update Synapse homeserver.yaml (MSC3861 issuer)
- [ ] Update Caddyfile domains
- [ ] Update /etc/hosts (local) or DNS records (production)
- [ ] Restart all services

### Changing OAuth Configuration
- [ ] Update MAS config.yaml
- [ ] Delete provider from MAS database
- [ ] Restart MAS to re-sync
- [ ] Verify provider was re-created in logs
- [ ] Test authentication flow

### Updating Claims Templates
- [ ] Ensure `fetch_userinfo: true` is set
- [ ] Use `preferred_username` not `name` for Authelia
- [ ] Delete provider from MAS database
- [ ] Restart MAS
- [ ] Test registration/login flow

### Debugging TLS Issues
- [ ] Check if MAS has Caddy CA certificate mounted
- [ ] Verify `SSL_CERT_FILE` environment variable
- [ ] Consider using `discovery_url` with HTTP for internal calls
- [ ] Check Caddy logs for SSL errors

---

---

## Common Pitfalls

### 1. Forgetting to Add Assets Resource
**Symptom:** MAS pages load but have no styling
**Fix:** Add `- name: assets` to MAS HTTP listener resources

### 2. Using `.localhost` Domain
**Symptom:** Authelia fails to start with cookie domain error
**Fix:** Use `example.test` or another non-public-suffix domain

### 3. Not Enabling Userinfo Fetching
**Symptom:** Template renders to empty string error
**Fix:** Add `fetch_userinfo: true` to MAS upstream provider

### 4. Not Restarting After Config Changes
**Symptom:** Changes don't take effect
**Fix:** Always restart the affected service: `docker compose restart service-name`

### 5. Forgetting to Delete Cached Provider
**Symptom:** MAS still uses old configuration after restart
**Fix:** Delete provider from database before restarting

### 6. Missing Redirect URIs in Authelia
**Symptom:** OAuth flow fails with invalid_request
**Fix:** Add all possible redirect URI patterns to Authelia client config

### 7. Using `{{ user.name }}` Template
**Symptom:** Template renders to empty string
**Fix:** Use `{{ user.preferred_username }}` instead for Authelia

### 8. SSL Certificate Trust Issues
**Symptom:** MAS can't fetch Authelia metadata
**Fix:** Mount Caddy CA certificate or use internal discovery_url

---

## Security Advisories

### CVE-2025-49090 — Synapse room version default

Synapse versions before 1.130.0 default to room version 10, which has a known vulnerability. This stack sets the default to room version 12 in `homeserver.yaml`:

```yaml
default_room_version: "12"
```

This is applied automatically by `deploy.sh` and `quickstart.sh`. If you have an existing `homeserver.yaml` generated before this fix, add the line manually and restart Synapse.

### CVE-2026-45078 / CVE-2026-45076 — Synapse worker-lock DoS and pagination bug (fixed in 1.152.1)

`CVE-2026-45078` (ELEMENTSEC-2026-1706): CPU starvation / denial of service under worker-lock contention. `CVE-2026-45076` (ELEMENTSEC-2025-1636): pagination could stop making progress when a page was full of rejected events. Neither needs a config change — both are image-level fixes, and this stack doesn't run Synapse workers, so the worker-lock issue has limited impact here regardless. Covered automatically by pulling a current `matrixdotorg/synapse` image.

### Synapse 1.157.2 — multi-CVE security release

Synapse 1.157.2 (2026-07-28) fixed 11 vulnerabilities (6 high, 3 moderate, 2 low severity) — see the [1.157.2 release notes](https://github.com/element-hq/synapse/releases/tag/v1.157.2) for the full ELEMENTSEC/GHSA list. Element HQ called this out as particularly relevant for homeservers that participate in open federation and/or have untrusted local users — this stack federates by default. No config changes needed; ensure you're running 1.157.2 or later.

### mautrix-slack v26.09.1 — GHSA-7q4r-cx6x-8fjm

Security release (2026-09-25); upstream says all users should update immediately. The pinned default includes the fix.

### lk-jwt-service v0.8.0 / v0.9.0 — standalone endpoint fixes

v0.8.0 (GHSA-rq24-fh66-rq7x) fixed missing OpenID response validation on the deprecated `/get_token` and `/sfu/get` endpoints, which this stack uses; v0.9.0 hardened them further. Covered by pulling a current `ghcr.io/element-hq/lk-jwt-service:latest`.

### December 2026 security releases

Released on 2026-12-17 unless noted. Update all of them; no configuration changes are needed beyond section 13.

| Component | Fixed in | Issues |
|---|---|---|
| Synapse | 1.167.1 | 5 critical federation flaws (forged events and invites, unauthorised joins, bypassed room authorisation), 1 medium SSO XSS |
| MAS | 1.31.1 | Critical XSS via client registration (GHSA-8ww5-r5jp-fv6r), high CSRF (GHSA-fvp4-5fmc-7qx7) |
| Element Web | 1.12.38 | Critical leak of encrypted messages via integration manager invites (GHSA-4crj-gcvp-hvww), widget permission flaws, crypto library fixes |
| Element Call | 0.30.2 | 4 critical crypto library advisories |
| Hookshot | 7.7.0 | 2 high (connection permission checks), 2 medium |
| LiveKit | 1.14.0 (2026-12-10) | Limits on untrusted input |
| Caddy | 2.11.9 (2026-11-05) | Several path and header handling bypasses |
| Grafana | 13.4.1 (2026-12-22) | Multiple CVEs |

### Updating images

**Never re-run `deploy.sh` or `quickstart.sh` to update.** They are for new installations and delete the database, including all accounts and messages.

`docker compose pull` does **not** update Synapse: its image is built locally from `synapse/Dockerfile`, so it has to be rebuilt with `--pull`. `pull` and `up` only cover services whose profile is listed in `COMPOSE_PROFILES` in `.env` (see [section 13](#optional-services-are-selected-in-env)). Most images track `latest`; the mautrix bridges and hookshot are pinned to release tags. If your `.env` sets `*_IMAGE` variables, update pinned versions there, since they override the compose defaults.

```bash
docker compose build --pull synapse
docker compose pull --ignore-buildable
docker compose up -d
```

Check the running version with:

```bash
docker exec matrix-synapse python -c 'import synapse; print(synapse.__version__)'
```

---

## Additional Resources

- [Public Suffix List](https://publicsuffix.org/)
- [MAS Configuration Reference](https://element-hq.github.io/matrix-authentication-service/)
- [Authelia Configuration](https://www.authelia.com/configuration/)
- [Synapse Configuration](https://element-hq.github.io/synapse/latest/usage/configuration/config_documentation.html)
