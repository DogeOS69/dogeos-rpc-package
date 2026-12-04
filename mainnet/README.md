# DogeOS RPC Package: Mainnet

**Mainnet is not released and cannot currently be deployed from this directory.**
The chain configuration, production image selection and L1 initialization
procedure are not complete. Do not copy testnet configuration or snapshots
here. See the [maintainer release checklist](docs/release-readiness.md) for the
missing artifacts and validation work.

This directory is self-contained. Mainnet and testnet are intended to run on
separate hosts; if you run both on one host, resolve host port conflicts yourself.

## Hardware Requirements

| Resource | Minimum | Recommended |
|----------|---------|-------------|
| RAM | 16 GB | 32 GB |
| CPU | 4 cores | 8 cores |
| Disk | 500 GB SSD | 1 TB NVMe SSD |

Memory per service (`docker-compose.yml` defaults, adjustable in `.env`):

| Service | Typical use | Limit | Notes |
|---------|-------------|-------|-------|
| `dogecoin-node` | about 3–4 GB (4 GB reserved) | 8 GB | Block index for every block (~1.6 GB at 6.5M blocks), dbcache 450 MB, mempool up to 300 MB; the limit covers startup and catch-up peaks |
| `l2reth-node` | grows with RPC traffic | 16 GB | Set `L2RETH_MEM_LIMIT` in `.env` to suit your machine and RPC workload; tracing calls use the most |
| `l1-interface` | small; more during startup | 2 GB | |

Set `L2RETH_MEM_LIMIT` in `.env` according to your machine's available memory
and RPC workload. The 16 GB default is a cap, not a reservation. Leave memory
for Dogecoin, L1 Interface, the operating system, and other services. On a
16 GB host, lower the limits before starting: the default service caps total
26 GB. A service that exceeds its limit can be OOM-killed (swap is disabled).

Disk: the Dogecoin mainnet chain alone is about 170 GiB of blocks (October
2026), roughly 200–250 GB with undo data, chain state, and the transaction
index, and it keeps growing. L2Reth and L1 Interface data start small. A
snapshot restore needs room for the downloaded archive and the extracted data
at the same time. Keep `DATA_ROOT` on an SSD.

## Deployment Workflow After Release

The following is the intended workflow **after the release checklist is
complete**. It is not a runnable mainnet installation today.

### Prerequisites

Use a Linux host with Docker Engine running and Docker Compose **2.24+**.
Beyond Docker, the scripts need only Bash **4.4+** and the base utilities every
mainstream distribution installs (GNU coreutils, util-linux, findutils, grep,
sed, awk). Python, jq, curl, sqlite3, GNU tar, ssh-keygen and socat are **not**
needed on the host: the scripts run them from a pinned helper image (see
[Helper Tools Image](#helper-tools-image)). Run everything as one ordinary login
user that can use Docker: add it to the `docker` group
([Docker's post-installation steps](https://docs.docker.com/engine/install/linux-postinstall/))
and log in again; `sudo` is not needed. As with any Docker deployment, that
group grants root-equivalent access to the host. Use the same user for every
script: it creates `DATA_ROOT` and owns the P2P key, snapshot cache and
restore journal there. From this directory (`mainnet/`), check the host; this also
pulls the helper image:

```bash
./scripts/doctor.sh
```

Run the deployment commands below in Bash. Allow outbound access to image
registries (Docker Hub for the node images, ghcr.io for the helper image), Dogecoin/L2 peers,
Ethereum RPC and DA sources; snapshot/bootstrap downloads also require HTTPS
access. macOS works for development only.

#### Helper Tools Image

The scripts run their helper tools from the `ghcr.io/dogeos69/rpc-toolbox` image, built
from [toolbox/Dockerfile](toolbox/Dockerfile) and named in
`scripts/lib/toolbox.sh` (the Compose service `toolbox`, profile `tools`, names
the same image). Tools are delivered the same way as the node images, so their
versions are identical on every host:

- Containers run as your login user, with all Linux capabilities dropped and
  `no-new-privileges`. Only `add-l2reth-peer.sh` runs as root, to reach the
  L2Reth IPC socket in its Docker volume. Because `CAP_DAC_OVERRIDE` is
  dropped, running a script under `sudo` (UID 0 in the container) cannot write
  to cache directories or existing `.partial` files owned by another user;
  keep the same user across runs or align directory ownership. Under rootless
  Docker, files written through bind mounts are owned by the mapped subuid on
  the host.
- No container gets the Docker socket; the scripts run Docker and Compose on
  the host.
- Each step mounts only the paths it needs, at the same paths; archive and
  data validators run read-only and without network. Downloads and RPC checks
  use host networking and forward `HTTP(S)_PROXY`/`NO_PROXY` when set.
- The image is pulled on first use. Releases pin it by digest; a tag that is
  not published yet is built locally from `toolbox/Dockerfile` instead. Hosts
  without registry access can transfer it with `docker save` and `docker load`.
  To override the image, export `DOGEOS_TOOLBOX_IMAGE` in the process
  environment (do not set it in `.env`, which scripts do not read before
  starting the helper).

Diagnostic commands in these guides use curl and jq. On a host without them,
run them from the image, for example
`docker run --rm -i --network host ghcr.io/dogeos69/rpc-toolbox:0.1.0 jq .`.

### Configure and Check Storage

From the repository root, enter `mainnet/` once (omit `cd` if already there):

```bash
cd mainnet
if [ ! -e .env ]; then cp env.example .env; fi
chmod 600 .env
```

Edit `.env`: set `DATA_ROOT` to an absolute directory on your mounted SSD,
set a nonempty `DOGECOIN_RPC_PASSWORD`, review all memory limits for your host,
and configure the Ethereum RPC required by the mainnet release.
Keep `INTERNAL_BIND_ADDR=127.0.0.1` unless trusted remote consumers need access.
Review [Network Security](docs/operations.md#network-security) before starting.

All three services use bind data under `DATA_ROOT`: `dogecoin/`,
`l1-interface/`, and `l2reth/`. Snapshot cache and restore metadata also live
there. Docker still needs space for images and logs in its own data directory.
Check your chosen data mount and free space before restoring:

```bash
mkdir -p /your/mounted/data/path
findmnt -T /your/mounted/data/path
df -h /your/mounted/data/path
docker info --format '{{.DockerRootDir}}'
docker compose config --quiet
```

Create `DATA_ROOT` as the user that will run the scripts (`mkdir -p`, without
`sudo`); `p2p-identity.sh init` then creates the service directories inside it
as the same user. If only root can write the mount point, create the directory
once with `sudo mkdir -p PATH && sudo chown "$USER": PATH`.

Allow room for downloaded archives, extracted data, retained backups and chain
growth. The configuration check must pass before continuing; it fails in the
current unreleased checkout because release configuration files are missing.

### Initialize P2P Identity

Before any snapshot restore or startup, generate a persistent key or migrate
an existing node's key:

```bash
./scripts/p2p-identity.sh init
```

The key lives at `${DATA_ROOT}/l2reth-identity/discovery-secret`, outside
replaceable chain data; `L2RETH_P2P_KEY_FILE` can select a different private
file. Back it up securely. Existing nodes must migrate their original identity
before replacing any data. See [P2P Identity](docs/p2p-identity.md) for import
and migration instructions.

To request allowlisting before the first sync, follow
[Collect Information for Operations](docs/p2p-identity.md#collect-information-for-operations):
use Geth's standard `devp2p key to-enode` command (run from Geth's official
container image, so nothing extra is installed on the host) to read the public
key, confirm
fixed outbound IPs/CIDRs from your host and NAT configuration, and submit the
public key/CIDRs to DogeOS operations. A single fixed IPv4 is submitted as `/32`.
The guide includes the exact commands and an alternative using the running
node's native log/IPC API. Outbound CIDRs are not node settings in `.env`;
a public inbound endpoint is optional and separate from outbound allowlisting.

### Choose a Recovery Source

For a new node, prefer a compatible group containing all three components:

```bash
./scripts/snapshot-group.sh list
# Replace GROUP_ID with a group marked MATCH after reviewing components/sizes.
./scripts/snapshot-group.sh restore GROUP_ID --no-start
```

Groups can omit any component. The list checks metadata and, when `.env`
exists, local release identity/images/upstream configuration; `MATCH` does not
check disk space or whether existing data can be replaced. Without `.env`,
compatibility is `NOT CHECKED`.

To use **no runtime snapshots**, skip both commands and follow the mainnet
fresh-genesis initialization procedure supplied with the release. That procedure
is still a release blocker in this checkout: the placeholder L1 image needs
an existing replay DB. Never substitute testnet bootstrap data. A chosen
snapshot that fails validation is an error, not a reason to bypass recovery
state. See [Snapshots and Recovery](docs/snapshots.md).

### Start, Observe and Verify

```bash
./scripts/snapshot-group.sh start
```

Keep this foreground process alive, preferably using tmux. It stops L1/L2,
waits for Dogecoin sync, then L1 historical sync/replay readiness, checks saved
checkpoints and finally starts L2Reth. Initial sync can take hours or longer.
Returning success means L2Reth has started; it does not mean L2 is caught up.
In another terminal in `mainnet/`, inspect progress without restarting:

```bash
docker compose ps -a
docker compose logs --tail=100 -f dogecoin-node l1-interface l2reth-node
```

Use [Check Synchronization Progress](docs/operations.md#check-synchronization-progress)
to inspect Dogecoin height/IBD and L1 indexing/replay progress.

L1 Interface's RPC (`eth_blockNumber` on port `8547`) reports its synthetic
chain height, not a Dogecoin height. It can rise at a steady rate while L1 is
still behind, so do not read it as catch-up speed or compare it with L2
heights; judge L1 progress by Dogecoin height and the L1 health endpoints.

After Ctrl-C, already-started containers keep running; re-run `start` to resume.
It stops downstream services again, so do not use it as a status command.
If restore failed, first [retry the saved group](docs/snapshots.md#restore-order-and-service-dependencies).
Plain Compose startup and daemon auto-restart do not run the helper's host-side
checkpoint sequence.

Once L2Reth has initialized P2P, verify its identity against the public key
you submitted (or collect it now if you skipped the offline query):

```bash
docker compose logs --no-color l2reth-node | grep 'P2P networking initialized'
```

The 128 hex characters between `enode://` and `@` are the P2P public key to
submit to DogeOS operations, together with your confirmed outbound CIDRs.
The enode IP is not proof of the outbound source IP. Wait for IP/public-key
allowlisting before expecting peers and completing RPC verification.
See [Collect Information for Operations](docs/p2p-identity.md#collect-information-for-operations)
for CIDR confirmation, log availability and the local API alternative.

Follow [Verify Your RPC Node](docs/verify-node.md) before routing traffic.
The mainnet reference RPC is not published yet; no default is configured.
Default L2 host ports are HTTP `8545`, WebSocket `8546`, P2P `30303`;
Dogecoin P2P is `22556`, RPC `22555`.

### Stop and Upgrade

```bash
docker compose stop l2reth-node l1-interface dogecoin-node
# Start again, preserving data and using dependency checks:
./scripts/snapshot-group.sh start
```

Follow the [changelog](CHANGELOG.md) for upgrades. Preserve `.env` and data.
Apply `.env` changes with `start` in a maintenance window;
`docker compose restart` does not reload settings.

## Documentation

- [Release Readiness](docs/release-readiness.md) — maintainer checklist
- [Verify Your RPC Node](docs/verify-node.md) — checks before serving traffic
- [P2P Identity and Allowlisting](docs/p2p-identity.md) — setup, migration and public information for operations
- [Operations](docs/operations.md) — configuration, security, endpoints,
  maintenance, troubleshooting, data storage
- [Snapshots and Recovery](docs/snapshots.md) — restoring snapshots, resetting
  and recovering data
- [Snapshot Publishing](docs/snapshot-publishing.md) — index format and
  publishing process (for the team that publishes snapshots)
- [Changelog](CHANGELOG.md)

For package contributors, `./scripts/check.sh` checks shell scripts, Compose
configuration (with missing release files stubbed), fixed L1 data layout, documentation
links and offline snapshot/restore behavior. CI runs it on every pull request.
