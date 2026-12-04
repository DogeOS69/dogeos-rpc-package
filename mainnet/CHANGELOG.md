# Mainnet Changelog

Each entry states what mainnet operators must do. Testnet has its own
changelog in `testnet/`.

## Unreleased

The host needs only Docker with Compose, Bash 4.4+ and the base system
utilities; Python is no longer used. `p2p-identity`, `snapshot-group`,
`verify-rpc`, `validate-data-archive` and `validate-l1-snapshot` are now Bash
scripts with the same commands, options and checks: replace
`python3 scripts/NAME.py` with `./scripts/NAME.sh` (for example
`./scripts/snapshot-group.sh start`). The scripts run jq, curl, sqlite3, GNU tar,
ssh-keygen and socat from a pinned helper image, `ghcr.io/dogeos69/rpc-toolbox`, pulled
on first use (or built from `toolbox/Dockerfile` while the tag is unpublished);
none of these tools needs to be installed on the host. Run
`./scripts/doctor.sh` to check a host; see [Helper Tools Image](README.md#helper-tools-image)
and the [host requirements](README.md#prerequisites).
Timestamps in snapshot metadata must use the `YYYY-MM-DDTHH:MM:SS[.fff]Z` form
that published manifests already use.

L2Reth now serves its admin IPC socket at `/run/reth/reth.ipc` in the
`l2reth_ipc` Docker volume, which `add-l2reth-peer.sh` reaches through the helper
image instead of `/proc` on the host. **Recreate the L2Reth container once**
(`docker compose up -d l2reth-node`) before using `add-l2reth-peer.sh`; it then
needs Docker access but not `sudo`. `L2RETH_IPC_PATH` was removed, and
`L2RETH_EXTRA_ARGS` may not set `--ipcpath` or `--ipcdisable`.

Run the scripts as one ordinary user in the `docker` group; `sudo` is not
needed. `p2p-identity.sh init` now creates `DATA_ROOT` and the service data
directories as that user, and stops with the owner's name and a one-time
`chown` command when `DATA_ROOT` belongs to someone else. On a node where
`DATA_ROOT` already belongs to root, either keep running every script with
`sudo` or hand the directory over once; do not mix the two (see
[P2P Identity](docs/p2p-identity.md)).

L2Reth now requires an independent persistent P2P key. **Before the first
restart, snapshot restore or reset after this upgrade**, run
`./scripts/p2p-identity.sh init` with the existing data still present.
It copies the old `l2reth/discovery-secret` when available, preserving the node
ID. Custom identities can be imported with `--import-key`; existing destination
keys are never overwritten. See [P2P Identity](docs/p2p-identity.md) for migration,
secure backup and using native node information for IP/key allowlisting.
The key helper only initializes/migrates/checks the private-key file. The custom
public-key/enode/CIDR exporter and `L2RETH_P2P_SOURCE_CIDRS` setting were removed;
remove that unused setting from existing `.env` files. The guide now covers
standard `devp2p` key generation and offline public-key lookup before first
sync (run from Geth's official container image; no host install), plus Reth's
native startup log/local `admin_nodeInfo` for runtime checks.
Network operators confirm egress CIDRs separately; `L2RETH_P2P_PUBLIC_IP` is only an optional inbound address.
`L2_P2P_PORT` now sets both the host and container TCP/UDP ports. P2P identity,
NAT and port overrides in `L2RETH_EXTRA_ARGS` must move to the dedicated settings.
Snapshots must exclude `discovery-secret` and all other node identity files.

The deployment guide now separates fresh sync, grouped restore, startup progress
and RPC verification. `snapshot-group.sh list` fetches pinned manifests and
shows components, heights, sizes and compatible images. With `.env` present
(or `--env-file`), it checks local identity/image/upstream compatibility without
starting services or downloading archives; otherwise it reports `NOT CHECKED`.

Snapshot groups now use a schema-2 catalog and immutable manifests with explicit
missing components, archive checksums, release identity and dependency
checkpoints. Use `./scripts/snapshot-group.sh list`, then `restore GROUP_ID`.
The group catalog is published as `mainnet/group-index.json`
(`SNAPSHOT_GROUP_INDEX_URL` overrides it) and must exist before these commands
can list or restore groups. The schema-1 component index stays at
`mainnet/index.json`, the default of the legacy `restore-snapshot.sh`.

Use `./scripts/snapshot-group.sh start` for cold startup and recovery.
It waits for Dogecoin initial sync, L1 startup/replay readiness, and recorded
checkpoint hashes before starting downstream services. While waiting, it warns
when the Dogecoin or L1 Interface container restarts or stops, for example
after an out-of-memory kill. Group restores keep an interruption journal and require the same group on retry. Direct component
restore/reset refuses grouped data. L2Reth archive checks now reject forbidden
subtrees even when tar directory headers are absent, plus links and duplicate
members. See [Snapshots and Recovery](docs/snapshots.md).

L2Reth now waits for L1 RPC availability and HTTP 200 from
`/api/v1/health/ready` on every start, including daemon restarts. If using a
custom L1 endpoint, also set `L2RETH_L1_READY_URL` in `config/l2reth.env`.
After mainnet is released, apply this entrypoint change during a maintenance window:

```bash
docker compose stop l2reth-node l1-interface dogecoin-node
docker compose create --force-recreate l2reth-node
./scripts/snapshot-group.sh start
```

`create` refreshes the container without starting it; the helper then performs
upstream checks. L2 RPC remains unavailable until startup and catch-up finish.

L1 Interface snapshots now require the complete fixed `/data` layout: both
service databases, `replay.artifacts/` (including its DA metadata DB and file
directory), and the historical artifact when configured. Restore validates
paths, archive structure, and SQLite integrity before stopping services. Old custom database-path overrides are rejected;
reconcile such deployments before upgrading. Components can be published
independently; service images remain pinned by Compose. See
[Snapshots and Recovery](docs/snapshots.md#l1-interface) for snapshot and
no-snapshot initialization paths.

L2Reth now defaults to a 16 GB memory cap (`L2RETH_MEM_LIMIT=16g`). Review
this setting in `.env` for your host's memory and RPC workload, leaving room
for the other services and the OS. An existing explicit override is preserved.
After mainnet is released, apply limit changes with
`./scripts/snapshot-group.sh start` during a maintenance window.
This applies changed limits and stops L1/L2 while upstream checks run.

Mainnet is not released; see [README.md](README.md) for what is still
missing. The prepared layout:

- Self-contained `mainnet/` directory with its own `docker-compose.yml`,
  configuration, scripts, documentation, and env template; nothing is shared
  with testnet.
- One settings file, `mainnet/.env`, created from `env.example`.
- All service data under `DATA_ROOT`, including Dogecoin in
  `${DATA_ROOT}/dogecoin`. A Dogecoin Docker volume created from the earlier
  root layout is not used and is left untouched.
- Dogecoin RPC and L1 Interface ports published on `127.0.0.1` by default;
  Dogecoin wallet disabled; an explicit RPC password is required.
- Dogecoin memory: 8 GB limit and 4 GB reservation by default (testnet uses
  24 GB), sized for mainnet's block count.
- No pre-v0.3.0 history bootstrap download.
- Snapshot restore through `scripts/snapshot-group.sh restore GROUP_ID --no-start`
  from the schema-2 `mainnet/group-index.json` catalog, once published; then use
  `scripts/snapshot-group.sh start`. The component script is reserved for
  internal restore and explicit legacy/direct-archive workflows.
