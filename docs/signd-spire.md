# The signd path — a hardware-bound SPIRE Server on a cloud VM

This path uses the same three VMs as the SSH path. It gives each VM a different
job. Each VM:

1. enrolls into your **signd** team by its cloud **vTPM**. The VM then shows in
   the **Devices** inventory of the team as a server;
2. runs a **stock SPIRE Server** (a pinned release). signd is the
   **UpstreamAuthority**, thus the CA of the SPIRE Server chains to the SPIRE
   root of your team;
3. keeps the **CA key of the SPIRE Server in the same vTPM**. The VM proves this
   to signd with a TPM key attestation. A copy of the disk of the VM does not
   contain a key that can sign SVIDs.

At the end you have a SPIRE Server in your own cloud account. Its signing key
has its root in the hardware identity of the VM.

```
Your cloud account (one VM for each cloud)             Your signd team (cell)
──────────────────────────────────────────             ──────────────────────
vTPM VM
  EK ── fingerprint, read from the CLOUD API ───────►  pairing token for that EK
  signd-agent ── enroll-host (pairing token) ───────►  Devices: this VM, kind server
    device key  (vTPM)  ── device certificate (24 h) ◄── team X.509 CA
    AK          (vTPM)  ── certifies keys in this TPM
  SPIRE Server (pinned)
    KeyManager "signd"        ── CA key made IN THE vTPM, certified by the AK
    UpstreamAuthority "signd" ── CSR + key attestation + device proof ──► signd
                                                         checks: the device is active,
                                                         the CA key is attested by the
                                                         AK of THIS device; signs with
                                                         the team SPIRE root (P-384);
                                                         writes a log record (spire-ca)
    NodeAttestor "signd"
  SPIRE Agent ── NodeAttestor "signd" (device certificate + signature)
    └─ workload ── X.509-SVID  spiffe://<trust domain>/<path>/<token>
```

## Before you start

You must have these items:

- The tools from the [README](../README.md): **Terraform**, the **Azure CLI**
  with Bicep, `ssh`/`scp`, and the CLI of each cloud that you use.
- `openssl`, `jq` and `curl` on your machine.
- A **signd team** in which you are an **owner** or an **admin**.
- A **verified domain** in that team. The SPIRE trust domain must be that
  domain or a name below it.

Two steps are not script steps: the pairing token (step 2) and the SPIRE
values of the team (step 4). An owner or an admin does them in the portal of
signd. If a different person, or an assistant, runs the scripts, the run stops
at these two steps until the owner or the admin does them.

Set the configuration in the environment:

```bash
export TF_VAR_ssh_public_key="$(cat ~/.ssh/id_ed25519.pub)"
export SIGND_URL=https://<cell>                 # the signd cell of your team
export SIGND_TEAM=<your-team-slug>
export SPIRE_TRUST_DOMAIN=spire.example.com     # in your verified domain
```

The scripts install `signd-agent` and the SPIRE plugins of signd from one
release, at `<cell>/dl/signd-agent/<tag>/`. Use a release that contains the
four plugins (`signd-upstreamauthority`, `signd-nodeattestor-server`,
`signd-nodeattestor-agent`, `signd-keymanager`). Set the tag and the version of
that release:

```bash
export SIGND_RELEASE_TAG=<tag>             # for example: agent-v1.2.3
export SIGND_RELEASE_VERSION=<version>     # for example: 1.2.3
```

The cell lists its releases in `<cell>/dl/manifest.json`. This command prints
the tag and the version of the newest stable release:

```bash
curl -fsS "$SIGND_URL/dl/manifest.json" \
  | jq -r '.channels.stable.releases[0] | "\(.tag) \(.version)"'
# → agent-v1.2.3 1.2.3
```

The manifest only gives the name of a release. The scripts check the signature
of that release before they install a file from it.

The cell that serves the files also serves their hashes (`SHA256SUMS`). A hash
from the cell shows only that a file came from the cell. Thus the scripts check
the **signature of the release** before they use a hash:

- The release key of `signd-agent` signs the `SHA256SUMS` file of each release.
  The public half of that key is a file in this repository:
  [`scripts/signd/signd-agent-release.pub`](../scripts/signd/signd-agent-release.pub).
  The scripts do not download the key.
- On your machine, `enroll.sh` and `setup-spire.sh` get `SHA256SUMS` and its
  signature (`SHA256SUMS.sigstore.json`) from the cell. They check the
  signature with `openssl` and the key from this repository. They stop if the
  signature is not good.
- On the VM, the scripts refuse a file whose SHA-256 is not the value in the
  signed `SHA256SUMS`.

If signd changes its release key, replace the key file in your copy of this
repository, or set `SIGND_RELEASE_PUBKEY` to a different file. Get the new key
from a source that is not the release that you examine.

You can also give a SHA-256 of your own for a file: `SIGND_AGENT_DEB_SHA256`,
`SIGND_UPSTREAMAUTHORITY_SHA256`, `SIGND_NODEATTESTOR_SERVER_SHA256`,
`SIGND_NODEATTESTOR_AGENT_SHA256`, `SIGND_KEYMANAGER_SHA256`. A value that you
set must also be the value in the signed `SHA256SUMS`.

If you have the `.deb` and the four plugin files on your machine, set
`SIGND_DEV_BIN_DIR` to their directory. The scripts then upload those files
and do not download a release. The scripts do not check a signature or a hash
for those files.

## Steps

Do these steps for each cloud. Do **GCP** first if you use more than one cloud.

### 1. Make the VM

```bash
scripts/provision.sh gcp
```

This is the same VM as in the SSH path. No new port is open: the SPIRE Server
listens only on the loopback address of the VM.

For AWS and GCP, the VM is in `terraform/`. For Azure, `provision.sh` uses the
Bicep file in `azure/`, not Terraform. Set the resource group, and the
subscription if it is not the default of the Azure CLI:

```bash
export AZ_RG=<a new resource group>
export AZ_LOCATION=eastus2
export AZ_SUBSCRIPTION=<subscription ID>
```

To let only your address connect to port 22, set
`TF_VAR_ssh_ingress_cidr=<your IP>/32` for each cloud.

### 2. Read the fingerprint of the vTPM, and make a pairing token for it

```bash
scripts/signd/ek-fingerprint.sh gcp      # → SHA256:…
```

The script reads the endorsement key (EK) of the vTPM **from the API of the
cloud**, not from the VM. It prints the fingerprint that signd uses for a TPM.
Azure is different. Refer to [What each cloud proves](#what-each-cloud-proves).

In signd, open **Servers** and make a **pairing token** for that fingerprint.
Keep the host name empty. Save the token in a file:

```bash
export SIGND_PAIRING_TOKEN_FILE=./pairing-token.txt
```

The token operates one time, only on the TPM with that fingerprint, for one
hour at most. A token that leaks cannot enroll a different machine.

### 3. Enroll the VM

```bash
scripts/signd/enroll.sh gcp              # → the device ID
```

The script checks the signature of the release (refer to
[Before you start](#before-you-start)). It installs `signd-agent` from its
`.deb`, and `tpm-udev`. Then it does `signd-agent enroll-host` and
`signd-agent host certificate`. The script compares the fingerprint that the VM
reports with the fingerprint from step 2. It stops if they are different. It
prints the **device ID**. You can delete the token file now.

On the VM, the pairing token is in a file below `/run` for this step only.
`/run` is a tmpfs: the token is in the memory of the VM and not on its disk.
Only root can read the file. The script removes the file after the enrollment,
and also when a step fails.

### 4. Set the trust domain and the SPIRE servers of the team

In signd, as an owner or an admin, set the SPIRE values for the team. In the
portal, open **Organization**, then **SPIRE**:

1. Enter the **Trust domain**.
2. Below **SPIRE servers**, select the VM.
3. Below **CA key**, set **Require a TPM-held CA key** to on.
4. Save.

The API call for the same values is:

```http
PUT /v1/org/spire
{
  "trust_domain": "spire.example.com",
  "server_device_ids": ["<the device ID of each VM>"],
  "require_attested_ca_key": true
}
```

- signd makes the SPIRE root of the team at this time. The root is P-384. It
  is for this trust domain only, and you cannot change the trust domain later.
- `server_device_ids` lists the VMs that can get a SPIRE Server CA. Add each
  new VM to the list. Send the full list each time.
- When you revoke a device, signd keeps it in `server_device_ids`, but it
  refuses all SPIRE requests from that device. signd refuses a save of the
  list while the list contains a revoked device (`422`). Remove the revoked
  devices from the list when you send it.
- `require_attested_ca_key` tells signd to refuse a CA for a key that the TPM
  of the VM did not attest. Keep it `true`.

The root is public at `GET /v1/orgs/<team>/spire-bundle`. Before you set the
trust domain, the team has no root, and this URL gives `404`
(`this team has no SPIRE root`).

### 5. Install and start SPIRE

```bash
scripts/signd/setup-spire.sh gcp
```

On the VM, the script:

- downloads **SPIRE 1.16.0** from the official release and checks the published
  SHA-256;
- downloads the SPIRE plugins of signd and checks their SHA-256 against the
  signed `SHA256SUMS` of the release;
- gets the SPIRE root and the X.509 CA of the team from signd, and makes sure
  that the SPIRE root is for your trust domain (refer to
  [Pin the SPIRE root](#pin-the-spire-root));
- lets the `spire` user use the SPIRE operations of `signd-agent`
  (`signd-agent spire allow`);
- writes `/etc/spire/server.conf` and `/etc/spire/agent.conf`, and starts
  `spire-server` and `spire-agent` under systemd;
- waits for the SPIRE Server to get its CA from signd, and for the SPIRE Agent
  to attest. An error in the log does not stop the script if SPIRE gets over
  it. The script stops when signd refuses a request, or after 90 seconds;
- registers one entry for the sample workload (the `spire-demo` user):
  `spiffe://<trust domain>/demo/<cloud>`.

To register a different SPIFFE ID, set the path and the token before you run
the script:

```bash
export SPIRE_WORKLOAD_PATH=team-a       # default: demo
export SPIRE_WORKLOAD_TOKEN=my-value    # default: the name of the cloud
# → spiffe://<trust domain>/team-a/my-value
```

| Setting | Value |
| --- | --- |
| `UpstreamAuthority` | `signd` — signd signs the CA of the SPIRE Server |
| `KeyManager` (server) | `signd` — the CA key is made in the vTPM and stays there |
| `NodeAttestor` | `signd` — the agent attests with the device certificate of the VM |
| `ca_key_type` | `ec-p384` if the vTPM can make P-384 keys, else `ec-p256` |
| `ca_ttl` | `24h` |
| `KeyManager` (agent) | `memory` |
| Datastore | SQLite, the SPIRE default |
| Network | the server listens on `127.0.0.1:8081`; the cloud firewall does not open port 8081 |
| Directories | `/var/lib/spire` and the agent directory are `0711`; the socket directory is `0755` |
| systemd units | the two services run as the `spire` user with `NoNewPrivileges=true`, `ProtectSystem=strict`, `ProtectHome=yes`, `PrivateTmp=yes`, `ReadWritePaths=/var/lib/spire` and an empty `CapabilityBoundingSet`. They can write only below `/var/lib/spire` |

#### Pin the SPIRE root

The SPIRE Agent uses `/etc/spire/spire-bundle.pem` as its trust bundle. This
file is the root that the agent trusts when it connects to the SPIRE Server
for the first time. The script gets the file from signd over public TLS. Thus,
without a pin, the bootstrap trusts the **web PKI**: a party that can get a TLS
certificate for the name of the cell, and that is between the VM and the cell,
can give the VM a different root.

To remove that trust, pin the root:

```bash
export SPIRE_BUNDLE_SHA256=<sha256>
```

The value is the SHA-256 of the file that signd serves at
`GET /v1/orgs/<team>/spire-bundle` (the output of `sha256sum`).

- With the pin, the script refuses a root that has a different SHA-256. It does
  not install that root, and it does not start SPIRE.
- Without the pin, the script gives a warning. It also prints the SHA-256 of
  the root that it installed.
- Get the value from a source that does not use the connection of the VM. For
  example, download the root on a different network when you set the trust
  domain (step 4), and keep its SHA-256.
- The pin is for this file only. The script also gets the X.509 CA of the team
  over public TLS, and the configuration gives the UpstreamAuthority plugin a
  URL for the root (`bundle_url`). The pin does not apply to them.

### 6. Do the proof

```bash
scripts/signd/prove.sh gcp
```

The script shows these facts. A ❌ on one line makes the exit status 1.

1. The sample workload gets an **X.509-SVID** from the SPIRE Agent.
2. On **your machine**, `openssl verify -x509_strict` accepts the chain
   SVID → SPIRE Server CA → SPIRE root. The script gets the root from signd, not
   from the VM. The bundle of the SPIRE Server is the same root, byte for byte.
3. The CA of the SPIRE Server is in the **transparency log** of signd, with the
   kind `spire-ca`. The record says that the TPM attested the CA key. The data
   directory of the SPIRE Server contains no private key file.
4. From the VM, the script asks signd to sign a CA for a **software key**.
   signd **refuses**.
5. **Cross-cloud:** if a VM in a different cloud also runs SPIRE, an SVID from
   each server verifies with the bundle of the other server. All servers chain
   to one signd root. Federation is not necessary.

The certificate chain (the SVID, then the CA of the SPIRE Server) goes to
stdout in PEM:

```bash
scripts/signd/prove.sh gcp > chain.pem
```

The SVID is valid for one hour (`default_x509_svid_ttl`). If you need a chain
that is valid at a later time, run `prove.sh` again: the SPIRE Agent gives an
SVID that is valid at that time.

To put your own value into the SPIFFE ID:

```bash
scripts/signd/prove.sh gcp --token my-value                 # spiffe://<trust domain>/demo/my-value
scripts/signd/prove.sh gcp --token my-value --path team-a   # spiffe://<trust domain>/team-a/my-value
```

### 7. Remove the VMs

```bash
scripts/teardown.sh all
```

The teardown deletes each VM with its vTPM. The device key and the CA key of
the SPIRE Server go with the vTPM. The teardown also removes the local files in
`.signd/`. It prints the device ID of each VM: **revoke those devices in
signd** (Servers), then remove them from `server_device_ids` (step 4). signd
does not connect to your cloud account, thus it cannot know that a VM is gone.

You can also keep the VMs. A SPIRE Server that continues to operate is the
purpose of this path. But the VMs increase the costs of your cloud account.
Refer to [Costs](#costs).

## The three hardware bindings

| Credential | Where the key is | How signd knows |
| --- | --- | --- |
| The identity of the VM | the EK of the vTPM | The pairing token is for one EK fingerprint. You read the fingerprint from the API of the cloud, not from the VM (Azure: refer to the next section). |
| The device certificate (24 hours) | the vTPM; `signd-agent` makes the key | signd issues it only to the enrolled device. The agent renews it at half of its life. |
| The CA key of the SPIRE Server | the vTPM | The key is made in the vTPM. The attestation key (AK) of the device certifies it (`TPM2_Certify`). `signd-agent` sends that proof with the CSR. signd examines the proof with the AK that it recorded for this device at enrollment. Thus the CA key and the device key are in **one** TPM. signd refuses a CSR if it cannot connect the key to the device that sent it. |

Without the third binding, the CA key of a SPIRE Server is a file in its data
directory. A person who copies that file can make SVIDs for the trust domain
until the CA expires.

The CA keys of SPIRE are different keys from the device key. `signd-agent`
makes them for SPIRE only, and only the `spire` user can use them.

## What each cloud proves

| Cloud | vTPM | Where the EK fingerprint comes from | CA key type |
| --- | --- | --- | --- |
| **GCP** | Shielded VM | the GCE API: `gcloud compute instances get-shielded-identity` | P-384 |
| **AWS** | NitroTPM | the EC2 API: `aws ec2 get-instance-tpm-ek-pub` (needs `ec2:GetInstanceTpmEkPub`) | P-384 |
| **Azure** | Trusted Launch | **the VM**: `tpm2_readpublic -c 0x81010001` | P-384 |

- **GCP and AWS:** the cloud tells you which EK is in the vTPM of your VM.
  The pairing token is for that EK. Thus signd enrolls the vTPM that the cloud
  made for this VM, and no other machine.
- **Azure:** Azure does not publish the EK of a VM through its API. The script
  reads the EK on the VM. The fingerprint then shows only what the VM
  reported. The token is only as good as the person who read the EK on the VM.
- **P-384:** `setup-spire.sh` asks the vTPM for its curves
  (`tpm2_getcap ecc-curves`). It sets `ca_key_type` to `ec-p384` only if the
  vTPM lists NIST P-384. If not, it uses `ec-p256`. The root of the team is
  always P-384.
- **Measured on 2026-12-10** (Ubuntu 24.04; `t3.small`, `e2-small`,
  `Standard_B2als_v2`): on each cloud the SPIRE Server got a P-384 CA with its
  key in the vTPM, and signd recorded the key attestation in its log. On GCP
  and AWS, the EK fingerprint from the API of the cloud was the same as the EK
  fingerprint that the VM reported. A second run downloaded the agent and the
  four plugins from a signd release, with a SHA-256 for each file. It gave the
  same results on the three clouds.

### What is proven, and what is not

- **Proven:** the VM holds keys that do not go out of its vTPM. The vTPM is the
  one with the EK that you gave to signd. The CA key of the SPIRE Server is in
  that same vTPM.
- **The word of the cloud for the EK.** Cloud vTPMs usually have no EK
  certificate from a TPM manufacturer. Thus the API of the cloud is the
  evidence for the vTPM.
- **Not proven:** the software that the VM started. signd does not examine
  boot measurements.
- **Not in the TPM:** the key of the SPIRE Agent (it is in memory) and the keys
  of the workloads.

## Revocation

Do this test on one cloud, as the last step before the teardown. In signd,
revoke the VM (Servers). Then:

```bash
scripts/signd/prove.sh gcp --revoked
```

The script asks the SPIRE Server to prepare a new CA, and it starts the SPIRE
Agent again. Both must fail. signd refuses the CA request of a revoked device.
The SPIRE Server asks signd about the device of the agent, and signd refuses
that request also. The script passes only if each failure is a refusal by
signd (`this device cannot act for the team's SPIRE server`).

In normal operation the effect of a revocation comes with these times:

- The SPIRE Server cannot get its next CA. Its current CA is valid for 24
  hours at most (`ca_ttl`).
- A SPIRE Agent attests again at approximately half of its `agent_ttl` (the
  SPIRE default is one hour). That attestation fails.
- An SVID that a workload already holds stays valid until it expires
  (`default_x509_svid_ttl`, one hour here).

A revoked VM cannot enroll again with its old token. Make a new VM, or a new
pairing token.

After the test, remove the revoked device from `server_device_ids` (step 4).
Until you do, signd refuses each save of the list.

## Costs

The scripts make real VMs, and a VM that operates continuously has a cost each
month. The default sizes in this repository are for a short demonstration:
`m7i.large` (AWS), `e2-standard-2` (GCP) and `Standard_D2s_v5` (Azure). SPIRE
Server, SPIRE Agent and `signd-agent` need much less. To keep a VM for a long
time, select a small size before you run `provision.sh`:

```bash
export TF_VAR_instance_type=t3.small      # AWS (must be a Nitro type)
export TF_VAR_machine_type=e2-small       # GCP
export AZ_VM_SIZE=Standard_B2als_v2       # Azure (must support Trusted Launch)
```

A small VM costs approximately 10 to 15 US dollars each month. Prices change
with the region and with time: examine the price list of your cloud. On AWS,
the AMI copy and its EBS snapshot add a small storage cost.

Each VM also uses the certificate allowance of your signd team: one device
certificate of 24 hours, which the agent renews.

## Troubleshooting

| What you see | What to do |
| --- | --- |
| `enroll-host`: `this pairing token is pinned to another TPM` | The fingerprint is not the fingerprint of this VM. Run `ek-fingerprint.sh` again for the correct cloud. |
| `enroll-host`: `the pairing token is unknown, expired, already used or revoked` | A token operates one time, for one hour at most. Make a new token. |
| `enroll-host`: `this pairing token is for <name>, not <name>` | You gave a host name with the token, and the VM reports a different name. Cloud VMs usually report the full name. Make a token with no host name. |
| `/dev/tpmrm0: permission denied` in the log of `signd-agent` | `tpm-udev` is not installed. `enroll.sh` installs it. |
| `SHA256SUMS of the release … has no good signature from the release key` | Do not install the release. Make sure that `SIGND_RELEASE_TAG` is correct and that `scripts/signd/signd-agent-release.pub` is the file from this repository. |
| `the signed SHA256SUMS of the release … does not list …` | `SIGND_RELEASE_VERSION` is not the version of that release, or the release does not contain the SPIRE plugins. |
| `setup-spire.sh`: `could not get the team's SPIRE root` | The team has no trust domain. Do step 4. |
| `setup-spire.sh`: `the team's SPIRE root … has the SHA-256 …, not the pinned …` | signd does not serve the root that you pinned with `SPIRE_BUNDLE_SHA256`. The script did not install it. Find the cause before you change the pin. |
| `setup-spire.sh`: `signd refused to sign the SPIRE Server's CA` | The device ID of this VM is not in `server_device_ids`, or the device is revoked. Do step 4 with the full list. |
| `setup-spire.sh`: `signd did not sign the SPIRE Server's CA in 90 s` | The message shows the last error of the SPIRE Server. Make sure that `signd-agent` is active and that the VM can connect to the cell. Then run the script again. |
| A workload gets `connect: permission denied` on the Workload API socket | The directories above the socket must be `0711`. Do not make `/var/lib/spire` with `useradd --create-home`. |

## Compare with the SSH path

| | SSH path | signd path |
| --- | --- | --- |
| Agent on the VM | `step-agent` | `signd-agent` |
| Enrollment | ACME `device-attest-01` | pairing token for one EK, then `enroll-host` |
| What the VM gets | a device certificate | a device certificate, and a SPIRE Server CA with its key in the vTPM |
| What you show | SSH access only with a hardware certificate | a workload SVID that chains to the root of your team |
| Documents | [acme-da.md](acme-da.md), [trust-model.md](trust-model.md) | this document |

The two paths do not change each other. You can run the two on the same VM.
