#!/usr/bin/env bash
# setup-spire.sh <aws|gcp|azure> — run a stock SPIRE Server and SPIRE Agent on
# the VM, with signd as the trust root.
#
# On the VM, this script:
#   1. downloads SPIRE (a pinned release; the SHA-256 is checked) and signd's
#      SPIRE plugins. This machine first checks the signature on SHA256SUMS of
#      the signd release with the release key in this repository. The VM then
#      checks the SHA-256 of each plugin;
#   2. gets the team's SPIRE root and X.509 CA from signd, over public TLS.
#      With SPIRE_BUNDLE_SHA256, it refuses a SPIRE root that is not the one
#      you pinned;
#   3. lets the `spire` user use the SPIRE operations of signd-agent
#      (`signd-agent spire allow`);
#   4. writes server.conf and agent.conf:
#        UpstreamAuthority "signd"  signd signs the SPIRE Server's CA
#        KeyManager "signd"         the CA key is made in the vTPM and stays there
#        NodeAttestor "signd"       the agent attests with the device certificate
#   5. starts both under systemd and registers one entry for a sample workload:
#        spiffe://<trust domain>/<path>/<token>
#
# Before you run it: enroll the VM (enroll.sh), then set the trust domain for
# your team in signd with this VM's device ID in the SPIRE servers.
#
# Prereqs:
#   export SIGND_URL=https://<cell>
#   export SIGND_TEAM=<your-team-slug>
#   export SPIRE_TRUST_DOMAIN=<the trust domain you set in signd>
# Optional:
#   SPIRE_BUNDLE_SHA256            the SHA-256 of the team's SPIRE root, as
#                                  signd serves it. Without this pin, the VM
#                                  trusts the web PKI for the root.
#   SPIRE_VERSION, SPIRE_SHA256    a different SPIRE release
#   SPIRE_WORKLOAD_PATH            default: demo
#   SPIRE_WORKLOAD_TOKEN           default: the cloud name
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/lib.sh"

CLOUD="${1:?usage: setup-spire.sh <aws|gcp|azure>}"
signd_require SIGND_URL SIGND_TEAM SPIRE_TRUST_DOMAIN
signd_check_config
signd_require_release
[[ -n "$SPIRE_SHA256" ]] || die "SPIRE $SPIRE_VERSION is not the pinned version: export SPIRE_SHA256 (from the release's sha256sum file)"
[[ "$SPIRE_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "SPIRE_VERSION must be like 1.16.0"
case "$SPIRE_KEY_MANAGER" in
  tpm) ;;
  disk) warn "SPIRE_KEY_MANAGER=disk: the SPIRE Server's CA key will be a FILE on the VM, not a key in the vTPM." ;;
  *) die "SPIRE_KEY_MANAGER must be tpm or disk" ;;
esac
SPIRE_BUNDLE_SHA256="$(tr 'A-F' 'a-f' <<<"${SPIRE_BUNDLE_SHA256:-}")"
if [[ -z "$SPIRE_BUNDLE_SHA256" ]]; then
  warn "SPIRE_BUNDLE_SHA256 is not set: the VM gets the team's SPIRE root over public TLS and trusts the web PKI for it."
elif [[ ! "$SPIRE_BUNDLE_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  die "SPIRE_BUNDLE_SHA256 must be 64 hexadecimal digits (the sha256sum of the team's spire-bundle)"
fi
TOKEN="${SPIRE_WORKLOAD_TOKEN:-$CLOUD}"
signd_check_segment SPIRE_WORKLOAD_PATH "$SPIRE_WORKLOAD_PATH"
signd_check_segment SPIRE_WORKLOAD_TOKEN "$TOKEN"

signd_vm "$CLOUD" || die "no $CLOUD VM found (run scripts/provision.sh $CLOUD)"
wait_for_ssh "$VM"

PLUGINS=(signd-upstreamauthority signd-nodeattestor-server signd-nodeattestor-agent)
[[ "$SPIRE_KEY_MANAGER" == tpm ]] && PLUGINS+=(signd-keymanager)

# One item for each plugin, with ";" between the items:
# "<name> <url or -> <sha256 or ->".
PLUGIN_LINES=""
if [[ -n "$SIGND_DEV_BIN_DIR" ]]; then
  warn "development build: uploading the plugins from $SIGND_DEV_BIN_DIR (no signature check, no hash)"
  ssh_admin "$VM" "rm -rf /tmp/signd-plugins && mkdir -m 0700 /tmp/signd-plugins"
  for p in "${PLUGINS[@]}"; do
    [[ -s "$SIGND_DEV_BIN_DIR/$p" ]] || die "SIGND_DEV_BIN_DIR has no $p"
    scp_admin "$SIGND_DEV_BIN_DIR/$p" "$VM:/tmp/signd-plugins/$p"
    PLUGIN_LINES+="$p - -;"
  done
else
  # The hashes come from SHA256SUMS only after its signature is good.
  signd_release_verify
  for p in "${PLUGINS[@]}"; do
    var="$(tr 'a-z-' 'A-Z_' <<<"$p")_SHA256"
    file="${p}_${SIGND_RELEASE_VERSION}_linux_amd64"
    sum="$(signd_release_sha256 "$file" "${!var:-}")"
    PLUGIN_LINES+="$p $(signd_release_url "$file") $sum;"
  done
fi

log "installing SPIRE $SPIRE_VERSION on $VM (trust domain $SPIRE_TRUST_DOMAIN, CA key: $SPIRE_KEY_MANAGER)"
{ remote_prelude; cat <<'REMOTE'
TD="$SPIRE_TRUST_DOMAIN"
STARTED="$(date -u '+%Y-%m-%d %H:%M:%S')"
[[ -n "$(device_id)" ]] || fail "this VM is not enrolled: run scripts/signd/enroll.sh first"

apt-get update -qq >/dev/null
apt-get install -y -qq curl ca-certificates jq openssl tpm2-tools >/dev/null

# ---- users ------------------------------------------------------------------
for u in spire "$WORKLOAD_USER"; do
  id "$u" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin "$u"
done

# ---- SPIRE (stock release, checksum checked) --------------------------------
if [[ "$("$SPIRE/bin/spire-server" --version 2>&1 || true)" != "$SPIRE_VERSION" ]]; then
  work="$(mktemp -d)"
  tgz="spire-$SPIRE_VERSION-linux-amd64-musl.tar.gz"
  curl -fsSL -o "$work/$tgz" "https://github.com/spiffe/spire/releases/download/v$SPIRE_VERSION/$tgz"
  echo "$SPIRE_SHA256  $work/$tgz" | sha256sum -c - >/dev/null \
    || fail "the SPIRE release does not have the pinned SHA-256"
  systemctl stop spire-agent spire-server 2>/dev/null || true
  tar -xzf "$work/$tgz" -C "$work"
  rm -rf "$SPIRE.new" && mv "$work/spire-$SPIRE_VERSION" "$SPIRE.new"
  [[ -d "$SPIRE/plugins" ]] && mv "$SPIRE/plugins" "$SPIRE.new/plugins"
  rm -rf "$SPIRE" && mv "$SPIRE.new" "$SPIRE"
  rm -rf "$work"
fi

# ---- signd's SPIRE plugins (hashes from the signed SHA256SUMS) ---------------
install -d -m 0755 "$SPIRE/plugins" /etc/spire
while read -r name url sum; do
  [[ -n "$name" ]] || continue
  tmp="$(mktemp)"
  if [[ "$url" == "-" ]]; then
    cp "/tmp/signd-plugins/$name" "$tmp"
  else
    curl -fsSL -o "$tmp" "$url"
    echo "$sum  $tmp" | sha256sum -c - >/dev/null || fail "$name does not have the SHA-256 from the signed SHA256SUMS"
  fi
  install -m 0755 "$tmp" "$SPIRE/plugins/$name"
  rm -f "$tmp"
done < <(tr ';' '\n' <<<"$PLUGIN_LINES")
rm -rf /tmp/signd-plugins
sum() { sha256sum "$SPIRE/plugins/$1" | cut -d' ' -f1; }

# ---- directories ------------------------------------------------------------
# The directories above the Workload API socket must let the workload's user
# pass through: 0711, and 0755 for the directory that holds the socket.
install -d -m 0711 -o spire -g spire /var/lib/spire /var/lib/spire/agent
install -d -m 0700 -o spire -g spire /var/lib/spire/server
install -d -m 0755 -o spire -g spire /var/lib/spire/agent/public

# ---- the team's SPIRE root and X.509 CA, from signd -------------------------
# Each file comes over public TLS: the web PKI vouches for it. A pin (the
# SHA-256 of the file as signd serves it) replaces that trust for one file.
fetch_pem() { # url file what [pinned sha256]
  local tmp got
  tmp="$(mktemp)"
  curl -fsS -o "$tmp" "$1" || fail "could not get $3 from $1. Did you set the trust domain for the team in signd?"
  openssl x509 -in "$tmp" -noout 2>/dev/null || fail "$3 from $1 is not a certificate"
  got="$(sha256sum "$tmp" | cut -d' ' -f1)"
  if [[ -n "${4:-}" && "$got" != "$4" ]]; then
    rm -f "$tmp"
    fail "$3 from $1 has the SHA-256 $got, not the pinned $4. It is not installed."
  fi
  install -m 0644 "$tmp" "$2"
  rm -f "$tmp"
}
fetch_pem "$SIGND_URL/v1/orgs/$SIGND_TEAM/spire-bundle" /etc/spire/spire-bundle.pem "the team's SPIRE root" "$BUNDLE_SHA256"
fetch_pem "$SIGND_URL/v1/orgs/$SIGND_TEAM/x509-ca" /etc/spire/team-x509-ca.pem "the team's X.509 CA"
if [[ -n "$BUNDLE_SHA256" ]]; then
  say "the team's SPIRE root has the pinned SHA-256"
else
  say "the team's SPIRE root has the SHA-256 $(sha256sum /etc/spire/spire-bundle.pem | cut -d' ' -f1). It is not pinned. To pin it, compare this value with one from a different source, then export SPIRE_BUNDLE_SHA256."
fi
# The root permits the SPIFFE IDs of one trust domain: its name constraints
# list "URI:<trust domain>" below "Permitted". Compare the full name as text. A
# pattern is not safe here: each "." of the trust domain would match any
# character.
permitted="$(openssl x509 -in /etc/spire/spire-bundle.pem -noout -ext nameConstraints 2>/dev/null | awk '
  /Permitted:/ { p = 1; next }
  /Excluded:/  { p = 0; next }
  p && /^[[:space:]]*URI:/ { sub(/^[[:space:]]*URI:/, ""); sub(/[[:space:]]+$/, ""); print }')"
grep -Fxq -- "$TD" <<<"$permitted" \
  || fail "the team's SPIRE root is not for the trust domain $TD"

# ---- signd-agent: let the spire user use the SPIRE operations ---------------
signd-agent spire allow --uid "$(id -u spire)" >&2

# ---- the CA key ------------------------------------------------------------
# P-384 if the vTPM can make P-384 keys, else P-256.
curves="$(TPM2TOOLS_TCTI=device:/dev/tpmrm0 tpm2_getcap ecc-curves 2>/dev/null || true)"
if [[ "$KEY_MANAGER" == disk ]] || grep -qi 'NIST_P384' <<<"$curves"; then
  KEY_TYPE=ec-p384
else
  KEY_TYPE=ec-p256
  say "this vTPM does not list NIST P-384; the CA key will be P-256"
fi
if [[ "$KEY_MANAGER" == tpm ]]; then
  KEY_MANAGER_BLOCK="KeyManager \"signd\" {
        plugin_cmd = \"$SPIRE/plugins/signd-keymanager\"
        plugin_checksum = \"$(sum signd-keymanager)\"
        plugin_data {}
    }"
else
  KEY_MANAGER_BLOCK="KeyManager \"disk\" {
        plugin_data { keys_path = \"/var/lib/spire/server/keys.json\" }
    }"
fi

# ---- SPIRE Server -----------------------------------------------------------
# The server listens on the loopback only: its one agent is on this VM.
cat >/etc/spire/server.conf <<CONF
server {
    bind_address = "127.0.0.1"
    bind_port = "8081"
    socket_path = "$SERVER_SOCK"
    trust_domain = "$TD"
    data_dir = "/var/lib/spire/server"
    log_level = "INFO"
    ca_key_type = "$KEY_TYPE"
    ca_ttl = "24h"
    default_x509_svid_ttl = "1h"
}
plugins {
    DataStore "sql" {
        plugin_data {
            database_type = "sqlite3"
            connection_string = "/var/lib/spire/server/datastore.sqlite3"
        }
    }
    $KEY_MANAGER_BLOCK
    UpstreamAuthority "signd" {
        plugin_cmd = "$SPIRE/plugins/signd-upstreamauthority"
        plugin_checksum = "$(sum signd-upstreamauthority)"
        plugin_data { bundle_url = "$SIGND_URL/v1/orgs/$SIGND_TEAM/spire-bundle" }
    }
    NodeAttestor "signd" {
        plugin_cmd = "$SPIRE/plugins/signd-nodeattestor-server"
        plugin_checksum = "$(sum signd-nodeattestor-server)"
        plugin_data { trust_bundle_file = "/etc/spire/team-x509-ca.pem" }
    }
}
CONF

# ---- SPIRE Agent ------------------------------------------------------------
cat >/etc/spire/agent.conf <<CONF
agent {
    data_dir = "/var/lib/spire/agent"
    log_level = "INFO"
    server_address = "127.0.0.1"
    server_port = "8081"
    socket_path = "$AGENT_SOCK"
    trust_bundle_path = "/etc/spire/spire-bundle.pem"
    trust_domain = "$TD"
}
plugins {
    NodeAttestor "signd" {
        plugin_cmd = "$SPIRE/plugins/signd-nodeattestor-agent"
        plugin_checksum = "$(sum signd-nodeattestor-agent)"
        plugin_data {}
    }
    KeyManager "memory" {
        plugin_data {}
    }
    WorkloadAttestor "unix" {
        plugin_data {}
    }
}
CONF

# ---- systemd units -----------------------------------------------------------
# The two services run as the spire user. They can write only below
# /var/lib/spire (and in a /tmp of their own), they do not see /home and
# /root, and they have no capabilities.
UNIT_HARDENING="NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/var/lib/spire
CapabilityBoundingSet="
cat >/etc/systemd/system/spire-server.service <<UNIT
[Unit]
Description=SPIRE Server
After=network-online.target signd-agent.service
Wants=network-online.target signd-agent.service

[Service]
User=spire
ExecStart=$SPIRE/bin/spire-server run -config /etc/spire/server.conf
Restart=on-failure
RestartSec=5
$UNIT_HARDENING

[Install]
WantedBy=multi-user.target
UNIT
cat >/etc/systemd/system/spire-agent.service <<UNIT
[Unit]
Description=SPIRE Agent
After=spire-server.service signd-agent.service
Wants=spire-server.service signd-agent.service

[Service]
User=spire
ExecStart=$SPIRE/bin/spire-agent run -config /etc/spire/agent.conf
Restart=on-failure
RestartSec=5
$UNIT_HARDENING

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable spire-server spire-agent >/dev/null 2>&1

# ---- start, and wait for the proof in the logs -------------------------------
systemctl reset-failed spire-server spire-agent 2>/dev/null || true
systemctl restart spire-server
# Wait for the line that tells the CA is prepared. An error line alone does not
# stop the wait: SPIRE can get over it. Only a refusal by signd stops it early.
if ! line="$(wait_log spire-server "$STARTED" 'X509 CA prepared' 90 "$SIGND_REFUSAL")"; then
  [[ -n "$line" ]] && fail "signd refused to sign the SPIRE Server's CA: $line"
  fail "signd did not sign the SPIRE Server's CA in 90 s (see: journalctl -u spire-server). The last error: $(unit_log spire-server "$STARTED" 'level=error')"
fi
# "prepared" tells whether the CA is self-signed. With signd it is not.
grep -q 'self_signed=false' <<<"$line" \
  || fail "signd did not sign the SPIRE Server's CA: $line"
say "SPIRE Server: its CA ($KEY_TYPE) is signed by signd"

systemctl restart spire-agent
if ! line="$(wait_log spire-agent "$STARTED" 'Node attestation was successful' 90 "$SIGND_REFUSAL")"; then
  [[ -n "$line" ]] && fail "signd refused the attestation of the SPIRE Agent: $line"
  fail "the SPIRE Agent did not attest in 90 s (see: journalctl -u spire-agent). The last error: $(unit_log spire-agent "$STARTED" 'level=error')"
fi
say "SPIRE Agent: attested as spiffe://$TD/spire/agent/signd/$(device_id)"

ensure_entry "$TD" "$WORKLOAD_PATH" "$WORKLOAD_TOKEN"
REMOTE
} | remote_root "$VM" SIGND_URL="$SIGND_URL" SIGND_TEAM="$SIGND_TEAM" \
      SPIRE_TRUST_DOMAIN="$SPIRE_TRUST_DOMAIN" SPIRE_VERSION="$SPIRE_VERSION" SPIRE_SHA256="$SPIRE_SHA256" \
      KEY_MANAGER="$SPIRE_KEY_MANAGER" PLUGIN_LINES="$PLUGIN_LINES" BUNDLE_SHA256="$SPIRE_BUNDLE_SHA256" \
      WORKLOAD_PATH="$SPIRE_WORKLOAD_PATH" WORKLOAD_TOKEN="$TOKEN"

log "SPIRE runs on the $CLOUD VM. The sample workload is spiffe://$SPIRE_TRUST_DOMAIN/$SPIRE_WORKLOAD_PATH/$TOKEN"
log "run: scripts/signd/prove.sh $CLOUD"
