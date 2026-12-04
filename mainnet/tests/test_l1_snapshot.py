"""Offline snapshot contract tests; no daemon, downloads, or live node data."""

import copy
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tarfile
import tempfile
import unittest

from shell import NETWORK_DIR, environment, gnu_path, run_script

NETWORK = NETWORK_DIR.name
DATABASES = ("l1-interface.sqlite", "replay.sqlite", "replay.artifacts/eth_da_artifacts.sqlite")
HISTORY = "l1-interface-historical-artifact.sqlite"
FIXED_ENV = {
    "DOGEOS_L1_INTERFACE_DATABASE_URL": "sqlite:///data/l1-interface.sqlite",
    "DOGEOS_L1_INTERFACE_REPLAY_READ__SQLITE_PATH": "/data/replay.sqlite",
}


class ValidationError(AssertionError):
    pass


class Validator:
    """Runs scripts/validate-l1-snapshot.sh; raises ValidationError(stderr) on failure."""
    def __init__(self, env):
        self.env = env

    def run(self, *args, stdin=None):
        result = run_script("validate-l1-snapshot.sh", *args, env=self.env, stdin=stdin)
        if result.returncode:
            raise ValidationError(result.stderr)
        return result.stdout.strip()

    def validate_config(self, config, network):
        return self.run("config", "--network", network, stdin=json.dumps(config))

    def validate_archive(self, archive, historical):
        self.run("archive", archive, "--network", NETWORK, "--historical", historical)

    def validate_extracted(self, directory, historical, replay=None):
        extra = () if replay is None else ("--replay", json.dumps(replay))
        self.run("extracted", directory, "--network", NETWORK, "--historical", historical, *extra)


class SnapshotTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="l1-snapshot-test-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.validator = Validator(environment(bindir=gnu_path(self.root / "gnu")))
        self.source = self.root / "source/l1-interface"
        for name in (*DATABASES, HISTORY):
            path = self.source / name
            path.parent.mkdir(parents=True, exist_ok=True)
            conn = sqlite3.connect(path)
            conn.execute("CREATE TABLE fixture(value TEXT)")
            conn.execute("INSERT INTO fixture VALUES ('snapshot data')")
            if name == "replay.sqlite":
                conn.execute("CREATE TABLE replay_manifest(id INTEGER PRIMARY KEY, validated_up_to INTEGER, "
                             "discovered_up_to INTEGER, validated_tip_state_hash TEXT)")
                conn.execute("INSERT INTO replay_manifest VALUES (1, 10, 10, ?)", ("c" * 64,))
            conn.commit()
            conn.close()
        (self.source / "replay.artifacts/eth_da_artifacts").mkdir()
        self.history = hashlib.sha256((self.source / HISTORY).read_bytes()).hexdigest()
        self.data = self.root / "data"
        self.config = {"services": {
            "l2reth-node": {"image": "fixture", "volumes": [
                {"type": "bind", "source": str(self.data / "l2reth"), "target": "/l2reth"}]},
            "l1-interface": {"image": "fixture", "environment": {
                **FIXED_ENV,
                "DOGEOS_L1_INTERFACE_EVENT_PLANE_ARTIFACT_PATH": "/data/" + HISTORY,
            }, "volumes": [{"type": "bind", "source": str(self.data / "l1-interface"), "target": "/data"}]},
            "l1-interface-init-fetch-sqlite": {"environment": {
                "DOGEOS_L1_INTERFACE_REPLAY_READ__SQLITE_PATH": "/data/replay.sqlite",
                "DOGEOS_L1_INTERFACE_EVENT_PLANE_ARTIFACT_PATH": "/data/" + HISTORY,
                "ARTIFACT_URL": "https://example.invalid/history-" + self.history + ".sqlite",
            }, "volumes": [{"type": "bind", "source": str(self.data / "l1-interface"), "target": "/data"}]},
        }}

    def archive(self, extra=None):
        path = self.root / "snapshot.tar.gz"
        with tarfile.open(path, "w:gz") as out:
            out.add(self.source, arcname="l1-interface")
            if extra:
                info, data = extra
                out.addfile(info, io.BytesIO(data) if data else None)
        return path

    def test_valid_complete_snapshot(self):
        self.validator.validate_archive(self.archive(), self.history)
        self.validator.validate_extracted(self.source, self.history)

    def test_mainnet_history_is_optional(self):
        (self.source / HISTORY).unlink()
        self.validator.validate_archive(self.archive(), "none")
        self.validator.validate_extracted(self.source, "none")

    def test_missing_files_rejected(self):
        for name in DATABASES:
            with self.subTest(name=name):
                path = self.source / name
                original = path.read_bytes()
                path.unlink()
                with self.assertRaises(ValidationError):
                    self.validator.validate_archive(self.archive(), self.history)
                path.write_bytes(original)

    def test_pinned_history_may_be_omitted(self):
        # The bootstrap job downloads and verifies a checksum-pinned artifact.
        (self.source / HISTORY).unlink()
        self.validator.validate_archive(self.archive(), self.history)
        self.validator.validate_extracted(self.source, self.history)

    def test_unpinned_history_is_required(self):
        (self.source / HISTORY).unlink()
        with self.assertRaises(ValidationError):
            self.validator.validate_archive(self.archive(), "required")
        with self.assertRaises(ValidationError):
            self.validator.validate_extracted(self.source, "required")

    def test_missing_blob_directory_rejected(self):
        (self.source / "replay.artifacts/eth_da_artifacts").rmdir()
        with self.assertRaises(ValidationError):
            self.validator.validate_archive(self.archive(), self.history)

    def test_invalid_archive_members(self):
        for name in ("l1-interface/replay.sqlite", "l1-interface/.env",
                     "l1-interface/l1-interface/replay.sqlite", "l1-interface/../outside",
                     "/outside", "l1-interface/replay.sqlite-wal",
                     "l1-interface/replay.artifacts/nested/password.env",
                     "./l1-interface/replay.artifacts/extra", "l1-interface//replay.artifacts/extra"):
            with self.subTest(name=name):
                info = tarfile.TarInfo(name)
                info.size = 1
                with self.assertRaises(ValidationError):
                    self.validator.validate_archive(self.archive((info, b"x")), self.history)

    def test_links_and_special_members_rejected(self):
        for kind in (tarfile.SYMTYPE, tarfile.LNKTYPE, tarfile.FIFOTYPE):
            with self.subTest(kind=kind):
                info = tarfile.TarInfo("l1-interface/replay.artifacts/link")
                info.type = kind
                info.linkname = "/outside"
                with self.assertRaises(ValidationError):
                    self.validator.validate_archive(self.archive((info, None)), self.history)

    def test_corrupt_sqlite_and_wrong_history_rejected(self):
        with self.assertRaises(ValidationError):
            self.validator.validate_extracted(self.source, "0" * 64)
        (self.source / "replay.sqlite").write_bytes(b"not a SQLite database")
        with self.assertRaises(ValidationError):
            self.validator.validate_extracted(self.source, self.history)

    def test_group_replay_metadata_must_match_snapshot(self):
        replay = {"validated_up_to": 10, "discovered_up_to": 10, "state_hash": "c" * 64}
        self.validator.validate_extracted(self.source, self.history, replay)
        for key, value in (("validated_up_to", 9), ("discovered_up_to", 11), ("state_hash", "d" * 64)):
            with self.assertRaisesRegex(ValidationError, "replay " + key + " does not match"):
                self.validator.validate_extracted(self.source, self.history, {**replay, key: value})
        # A component restore has no group metadata to compare.
        self.validator.validate_extracted(self.source, self.history)

    def test_replay_metadata_needs_a_replay_manifest(self):
        replay = {"validated_up_to": 10, "discovered_up_to": 10, "state_hash": "c" * 64}
        conn = sqlite3.connect(self.source / "replay.sqlite")
        conn.execute("DELETE FROM replay_manifest")
        conn.commit()
        with self.assertRaisesRegex(ValidationError, "no replay manifest row"):
            self.validator.validate_extracted(self.source, self.history, replay)
        conn.execute("DROP TABLE replay_manifest")
        conn.commit()
        conn.close()
        with self.assertRaisesRegex(ValidationError, "cannot read the replay manifest"):
            self.validator.validate_extracted(self.source, self.history, replay)

    def test_fixed_config(self):
        self.assertEqual(self.validator.validate_config(self.config, "testnet"), self.history)
        mainnet = copy.deepcopy(self.config)
        del mainnet["services"]["l1-interface"]["environment"]["DOGEOS_L1_INTERFACE_EVENT_PLANE_ARTIFACT_PATH"]
        self.assertEqual(self.validator.validate_config(mainnet, "mainnet"), "none")

    def test_changed_paths_rejected(self):
        for field in (*FIXED_ENV, "DOGEOS_L1_INTERFACE_EVENT_PLANE_ARTIFACT_PATH"):
            with self.subTest(field=field):
                config = copy.deepcopy(self.config)
                config["services"]["l1-interface"]["environment"][field] = "/somewhere/else"
                with self.assertRaises(ValidationError):
                    self.validator.validate_config(config, NETWORK)
        for target in ("/data", "/data/replay.sqlite"):
            config = copy.deepcopy(self.config)
            config["services"]["l1-interface"]["volumes"].append(
                {"type": "bind", "source": "/other", "target": target})
            with self.assertRaises(ValidationError):
                self.validator.validate_config(config, NETWORK)
        config = copy.deepcopy(self.config)
        config["services"]["l1-interface"]["volumes"][0]["source"] = "/other"
        with self.assertRaises(ValidationError):
            self.validator.validate_config(config, NETWORK)

    def test_entrypoint_rejects_legacy_path_overrides_before_writing(self):
        script = NETWORK_DIR / "scripts/l1-interface_entrypoint.sh"
        for field in (*FIXED_ENV, "DOGEOS_L1_INTERFACE_EVENT_PLANE_ARTIFACT_PATH"):
            with self.subTest(field=field):
                env = dict(os.environ, **self.config["services"]["l1-interface"]["environment"])
                env[field] = "/invalid/custom/path"
                result = subprocess.run(["sh", str(script)], env=env, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("must be", result.stderr)

    @unittest.skipUnless(NETWORK == "testnet", "only testnet has a bootstrap downloader")
    def test_bootstrap_rejects_partial_existing_data(self):
        # Execute the actual downloader prefix before it reaches any download.
        # Substitute only the fixed /data mount with a temporary test directory.
        import textwrap
        compose = (NETWORK_DIR / "docker-compose.yml").read_text()
        prefix = compose.split("        set -eu", 1)[1].split("        # --- Task 1:", 1)[0]
        script = "set -eu\n" + textwrap.dedent(prefix).replace("$$", "$")
        script = script.replace("/data/l1-interface.sqlite", str(self.source / "l1-interface.sqlite"))
        env = dict(os.environ, DOGEOS_L1_INTERFACE_REPLAY_READ__SQLITE_PATH=str(self.source / "replay.sqlite"))
        valid = subprocess.run(["sh", "-c", script], env=env, capture_output=True, text=True)
        self.assertEqual(valid.returncode, 0, valid.stderr)
        (self.source / "replay.sqlite").unlink()
        partial = subprocess.run(["sh", "-c", script], env=env, capture_output=True, text=True)
        self.assertNotEqual(partial.returncode, 0)
        self.assertIn("Incomplete L1 data", partial.stderr)
        (self.source / "l1-interface.sqlite").unlink()
        fresh = subprocess.run(["sh", "-c", script], env=env, capture_output=True, text=True)
        self.assertEqual(fresh.returncode, 0, fresh.stderr)

    def restore(self, bad_sqlite=False, fail_stop=False, component="l1-interface", missing_key=False,
                genesis_only=False):
        package = self.root / "package" / NETWORK
        shutil.copytree(NETWORK_DIR / "scripts", package / "scripts")
        (package / ".env").write_text("# fixture; mocked Compose supplies resolved config\n")
        target = self.data / component
        target.mkdir(parents=True)
        if genesis_only:
            # Mountpoint Docker creates for the package genesis file.
            (target / "genesis").mkdir()
            (target / "genesis/genesis.json").touch()
        else:
            (target / "original").write_text("keep me")
        if bad_sqlite:
            (self.source / "replay.sqlite").write_bytes(b"bad database")
        archive = self.archive()
        if component == "l2reth":
            with tarfile.open(archive, "w:gz") as out:
                for name in ("db/mdbx.dat", "db/scroll.db", "static_files/header", "rocksdb/CURRENT"):
                    item = tarfile.TarInfo("l2reth/" + name)
                    item.size = 1
                    out.addfile(item, io.BytesIO(b"x"))
            key = self.data / "l2reth-identity/discovery-secret"
            if not missing_key:
                key.parent.mkdir()
                key.write_text("0" * 63 + "1")  # Public test vector only.
                key.chmod(0o600)
            self.config["services"]["l2reth-node"]["volumes"].append({
                "type": "bind", "source": str(key), "target": "/run/dogeos/l2reth-p2p.key",
                "read_only": True, "bind": {"create_host_path": False}})
        cache = self.data / ".snapshot-cache" / component
        cache.mkdir(parents=True)
        shutil.copyfile(archive, cache / archive.name)
        config_file = self.root / "config.json"
        config_file.write_text(json.dumps(self.config))
        bindir = self.root / "bin"
        bindir.mkdir()
        docker = bindir / "docker"
        docker.write_text("#!/usr/bin/env python3\nimport os,sys\nfrom pathlib import Path\n"
                          "if 'config' in sys.argv: print(Path(os.environ['TEST_CONFIG']).read_text())\n"
                          "elif 'stop' in sys.argv or 'down' in sys.argv:\n"
                          " Path(os.environ['TEST_STOP']).write_text(' '.join(sys.argv))\n"
                          " sys.exit(int(os.environ['TEST_FAIL_STOP']))\n"
                          "else: sys.exit('unexpected docker call: '+repr(sys.argv))\n")
        docker.chmod(0o755)
        gnu_path(bindir)
        stop_log = self.root / "stopped"
        env = environment({"TEST_CONFIG": str(config_file), "TEST_STOP": str(stop_log),
                           "TEST_FAIL_STOP": str(int(fail_stop)), "PYTHONDONTWRITEBYTECODE": "1"},
                          bindir=bindir)
        for key in ("SNAPSHOT_INDEX_URL", "SNAPSHOT_CACHE_DIR"):
            env.pop(key, None)
        self.restore_env = env
        self.fixture_package = package
        result = subprocess.run([
            "bash", str(package / "scripts/restore-snapshot.sh"), "--no-start",
            *([] if genesis_only else ["--force"]),
            "--snapshot-url", "https://example.invalid/" + archive.name,
            "--sha256", hashlib.sha256(archive.read_bytes()).hexdigest(), component,
        ], env=env, capture_output=True, text=True)
        return result, target, stop_log

    def test_l2_restore_and_reset_preserve_external_identity(self):
        result, target, stop_log = self.restore(component="l2reth")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        key = self.data / "l2reth-identity/discovery-secret"
        original = key.read_bytes()
        self.assertTrue((target / "db/mdbx.dat").is_file())
        reset = subprocess.run(["bash", str(self.fixture_package / "scripts/reset-chain-data.sh"),
                                "--delete", "--yes"], env=self.restore_env, capture_output=True, text=True)
        self.assertEqual(reset.returncode, 0, reset.stdout + reset.stderr)
        self.assertEqual(key.read_bytes(), original)
        self.assertFalse(any(target.iterdir()))

    def test_l2_genesis_mountpoint_needs_no_force(self):
        result, target, _ = self.restore(component="l2reth", genesis_only=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((target / "db/mdbx.dat").is_file())
        # The mountpoint is moved aside like any other content, never deleted.
        backups = list(self.data.glob("l2reth.backup-*"))
        self.assertEqual(len(backups), 1)
        self.assertTrue((backups[0] / "genesis/genesis.json").is_file())

    def test_legacy_restore_reads_component_index_by_default(self):
        # <network>/index.json is the schema-1 component index; groups have
        # their own group-index.json. A curl shim records the URL it is asked
        # for and serves a prepared document instead of using the network.
        result, _, _ = self.restore(component="l2reth")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        served = self.root / "served.json"
        log = self.root / "curl.log"
        curl = self.root / "bin" / "curl"
        curl.write_text("#!/usr/bin/env python3\n"
                        "import shutil, sys\n"
                        "args = sys.argv[1:]\n"
                        f"open({str(log)!r}, 'a').write(args[-1] + '\\n')\n"
                        f"shutil.copyfile({str(served)!r}, args[args.index('-o') + 1])\n")
        curl.chmod(0o755)
        script = str(self.fixture_package / "scripts/restore-snapshot.sh")
        env = {k: v for k, v in self.restore_env.items() if not k.startswith("SNAPSHOT_")}
        served.write_text(json.dumps({"schema_version": 1, "network": NETWORK,
                                      "published_at": "2026-10-20T14:37:22Z", "components": {}}))
        listed = subprocess.run(["bash", script, "--list"], env=env, capture_output=True, text=True)
        self.assertEqual(listed.returncode, 0, listed.stdout + listed.stderr)
        self.assertEqual(log.read_text().split(),
                         ["https://dogeos-rpc-snapshots.s3.us-west-2.amazonaws.com/" + NETWORK + "/index.json"])
        self.assertIn("(no snapshots published)", listed.stdout)
        # A group catalog given to the component script points to snapshot-group.sh.
        served.write_text(json.dumps({"schema_version": 2, "network": NETWORK,
                                      "published_at": "2026-10-23T02:00:00Z", "groups": []}))
        wrong = subprocess.run(["bash", script, "--index-url", "https://mirror.invalid/group-index.json", "--list"],
                               env=env, capture_output=True, text=True)
        self.assertNotEqual(wrong.returncode, 0)
        self.assertIn("snapshot-group.sh", wrong.stderr)

    def test_l2_restore_without_identity_stops_before_replacement(self):
        result, target, stop_log = self.restore(component="l2reth", missing_key=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("init first", result.stderr)
        self.assertFalse(stop_log.exists())
        self.assertEqual((target / "original").read_text(), "keep me")

    def test_restore_preserves_old_data_and_stops_dependents(self):
        result, target, stop_log = self.restore()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((target / "replay.sqlite").is_file())
        self.assertIn("stop l2reth-node l1-interface", stop_log.read_text())
        backups = list(self.data.glob("l1-interface.backup-*"))
        self.assertEqual(len(backups), 1)
        self.assertEqual((backups[0] / "original").read_text(), "keep me")

    def test_corrupt_data_does_not_stop_or_replace_services(self):
        result, target, stop_log = self.restore(bad_sqlite=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("invalid SQLite header", result.stderr)
        self.assertFalse(stop_log.exists())
        self.assertEqual((target / "original").read_text(), "keep me")
        self.assertFalse(list(self.data.glob(".l1-interface-snapshot-restore-*")))

    def test_failed_stop_does_not_replace_data(self):
        result, target, stop_log = self.restore(fail_stop=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(stop_log.exists())
        self.assertEqual((target / "original").read_text(), "keep me")
        self.assertFalse(list(self.data.glob("l1-interface.backup-*")))

    def test_symlinked_extracted_dir_is_traversed(self):
        linked = self.root / "l1-symlink"
        linked.symlink_to(self.source)
        self.validator.validate_extracted(linked, self.history)
        (self.source / "replay.sqlite-wal").write_bytes(b"wal")
        with self.assertRaisesRegex(ValidationError, "uncheckpointed SQLite"):
            self.validator.validate_extracted(linked, self.history)


if __name__ == "__main__":
    unittest.main()
