"""Group pinning, missing components, startup ordering and failure boundaries.

The tests source scripts/snapshot-group.sh and replace its Docker, HTTP and
sleeping functions with Bash stubs (PRELUDE) that read fixture files from
TEST_DIR and log every call to TEST_DIR/log.
"""
import copy
import fcntl
import hashlib
import json
import os
from pathlib import Path
import tarfile
import tempfile
import unittest

from shell import NETWORK_DIR, SCRIPTS, call, environment, gnu_path, write_executable

NETWORK = NETWORK_DIR.name
COMPONENTS = ("dogecoin", "l1-interface", "l2reth")
SERVICES = ("dogecoin-node", "l1-interface", "l2reth-node")
INDEX_BASE = "https://dogeos-rpc-snapshots.s3.us-west-2.amazonaws.com"

PRELUDE = r'''
T="$TEST_DIR"
SG_DATA="$T/data"
SG_STATE="$SG_DATA/.snapshot-group-state.json"
SG_ENV_FILE="$T/.env"
SG_CONFIG="$(cat "$T/config.json")"
SG_EXTERNAL_DOGE="$(cat "$T/external" 2>/dev/null || true)"
SG_DOGE_VOLUME="$(cat "$T/doge_volume" 2>/dev/null || true)"
SG_L1_PROTOCOL_CONTEXT=/app/protocol_context.json
SG_COMPOSE=(false)
log() { printf '%s\n' "$*" >> "$T/log"; }
compose() { log "compose $*"; }
volume_exists() { grep -qxF -- "$1" "$T/volumes" 2>/dev/null; }
doge_volume_stale() { [ -e "$T/stale" ]; }
release_identity() { cat "$T/identity.json"; }
container_state() {
  jq -r --arg s "$1" '.[$s] // empty | "\(.[0]) \(.[1])"' "$T/containers.json" 2>/dev/null || true
}
endpoint() {
  if [ "${2:-}" = l2reth-node ]; then
    [ ! -e "$T/l2_unpublished" ] || return 1
    printf 'http://l2:%s' "$1"
  else
    printf 'http://l1:%s' "$1"
  fi
}
doge() {
  log "doge $1"
  if [ "$1" = getblockchaininfo ]; then cat "$T/doge.json"; else printf '"%s"' "$(cat "$T/doge_hash")"; fi
}
http_json() {
  log "http $1"
  case "$1" in */health) cat "$T/health.json" ;; *) cat "$T/ready.json" ;; esac
}
rpc() {
  local node=l1
  case "$1" in http://l2:*) node=l2 ;; esac
  log "rpc $node $2"
  case "$2" in
    eth_blockNumber) printf '"%s"' "$(cat "$T/${node}_height")" ;;
    *) printf '{"hash":"0x%s"}' "$(cat "$T/${node}_hash")" ;;
  esac
}
SLEEPS=0
on_sleep() { :; }
pause() { SLEEPS=$((SLEEPS + 1)); log "sleep"; on_sleep; }
component_restore() {
  log "restore $1 force=$3"
  ! grep -qxF -- "$1" "$T/restore_fail" 2>/dev/null
}
'''


def manifest():
    def point(height):
        return {"height": height, "hash": "a" * 64}
    entries = {}
    for name, height, minute in (("dogecoin", 100, 5), ("l1-interface", 20, 2), ("l2reth", 10, 0)):
        entries[name] = {"id": name + "-one", "captured_at": f"2026-10-23T01:0{minute}:00Z",
                         "source_revision": "source-commit", "compatible_images": ["image:1"],
                         "checkpoint": point(height), "requires": {},
                         "archive": {"url": "https://example.invalid/" + name + ".tar.gz",
                                     "sha256": "b" * 64, "size_bytes": 100, "uncompressed_bytes": 200}}
    entries["l1-interface"]["requires"] = {"dogecoin": point(99)}
    entries["l1-interface"]["replay"] = {"validated_up_to": 10, "discovered_up_to": 10, "state_hash": "c" * 64}
    entries["l2reth"]["requires"] = {"l1-interface": point(19)}
    return {"schema_version": 2, "network": NETWORK, "group_id": "one",
            "published_at": "2026-10-23T02:00:00Z",
            "identity": {"genesis_sha256": "d" * 64, "protocol_context_sha256": "e" * 64},
            "components": entries}


class GroupTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name).resolve()
        self.path = self.dir / "data"
        self.path.mkdir()
        self.state = self.path / ".snapshot-group-state.json"
        self.bindir = self.dir / "bin"
        self.env = environment({"TEST_DIR": str(self.dir)}, bindir=gnu_path(self.bindir))
        self.config = {"services": {name: {"image": "image:1"} for name in SERVICES}}
        self.write("identity.json", json.dumps(manifest()["identity"]))
        self.set_doge(ibd=False, blocks=100)
        self.write("doge_hash", "a" * 64)
        self.write("health.json", '{"historical_sync": "completed"}')
        self.write("ready.json", '{"ready": true}')
        for node in ("l1", "l2"):
            self.write(node + "_height", "0x14")
            self.write(node + "_hash", "a" * 64)

    # --- fixtures ---------------------------------------------------------

    def write(self, name, text):
        path = self.dir / name
        path.write_text(text)
        return path

    def set_doge(self, ibd=False, blocks=100):
        self.write("doge.json", json.dumps({"chain": "test" if NETWORK == "testnet" else "main", "pruned": False,
                                            "initialblockdownload": ibd, "blocks": blocks, "headers": 100}))

    def group_file(self, group, name="group.json"):
        return self.write(name, json.dumps(group))

    def sh(self, command, *args, extra=""):
        self.write("config.json", json.dumps(self.config))
        return call("snapshot-group.sh", PRELUDE + extra + "\n" + command, *args, env=self.env)

    def calls(self):
        log = self.dir / "log"
        return log.read_text().splitlines() if log.exists() else []

    def compose_calls(self):
        return [line[len("compose "):] for line in self.calls() if line.startswith("compose ")]

    def ok(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def fails(self, result, message):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertRegex(result.stderr, message)
        return result

    def validate(self, group):
        return self.sh('validate_manifest "$(cat "$1")"', self.group_file(group))

    def restore(self, group, force=False, no_start=True, extra=""):
        return self.sh('restore "$(cat "$1")" "$2" "$3"', self.group_file(group),
                       "1" if force else "", "1" if no_start else "", extra=extra)

    def start(self, group=None, extra=""):
        if group is None:
            return self.sh("start", extra=extra)
        return self.sh('start "$(cat "$1")"', self.group_file(group), extra=extra)

    def save_state(self, value):
        self.state.write_text(json.dumps(value))

    def serve(self, index, group):
        """Stub download_json: serves files by URL basename and logs URLs."""
        serve = self.dir / "serve"
        serve.mkdir(exist_ok=True)
        (serve / "index.json").write_text(json.dumps(index))
        (serve / "one.json").write_text(json.dumps(group))
        return '\ndownload_json() { log "download $1"; cp "$T/serve/$(basename "$1")" "$2"; }\n'

    def catalog(self, group):
        body = json.dumps(group)
        return {"schema_version": 2, "network": NETWORK, "published_at": group["published_at"],
                "groups": [{"id": "one", "published_at": group["published_at"],
                            "manifest": {"url": "https://example.invalid/one.json",
                                         "sha256": hashlib.sha256(body.encode()).hexdigest()}}]}

    # --- listing and catalog ------------------------------------------------

    def test_list_fetches_pinned_manifests_without_archives_or_stack_changes(self):
        group = manifest()
        group["components"]["dogecoin"] = None
        index = self.catalog(group)
        output = self.ok(self.sh('list_groups https://example.invalid/index.json "$T" 1', extra=self.serve(index, group)))
        self.assertEqual(self.calls(), ["download https://example.invalid/index.json",
                                        "download https://example.invalid/one.json"])
        self.assertFalse(self.state.exists())
        for text in ("Compatibility: MATCH", "dogecoin: absent", "l2reth: height=10",
                     "captured=2026-10-23T01:00:00Z", "Total: download=200 B extracted=400 B",
                     "requires l1-interface: height=19", "compatible images: image:1"):
            self.assertIn(text, output)
        index["groups"][0]["manifest"]["sha256"] = "0" * 64
        result = self.sh('list_groups https://example.invalid/index.json "$T" 1', extra=self.serve(index, group))
        self.fails(result, "checksum")
        self.assertNotIn("Compatibility", result.stdout)

    def test_list_sizes_use_thousands_and_gib(self):
        group = manifest()
        group["components"]["l2reth"]["archive"].update(size_bytes=123456, uncompressed_bytes=5 * 1024 ** 3 // 2)
        output = self.ok(self.sh('print_group "$(cat "$1")" ""', self.group_file(group)))
        self.assertIn("download=123,456 B extracted=2.500 GiB", output)

    def test_list_reports_unknown_and_incompatible_configuration(self):
        group = manifest()
        self.assertIn("Compatibility: NOT CHECKED", self.ok(self.sh('print_group "$(cat "$1")" ""', self.group_file(group))))
        for reason in ("image", "identity", "external"):
            with self.subTest(reason=reason):
                item = copy.deepcopy(group)
                if reason == "image":
                    item["components"]["l2reth"]["compatible_images"] = ["image:2"]
                elif reason == "identity":
                    item["identity"]["genesis_sha256"] = "0" * 64
                else:
                    self.write("external", "http://external:1234")
                output = self.ok(self.sh('print_group "$(cat "$1")" 1', self.group_file(item)))
                self.assertIn("Compatibility: INCOMPATIBLE", output)
                self.assertNotIn("Compatibility: MATCH", output)

    def list_cli(self, *args, env_present=False):
        root = self.dir / "package"
        root.mkdir(exist_ok=True)
        if env_present:
            (root / ".env").touch()
        stubs = f'''
SG_ROOT="{root}"
stack_init() {{ log "stack_init [$1]"; }}
list_groups() {{ log "list_groups $1 [$3]"; }}
'''
        (self.dir / "log").unlink(missing_ok=True)
        return self.sh('sg_main "$@"', "list", *args, extra=stubs)

    def test_list_cli_checks_local_config_only_when_env_supplied_or_present(self):
        self.ok(self.list_cli())
        self.assertEqual(self.calls(), ["list_groups " + INDEX_BASE + "/" + NETWORK + "/group-index.json []"])
        self.ok(self.list_cli(env_present=True))
        self.assertEqual([c.split(" ")[0] + " " + c.split(" ")[-1] for c in self.calls()],
                         ["stack_init []", "list_groups [1]"])
        self.ok(self.list_cli("--env-file", "custom.env"))
        self.assertEqual(self.calls()[0], "stack_init [custom.env]")

    def test_group_catalog_has_its_own_url_and_override(self):
        # <network>/index.json stays the schema-1 component index of
        # restore-snapshot.sh; groups are read from group-index.json.
        expected = INDEX_BASE + "/" + NETWORK + "/group-index.json"
        self.assertEqual(self.ok(self.sh('printf "%s" "$GROUP_INDEX_URL"')), expected)
        base = dict(self.env)
        for extra, url in (({}, expected),
                           ({"SNAPSHOT_GROUP_INDEX_URL": "https://mirror.invalid/g.json"}, "https://mirror.invalid/g.json"),
                           # The component-index override must not redirect group selection.
                           ({"SNAPSHOT_INDEX_URL": "https://mirror.invalid/component.json"}, expected)):
            with self.subTest(env=extra):
                self.env = dict(base, **extra)
                self.ok(self.list_cli())
                self.assertEqual(self.calls(), ["list_groups " + url + " []"])
        self.env = base
        self.ok(self.list_cli("--index-url", "https://mirror.invalid/flag.json"))
        self.assertEqual(self.calls(), ["list_groups https://mirror.invalid/flag.json []"])

    def test_component_index_and_missing_catalog_are_explained(self):
        component_index = {"schema_version": 1, "network": NETWORK,
                           "published_at": "2026-10-20T14:37:22Z", "components": {}}
        self.fails(self.sh('validate_catalog "$(cat "$1")"', self.write("i.json", json.dumps(component_index))),
                   "schema-1 component index.*restore-snapshot.sh")
        result = self.sh('fetch_catalog https://mirror.invalid/secret-token/group-index.json "$T"',
                         extra='\ndownload_json() { return 22; }\n')
        self.fails(result, "cannot download the snapshot group catalog")
        self.assertNotIn("secret-token", result.stdout + result.stderr)
        self.fails(self.sh('fetch_catalog http://mirror.invalid/group-index.json "$T"'), "must use HTTPS")

    def test_index_group_ids_unique(self):
        item = {"id": "one", "published_at": manifest()["published_at"],
                "manifest": {"url": "https://example.invalid/one.json", "sha256": "a" * 64}}
        index = {"schema_version": 2, "network": NETWORK, "published_at": item["published_at"], "groups": [item, item]}
        self.fails(self.sh('validate_catalog "$(cat "$1")"', self.write("i.json", json.dumps(index))), "duplicate")
        index["groups"] = [item]
        self.ok(self.sh('validate_catalog "$(cat "$1")"', self.write("i.json", json.dumps(index))))
        for mutate, message in ((lambda i: i["groups"][0]["manifest"].update(url="https://user:pw@example.invalid/x"),
                                 "HTTPS without credentials"),
                                (lambda i: i["groups"][0].update(published_at="2026-10-23 02:00:00"), "UTC with Z"),
                                (lambda i: i.update(network="other"), "schema_version 2 group catalog")):
            bad = copy.deepcopy(index)
            mutate(bad)
            self.fails(self.sh('validate_catalog "$(cat "$1")"', self.write("i.json", json.dumps(bad))), message)

    def test_manifest_pinned_to_index_checksum(self):
        group = manifest()
        index = self.catalog(group)
        self.ok(self.sh('select_group https://example.invalid/index.json one "$T"; printf "%s" "$FETCHED_GROUP" > "$T/out"',
                        extra=self.serve(index, group)))
        self.assertEqual(json.loads((self.dir / "out").read_text()), group)
        self.assertEqual(len(self.calls()), 2)
        (self.dir / "log").unlink()
        self.ok(self.sh('select_group https://example.invalid/index.json latest "$T"', extra=self.serve(index, group)))
        self.fails(self.sh('select_group https://example.invalid/index.json other "$T"', extra=self.serve(index, group)),
                   "no such group")
        index["groups"][0]["manifest"]["sha256"] = "0" * 64
        self.fails(self.sh('select_group https://example.invalid/index.json one "$T"', extra=self.serve(index, group)),
                   "checksum")

    def test_descriptor_must_match_manifest(self):
        group = manifest()
        index = self.catalog(group)
        index["groups"][0]["published_at"] = "2026-10-23T03:00:00Z"
        self.fails(self.sh('select_group https://example.invalid/index.json one "$T"', extra=self.serve(index, group)),
                   "does not match manifest")

    # --- manifest validation ----------------------------------------------

    def test_full_partial_and_empty_groups(self):
        group = manifest()
        self.ok(self.validate(group))
        for name in COMPONENTS:
            group["components"][name] = None
            self.ok(self.validate(group))
        del group["components"]["dogecoin"]
        self.fails(self.validate(group), "all three names")

    def test_example_manifest_is_valid(self):
        result = call("snapshot-group.sh", 'sg_main validate "$1"', NETWORK_DIR / "docs/group-manifest.example.json",
                      env=self.env)
        self.assertIn("Snapshot metadata valid", self.ok(result))

    def test_invalid_metadata_rejected(self):
        for mutate, message in (
            (lambda g: g.update(network="other"), "network does not match"),
            (lambda g: g["identity"].update(genesis_sha256="bad"), "identity.genesis_sha256"),
            (lambda g: g["components"]["l2reth"]["archive"].update(size_bytes=0), "size_bytes"),
            (lambda g: g["components"]["l2reth"]["archive"].update(url="http://example.invalid/a.tar.gz"), "HTTPS"),
            (lambda g: g["components"]["l2reth"]["archive"].update(url="https://u:p@example.invalid/a.tar.gz"), "HTTPS"),
            (lambda g: g["components"]["l2reth"]["requires"].clear(), "invalid requires"),
            (lambda g: g["components"]["l2reth"]["requires"].update({"l1-interface": {"height": 20, "hash": "f" * 64}}),
             "conflicting"),
            (lambda g: g["components"]["l2reth"].update(captured_at="2026-10-23T03:00:00Z"), "capture must precede"),
            (lambda g: g["components"]["l1-interface"]["replay"].update(validated_up_to=11), "invalid replay progress"),
            (lambda g: g["components"]["dogecoin"]["checkpoint"].update(hash="0x" + "a" * 62), "checkpoint hash"),
            (lambda g: g.update(group_id="../escape"), "invalid group_id"),
        ):
            with self.subTest(message=message):
                group = manifest()
                mutate(group)
                self.fails(self.validate(group), message)

    def test_publication_labels_are_optional(self):
        group = manifest()
        for entry in group["components"].values():
            del entry["id"], entry["source_revision"]
        self.ok(self.validate(group))
        for key in ("id", "source_revision"):
            for value in ("", 7):
                with self.subTest(key=key, value=value):
                    group = manifest()
                    group["components"]["l2reth"][key] = value
                    self.fails(self.validate(group), key)

    def test_older_upstream_allowed_but_gate_waits(self):
        group = manifest()
        group["components"]["dogecoin"]["checkpoint"]["height"] = 90
        self.ok(self.validate(group))
        output = self.ok(self.sh('hash_a() { printf "%s" "$(printf "a%.0s" {1..64})"; }\n'
                                 'check_points "$(requirements "$(cat "$1")" dogecoin)" 90 hash_a || echo "pending: $PENDING"',
                                 self.group_file(group)))
        self.assertIn("pending: upstream has not reached required height 99", output)

    def test_hash_mismatch_stops_instead_of_waiting(self):
        points = json.dumps([{"height": 10, "hash": "a" * 64}])
        self.fails(self.sh('hash_b() { printf "0x%s" "$(printf "B%.0s" {1..64})"; }\ncheck_points "$1" 20 hash_b', points),
                   "hash mismatch")
        # Hashes are compared without 0x and case-insensitively.
        self.ok(self.sh('hash_a() { printf "0x%s" "$(printf "A%.0s" {1..64})"; }\ncheck_points "$1" 20 hash_a', points))

    # --- restore ------------------------------------------------------------

    def test_partial_restore_does_not_fetch_missing_component(self):
        group = manifest()
        group["components"]["l1-interface"] = None
        self.ok(self.restore(group))
        restores = [c for c in self.calls() if c.startswith("restore ")]
        self.assertEqual(restores, ["restore dogecoin force=", "restore l2reth force="])
        self.assertEqual(json.loads(self.state.read_text())["status"], "complete")
        self.assertFalse(any(c.startswith("up") for c in self.compose_calls()))
        self.assertIn("stop l2reth-node l1-interface dogecoin-node", self.compose_calls())

    def real_l1_group(self):
        """A one-component group over the L1 fixture archive, restored by the real worker."""
        from test_l1_snapshot import SnapshotTests
        fixture = SnapshotTests()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        first, target, stop_log = fixture.restore()
        self.assertEqual(first.returncode, 0, first.stderr)
        package = fixture.root / "package" / NETWORK
        self.config["services"]["l1-interface"]["image"] = "fixture"
        group = manifest()
        group["components"]["dogecoin"] = None
        group["components"]["l2reth"] = None
        entry = group["components"]["l1-interface"]
        entry["compatible_images"] = ["fixture"]
        archive = fixture.data / ".snapshot-cache/l1-interface/snapshot.tar.gz"
        with tarfile.open(archive) as content:
            extracted_size = sum(m.size for m in content)
        entry["archive"] = {"url": "https://example.invalid/snapshot.tar.gz",
                            "sha256": hashlib.sha256(archive.read_bytes()).hexdigest(),
                            "size_bytes": archive.stat().st_size, "uncompressed_bytes": extracted_size}
        self.env = dict(fixture.restore_env, TEST_DIR=str(self.dir))
        stubs = f'''
unset -f component_restore
. "{SCRIPTS}/snapshot-group.sh"
SG_ROOT="{package}"
SG_DATA="{fixture.data}"
SG_STATE="$SG_DATA/.snapshot-group-state.json"
SG_ENV_FILE="{package}/.env"
compose() {{ log "compose $*"; }}
release_identity() {{ cat "$T/identity.json"; }}
'''
        return group, target, fixture, stubs

    def test_group_runs_real_component_restore_with_pinned_metadata(self):
        group, target, fixture, stubs = self.real_l1_group()
        self.ok(self.restore(group, force=True, extra=stubs))
        self.assertTrue((target / "replay.sqlite").exists())
        state = json.loads((fixture.data / ".snapshot-group-state.json").read_text())
        self.assertEqual(state["applied"], ["l1-interface"])
        self.assertEqual(state["status"], "complete")

    def test_group_replay_mismatch_keeps_existing_l1_data(self):
        group, target, fixture, stubs = self.real_l1_group()
        group["components"]["l1-interface"]["replay"]["state_hash"] = "d" * 64
        (target / "marker").write_text("live data")
        result = self.fails(self.restore(group, force=True, extra=stubs), "l1-interface restore failed")
        self.assertIn("replay state_hash does not match", result.stderr)
        self.assertEqual((target / "marker").read_text(), "live data")
        state = json.loads((fixture.data / ".snapshot-group-state.json").read_text())
        self.assertEqual((state["status"], state["applied"]), ("restoring", []))

    def test_component_restore_passes_pinned_entry_without_legacy_overrides(self):
        package = self.dir / "package"
        write_executable(package / "scripts/restore-snapshot.sh",
                         '#!/usr/bin/env bash\n{ printf "%s\\n" "$*"; env | grep -E "^(DOGEOS_GROUP|SNAPSHOT_|L2RETH_SNAPSHOT_)" | sort; } > "$TEST_DIR/worker"\n')
        self.env = dict(self.env, SNAPSHOT_INDEX_URL="https://x.invalid/i.json", L2RETH_SNAPSHOT_URL="https://x.invalid/a")
        entry = manifest()["components"]["l2reth"]
        self.ok(self.sh(f'unset -f component_restore; . "{SCRIPTS}/snapshot-group.sh"; SG_ROOT="{package}"; '
                        'SG_ENV_FILE="$T/.env"; component_restore l2reth "$1" 1', json.dumps(entry)))
        worker = (self.dir / "worker").read_text().splitlines()
        self.assertEqual(worker[0], "--no-start --snapshot-url https://example.invalid/l2reth.tar.gz --sha256 "
                         + "b" * 64 + " --force l2reth " + str(self.dir / ".env"))
        self.assertIn("DOGEOS_GROUP_RESTORE=1", worker)
        self.assertEqual(json.loads(next(l for l in worker if l.startswith("DOGEOS_GROUP_ENTRY="))[19:]), entry)
        self.assertFalse(any(l.startswith(("SNAPSHOT_", "L2RETH_SNAPSHOT_")) for l in worker))

    def test_failed_restore_blocks_start_and_different_group(self):
        self.write("restore_fail", "dogecoin\n")
        self.fails(self.restore(manifest(), no_start=False), "dogecoin restore failed")
        self.fails(self.start(), "interrupted")
        other = manifest()
        other["group_id"] = "different"
        self.fails(self.restore(other, force=True), "same immutable")
        self.assertFalse(any(c.startswith("up") for c in self.compose_calls()))

    def test_retained_live_downstream_cannot_use_stale_receipt(self):
        (self.path / "l2reth").mkdir()
        (self.path / "l2reth/data").write_text("progressed beyond original snapshot")
        self.save_state({"status": "complete", "effective_manifest": manifest()})
        group = manifest()
        group["group_id"] = "new"
        group["components"]["l2reth"] = None
        self.fails(self.restore(group, force=True), "unknown current dependencies")
        self.assertFalse(self.calls())

    def test_resume_uses_pinned_manifest_and_skips_completed_components(self):
        self.write("restore_fail", "l1-interface\n")
        self.fails(self.restore(manifest()), "l1-interface restore failed")
        self.assertEqual(json.loads(self.state.read_text())["applied"], ["dogecoin"])
        (self.dir / "restore_fail").unlink()
        (self.dir / "log").unlink()
        output = self.ok(self.sh('resolve_restore_group one unused "$T"; restore "$FETCHED_GROUP" 1 1',
                                 extra='\nselect_group() { echo "must not fetch a new catalog" >&2; exit 98; }\n'))
        self.assertEqual([c for c in self.calls() if c.startswith("restore ")],
                         ["restore l1-interface force=1", "restore l2reth force=1"])
        self.assertIn("dogecoin: already restored by this interrupted group", output)
        self.assertEqual(json.loads(self.state.read_text())["applied"], list(COMPONENTS))
        # Another group id cannot take over the interrupted pinned restore.
        self.save_state({**json.loads(self.state.read_text()), "status": "restoring"})
        self.fails(self.sh('resolve_restore_group other unused "$T"'), "retry pinned group one")

    def test_force_required_before_stop_or_journal(self):
        (self.path / "l2reth").mkdir()
        (self.path / "l2reth/data").write_text("existing")
        self.fails(self.restore(manifest()), "--force")
        self.assertFalse(self.calls())
        self.assertFalse(self.state.exists())

    def test_same_group_id_cannot_change(self):
        self.ok(self.restore(manifest()))
        changed = manifest()
        changed["components"]["dogecoin"]["archive"]["sha256"] = "f" * 64
        self.fails(self.restore(changed, force=True), "republished")

    def test_dogecoin_volume_name_from_config(self):
        volume = {"services": {"dogecoin-node": {"volumes": [
                      {"type": "volume", "source": "dogecoin_data", "target": "/data"}]}},
                  "volumes": {"dogecoin_data": {"name": "custom_dogecoin_data"}}}
        self.assertEqual(self.ok(self.sh("dogecoin_volume <<<\"$1\"", json.dumps(volume))), "custom_dogecoin_data")
        bind = {"services": {"dogecoin-node": {"volumes": [
                    {"type": "bind", "source": "/srv/data/dogecoin", "target": "/data"}]}}}
        self.assertEqual(self.ok(self.sh("dogecoin_volume <<<\"$1\"", json.dumps(bind))), "")
        self.fails(self.sh("dogecoin_volume <<<\"$1\"", json.dumps({"services": {"dogecoin-node": {}}})),
                   "must mount its data at /data")

    def test_existing_dogecoin_volume_rejected_before_stop_or_journal(self):
        self.write("doge_volume", "dogeos-rpc-package_dogecoin_data")
        self.write("volumes", "dogeos-rpc-package_dogecoin_data\n")
        # --force never replaces a Docker volume, so it does not bypass the check.
        self.fails(self.restore(manifest(), force=True), "DOGECOIN_VOLUME_NAME")
        self.assertFalse(self.calls())
        self.assertFalse(self.state.exists())
        # Retaining the populated volume (a group without Dogecoin) is allowed.
        group = manifest()
        group["components"]["dogecoin"] = None
        self.ok(self.restore(group, force=True))
        self.assertEqual([c for c in self.calls() if c.startswith("restore ")],
                         ["restore l1-interface force=1", "restore l2reth force=1"])

    def test_l2_genesis_mountpoint_is_not_chain_data(self):
        # Docker creates this mountpoint when the l2reth container starts.
        (self.path / "l2reth/genesis").mkdir(parents=True)
        (self.path / "l2reth/genesis/genesis.json").touch()
        l1_only = manifest()
        l1_only["components"]["dogecoin"] = None
        l1_only["components"]["l2reth"] = None
        self.ok(self.restore(l1_only))
        self.assertEqual([c for c in self.calls() if c.startswith("restore ")], ["restore l1-interface force="])
        # Real chain data still counts.
        (self.path / "l2reth/db").mkdir()
        other = manifest()
        other["group_id"] = "with-l2"
        self.fails(self.restore(other), "--force")

    def upgrade_package(self):
        # A later release changes service images and genesis fork settings.
        for service in self.config["services"].values():
            service["image"] = "image:2"
        identity = {"genesis_sha256": "f" * 64, "protocol_context_sha256": "e" * 64}
        self.write("identity.json", json.dumps(identity))
        return identity

    def test_partial_restore_retains_checkpoints_recorded_before_upgrade(self):
        old = manifest()
        self.save_state({"status": "complete", "effective_manifest": old})
        identity = self.upgrade_package()
        group = manifest()
        group["group_id"] = "l2-only"
        group["identity"] = identity
        group["components"]["dogecoin"] = None
        group["components"]["l1-interface"] = None
        group["components"]["l2reth"]["compatible_images"] = ["image:2"]
        self.ok(self.restore(group, force=True))
        self.assertEqual([c for c in self.calls() if c.startswith("restore ")], ["restore l2reth force=1"])
        effective = json.loads(self.state.read_text())["effective_manifest"]
        self.assertEqual(effective["identity"], group["identity"])
        self.assertEqual(effective["components"]["dogecoin"], old["components"]["dogecoin"])
        self.assertEqual(effective["components"]["l1-interface"], old["components"]["l1-interface"])
        # A new group must still match the current package.
        incompatible = copy.deepcopy(group)
        incompatible["group_id"] = "old-image"
        incompatible["components"]["l2reth"]["compatible_images"] = ["image:1"]
        self.fails(self.restore(incompatible, force=True), "image incompatible")

    # --- startup ------------------------------------------------------------

    def assert_last_up_is_l2(self):
        self.assertEqual(self.compose_calls()[-1], "up -d --no-deps l2reth-node")

    def test_start_waits_for_doge_then_l1_then_l2(self):
        self.set_doge(ibd=True)
        on_sleep = f'''
on_sleep() {{
  if grep -q "up -d l1-interface" "$T/log" || grep -q "^http " "$T/log"; then echo "L1 started early" >&2; exit 97; fi
  printf '%s' '{json.dumps({"chain": "test" if NETWORK == "testnet" else "main", "pruned": False,
                            "initialblockdownload": False, "blocks": 100, "headers": 100})}' > "$T/doge.json"
}}
'''
        output = self.ok(self.start(manifest(), extra=on_sleep))
        calls = self.compose_calls()
        self.assertEqual(calls[0], "stop l2reth-node l1-interface")
        self.assertLess(calls.index("up -d dogecoin-node"), calls.index("up -d l1-interface"))
        if NETWORK == "testnet":
            self.assertNotIn("up -d --force-recreate l1-interface-init-fetch-sqlite", calls)
        self.assert_last_up_is_l2()
        self.assertIn("Dogecoin initial synchronization is incomplete; retrying in 5 seconds", output)
        self.assertIn("L2Reth checkpoint verified at height 10", output)

    def test_bootstrap_job_is_rerun_when_configured(self):
        self.config["services"]["l1-interface-init-fetch-sqlite"] = {"image": "curl"}
        self.ok(self.start(manifest()))
        calls = self.compose_calls()
        self.assertLess(calls.index("up -d --force-recreate l1-interface-init-fetch-sqlite"),
                        calls.index("up -d l1-interface"))

    def test_external_dogecoin_is_not_started(self):
        self.write("external", "http://external:1234")
        group = manifest()
        group["components"]["dogecoin"] = None
        self.ok(self.start(group))
        self.assertNotIn("up -d dogecoin-node", self.compose_calls())
        self.assert_last_up_is_l2()

    def test_crash_looping_upstream_is_reported_while_waiting(self):
        self.set_doge(ibd=True)
        self.write("containers.json", json.dumps({"dogecoin-node": [2, "running"], "l1-interface": [0, "running"]}))
        doge_ready = json.dumps({"chain": "test" if NETWORK == "testnet" else "main", "pruned": False,
                                 "initialblockdownload": False, "blocks": 100, "headers": 100})
        on_sleep = f'''
on_sleep() {{
  if [ "$SLEEPS" -eq 1 ]; then
    echo '{{"dogecoin-node": [3, "restarting"], "l1-interface": [0, "running"]}}' > "$T/containers.json"
  else
    printf '%s' '{doge_ready}' > "$T/doge.json"
  fi
}}
'''
        output = self.ok(self.start(manifest(), extra=on_sleep))
        lines = [line for line in output.splitlines() if "WARNING" in line]
        # Restarts before this start are not counted; a stable container gets no warning.
        self.assertEqual(len(lines), 1, output)
        self.assertIn("dogecoin-node container is restarting, restarted 1 time(s) during this wait", lines[0])
        self.assertIn("DOGECOIN_MEM_LIMIT", lines[0])

    def test_wrong_dogecoin_network_or_pruned_node_stops(self):
        info = {"chain": "other", "pruned": False, "initialblockdownload": False, "blocks": 100, "headers": 100}
        self.write("doge.json", json.dumps(info))
        self.fails(self.start(manifest()), "wrong network")
        info["chain"] = "test" if NETWORK == "testnet" else "main"
        info["pruned"] = True
        self.write("doge.json", json.dumps(info))
        self.fails(self.start(manifest()), "unpruned")
        self.assertNotIn("up -d l1-interface", self.compose_calls())

    def test_l1_readiness_failure_keeps_l2_stopped(self):
        self.write("ready.json", '{"ready": false}')
        on_sleep = '''
on_sleep() {
  if grep -q "up -d --no-deps l2reth-node" "$T/log"; then echo "L2 started early" >&2; exit 97; fi
  echo '{"ready": true}' > "$T/ready.json"
}
'''
        output = self.ok(self.start(manifest(), extra=on_sleep))
        self.assertIn("L1 replay is not ready; retrying in 5 seconds", output)
        self.assert_last_up_is_l2()

    def test_l1_hash_mismatch_never_starts_l2(self):
        self.write("l1_hash", "b" * 64)
        self.fails(self.start(manifest()), "hash mismatch")
        self.assertNotIn("up -d --no-deps l2reth-node", self.compose_calls())

    def start_with_l2(self, l2_height, l2_hash):
        self.write("l2_height", hex(l2_height))
        self.write("l2_hash", l2_hash)
        return self.start(manifest())

    def test_l2_checkpoint_verified_after_start(self):
        output = self.ok(self.start_with_l2(10, "A" * 64))
        self.assertIn("L2Reth checkpoint verified at height 10", output)
        self.assert_last_up_is_l2()

    def test_l2_hash_mismatch_stops_l2(self):
        self.fails(self.start_with_l2(10, "b" * 64), "L2Reth checkpoint hash mismatch at height 10")
        self.assertEqual(self.compose_calls()[-2:], ["up -d --no-deps l2reth-node", "stop l2reth-node"])

    def test_l2_below_checkpoint_is_reported_not_awaited(self):
        output = self.ok(self.start_with_l2(9, "b" * 64))
        self.assertIn("head 9 is below checkpoint height 10", output)
        self.assertNotEqual(self.compose_calls()[-1], "stop l2reth-node")

    def test_unpublished_l2_rpc_skips_checkpoint(self):
        self.write("l2_unpublished", "")
        output = self.ok(self.start_with_l2(10, "b" * 64))
        self.assertIn("L2Reth checkpoint not verified", output)
        self.assert_last_up_is_l2()

    def test_start_without_l2_snapshot_skips_l2_checkpoint(self):
        group = manifest()
        group["components"]["l2reth"] = None
        self.ok(self.start(group))
        self.assertFalse(any(c.startswith("rpc l2") for c in self.calls()))
        self.assert_last_up_is_l2()

    def test_start_without_group_state(self):
        self.ok(self.start())
        self.assertFalse(any(c.startswith("rpc l2") for c in self.calls()))
        self.assert_last_up_is_l2()

    def test_start_after_package_upgrade_keeps_checkpoint_gates(self):
        self.save_state({"status": "complete", "effective_manifest": manifest()})
        self.upgrade_package()
        self.ok(self.start())
        self.assert_last_up_is_l2()
        # The saved checkpoints are still enforced after the upgrade.
        (self.dir / "log").unlink()
        self.write("l1_hash", "b" * 64)
        self.fails(self.start(), "hash mismatch")
        self.assertNotIn("up -d --no-deps l2reth-node", self.compose_calls())

    def test_start_recreates_dogecoin_attached_to_another_volume(self):
        self.write("stale", "")
        self.ok(self.start(manifest()))
        self.assertIn("up -d --force-recreate dogecoin-node", self.compose_calls())
        self.assertNotIn("up -d dogecoin-node", self.compose_calls())

    # --- Docker and HTTP helpers -------------------------------------------

    def fake_docker(self, body):
        write_executable(self.bindir / "docker", "#!/usr/bin/env bash\n"
                         'printf "%s\\n" "$*" >> "$TEST_DIR/docker.log"\n' + body)

    def test_container_state_never_raises(self):
        real = f'\nunset -f container_state; . "{SCRIPTS}/snapshot-group.sh"; SG_COMPOSE=(docker compose)\n'
        self.fake_docker("exit 1\n")
        self.assertEqual(self.ok(self.sh('printf "[%s]" "$(container_state dogecoin-node)"', extra=real)), "[]")
        self.fake_docker('case "$*" in *" ps "*) echo 0123abcd ;; *inspect*) echo "4 restarting" ;; esac\n')
        self.assertEqual(self.ok(self.sh('printf "[%s]" "$(container_state dogecoin-node)"', extra=real)),
                         "[4 restarting]")
        self.fake_docker('case "$*" in *" ps "*) echo 0123abcd ;; *inspect*) echo "garbage" ;; esac\n')
        self.assertEqual(self.ok(self.sh('printf "[%s]" "$(container_state dogecoin-node)"', extra=real)), "[]")

    def test_doge_volume_stale_compares_container_mount(self):
        real = f'\nunset -f doge_volume_stale; . "{SCRIPTS}/snapshot-group.sh"; SG_COMPOSE=(docker compose)\n'
        check = 'if doge_volume_stale; then echo stale; else echo current; fi'
        self.write("doge_volume", "new_dogecoin_data")
        for mounted, expected in (("old_dogecoin_data", "stale"), ("new_dogecoin_data", "current")):
            with self.subTest(mounted=mounted):
                mounts = json.dumps([{"Type": "bind", "Destination": "/entrypoint.sh"},
                                     {"Type": "volume", "Name": mounted, "Destination": "/data"}])
                self.fake_docker(f'case "$*" in *" ps "*) echo 0123abcd ;; *inspect*) echo \'{mounts}\' ;; esac\n')
                self.assertEqual(self.ok(self.sh(check, extra=real)).strip(), expected)
                self.assertTrue((self.dir / "docker.log").read_text().splitlines()[-1].endswith(" 0123abcd"))
        # No container yet, or a bind-mounted data directory: nothing to recreate.
        self.fake_docker('exit 0\n')
        self.assertEqual(self.ok(self.sh(check, extra=real)).strip(), "current")
        (self.dir / "doge_volume").unlink()
        (self.dir / "docker.log").unlink()
        self.assertEqual(self.ok(self.sh(check, extra=real)).strip(), "current")
        self.assertFalse((self.dir / "docker.log").exists())

    def http(self, curl_body, url="http://127.0.0.1:9090/health", user="", password=""):
        write_executable(self.bindir / "curl", "#!/usr/bin/env bash\n" + curl_body)
        real = f'\nunset -f http_json; . "{SCRIPTS}/snapshot-group.sh"\n'
        return self.sh('if out="$(http_json "$1" "" "$2" "$3")"; then printf "ok:%s" "$out"; else echo pending; fi',
                       url, user, password, extra=real)

    def test_service_still_starting_is_pending(self):
        # A published port whose service is not listening yet refuses, resets
        # or closes the connection (curl exits 7, 56 or 52) or times out (28).
        for code in (7, 52, 56, 28):
            with self.subTest(code=code):
                self.assertEqual(self.ok(self.http(f"exit {code}\n")).strip(), "pending")
        self.assertEqual(self.ok(self.http("printf '{}\\n302'\n")).strip(), "pending")
        self.assertEqual(self.ok(self.http("printf 'not json\\n200'\n")).strip(), "pending")
        self.assertEqual(self.ok(self.http("printf '{\"ready\": true}\\n200'\n")), 'ok:{"ready": true}')

    def test_http_credentials_never_appear_on_the_command_line(self):
        record = ('printf "%s\\n" "$*" > "$TEST_DIR/curl.args"\n'
                  'case " $* " in *" -K - "*) cat > "$TEST_DIR/curl.header" ;; esac\n'
                  "printf '{}\\n200'\n")
        self.ok(self.http(record, "http://user%40x:pa%3Ass@node.invalid:22555/"))
        args = (self.dir / "curl.args").read_text()
        self.assertNotIn("pa%3Ass", args)
        self.assertNotIn("pa:ss", args)
        self.assertIn("http://node.invalid:22555/", args)
        import base64
        self.assertEqual((self.dir / "curl.header").read_text().strip(),
                         'header = "Authorization: Basic ' + base64.b64encode(b"user@x:pa:ss").decode() + '"')
        self.ok(self.http(record, "http://node.invalid:22555/", "rpcuser", "secret"))
        self.assertNotIn("secret", (self.dir / "curl.args").read_text())

    # --- command line ---------------------------------------------------------

    def cli_package(self, identity_exit=0):
        root = self.dir / "package"
        write_executable(root / "scripts/p2p-identity.sh", f"#!/usr/bin/env bash\nexit {identity_exit}\n")
        return f'''
SG_ROOT="{root}"
stack_init() {{ :; }}
'''

    def test_concurrent_run_names_the_lock(self):
        lock_path = self.path / ".snapshot-group.lock"
        with lock_path.open("a") as held:
            fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = self.sh('sg_main start', extra=self.cli_package())
        self.fails(result, "another snapshot-group.sh .* is running")
        self.assertIn(str(lock_path), result.stderr)
        self.assertFalse(self.compose_calls())

    def test_failed_identity_check_exits_without_a_second_error(self):
        result = self.sh('sg_main start', extra=self.cli_package(identity_exit=1))
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("ERROR", result.stderr)
        self.assertFalse(self.compose_calls())

    def test_restore_requires_a_group(self):
        self.fails(self.sh('sg_main restore', extra=self.cli_package()), "explicit group id or latest")

    def test_doge_check_points_checks_all_checkpoints_even_when_exec_reads_stdin(self):
        bindir = self.dir / "doge-stdin-bin"
        good_hash = "a" * 64
        bad_hash = "f" * 64
        write_executable(bindir / "docker", f"""#!/usr/bin/env bash
# Simulate `docker compose exec -T` consuming stdin from the calling shell.
cat >/dev/null
height="${{@: -1}}"
if [ "$height" = 100 ]; then
  printf '%s\\n' "{good_hash}"
else
  printf '%s\\n' "{bad_hash}"
fi
""")
        env = dict(self.env)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        points = json.dumps([{"height": 100, "hash": good_hash}, {"height": 99, "hash": good_hash}])
        result = call("snapshot-group.sh",
                      'SG_EXTERNAL_DOGE=""; SG_COMPOSE=(docker compose); check_points "$1" 200 doge_hash',
                      points, env=env)
        self.fails(result, "checkpoint hash mismatch at height 99")

    def test_has_data_follows_symlinked_component_dir(self):
        real_l2 = self.dir / "external-l2reth"
        (real_l2 / "db").mkdir(parents=True)
        (real_l2 / "db/mdbx.dat").write_text("chain")
        (self.path / "l2reth").symlink_to(real_l2)
        result = self.sh('has_data "$SG_DATA/l2reth"')
        self.assertEqual(result.returncode, 0, result.stderr)
        # Replacing upstream while retaining symlinked L2 data must be rejected.
        group = manifest()
        group["components"]["l2reth"] = None
        self.fails(self.sh('restore "$1" "" 1', json.dumps(group)),
                   "cannot replace upstream while retaining live l2reth data")

    def test_manifest_rejects_float_integers_and_invalid_calendar_dates(self):
        raw_float = json.dumps(manifest()).replace('"size_bytes": 100', '"size_bytes": 100.0', 1)
        self.fails(self.sh('validate_manifest "$1"', raw_float), "size_bytes")
        raw_exp = json.dumps(manifest()).replace('"height": 100', '"height": 1E+2', 1)
        self.fails(self.sh('validate_manifest "$1"', raw_exp), "checkpoint height")
        for bad_ts in ("2026-02-30T00:00:00Z", "2026-02-28T23:59:60Z", "2025-02-29T12:00:00Z"):
            with self.subTest(ts=bad_ts):
                bad = manifest()
                bad["published_at"] = bad_ts
                self.fails(self.sh('validate_manifest "$1"', json.dumps(bad)), "timestamps must be UTC")


if __name__ == "__main__":
    unittest.main()
