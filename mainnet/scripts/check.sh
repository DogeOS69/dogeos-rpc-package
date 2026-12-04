#!/usr/bin/env bash
set -euo pipefail

# Checks for this network directory, run by CI (.github/workflows/check.yml)
# and runnable locally: shellcheck on its scripts, its Compose configuration
# resolved the way an operator runs it, the toolbox image, and its
# documentation links. Needs bash, git, docker with Compose, and shellcheck (or
# Docker, which runs the shellcheck image instead). The offline tests run the
# tools directly (DOGEOS_IN_TOOLBOX=1), so they also need jq, curl, sqlite3,
# GNU tar, flock and python3. Operators need none of these on their hosts.

NETWORK=mainnet
NETWORK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
REPO_ROOT="$(cd "$NETWORK_DIR/.." && pwd -P)"
cd "$REPO_ROOT"
SHELLCHECK_IMAGE="koalaman/shellcheck:v0.10.0"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
failures=0

step() { printf '\n== %s: %s\n' "$NETWORK" "$*"; }
failed() { echo "FAILED: $*" >&2; failures=$((failures + 1)); }

step "shellcheck"
scripts=()
# Tracked and new (untracked, not ignored) files, so new work is checked too.
while IFS= read -r f; do scripts+=("$f"); done < <(git ls-files -co --exclude-standard "$NETWORK/*.sh")
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck -S warning -x "${scripts[@]}" || failed "shellcheck"
else
  docker run --rm -v "$REPO_ROOT:/mnt:ro" -w /mnt "$SHELLCHECK_IMAGE" \
    -S warning -x "${scripts[@]}" || failed "shellcheck"
fi

# Resolve the Compose configuration the way an operator runs it: env.example
# copied to .env, plain `docker compose` in this directory. Configuration files
# not shipped yet (see README.md) are stubbed in a temporary copy so the rest
# is still checked; the repository is not modified.
step "docker compose config"
copy="$WORK_DIR/$NETWORK"
mkdir -p "$copy"
git ls-files -z -co --exclude-standard "$NETWORK" | tar --null -T - -cf - | tar -xf - -C "$WORK_DIR"
for f in docker-compose.yml env.example README.md CHANGELOG.md \
    scripts/dogecoin_entrypoint.sh scripts/l1-interface_entrypoint.sh \
    scripts/l2reth_entrypoint.sh scripts/restore-snapshot.sh \
    scripts/reset-chain-data.sh scripts/lib/env.sh scripts/lib/tar-members.sh scripts/lib/toolbox.sh \
    scripts/doctor.sh toolbox/Dockerfile scripts/validate-l1-snapshot.sh \
    scripts/snapshot-group.sh scripts/validate-data-archive.sh scripts/verify-rpc.sh scripts/p2p-identity.sh \
    tests/shell.py tests/test_l1_snapshot.py tests/test_l2reth_startup.py tests/test_p2p_identity.py \
    tests/test_snapshot_groups.py tests/test_data_archive.py tests/test_verify_rpc.py tests/test_toolbox.py \
    docs/group-manifest.example.json; do
  [ -e "$copy/$f" ] || failed "$NETWORK/$f is missing"
done
stubbed=""
for f in dogecoin.conf l2reth.env l2reth-genesis.json protocol_context.json l1-interface.env; do
  if [ ! -e "$copy/config/$f" ]; then
    case "$f" in
      *.json) echo '{}' >"$copy/config/$f" ;;
      l1-interface.env)
        printf '%s\n' \
          'DOGEOS_L1_INTERFACE_DATABASE_URL=sqlite:///data/l1-interface.sqlite' \
          'DOGEOS_L1_INTERFACE_REPLAY_READ__SQLITE_PATH=/data/replay.sqlite' >"$copy/config/$f"
        ;;
      *) : >"$copy/config/$f" ;;
    esac
    stubbed="$stubbed $f"
  fi
done
[ -z "$stubbed" ] || echo "stubbed (not shipped yet):$stubbed"
sed -e "s|^DATA_ROOT=.*|DATA_ROOT=$WORK_DIR/data|" \
    -e "s|^DOGECOIN_RPC_PASSWORD=\$|DOGECOIN_RPC_PASSWORD=check|" \
    "$copy/env.example" >"$copy/.env"
if config="$(cd "$copy" && docker compose config --format json)"; then
  printf '%s' "$config" | bash "$NETWORK/scripts/validate-l1-snapshot.sh" \
    config --network "$NETWORK" >/dev/null || failed "L1 Interface fixed data layout"
  printf '%s' "$config" | python3 -c '
import json, sys
network = sys.argv[1]
services = json.load(sys.stdin)["services"]
expected = {"dogecoin-node", "l1-interface", "l2reth-node"}
if network == "testnet":
    expected.add("l1-interface-init-fetch-sqlite")
problems = []
if set(services) != expected:
    problems.append(f"services {sorted(services)}, expected {sorted(expected)}")
for name in sorted(set(services) & expected):
    svc = services[name]
    image = svc.get("image", "")
    if not image or image.endswith(":latest") or ":" not in image:
        problems.append(f"{name} must pin an image tag, got {image!r}")
    entrypoint = svc.get("entrypoint")
    if name != "l1-interface-init-fetch-sqlite" and entrypoint != ["/bin/sh", "/entrypoint.sh"]:
        problems.append(f"{name} must run its scripts/ entrypoint, got {entrypoint}")
    print(f"  {name:32} {image}")
key_mounts = [m for m in services["l2reth-node"].get("volumes", [])
              if m.get("target") == "/run/dogeos/l2reth-p2p.key"]
if len(key_mounts) != 1 or not key_mounts[0].get("read_only") or key_mounts[0].get("bind", {}).get("create_host_path", False) is not False:
    problems.append("L2Reth must mount a pre-existing read-only P2P identity file")
elif not key_mounts[0]["source"].endswith("/l2reth-identity/discovery-secret"):
    problems.append("default P2P identity must be outside the L2 chain data directory")
ipc_mounts = [m for m in services["l2reth-node"].get("volumes", []) if m.get("target") == "/run/reth"]
if len(ipc_mounts) != 1 or ipc_mounts[0].get("type") != "volume":
    problems.append("L2Reth must keep its IPC socket in a named volume at /run/reth (add-l2reth-peer.sh)")
if problems:
    sys.exit("\n".join(f"{network}: {p}" for p in problems))
' "$NETWORK" || failed "configuration checks"
else
  failed "docker compose config"
fi

# The scripts name the toolbox image in scripts/lib/toolbox.sh; the Compose
# service (profile "tools") must name the same one. doctor.sh then pulls or
# builds it and runs its tools, as an operator's first run does.
step "toolbox image"
toolbox_compose="$(cd "$copy" && docker compose --profile tools config --format json)" &&
  compose_image="$(printf '%s' "$toolbox_compose" |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["services"]["toolbox"]["image"])')" &&
  script_image="$(DOGEOS_TOOLBOX_IMAGE='' bash -c '. "$1"; printf "%s" "$TOOLBOX_IMAGE"' _ "$NETWORK/scripts/lib/toolbox.sh")" ||
  failed "cannot read the toolbox image names"
if [ "${compose_image:-}" != "${script_image:-x}" ]; then
  failed "toolbox image differs: compose ${compose_image:-?}, scripts/lib/toolbox.sh ${script_image:-?}"
fi
bash "$NETWORK/scripts/doctor.sh" || failed "doctor.sh"

step "Snapshot group manifest example"
bash "$NETWORK/scripts/snapshot-group.sh" validate "$NETWORK/docs/group-manifest.example.json" || failed "example manifest"

step "Snapshot restore, groups and startup tests"
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s "$NETWORK/tests" -v || failed "Offline tests"

step "Markdown links"
python3 - "$NETWORK" <<'EOF' || failed "Markdown links"
import os, re, subprocess, sys
network = sys.argv[1]
files = subprocess.run(["git", "ls-files", "-co", "--exclude-standard", f"{network}/*.md"],
                       capture_output=True, text=True, check=True).stdout.split()

def anchors(path):
    found = set()
    for line in open(path, encoding="utf-8"):
        m = re.match(r"^#+\s+(.*)", line)
        if m:
            slug = re.sub(r"[^\w\- ]", "", m.group(1).strip().lower()).replace(" ", "-")
            found.add(slug)
    return found

broken = 0
for f in files:
    for m in re.finditer(r"\]\(([^)\s]+)\)", open(f, encoding="utf-8").read()):
        link = m.group(1)
        if link.startswith(("http://", "https://", "mailto:")):
            continue
        path, _, anchor = link.partition("#")
        target = os.path.normpath(os.path.join(os.path.dirname(f), path)) if path else f
        if not os.path.exists(target):
            print(f"{f}: missing target {link}")
            broken += 1
        elif anchor and target.endswith(".md") and anchor not in anchors(target):
            print(f"{f}: missing anchor {link}")
            broken += 1
print(f"{len(files)} files checked, {broken} broken links")
sys.exit(1 if broken else 0)
EOF

echo
if [ "$failures" -gt 0 ]; then
  echo "$NETWORK: $failures check(s) failed" >&2
  exit 1
fi
echo "$NETWORK: all checks passed."
