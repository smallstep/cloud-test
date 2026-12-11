#!/usr/bin/env bash
# scripts/signd/lib.sh — settings and helpers for the signd path.
# Sourced by ek-fingerprint.sh / enroll.sh / setup-spire.sh / prove.sh.
#
# Configuration comes from the environment, like the SaaS path:
#   SIGND_URL                 the signd cell, e.g. https://fr.signd.smallstep.com
#   SIGND_TEAM                your team's slug
#   SIGND_PAIRING_TOKEN_FILE  a file that holds one pairing token (enroll.sh only)
#   SPIRE_TRUST_DOMAIN        the trust domain you set for the team in signd
#   SPIRE_VERSION             optional; the pinned default is below
set -euo pipefail
SIGND_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
source "$SIGND_HERE/../lib.sh"

# ---- Pinned versions --------------------------------------------------------
# SPIRE: a stock release from github.com/spiffe/spire. The SHA-256 is the one
# published with the release (spire-<version>-linux-amd64-musl_sha256sum.txt).
SPIRE_PINNED_VERSION="1.16.0"
SPIRE_PINNED_SHA256="7bcf5e167151a1fc58293768462b44e155ba8784214582aefa6adf18c633d1d5"
SPIRE_VERSION="${SPIRE_VERSION:-$SPIRE_PINNED_VERSION}"
SPIRE_SHA256="${SPIRE_SHA256:-}"
if [[ -z "$SPIRE_SHA256" && "$SPIRE_VERSION" == "$SPIRE_PINNED_VERSION" ]]; then
  SPIRE_SHA256="$SPIRE_PINNED_SHA256"
fi

# signd: the agent package and the SPIRE plugins, all from one signd-agent
# release. Each cell serves its releases at <cell>/dl/signd-agent/<tag>/. The
# files are signd-agent_<version>_amd64.deb and <plugin>_<version>_linux_amd64.
# The SHA-256 values pin that release: the scripts refuse a file whose hash is
# different.
SIGND_RELEASE_TAG="${SIGND_RELEASE_TAG:-}"
SIGND_RELEASE_VERSION="${SIGND_RELEASE_VERSION:-}"
SIGND_AGENT_DEB_SHA256="${SIGND_AGENT_DEB_SHA256:-}"
SIGND_UPSTREAMAUTHORITY_SHA256="${SIGND_UPSTREAMAUTHORITY_SHA256:-}"
SIGND_NODEATTESTOR_SERVER_SHA256="${SIGND_NODEATTESTOR_SERVER_SHA256:-}"
SIGND_NODEATTESTOR_AGENT_SHA256="${SIGND_NODEATTESTOR_AGENT_SHA256:-}"
SIGND_KEYMANAGER_SHA256="${SIGND_KEYMANAGER_SHA256:-}"

# Development only: a local directory with files you built yourself
# (signd-agent.deb, signd-upstreamauthority, signd-nodeattestor-server,
# signd-nodeattestor-agent, signd-keymanager). The scripts upload them in place
# of the pinned release. The files are not checked against a pinned hash.
SIGND_DEV_BIN_DIR="${SIGND_DEV_BIN_DIR:-}"

# The URL of one file of the pinned release.
signd_release_url() { printf '%s/dl/signd-agent/%s/%s' "$SIGND_URL" "$SIGND_RELEASE_TAG" "$1"; }

# Stop unless there is a pinned release or a development directory.
signd_require_release() {
  [[ -n "$SIGND_DEV_BIN_DIR" ]] && { [[ -d "$SIGND_DEV_BIN_DIR" ]] || die "SIGND_DEV_BIN_DIR is not a directory"; return 0; }
  [[ -n "$SIGND_RELEASE_TAG" && -n "$SIGND_RELEASE_VERSION" ]] \
    || die "no signd release is pinned: export SIGND_RELEASE_TAG, SIGND_RELEASE_VERSION and the SHA-256 values (see scripts/signd/lib.sh)"
}

# ---- Sample workload --------------------------------------------------------
# The sample workload gets spiffe://<trust domain>/<path>/<token>.
SPIRE_WORKLOAD_PATH="${SPIRE_WORKLOAD_PATH:-demo}"

# Where the SPIRE Server keeps its CA key:
#   tpm   in the VM's vTPM (the default, and the purpose of this path)
#   disk  a key file on the VM. For bring-up only: prove.sh reports a failure
#         for the hardware binding when the key is on disk.
SPIRE_KEY_MANAGER="${SPIRE_KEY_MANAGER:-tpm}"

# ---- Local state ------------------------------------------------------------
# Small files the scripts keep between steps: the EK public key, the device ID,
# the last SVID. Nothing here is secret. teardown.sh removes them.
SIGND_STATE_DIR="${SIGND_STATE_DIR:-$REPO_ROOT/.signd}"
signd_state() { mkdir -p "$SIGND_STATE_DIR"; printf '%s/%s.%s' "$SIGND_STATE_DIR" "$1" "$2"; }

# ---- Helpers ----------------------------------------------------------------
signd_require() {
  local v
  for v in "$@"; do
    [[ -n "${!v:-}" ]] || die "export $v (see docs/signd-spire.md)"
  done
}

# Normalize and check SIGND_URL / SIGND_TEAM / SPIRE_TRUST_DOMAIN when set.
signd_check_config() {
  if [[ -n "${SIGND_URL:-}" ]]; then
    SIGND_URL="${SIGND_URL%/}"
    [[ "$SIGND_URL" == https://* ]] || die "SIGND_URL must start with https://"
  fi
  if [[ -n "${SIGND_TEAM:-}" ]]; then
    [[ "$SIGND_TEAM" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "SIGND_TEAM is not a team slug: $SIGND_TEAM"
  fi
  if [[ -n "${SPIRE_TRUST_DOMAIN:-}" ]]; then
    [[ "$SPIRE_TRUST_DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] \
      || die "SPIRE_TRUST_DOMAIN is not a trust domain name: $SPIRE_TRUST_DOMAIN"
  fi
}

# A SPIFFE path segment: letters, digits, dot, hyphen, underscore.
signd_check_segment() {
  local what="$1" value="$2"
  [[ "$value" =~ ^[A-Za-z0-9._-]+$ && "$value" != "." && "$value" != ".." ]] \
    || die "$what must use only letters, digits, '.', '-' and '_': $value"
}

# cloud_output without the carriage return that some CLIs add on Windows.
signd_output() { cloud_output "$@" | tr -d '\r'; }

# Set VM (admin@ip) for a cloud. Returns 1 when the cloud has no VM.
signd_vm() {
  local cloud="$1" ip user
  ip="$(signd_output "$cloud" public_ip 2>/dev/null)" || return 1
  user="$(signd_output "$cloud" ssh_user 2>/dev/null)" || return 1
  [[ -n "$ip" && -n "$user" ]] || return 1
  VM="$user@$ip"
}

# remote_root <admin@ip> [VAR=value ...] — run the script on stdin as root on
# the VM, with the given variables in its environment.
remote_root() {
  local vm="$1" env="" kv
  shift
  for kv in "$@"; do env+=" $(printf '%q' "$kv")"; done
  ssh_admin "$vm" "sudo env$env bash -s"
}

# signd's fingerprint of an RSA EK public key (PEM, SubjectPublicKeyInfo):
# SHA-256 of the DER RSAPublicKey, in base64.
signd_ek_fingerprint() {
  printf 'SHA256:%s\n' "$(openssl rsa -pubin -in "$1" -RSAPublicKey_out -outform DER 2>/dev/null \
    | openssl dgst -sha256 -binary | openssl base64 -A)"
}

# The start of each remote script: paths, and helpers that the steps share.
remote_prelude() {
  cat <<'PRELUDE'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
SPIRE=/opt/spire
SERVER_SOCK=/var/lib/spire/server/api.sock
AGENT_SOCK=/var/lib/spire/agent/public/api.sock
SIGND_SOCK=/run/signd-agent/agent.sock
HOST_JSON=/var/lib/signd-agent/host.json
WORKLOAD_USER=spire-demo
say()  { printf '%s\n' "$*" >&2; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

device_id() { jq -r '.device_id // empty' "$HOST_JSON" 2>/dev/null; }

# wait_log <unit> <since> <pattern> <seconds>: print the newest journal line of
# the unit that matches the pattern, or nothing after the time is up.
wait_log() {
  local unit="$1" since="$2" pattern="$3" secs="$4" line=""
  for _ in $(seq 1 "$secs"); do
    line="$(journalctl -u "$unit" --since "$since" --no-pager -o cat 2>/dev/null | grep -E "$pattern" | tail -1 || true)"
    [[ -n "$line" ]] && break
    sleep 1
  done
  printf '%s' "$line"
}

# ensure_entry <trust domain> <path> <token>: the sample workload has exactly
# one registration entry, spiffe://<trust domain>/<path>/<token>.
ensure_entry() {
  local td="$1" want="/$2/$3" dev parent have id found=0
  dev="$(device_id)"
  [[ -n "$dev" ]] || fail "this VM is not enrolled (no device ID)"
  parent="spiffe://$td/spire/agent/signd/$dev"
  have="$("$SPIRE/bin/spire-server" entry show -socketPath "$SERVER_SOCK" \
            -selector "unix:user:$WORKLOAD_USER" -output json 2>/dev/null || echo '{}')"
  while IFS=$'\t' read -r id path; do
    [[ -n "$id" ]] || continue
    if [[ "$path" == "$want" ]]; then
      found=1
    else
      "$SPIRE/bin/spire-server" entry delete -socketPath "$SERVER_SOCK" -entryID "$id" >/dev/null
      say "removed the entry for spiffe://$td$path"
    fi
  done < <(jq -r '.entries[]? | [.id, .spiffe_id.path] | @tsv' <<<"$have")
  if [[ "$found" == 0 ]]; then
    "$SPIRE/bin/spire-server" entry create -socketPath "$SERVER_SOCK" \
      -parentID "$parent" -spiffeID "spiffe://$td$want" \
      -selector "unix:user:$WORKLOAD_USER" >/dev/null
    say "registered spiffe://$td$want for the user $WORKLOAD_USER"
  fi
}
PRELUDE
}
