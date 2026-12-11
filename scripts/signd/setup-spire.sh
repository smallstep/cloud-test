#!/usr/bin/env bash
# setup-spire.sh <aws|gcp|azure> — run a stock SPIRE Server and SPIRE Agent on
# the VM, with signd as the trust root.
#
# On the VM, this script:
#   1. downloads SPIRE (a pinned release; the SHA-256 is checked) and signd's
#      SPIRE plugins (pinned; the SHA-256 is checked);
#   2. gets the team's SPIRE root and X.509 CA from signd;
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
  warn "development build: uploading the plugins from $SIGND_DEV_BIN_DIR (no pinned hash)"
  ssh_admin "$VM" "rm -rf /tmp/signd-plugins && mkdir -m 0700 /tmp/signd-plugins"
  for p in "${PLUGINS[@]}"; do
    [[ -s "$SIGND_DEV_BIN_DIR/$p" ]] || die "SIGND_DEV_BIN_DIR has no $p"
    scp_admin "$SIGND_DEV_BIN_DIR/$p" "$VM:/tmp/signd-plugins/$p"
    PLUGIN_LINES+="$p - -;"
  done
else
  for p in "${PLUGINS[@]}"; do
    var="$(tr 'a-z-' 'A-Z_' <<<"$p")_SHA256"
    [[ -n "${!var:-}" ]] || die "export $var (the SHA-256 of ${p}_${SIGND_RELEASE_VERSION}_linux_amd64)"
    PLUGIN_LINES+="$p $(signd_release_url "${p}_${SIGND_RELEASE_VERSION}_linux_amd64") ${!var};"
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

# ---- signd's SPIRE plugins (pinned, checksum checked) -----------------------
install -d -m 0755 "$SPIRE/plugins" /etc/spire
while read -r name url sum; do
  [[ -n "$name" ]] || continue
  tmp="$(mktemp)"
  if [[ "$url" == "-" ]]; then
    cp "/tmp/signd-plugins/$name" "$tmp"
  else
    curl -fsSL -o "$tmp" "$url"
    echo "$sum  $tmp" | sha256sum -c - >/dev/null || fail "$name does not have the pinned SHA-256"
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
fetch_pem() { # url file what
  local tmp
  tmp="$(mktemp)"
  curl -fsS -o "$tmp" "$1" || fail "could not get $3 from $1. Did you set the trust domain for the team in signd?"
  openssl x509 -in "$tmp" -noout 2>/dev/null || fail "$3 from $1 is not a certificate"
  install -m 0644 "$tmp" "$2"
  rm -f "$tmp"
}
fetch_pem "$SIGND_URL/v1/orgs/$SIGND_TEAM/spire-bundle" /etc/spire/spire-bundle.pem "the team's SPIRE root"
fetch_pem "$SIGND_URL/v1/orgs/$SIGND_TEAM/x509-ca" /etc/spire/team-x509-ca.pem "the team's X.509 CA"
openssl x509 -in /etc/spire/spire-bundle.pem -noout -ext nameConstraints 2>/dev/null | grep -Eq "URI:$TD[[:space:]]*\$" \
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
NoNewPrivileges=true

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
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable spire-server spire-agent >/dev/null 2>&1

# ---- start, and wait for the proof in the logs -------------------------------
systemctl reset-failed spire-server spire-agent 2>/dev/null || true
systemctl restart spire-server
# "prepared" tells whether the CA is self-signed. With signd it is not.
line="$(wait_log spire-server "$STARTED" 'X509 CA prepared|level=error' 90)"
grep -q 'self_signed=false' <<<"$line" \
  || fail "signd did not sign the SPIRE Server's CA: ${line:-no answer in 90 s (see: journalctl -u spire-server)}"
say "SPIRE Server: its CA ($KEY_TYPE) is signed by signd"

systemctl restart spire-agent
line="$(wait_log spire-agent "$STARTED" 'Node attestation was successful|level=error' 90)"
grep -q 'Node attestation was successful' <<<"$line" \
  || fail "the SPIRE Agent did not attest: ${line:-no answer in 90 s (see: journalctl -u spire-agent)}"
say "SPIRE Agent: attested as spiffe://$TD/spire/agent/signd/$(device_id)"

ensure_entry "$TD" "$WORKLOAD_PATH" "$WORKLOAD_TOKEN"
REMOTE
} | remote_root "$VM" SIGND_URL="$SIGND_URL" SIGND_TEAM="$SIGND_TEAM" \
      SPIRE_TRUST_DOMAIN="$SPIRE_TRUST_DOMAIN" SPIRE_VERSION="$SPIRE_VERSION" SPIRE_SHA256="$SPIRE_SHA256" \
      KEY_MANAGER="$SPIRE_KEY_MANAGER" PLUGIN_LINES="$PLUGIN_LINES" \
      WORKLOAD_PATH="$SPIRE_WORKLOAD_PATH" WORKLOAD_TOKEN="$TOKEN"

log "SPIRE runs on the $CLOUD VM. The sample workload is spiffe://$SPIRE_TRUST_DOMAIN/$SPIRE_WORKLOAD_PATH/$TOKEN"
log "run: scripts/signd/prove.sh $CLOUD"
