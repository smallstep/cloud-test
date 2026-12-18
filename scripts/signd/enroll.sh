#!/usr/bin/env bash
# enroll.sh <aws|gcp|azure> — enroll the VM into your signd team by its vTPM.
#
# On the VM, this script:
#   1. installs tpm-udev, so that /dev/tpmrm0 belongs to the tss group;
#   2. installs signd-agent from its .deb. This machine first checks the
#      signature on SHA256SUMS of the release with the release key in this
#      repository. The VM then checks the SHA-256 of the .deb;
#   3. runs `signd-agent enroll-host` with your pairing token. The token is in
#      a file on a tmpfs (/run) on the VM, for this step only;
#   4. gets the device certificate (`signd-agent host certificate`). The private
#      key of this certificate is made in the vTPM and stays there.
#
# The device ID goes to stdout. You put it in `server_device_ids` when you set
# the SPIRE trust domain for your team.
#
# Prereqs:
#   export SIGND_URL=https://<cell>
#   export SIGND_TEAM=<your-team-slug>
#   export SIGND_PAIRING_TOKEN_FILE=<file with one pairing token>
#     Make the token in signd for the fingerprint that ek-fingerprint.sh prints.
#     A token works one time, for one hour at most.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/lib.sh"

CLOUD="${1:?usage: enroll.sh <aws|gcp|azure>}"
signd_require SIGND_URL SIGND_TEAM
signd_check_config
signd_require_release

signd_vm "$CLOUD" || die "no $CLOUD VM found (run scripts/provision.sh $CLOUD)"
wait_for_ssh "$VM"

ENROLLED="$(remote_root "$VM" <<'REMOTE' | tr -d '\r'
jq -r '.device_id // empty' /var/lib/signd-agent/host.json 2>/dev/null || true
REMOTE
)"

if [[ -z "$ENROLLED" ]]; then
  signd_require SIGND_PAIRING_TOKEN_FILE
  [[ -s "$SIGND_PAIRING_TOKEN_FILE" ]] || die "SIGND_PAIRING_TOKEN_FILE not found or empty: $SIGND_PAIRING_TOKEN_FILE"
else
  log "$VM is already enrolled as device $ENROLLED; the pairing token is not used"
fi

DEB="signd-agent_${SIGND_RELEASE_VERSION}_amd64.deb"
DEB_URL=""
DEB_SHA256=""
if [[ -n "$SIGND_DEV_BIN_DIR" ]]; then
  [[ -s "$SIGND_DEV_BIN_DIR/signd-agent.deb" ]] || die "SIGND_DEV_BIN_DIR has no signd-agent.deb"
  warn "development build: uploading $SIGND_DEV_BIN_DIR/signd-agent.deb (no signature check, no hash)"
  scp_admin "$SIGND_DEV_BIN_DIR/signd-agent.deb" "$VM:/tmp/signd-agent.deb"
else
  # The hash comes from SHA256SUMS only after its signature is good.
  signd_release_verify
  DEB_SHA256="$(signd_release_sha256 "$DEB" "$SIGND_AGENT_DEB_SHA256")"
  DEB_URL="$(signd_release_url "$DEB")"
fi

# The pairing token goes to a file on /run, which is a tmpfs: the token is in
# the memory of the VM and not on its disk. (To overwrite a file does not
# reliably remove its data from a cloud disk.) Only root can read the file. The
# script on the VM removes it when it stops, with or without an error. If that
# script does not start, this script removes the file.
TOKEN_FILE=/run/signd-pairing-token
TOKEN_ON_VM=0
remove_token() {
  [[ "$TOKEN_ON_VM" == 1 ]] || return 0
  ssh_admin "$VM" "sudo rm -f $TOKEN_FILE" 2>/dev/null \
    || warn "could not remove $TOKEN_FILE on $VM. Remove it: the token stays there until the VM starts again."
}
trap remove_token EXIT
if [[ -z "$ENROLLED" ]]; then
  log "uploading the pairing token → $VM (root only, in memory; removed after use)"
  TOKEN_ON_VM=1
  ssh_admin "$VM" "sudo sh -c '[ \"\$(stat -f -c %T /run)\" = tmpfs ] || { echo \"/run is not a tmpfs: the token is not uploaded\" >&2; exit 1; }; umask 077; tr -d \"\\r\\n\" > $TOKEN_FILE'" <"$SIGND_PAIRING_TOKEN_FILE"
fi

log "installing signd-agent on $VM and enrolling into the team '$SIGND_TEAM'"
OUT="$({ remote_prelude; cat <<'REMOTE'
trap 'rm -f "$TOKEN_FILE"' EXIT
apt-get update -qq >/dev/null
apt-get install -y -qq tpm-udev curl ca-certificates jq >/dev/null
# Stock Ubuntu cloud images give /dev/tpmrm0 to root only. tpm-udev gives it to
# the tss group, which the signd-agent service is a member of.
udevadm trigger --subsystem-match=tpmrm --action=change || true
udevadm settle || true
[[ -c /dev/tpmrm0 ]] || fail "this VM has no TPM (/dev/tpmrm0 is absent)"

if ! dpkg -s signd-agent >/dev/null 2>&1; then
  work="$(mktemp -d)"
  if [[ -n "$DEB_URL" ]]; then
    curl -fsSL -o "$work/signd-agent.deb" "$DEB_URL"
    echo "$DEB_SHA256  $work/signd-agent.deb" | sha256sum -c - >/dev/null \
      || fail "the signd-agent package does not have the SHA-256 from the signed SHA256SUMS"
  else
    mv /tmp/signd-agent.deb "$work/signd-agent.deb"
  fi
  chmod 0755 "$work" && chmod 0644 "$work/signd-agent.deb"
  apt-get install -y -qq "$work/signd-agent.deb" >/dev/null
  rm -rf "$work"
fi
systemctl is-active --quiet signd-agent || fail "the signd-agent service is not active (see: journalctl -u signd-agent)"

if [[ -z "$(device_id)" ]]; then
  [[ -s "$TOKEN_FILE" ]] || fail "no pairing token on the VM"
  signd-agent enroll-host --server "$SIGND_URL" --tenant "$SIGND_TEAM" \
    --pairing-token-file "$TOKEN_FILE" >&2
fi
rm -f "$TOKEN_FILE"

# The device certificate: 24 hours. The service renews it from now on.
signd-agent host certificate >&2

echo "DEVICE_ID=$(device_id)"
echo "EK_FINGERPRINT=$(jq -r '.ek_fingerprint // empty' "$HOST_JSON")"
echo "HOSTNAME=$(hostname -f 2>/dev/null || hostname)"
REMOTE
} | remote_root "$VM" SIGND_URL="$SIGND_URL" SIGND_TEAM="$SIGND_TEAM" \
      DEB_URL="$DEB_URL" DEB_SHA256="$DEB_SHA256" TOKEN_FILE="$TOKEN_FILE" | tr -d '\r')"
# The script on the VM removed the token file when it stopped.
TOKEN_ON_VM=0

DEVICE_ID="$(sed -n 's/^DEVICE_ID=//p' <<<"$OUT")"
EK_FP="$(sed -n 's/^EK_FINGERPRINT=//p' <<<"$OUT")"
[[ -n "$DEVICE_ID" ]] || die "enrollment did not give a device ID"
printf '%s\n' "$DEVICE_ID" >"$(signd_state "$CLOUD" device-id)"

# The fingerprint that the VM reports must be the one from the cloud API.
WANT_FILE="$(signd_state "$CLOUD" ek-fingerprint)"
if [[ -n "$EK_FP" && -s "$WANT_FILE" ]]; then
  if [[ "$EK_FP" == "$(cat "$WANT_FILE")" ]]; then
    log "the VM's EK fingerprint is the same as the one from ek-fingerprint.sh"
  else
    die "EK fingerprint mismatch: the VM reports $EK_FP, ek-fingerprint.sh gave $(cat "$WANT_FILE")"
  fi
fi

log "enrolled: $CLOUD VM is device $DEVICE_ID in the team '$SIGND_TEAM'"
cat >&2 <<EOF

  Next:
    In signd, put this device ID in the team's SPIRE servers (server_device_ids).
    scripts/signd/setup-spire.sh $CLOUD
EOF
printf '%s\n' "$DEVICE_ID"
