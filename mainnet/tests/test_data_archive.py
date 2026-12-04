import io
from pathlib import Path
import tarfile
import tempfile
import unittest

from shell import NETWORK_DIR, environment, gnu_path, run_script

NETWORK = NETWORK_DIR.name


class ArchiveTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.env = environment(bindir=gnu_path(self.root / "bin"))

    def validate(self, names_or_items, component):
        path = self.root / "archive.tar.gz"
        with tarfile.open(path, "w:gz") as out:
            for item in names_or_items:
                if isinstance(item, str):
                    info = tarfile.TarInfo(item)
                    info.size = 1
                    out.addfile(info, io.BytesIO(b"x"))
                else:
                    out.addfile(item)
        return run_script("validate-data-archive.sh", path, "--component", component, "--network", NETWORK,
                          env=self.env)

    def check(self, extra=None):
        names = ["l2reth/db/mdbx.dat", "l2reth/db/scroll.db", "l2reth/static_files/header",
                 "l2reth/rocksdb/CURRENT", "l2reth/rocksdb/000012.log"]
        return self.validate(names + ([extra] if extra is not None else []), "l2reth")

    def assert_rejected(self, result, reason=None):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        if reason:
            self.assertRegex(result.stderr, reason)

    def test_directory_headers_optional(self):
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_names_with_spaces_are_ordinary_files(self):
        result = self.check("l2reth/static_files/segment with space")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_forbidden_descendant_without_directory_header(self):
        for name in ("l2reth/genesis/genesis.json", "l2reth/lost+found/recovered"):
            with self.subTest(name=name):
                self.assert_rejected(self.check(tarfile.TarInfo(name)), "forbidden")

    def test_node_state_locks_and_logs_rejected(self):
        for name, reason in (("l2reth/known-peers.json", "forbidden"), ("l2reth/db/lock", "lock"),
                             ("l2reth/db/mdbx.lck", "lock"), ("l2reth/db/scroll.db-wal", "sidecar"),
                             ("l2reth/db/scroll.db-shm", "sidecar"), ("l2reth/db/scroll.db-journal", "sidecar"),
                             ("l2reth/rocksdb/LOG", "RocksDB"), ("l2reth/rocksdb/LOG.old.1794620000", "RocksDB"),
                             ("l2reth/rocksdb/LOCK", "RocksDB")):
            with self.subTest(name=name):
                self.assert_rejected(self.check(tarfile.TarInfo(name)), reason)

    def test_rocksdb_tree_is_required(self):
        result = self.validate(["l2reth/db/mdbx.dat", "l2reth/db/scroll.db", "l2reth/static_files/header"], "l2reth")
        self.assert_rejected(result, "rocksdb must be a directory")

    def test_identity_keys_rejected_at_any_depth(self):
        for name in ("discovery-secret", "nodekey", "p2p-secret-key", "l2reth-p2p.key", "l2reth-identity/key"):
            for prefix in ("l2reth/", "l2reth/db/"):
                with self.subTest(name=prefix + name):
                    self.assert_rejected(self.check(tarfile.TarInfo(prefix + name)))

    def test_links_duplicates_and_traversal_rejected(self):
        link = tarfile.TarInfo("l2reth/db/link")
        link.type = tarfile.SYMTYPE
        link.linkname = "/tmp/outside"
        hard = tarfile.TarInfo("l2reth/db/hard")
        hard.type = tarfile.LNKTYPE
        hard.linkname = "l2reth/db/mdbx.dat"
        fifo = tarfile.TarInfo("l2reth/db/fifo")
        fifo.type = tarfile.FIFOTYPE
        for item, reason in ((link, "links"), (hard, "links"), (fifo, "special"),
                             (tarfile.TarInfo("l2reth/db/mdbx.dat"), "duplicate"),
                             (tarfile.TarInfo("l2reth/../outside"), "unsafe"),
                             (tarfile.TarInfo("/l2reth/db/abs"), "unsafe"),
                             (tarfile.TarInfo("other/db/file"), "unsafe"),
                             (tarfile.TarInfo("l2reth/db/new\nline"), "unsafe")):
            with self.subTest(name=item.name):
                self.assert_rejected(self.check(item), reason)

    def test_non_normalized_paths_rejected(self):
        for name in ("./l2reth/db/extra", "l2reth//db/extra", "l2reth/db/./extra"):
            with self.subTest(name=name):
                self.assert_rejected(self.check(tarfile.TarInfo(name)), "normalized")

    def test_root_must_be_a_directory(self):
        self.assert_rejected(self.validate(["l2reth"], "l2reth"), "archive root must be a directory")

    def test_corrupt_archive_rejected(self):
        path = self.root / "bad.tar.gz"
        path.write_bytes(b"not an archive")
        result = run_script("validate-data-archive.sh", path, "--component", "l2reth", "--network", NETWORK,
                            env=self.env)
        self.assert_rejected(result, "cannot read the archive")

    def test_dogecoin_private_state_and_required_trees(self):
        chain = "dogecoin/" + ("testnet3/" if NETWORK == "testnet" else "")
        required = [chain + "blocks/index/CURRENT", chain + "chainstate/CURRENT"]
        result = self.validate(required, "dogecoin")
        self.assertEqual(result.returncode, 0, result.stderr)
        for private in ("wallet.dat", "wallets/w1", "dogecoin.conf", ".cookie", "peers.dat", "banlist.dat", ".lock"):
            with self.subTest(name=private):
                self.assert_rejected(self.validate(required + [chain + private], "dogecoin"), "forbidden")
        self.assert_rejected(self.validate(required[:1], "dogecoin"), "missing")


if __name__ == "__main__":
    unittest.main()
