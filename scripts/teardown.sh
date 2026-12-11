#!/usr/bin/env bash
# teardown.sh <aws|gcp|azure|all> — destroy the VM(s). Leave nothing running.
#
# AWS also removes the TPM-enabled AMI copy + its EBS snapshot (handled by the
# terraform destroy). Verify the cloud console afterward — a failed teardown is
# the only real cost risk.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/lib.sh"

destroy_one() {
  local cloud="$1"
  case "$cloud" in
    aws|gcp)
      # destroy operates from state, and ssh_public_key is only a resource input,
      # so a placeholder satisfies terraform's "variable not set" check — you don't
      # need to re-export the original key just to tear down.
      export TF_VAR_ssh_public_key="${TF_VAR_ssh_public_key:-ssh-ed25519 AAAAB3NzaC1teardown-placeholder}"
      if [[ "$cloud" == gcp ]]; then
        # project_id is provider config (not just a resource input), so it must be real.
        export TF_VAR_project_id="${TF_VAR_project_id:-$(gcloud config get-value project 2>/dev/null)}"
        [[ -n "${TF_VAR_project_id:-}" ]] || die "GCP teardown needs TF_VAR_project_id (or a gcloud default project)"
      fi
      log "terraform destroy → $cloud"
      terraform -chdir="$(iac_dir "$cloud")" destroy -auto-approve
      ;;
    azure)
      log "az group delete → $AZ_RG"
      az group delete -n "$AZ_RG" --yes ${AZ_SUB_ARGS[@]+"${AZ_SUB_ARGS[@]}"} -o none
      ;;
    *) die "unknown cloud '$cloud'" ;;
  esac
  signd_cleanup "$cloud"
  log "$cloud torn down"
}

# The signd path keeps small local files for each VM (scripts/signd/lib.sh), and
# the VM is a device in your signd team. The VM's vTPM, with the device key and
# the SPIRE Server's CA key in it, is gone with the VM. The inventory record is
# not: signd never reaches into your cloud account, so you revoke it there.
signd_cleanup() {
  local cloud="$1" dir="${SIGND_STATE_DIR:-$REPO_ROOT/.signd}" id=""
  [[ -d "$dir" ]] || return 0
  [[ -s "$dir/$cloud.device-id" ]] && id="$(cat "$dir/$cloud.device-id")"
  rm -f "$dir/$cloud".*
  # When no VM has files left, remove the directory (and the copy of the root).
  if ! ls "$dir" | grep -qv '^signd\.'; then rm -rf "$dir"; fi
  [[ -n "$id" ]] && warn "signd: the $cloud VM was device $id. Revoke it in your team's inventory (Servers), then remove it from the team's SPIRE servers (server_device_ids)."
  return 0
}

CLOUD="${1:?usage: teardown.sh <aws|gcp|azure|all>}"
if [[ "$CLOUD" == "all" ]]; then
  for c in aws gcp azure; do destroy_one "$c" || warn "teardown failed for $c — CHECK THE CONSOLE"; done
else
  destroy_one "$CLOUD"
fi
