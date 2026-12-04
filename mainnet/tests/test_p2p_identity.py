"""Offline persistent private-key lifecycle regression tests."""
import copy
import json
import os
from pathlib import Path
import tempfile
import unittest

from shell import FAKE_DOCKER, NETWORK_DIR, call, environment, gnu_path, run_script, write_executable

KEY_TARGET = "/run/dogeos/l2reth-p2p.key"
ORDER = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
# Public secp256k1 test vector, never an operational key.
ONE = b"0" * 63 + b"1"
# Directories p2p-identity.sh init creates under DATA_ROOT.
DATA_DIRS = ("dogecoin", "l2reth", "l1-interface")


class IdentityTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.data = self.root / "l2reth"
        self.key = self.root / "l2reth-identity/discovery-secret"
        self.bindir = self.root / "bin"
        self.env = environment(bindir=gnu_path(self.bindir))

    def write_key(self, path, raw=ONE):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(raw)
        path.chmod(0o600)
        return path

    def config(self):
        return {"services": {"l2reth-node": {
            "volumes": [{"type": "bind", "source": str(self.data), "target": "/l2reth"},
                        {"type": "bind", "source": str(self.key), "target": KEY_TARGET,
                         "read_only": True, "bind": {"create_host_path": False}}],
            "environment": {}
        }}}

    def initialize(self, import_key=None):
        result = call("p2p-identity.sh", 'initialize "$@"', self.key, self.data,
                      *([import_key] if import_key else []), env=self.env)
        return result

    def read_key(self, path):
        return call("p2p-identity.sh", 'read_key "$1"', path, env=self.env)

    def settings(self, config):
        return call("p2p-identity.sh", 'p2p_settings; printf "%s\\n" "$KEY_PATH"',
                    env=self.env, stdin=json.dumps(config))

    def assert_ok(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def test_generation_idempotence_and_permissions(self):
        self.assertIn("Generated new identity", self.assert_ok(self.initialize()))
        first = self.key.read_bytes()
        self.assertRegex(first.decode(), r"^[0-9a-f]{64}$")
        self.assertIn("Existing identity retained", self.assert_ok(self.initialize()))
        self.assertEqual(self.key.read_bytes(), first)
        self.assertEqual(self.assert_ok(self.read_key(self.key)).encode(), first)
        self.assertEqual(self.key.stat().st_mode & 0o777, 0o600)

    def test_legacy_migration_preserves_identity_across_data_replacement(self):
        legacy = self.write_key(self.data / "discovery-secret", ONE + b"\n")
        self.assertIn("Copied existing Reth identity", self.assert_ok(self.initialize()))
        self.assertEqual(self.key.read_bytes(), ONE)
        self.assertEqual(legacy.read_bytes(), ONE + b"\n")
        # Restore/reset moves the old chain tree; a different snapshot has no key.
        self.data.rename(self.root / "l2reth.backup")
        self.data.mkdir()
        (self.data / "db").mkdir()
        self.assert_ok(self.initialize())
        self.assertEqual(self.key.read_bytes(), ONE)

    def test_import_normalizes_and_never_overwrites(self):
        source = self.write_key(self.root / "import", b"0x" + ONE + b"\n")
        self.assertIn("Imported identity", self.assert_ok(self.initialize(source)))
        self.assertEqual(self.key.read_bytes(), ONE)
        source.write_bytes(b"0" * 63 + b"2")
        result = self.initialize(source)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing to overwrite", result.stderr)
        self.assertEqual(self.key.read_bytes(), ONE)

    def test_existing_chain_without_identity_fails(self):
        self.data.mkdir()
        (self.data / "db").mkdir()
        result = self.initialize()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no automatic rotation", result.stderr)
        self.assertFalse(self.key.exists())

    def test_genesis_mountpoint_alone_is_not_chain_data(self):
        (self.data / "genesis").mkdir(parents=True)
        self.assertIn("Generated new identity", self.assert_ok(self.initialize()))

    def test_invalid_scalar_format_permissions_and_symlink(self):
        for raw in (b"0" * 64, f"{ORDER:064x}".encode(), b"x" * 64, ONE + b"\n"):
            with self.subTest(raw=raw):
                self.write_key(self.key, raw)
                self.assertNotEqual(self.read_key(self.key).returncode, 0)
        self.write_key(self.key, f"{ORDER - 1:064X}".encode())
        self.assertEqual(self.assert_ok(self.read_key(self.key)), f"{ORDER - 1:064x}")
        self.write_key(self.key).chmod(0o644)
        result = self.read_key(self.key)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("permissions", result.stderr)
        self.key.unlink()
        source = self.write_key(self.root / "other")
        self.key.symlink_to(source)
        self.assertNotEqual(self.read_key(self.key).returncode, 0)

    def cli(self, *args, config=None):
        write_executable(self.bindir / "docker", FAKE_DOCKER)
        config_file = self.root / "config.json"
        config_file.write_text(json.dumps(config or self.config()))
        env = dict(self.env, TEST_CONFIG=str(config_file), TEST_STOP=str(self.root / "stopped"))
        return run_script("p2p-identity.sh", *args, env=env)

    def test_cli_init_without_network_addresses_preserves_key_and_keeps_it_private(self):
        # A new outbound-only node needs no advertised IP or egress declaration.
        first_run = self.cli("init")
        self.assert_ok(first_run)
        first = self.key.read_bytes().decode()
        second_run = self.cli("init")
        self.assert_ok(second_run)
        self.assertEqual(self.key.read_bytes().decode(), first)
        self.assertIn("private key is not displayed", first_run.stdout)
        for result in (first_run, second_run):
            self.assertNotIn(first, result.stdout + result.stderr)
        check = self.cli("check")
        self.assertIn("Persistent P2P identity valid", self.assert_ok(check))
        self.assertNotIn(first, check.stdout + check.stderr)

    def test_cli_rejects_import_key_with_check(self):
        result = self.cli("check", "--import-key", str(self.root / "import"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("only valid with init", result.stderr)

    def test_key_inside_repository_names_path_and_guide(self):
        # A relative or in-repository DATA_ROOT of an earlier layout ends up here.
        cfg = self.config()
        inside = NETWORK_DIR / "data/l2reth-identity/discovery-secret"
        cfg["services"]["l2reth-node"]["volumes"][0]["source"] = str(NETWORK_DIR / "data/l2reth")
        cfg["services"]["l2reth-node"]["volumes"][1]["source"] = str(inside)
        result = self.settings(cfg)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(str(inside), result.stderr)
        self.assertIn("CHANGELOG.md", result.stderr)

    def test_cli_permission_error_names_path_and_remedy(self):
        if os.geteuid() == 0:
            self.skipTest("root is not subject to directory permissions")
        self.root.chmod(0o555)
        self.addCleanup(self.root.chmod, 0o755)
        # The fake docker and its config live outside the read-only directory.
        outside = tempfile.TemporaryDirectory()
        self.addCleanup(outside.cleanup)
        bindir = Path(outside.name) / "bin"
        write_executable(bindir / "docker", FAKE_DOCKER)
        config_file = Path(outside.name) / "config.json"
        config_file.write_text(json.dumps(self.config()))
        env = environment({"TEST_CONFIG": str(config_file), "TEST_STOP": str(Path(outside.name) / "stopped")},
                          bindir=gnu_path(bindir))
        result = run_script("p2p-identity.sh", "init", env=env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"DATA_ROOT {self.root} belongs to", result.stderr)
        self.assertIn("sudo chown", result.stderr)
        self.assertFalse(self.key.exists())

    def test_init_creates_data_directories_as_the_invoking_user(self):
        root = self.root / "fresh"
        self.data = root / "l2reth"
        self.key = root / "l2reth-identity/discovery-secret"
        write_executable(self.bindir / "docker", FAKE_DOCKER)
        config_file = self.root / "config.json"
        config_file.write_text(json.dumps(self.config()))
        self.env.update({"TEST_CONFIG": str(config_file), "TEST_STOP": str(self.root / "stopped")})
        output = self.assert_ok(run_script("p2p-identity.sh", "init", env=self.env))
        self.assertIn("Generated new identity", output)
        for name in DATA_DIRS:
            path = root / name
            self.assertTrue(path.is_dir(), name)
            self.assertEqual(path.stat().st_uid, os.geteuid(), name)
        self.assertEqual(self.key.stat().st_uid, os.geteuid())
        if os.geteuid() != 0:
            self.assertNotIn("running as root", output)

    def test_compose_normalization_omits_false_create_host_path(self):
        cfg = self.config()
        cfg["services"]["l2reth-node"]["volumes"][1]["bind"] = {}
        self.assertEqual(self.assert_ok(self.settings(cfg)).strip(), str(self.key))

    def test_reject_replaceable_paths_writable_mount_and_extra_overrides(self):
        cfg = self.config()
        for name in ("l2reth", "l1-interface", "dogecoin", ".snapshot-cache"):
            with self.subTest(name=name):
                bad = copy.deepcopy(cfg)
                bad["services"]["l2reth-node"]["volumes"][1]["source"] = str(self.root / name / "key")
                self.assertNotEqual(self.settings(bad).returncode, 0)
        for field, value in (("read_only", False), ("bind", {"create_host_path": True})):
            with self.subTest(field=field):
                bad = copy.deepcopy(cfg)
                bad["services"]["l2reth-node"]["volumes"][1][field] = value
                self.assertNotEqual(self.settings(bad).returncode, 0)
        for flag in ("--p2p-secret-key-hex=hidden", "--nat=none", "--port 1234", "--discovery.port=1234",
                     "--instance=2", "--with-unused-ports"):
            with self.subTest(flag=flag):
                cfg["services"]["l2reth-node"]["environment"]["L2RETH_EXTRA_ARGS"] = flag
                self.assertNotEqual(self.settings(cfg).returncode, 0)
        cfg["services"]["l2reth-node"]["environment"]["L2RETH_EXTRA_ARGS"] = "--log.stdout.format json"
        self.assert_ok(self.settings(cfg))

    def test_unreadable_l2_data_dir_refuses_to_rotate_identity(self):
        if os.geteuid() == 0:
            self.skipTest("root is not subject to directory permissions")
        self.write_key(self.data / "discovery-secret", ONE)
        self.data.chmod(0o000)
        self.addCleanup(self.data.chmod, 0o700)
        result = self.initialize()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("permission denied: " + str(self.data), result.stderr)
        self.assertFalse(self.key.exists())

    def test_symlinked_l2_data_dir_with_chain_data_refuses_rotation(self):
        real_data = self.root / "external-l2reth"
        (real_data / "db").mkdir(parents=True)
        (real_data / "db/mdbx.dat").write_text("data")
        self.data.symlink_to(real_data)
        result = self.initialize()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no automatic rotation", result.stderr)
        self.assertFalse(self.key.exists())


if __name__ == "__main__":
    unittest.main()
