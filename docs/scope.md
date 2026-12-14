# Scope

The repository has two paths. The two paths use the same three VMs.

## In scope, SSH path: two functions, three clouds

1. **ACME Device Attestation (`device-attest-01`)** — Enroll the cloud vTPM of
   each VM into Smallstep. Then the VM holds a hardware-attested device
   identity. The private key of this identity stays in the TPM.
2. **SSH device identity** — Permit `operator` login only with a
   hardware-attested Smallstep SSH certificate. Show that the server refuses
   access without this certificate.

The project uses three vTPM surfaces, with one VM for each surface:

- **AWS** NitroTPM
- **GCP** Shielded VM
- **Azure** Trusted Launch (Gen2 + vTPM + Secure Boot)

## In scope, signd path: a hardware-bound SPIRE Server

1. **Enrollment by vTPM** — Enroll each VM into a signd team with a pairing
   token for the EK of its vTPM. The VM shows in the device inventory of the
   team as a server.
2. **SPIRE with signd as the trust root** — Run a stock SPIRE Server and SPIRE
   Agent on each VM. signd signs the CA of the SPIRE Server. The key of that CA
   stays in the vTPM, and the VM proves this to signd with a TPM key
   attestation.
3. **Workload identity (SPIFFE)** — Give a sample workload an X.509-SVID that
   chains to the SPIRE root of the team.

Refer to [signd-spire.md](signd-spire.md).

## Success criteria

- **Three VMs operate**, one for each cloud. Each VM has an attested vTPM
  device identity.
- **SSH device identity is the only access path.** You can log in to
  `operator@<vm>` with a hardware SSH certificate. You cannot log in without
  one. The script [`scripts/prove.sh`](../scripts/prove.sh) shows this on all
  three VMs. The script does a positive test and a negative test.
- **signd path:** the SVID of the sample workload verifies against the SPIRE
  root that signd publishes for the team. The CA of the SPIRE Server is in the
  transparency log of signd, and its key is in the vTPM. signd refuses a CA for
  a software key. An SVID from the server in one cloud verifies with the
  bundle of the server in a different cloud. The script
  [`scripts/signd/prove.sh`](../scripts/signd/prove.sh) shows this.

## Out of scope

We keep these items out. Thus the repository shows one clear story:

- **mTLS / HTTPS / REST** access (client-certificate gateways).
- **MCP** or other application-layer bridges.
- **Workload identity** on the SSH path, and OIDC on the two paths. SPIFFE
  X.509-SVIDs are in scope for the signd path only.
- On the signd path: production hardening (high-availability SPIRE, an
  external datastore), SPIRE Agent keys in the TPM, federation, and JWT-SVIDs.
- **Confidential computing** (SEV-SNP / TDX) as an identity root, and the EK
  lifecycle tests (reboot, stop-start, and redeploy).
- **Post-quantum** cryptography.

These items are for different documents.

## Notes

- **The hardware SSH certificate is the access control.** Port 22 is open by
  design. Thus you can show the refused login from each location. Network
  limits (a `/32` rule, a bastion) are an optional layer. They are not the
  gate.
- The admin user (`ubuntu` / `azureuser`) uses a key. This user cannot use a
  certificate. This user exists only for the initial configuration of the VM
  and `sshd`.
- This repository is a **reference demonstration**, not production IaC. Refer
  to the security notes in the README.
