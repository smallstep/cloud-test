#!/usr/bin/env bash
# ek-fingerprint.sh <aws|gcp|azure> — print signd's fingerprint of the VM's vTPM
# endorsement key (EK): one line that starts with "SHA256:".
#
# You bind a signd pairing token to this fingerprint. Then only this VM can use
# the token.
#
#   AWS   → the EK comes from the EC2 API   (ec2:GetInstanceTpmEkPub)
#   GCP   → the EK comes from the GCE API   (get-shielded-identity)
#   Azure → Azure has no API for the EK. The script reads it ON THE VM. Thus the
#           fingerprint is what the VM reported, not what Azure knows.
#
# The fingerprint goes to stdout. All other text goes to stderr.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/lib.sh"

CLOUD="${1:?usage: ek-fingerprint.sh <aws|gcp|azure>}"
iac_dir "$CLOUD" >/dev/null
signd_vm "$CLOUD" || die "no $CLOUD VM found (run scripts/provision.sh $CLOUD)"
PEM="$(signd_state "$CLOUD" ek.pem)"

case "$CLOUD" in
  aws)
    id="$(signd_output aws instance_id)"
    region="$(signd_output aws region 2>/dev/null || true)"
    region="${region:-${TF_VAR_region:-us-east-1}}"
    log "reading the EK of $id from the EC2 API ($region)"
    # Through a file, not a pipe: some OpenSSL builds cannot read a DER key
    # from a pipe.
    aws ec2 get-instance-tpm-ek-pub --region "$region" --instance-id "$id" \
        --key-type rsa-2048 --key-format der --query KeyValue --output text \
      | tr -d '\r\n' | openssl base64 -d -A -out "$PEM.der"
    openssl pkey -pubin -inform DER -in "$PEM.der" -out "$PEM"
    rm -f "$PEM.der"
    ;;
  gcp)
    name="$(signd_output gcp instance_name)"
    zone="$(signd_output gcp zone 2>/dev/null || true)"
    zone="${zone:-${TF_VAR_zone:-us-central1-a}}"
    project="$(signd_output gcp project_id 2>/dev/null || true)"
    project="${project:-${TF_VAR_project_id:-}}"
    [[ -n "$project" ]] || die "export TF_VAR_project_id=<your GCP project>"
    log "reading the EK of $name from the GCE API ($project, $zone)"
    gcloud compute instances get-shielded-identity "$name" \
        --zone "$zone" --project "$project" --format=json \
      | jq -r '.encryptionKey.ekPub' | tr -d '\r' >"$PEM"
    ;;
  azure)
    wait_for_ssh "$VM"
    warn "Azure has no API for the EK. The script reads the EK on the VM."
    warn "The fingerprint is what the VM reported. See docs/signd-spire.md."
    remote_root "$VM" <<'REMOTE' | tr -d '\r' >"$PEM"
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
command -v tpm2_readpublic >/dev/null 2>&1 \
  || { apt-get update -qq >/dev/null && apt-get install -y -qq tpm2-tools >/dev/null; }
out="$(mktemp)"
# 0x81010001 is the usual persistent handle of the RSA EK.
TPM2TOOLS_TCTI=device:/dev/tpmrm0 tpm2_readpublic -c 0x81010001 -f pem -o "$out" >/dev/null
cat "$out"
rm -f "$out"
REMOTE
    ;;
  *) die "unknown cloud '$CLOUD' (expected: aws | gcp | azure)" ;;
esac

grep -q 'BEGIN PUBLIC KEY' "$PEM" || die "could not read the EK public key for $CLOUD"
FP="$(signd_ek_fingerprint "$PEM")"
[[ "$FP" =~ ^SHA256:[A-Za-z0-9+/]{43}=$ ]] || die "the EK is not an RSA key that signd can fingerprint"
printf '%s\n' "$FP" >"$(signd_state "$CLOUD" ek-fingerprint)"
log "vTPM fingerprint for $CLOUD (bind the pairing token to this value):"
printf '%s\n' "$FP"
