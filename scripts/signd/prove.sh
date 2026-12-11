#!/usr/bin/env bash
# prove.sh <aws|gcp|azure> [--token <value>] [--path <path>] [--revoked]
#
# Show that the workload identity on the VM has its root in signd and in the
# VM's vTPM. The script:
#
#   1. gets the sample workload's X.509-SVID from the SPIRE Agent on the VM;
#   2. gets your team's SPIRE root from signd, on THIS machine, and does
#      `openssl verify` on the chain: SVID → SPIRE Server CA → signd root;
#   3. reads the record of the SPIRE Server's CA from signd's transparency log
#      (kind `spire-ca`), and reads there that the CA key was attested by the TPM;
#   4. asks signd, from the VM, to sign a CA for a SOFTWARE key. signd must
#      refuse;
#   5. when VMs in other clouds also run SPIRE: verifies each SVID with the
#      other server's bundle. All servers chain to one signd root, thus no
#      federation is necessary.
#
#   --token <value>   register the sample workload as
#                     spiffe://<trust domain>/<path>/<value> before the proof
#   --path <path>     the path part (default: SPIRE_WORKLOAD_PATH, or "demo")
#   --revoked         run AFTER you revoke the VM in signd: the next CA request
#                     and the agent's next attestation must both fail
#
# The certificate chain (SVID, then the SPIRE Server CA) goes to stdout in PEM.
# All other text goes to stderr.
#
# Prereqs:
#   export SIGND_URL=https://<cell>
#   export SIGND_TEAM=<your-team-slug>
#   export SPIRE_TRUST_DOMAIN=<the trust domain you set in signd>
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/lib.sh"

USAGE="usage: prove.sh <aws|gcp|azure> [--token <value>] [--path <path>] [--revoked]"
CLOUD="${1:?$USAGE}"
shift
TOKEN="" REVOKED=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --token)   TOKEN="${2:?--token needs a value}"; shift 2 ;;
    --path)    SPIRE_WORKLOAD_PATH="${2:?--path needs a value}"; shift 2 ;;
    --revoked) REVOKED=1; shift ;;
    *) die "$USAGE" ;;
  esac
done
signd_require SIGND_URL SIGND_TEAM SPIRE_TRUST_DOMAIN
signd_check_config
signd_check_segment "the path" "$SPIRE_WORKLOAD_PATH"
[[ -z "$TOKEN" ]] || signd_check_segment "the token" "$TOKEN"
TD="$SPIRE_TRUST_DOMAIN"

fail=0
pass() { printf '  ✅ %s\n' "$*" >&2; }
bad()  { printf '  ❌ %s\n' "$*" >&2; fail=1; }
step() { printf '── %s ──\n' "$*" >&2; }
field() { sed -n "s/^$2=//p" "$1" | head -1; }

signd_vm "$CLOUD" || die "no $CLOUD VM found (run scripts/provision.sh $CLOUD)"
THIS_VM="$VM"

# ---- --revoked: the VM must now be shut out ----------------------------------
if [[ "$REVOKED" == 1 ]]; then
  step "revoked: the next CA request and the next attestation must fail"
  OUT="$({ remote_prelude; cat <<'REMOTE'
STARTED="$(date -u '+%Y-%m-%d %H:%M:%S')"
rc=0
"$SPIRE/bin/spire-server" localauthority x509 prepare -socketPath "$SERVER_SOCK" >/dev/null 2>&1 || rc=$?
echo "PREPARE_RC=$rc"
echo "PREPARE_LINE=$(wait_log spire-server "$STARTED" 'X509 CA prepared|Failed to prepare X.509 authority' 30)"
# Stop first, then take the time: the old agent's shutdown must not count.
systemctl stop spire-agent 2>/dev/null || true
systemctl reset-failed spire-agent 2>/dev/null || true
sleep 1
STARTED="$(date -u '+%Y-%m-%d %H:%M:%S')"
systemctl start spire-agent || true
echo "AGENT_LINE=$(wait_log spire-agent "$STARTED" 'Node attestation was successful|node attestation failed' 60)"
REMOTE
  } | remote_root "$THIS_VM" | tr -d '\r')"
  tmp="$(signd_state "$CLOUD" revoked)"; printf '%s\n' "$OUT" >"$tmp"
  line="$(field "$tmp" PREPARE_LINE)"
  if grep -q 'self_signed=false' <<<"$line"; then
    bad "signd signed a new CA for a revoked VM: $line"
  elif [[ "$line" == *"(403 "* ]]; then
    pass "signd refused the next CA request: $(sed -E 's/.*(signd: [^"]*\(403 [^)]*\)).*/\1/' <<<"$line")"
  elif [[ "$(field "$tmp" PREPARE_RC)" != 0 || -n "$line" ]]; then
    bad "the CA request failed, but not from a refusal by signd: ${line:-spire-server prepare failed}"
  else
    bad "no answer to the CA request in 30 s (see: journalctl -u spire-server)"
  fi
  line="$(field "$tmp" AGENT_LINE)"
  if grep -q 'Node attestation was successful' <<<"$line"; then
    bad "a revoked VM attested as a SPIRE node"
  elif [[ "$line" == *"(403 "* ]]; then
    pass "signd refused the agent's attestation: $(sed -E 's/.*(signd: [^"]*\(403 [^)]*\)).*/\1/' <<<"$line")"
  elif [[ -n "$line" ]]; then
    bad "the attestation failed, but not from a refusal by signd: $line"
  else
    bad "no answer to the attestation in 60 s (see: journalctl -u spire-agent)"
  fi
  echo >&2
  if [[ "$fail" -eq 0 ]]; then
    echo "RESULT ($CLOUD): the revoked VM cannot get a CA and cannot attest." >&2
  else
    echo "RESULT ($CLOUD): incomplete — see ❌ above." >&2
  fi
  exit "$fail"
fi

# ---- get an SVID (and facts about the VM) from one cloud's VM ----------------
# fetch_svid <cloud> <admin@ip> <path> <token> <software-key test: 1|0>
# Writes .signd/<cloud>.info, .svid.pem (SVID + SPIRE CA) and .bundle.pem.
fetch_svid() {
  local cloud="$1" vm="$2" raw
  raw="$(signd_state "$cloud" fetch)"
  { remote_prelude; cat <<'REMOTE'
[[ -n "$WANT_TOKEN" ]] && ensure_entry "$TD" "$WANT_PATH" "$WANT_TOKEN"
want=""
[[ -n "$WANT_TOKEN" ]] && want="URI:spiffe://$TD/$WANT_PATH/$WANT_TOKEN"

d="$(mktemp -d)"
chown "$WORKLOAD_USER" "$d"
ok=0
for _ in $(seq 1 30); do
  rm -f "$d"/*
  if runuser -u "$WORKLOAD_USER" -- "$SPIRE/bin/spire-agent" api fetch x509 \
       -socketPath "$AGENT_SOCK" -write "$d" >/dev/null 2>&1 && [[ -s "$d/svid.0.pem" ]]; then
    san="$(openssl x509 -in "$d/svid.0.pem" -noout -ext subjectAltName 2>/dev/null | grep -o 'URI:[^,[:space:]]*' | head -1)"
    if [[ -z "$want" || "$san" == "$want" ]]; then ok=1; break; fi
  fi
  sleep 2
done
# The workload's private key is not part of the proof.
[[ -e "$d/svid.0.key" ]] && shred -u "$d/svid.0.key"

echo "@@INFO"
echo "DEVICE_ID=$(device_id)"
echo "SERVER_ACTIVE=$(systemctl is-active spire-server 2>/dev/null || true)"
echo "AGENT_ACTIVE=$(systemctl is-active spire-agent 2>/dev/null || true)"
echo "SIGND_AGENT_ACTIVE=$(systemctl is-active signd-agent 2>/dev/null || true)"
echo "KEY_MANAGER=$(sed -n 's/^ *KeyManager "\([a-z_]*\)".*/\1/p' /etc/spire/server.conf 2>/dev/null | head -1)"
echo "CA_KEY_TYPE=$(sed -n 's/^ *ca_key_type = "\(.*\)"/\1/p' /etc/spire/server.conf 2>/dev/null | head -1)"
# Private key files in the SPIRE Server's data directory. With the CA key in
# the vTPM there are none.
echo "KEY_FILES=$( { grep -rlE 'PRIVATE KEY|"PrivateKey"' /var/lib/spire/server 2>/dev/null; ls /var/lib/spire/server/keys.json 2>/dev/null; } | sort -u | wc -l)"
cert=/var/lib/signd-agent/device-certificate.pem
if openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1; then
  echo "DEVICE_CERT=valid until $(openssl x509 -in "$cert" -noout -enddate | cut -d= -f2)"
else
  echo "DEVICE_CERT="
fi
echo "SVID_OK=$ok"

# Ask signd, through signd-agent, to sign a CA for a key made in software. With
# the CA key on disk the test has no purpose: signd must accept software keys.
if [[ "$SOFT_KEY_TEST" == 1 ]] && grep -q 'KeyManager "signd"' /etc/spire/server.conf 2>/dev/null; then
  t="$(mktemp -d)"
  openssl ecparam -name prime256v1 -genkey -noout -out "$t/k.pem" 2>/dev/null
  openssl req -new -key "$t/k.pem" -subj "/O=SPIFFE" -addext "subjectAltName=URI:spiffe://$TD" \
    -outform DER -out "$t/csr.der" 2>/dev/null
  shred -u "$t/k.pem"
  printf '{"csr":"%s","ttl_seconds":300}' "$(base64 -w0 "$t/csr.der")" >"$t/req.json"
  chmod 0755 "$t" && chmod 0644 "$t/req.json"
  out="$(runuser -u spire -- curl -s -w '\n%{http_code}' -X POST --unix-socket "$SIGND_SOCK" \
           -H 'Content-Type: application/json' --data @"$t/req.json" \
           http://signd-agent/v1/spire/mint-ca 2>&1 || true)"
  rm -rf "$t"
  echo "SOFT_KEY_HTTP=$(tail -1 <<<"$out")"
  err="$(sed '$d' <<<"$out" | jq -r '.error // .detail // empty' 2>/dev/null | tr '\n' ' ')"
  # signd's own refusal ends with "(403 <problem type>/forbidden)". Examine the
  # full text here: the copy that goes back is cut short.
  refused=0
  [[ "$err" == *"(403 "* && "$err" == *"problems/forbidden"* ]] && refused=1
  echo "SOFT_KEY_REFUSED=$refused"
  echo "SOFT_KEY_DETAIL=$(cut -c1-300 <<<"$err")"
fi

echo "@@SVID"
[[ "$ok" == 1 ]] && cat "$d/svid.0.pem"
echo "@@BUNDLE"
[[ "$ok" == 1 ]] && cat "$d/bundle.0.pem"
echo "@@END"
rm -rf "$d"
REMOTE
  } | remote_root "$vm" TD="$TD" WANT_PATH="$3" WANT_TOKEN="$4" SOFT_KEY_TEST="$5" | tr -d '\r' >"$raw"
  awk '/^@@/{s=$0; next} s=="@@INFO"'   "$raw" >"$(signd_state "$cloud" info)"
  awk '/^@@/{s=$0; next} s=="@@SVID"'   "$raw" >"$(signd_state "$cloud" svid.pem)"
  awk '/^@@/{s=$0; next} s=="@@BUNDLE"' "$raw" >"$(signd_state "$cloud" bundle.pem)"
  rm -f "$raw"
  [[ "$(field "$(signd_state "$cloud" info)" SVID_OK)" == 1 ]]
}

# nth_cert <file> <n>: certificate number n of a PEM file.
nth_cert() { awk -v want="$2" '/-----BEGIN CERTIFICATE-----/{n++} n==want' "$1"; }
# rest_certs <file>: all certificates after the first.
rest_certs() { awk '/-----BEGIN CERTIFICATE-----/{n++} n>=2' "$1"; }
cert_sha256() { openssl x509 -in "$1" -outform DER | openssl dgst -sha256 -r | cut -d' ' -f1; }

# verify_chain <svid.pem> <root.pem>: SVID → intermediates → root.
verify_chain() {
  local leaf inter rc=0
  leaf="$(mktemp)"; inter="$(mktemp)"
  nth_cert "$1" 1 >"$leaf"; rest_certs "$1" >"$inter"
  openssl verify -x509_strict -CAfile "$2" -untrusted "$inter" "$leaf" >/dev/null 2>&1 || rc=$?
  rm -f "$leaf" "$inter"
  return "$rc"
}

# ---- 1. the VM and its SVID --------------------------------------------------
step "the VM: an enrolled device that runs SPIRE"
SOFT=1
if ! fetch_svid "$CLOUD" "$THIS_VM" "$SPIRE_WORKLOAD_PATH" "$TOKEN" "$SOFT"; then
  bad "the sample workload got no SVID from the SPIRE Agent (see: journalctl -u spire-agent)"
  echo "RESULT ($CLOUD): incomplete — see ❌ above." >&2
  exit 1
fi
INFO="$(signd_state "$CLOUD" info)"
SVID="$(signd_state "$CLOUD" svid.pem)"
BUNDLE="$(signd_state "$CLOUD" bundle.pem)"
DEVICE_ID="$(field "$INFO" DEVICE_ID)"
if [[ -n "$(field "$INFO" DEVICE_CERT)" ]]; then
  pass "device $DEVICE_ID; device certificate $(field "$INFO" DEVICE_CERT)"
else
  bad "device $DEVICE_ID has no valid device certificate (see: sudo signd-agent status)"
fi

# ---- 2. the chain, against the root that signd publishes ---------------------
step "the SVID chains to your team's SPIRE root in signd"
ROOT="$(signd_state signd root.pem)"
curl -fsS -o "$ROOT" "$SIGND_URL/v1/orgs/$SIGND_TEAM/spire-bundle" \
  || die "could not get the team's SPIRE root from $SIGND_URL"
LEAF="$(mktemp)"; CA="$(mktemp)"
trap 'rm -f "$LEAF" "$CA"' EXIT
nth_cert "$SVID" 1 >"$LEAF"; nth_cert "$SVID" 2 >"$CA"
SPIFFE_ID="$(openssl x509 -in "$LEAF" -noout -ext subjectAltName 2>/dev/null | grep -o 'spiffe://[^,[:space:]]*' | head -1)"
if [[ -n "$TOKEN" && "$SPIFFE_ID" != "spiffe://$TD/$SPIRE_WORKLOAD_PATH/$TOKEN" ]]; then
  bad "the SVID is for $SPIFFE_ID, not spiffe://$TD/$SPIRE_WORKLOAD_PATH/$TOKEN"
elif [[ "$SPIFFE_ID" == "spiffe://$TD/"* ]]; then
  pass "SPIFFE ID: $SPIFFE_ID"
else
  bad "the SVID is not in the trust domain $TD: ${SPIFFE_ID:-no SPIFFE ID}"
fi
if [[ ! -s "$CA" ]]; then
  bad "the SVID has no SPIRE Server CA in its chain"
elif verify_chain "$SVID" "$ROOT"; then
  pass "openssl verify -x509_strict: SVID → SPIRE Server CA → signd root"
else
  bad "the chain does not verify against the root from $SIGND_URL"
fi
if [[ "$(cert_sha256 "$BUNDLE" 2>/dev/null)" == "$(cert_sha256 "$ROOT")" ]]; then
  pass "the SPIRE Server's bundle is the signd root, byte for byte"
else
  bad "the SPIRE Server's bundle is not the signd root"
fi
{
  echo "  chain:"
  for f in "$LEAF" "$CA" "$ROOT"; do
    [[ -s "$f" ]] && openssl x509 -in "$f" -noout -subject -issuer -enddate 2>/dev/null | sed 's/^/    /'
  done
} >&2

# ---- 3. the SPIRE Server's CA: logged by signd, key in the vTPM --------------
step "the SPIRE Server's CA key is in the vTPM"
KM="$(field "$INFO" KEY_MANAGER)"
KEY_TYPE="$(field "$INFO" CA_KEY_TYPE)"
if [[ "$KM" == signd && "$(field "$INFO" KEY_FILES)" == 0 ]]; then
  pass "KeyManager \"signd\" ($KEY_TYPE): no CA key file in the SPIRE Server's data directory"
else
  bad "KeyManager \"$KM\": the CA key is a file on the VM, not a key in the vTPM"
fi
RECORD=""
if [[ -s "$CA" ]]; then
  LOG_ID="$(curl -fsS "$SIGND_URL/v1/log" | jq -r '.cloud // empty' | tr -d '\r')"
  HASH="$(cert_sha256 "$CA")"
  # signd signs a checkpoint every 30 seconds; a new record can need a retry.
  for _ in $(seq 1 12); do
    RECORD="$(curl -fsS "$SIGND_URL/v1/log/$LOG_ID/proof?cert_sha256=$HASH" 2>/dev/null | tr -d '\r' || true)"
    [[ -n "$RECORD" ]] && break
    sleep 10
  done
fi
if [[ -z "$RECORD" ]]; then
  bad "the SPIRE Server's CA is not in signd's transparency log"
elif [[ "$(jq -r '.record.kind // empty' <<<"$RECORD")" == "spire-ca" ]]; then
  pass "in signd's transparency log: kind spire-ca, entry $(jq -r '.seq' <<<"$RECORD") of $(jq -r '.tree_size' <<<"$RECORD")"
  # The record's attestation is empty for a key that signd could not connect to
  # a TPM. For a key that the device's TPM certified it is "tpm-ek-certify".
  ATTESTATION="$(jq -r '.record.attestation // empty' <<<"$RECORD")"
  if [[ "$ATTESTATION" == "tpm-ek-certify" ]]; then
    pass "the log record says: the CA key was attested by this VM's TPM ($ATTESTATION)"
  else
    bad "the log record does not say that the CA key was attested by the TPM (attestation: '${ATTESTATION:-none}')"
  fi
else
  bad "the log record for the CA has kind '$(jq -r '.record.kind // empty' <<<"$RECORD")', not spire-ca"
fi

# ---- 4. a software key gets no CA --------------------------------------------
step "signd refuses a CA for a key that is not in this VM's TPM"
CODE="$(field "$INFO" SOFT_KEY_HTTP)"
DETAIL="$(field "$INFO" SOFT_KEY_DETAIL)"
# signd-agent answers 502 when signd itself refused the request, with signd's
# answer in the body. A 502 for a different cause (signd not reachable) is not
# a refusal, thus the answer must also carry signd's 403 and its problem type.
case "$CODE" in
  502) if [[ "$(field "$INFO" SOFT_KEY_REFUSED)" == 1 ]]; then
         pass "refused by signd: $DETAIL"
       else
         bad "signd-agent could not get an answer from signd (HTTP 502): $DETAIL"
       fi ;;
  200) bad "signd SIGNED a CA for a software key. Set the team to require an attested CA key." ;;
  "")  bad "not tested: the SPIRE Server's CA key is itself a software key" ;;
  *)   bad "unexpected answer (HTTP ${CODE:-none}): $DETAIL" ;;
esac

# ---- 5. cross-cloud ----------------------------------------------------------
step "cross-cloud: one signd root, no federation"
others=0
for other in aws gcp azure; do
  [[ "$other" == "$CLOUD" ]] && continue
  signd_vm "$other" 2>/dev/null || continue
  ssh_admin "$VM" true 2>/dev/null || continue
  if ! fetch_svid "$other" "$VM" "" "" 0 2>/dev/null; then
    echo "  (skipped $other: its VM is up, but it gave no SVID)" >&2
    continue
  fi
  others=$((others + 1))
  O_SVID="$(signd_state "$other" svid.pem)"; O_BUNDLE="$(signd_state "$other" bundle.pem)"
  if verify_chain "$O_SVID" "$BUNDLE"; then
    pass "an SVID from the $other server verifies with the $CLOUD server's bundle"
  else
    bad "an SVID from the $other server does NOT verify with the $CLOUD server's bundle"
  fi
  if verify_chain "$SVID" "$O_BUNDLE"; then
    pass "an SVID from the $CLOUD server verifies with the $other server's bundle"
  else
    bad "an SVID from the $CLOUD server does NOT verify with the $other server's bundle"
  fi
done
[[ "$others" -gt 0 ]] || echo "  (no other cloud runs SPIRE now; run this again when one does)" >&2

echo >&2
if [[ "$fail" -eq 0 ]]; then
  echo "RESULT ($CLOUD): $SPIFFE_ID chains to your signd root, and the SPIRE Server's CA key is in the vTPM." >&2
else
  echo "RESULT ($CLOUD): incomplete — see ❌ above." >&2
fi
# The chain, in PEM: the SVID, then the SPIRE Server's CA.
cat "$SVID"
exit "$fail"
