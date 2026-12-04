"""RPC acceptance failures, reference defaults and credential-safe diagnostics."""
import json
from pathlib import Path
import shutil
import tempfile
import unittest

from shell import NETWORK_DIR, SCRIPTS, call, environment, gnu_path, run_script, write_executable

NETWORK = NETWORK_DIR.name

# A curl stand-in serving canned JSON-RPC replies. TEST_RESPONSES maps a URL to
# {method: reply}; a reply is a result value, or {"exit": N} for a transport
# failure, {"http": CODE, "body": TEXT} for an HTTP error, or {"body": TEXT}
# for a raw body. Every requested URL is appended to TEST_CURL_LOG.
FAKE_CURL = """#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
url = args[-1]
out = args[args.index("-o") + 1]
fmt = args[args.index("-w") + 1] if "-w" in args else ""
payload = json.loads(sys.stdin.read() or "{}")
with open(os.environ["TEST_CURL_LOG"], "a") as log:
    log.write(url + "\\n")
replies = json.load(open(os.environ["TEST_RESPONSES"])).get(url, {})
reply = replies.get(payload.get("method"), {"exit": 7})
code = 200
if isinstance(reply, dict) and "exit" in reply:
    sys.exit(reply["exit"])
if isinstance(reply, dict) and ("http" in reply or "body" in reply):
    code = reply.get("http", 200)
    body = reply.get("body", "")
else:
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "result": reply})
open(out, "w").write(body)
sys.stdout.write(fmt.replace("%{http_code}", str(code)))
"""


class VerifyTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        bindir = self.root / "bin"
        write_executable(bindir / "curl", FAKE_CURL)
        self.responses_file = self.root / "responses.json"
        self.log = self.root / "curl.log"
        self.env = environment({"TEST_RESPONSES": str(self.responses_file), "TEST_CURL_LOG": str(self.log)},
                               bindir=gnu_path(bindir))
        self.responses = {
            label: {"eth_chainId": "0x123", "eth_syncing": False,
                    "eth_blockNumber": hex(height), "eth_getBlockByNumber": {"hash": "0x" + "a" * 64}}
            for label, height in (("http://local", 100), ("http://reference", 102))}

    def sample(self, block_number=None):
        self.responses_file.write_text(json.dumps(self.responses))
        return call("verify-rpc.sh", 'vr_sample "$@"; echo "heights=$VR_LOCAL_HEIGHT,$VR_REFERENCE_HEIGHT"',
                    "http://local", "http://reference", 0x123, 5, *([block_number] if block_number is not None else []),
                    env=self.env)

    def assert_fail(self, result, message):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("FAIL: ", result.stderr)
        self.assertRegex(result.stderr, message)

    def test_matching_chain_and_hash_with_bounded_lag(self):
        result = self.sample()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("heights=100,102", result.stdout)
        self.assertIn("reference-minus-local=2 blocks", result.stdout)
        self.assertIn("block 80 hash match", result.stdout)
        result = self.sample(block_number=50)
        self.assertIn("block 50 hash match", result.stdout)

    def test_wrong_network_syncing_and_lag_fail_with_actionable_reason(self):
        cases = (("eth_chainId", "0x999", "chain ID"), ("eth_syncing", {}, "reports syncing"),
                 ("eth_blockNumber", "0xff", "head difference"),
                 ("eth_blockNumber", "0x0", "head difference"),
                 ("eth_blockNumber", "oops", "hexadecimal"))
        for method, value, message in cases:
            with self.subTest(method=method, value=value):
                original = self.responses["http://reference"][method]
                self.responses["http://reference"][method] = value
                self.assert_fail(self.sample(), message)
                self.responses["http://reference"][method] = original

    def test_hash_mismatch_missing_hash_and_out_of_range_block(self):
        for value, message in (({"hash": "0x" + "b" * 64}, "hash mismatch"), ({}, "missing/invalid")):
            self.responses["http://reference"]["eth_getBlockByNumber"] = value
            self.assert_fail(self.sample(), message)
        self.responses["http://reference"]["eth_getBlockByNumber"] = {"hash": "0x" + "a" * 64}
        self.assert_fail(self.sample(block_number=1000), "outside the shared history")

    def test_hash_comparison_ignores_case(self):
        self.responses["http://reference"]["eth_getBlockByNumber"] = {"hash": "0x" + "A" * 64}
        self.assertEqual(self.sample().returncode, 0)

    def rpc(self, url, reply, method="eth_chainId"):
        self.responses_file.write_text(json.dumps({url: {method: reply}}))
        return call("verify-rpc.sh", 'vr_rpc "$1" reference "$2"', url, method, env=self.env)

    def test_transport_and_provider_errors_never_disclose_url_or_body(self):
        secret = "provider-secret-value"
        url = "https://example.invalid/" + secret
        for reply, message in (({"http": 429, "body": secret}, "reference eth_chainId: HTTP 429"),
                               ({"exit": 7}, "connection"), ({"exit": 28}, "timeout")):
            with self.subTest(reply=reply):
                result = self.rpc(url, reply)
                self.assert_fail(result, message)
                self.assertNotIn(secret, result.stdout + result.stderr)
        for body in (json.dumps({"error": {"message": secret}}), json.dumps({"result": None}), "[]", "bad JSON " + secret):
            with self.subTest(body=body):
                result = self.rpc(url, {"body": body})
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn(secret, result.stdout + result.stderr)

    def test_invalid_url_is_rejected_before_any_request(self):
        result = call("verify-rpc.sh", 'vr_rpc "$1" local eth_chainId', "ftp://local", env=self.env)
        self.assert_fail(result, "configure an HTTP\\(S\\) RPC URL")
        self.assertFalse(self.log.exists())

    def test_false_sync_response_is_valid(self):
        result = self.rpc("http://local", False, "eth_syncing")
        self.assertEqual((result.returncode, result.stdout.strip()), (0, "false"))

    def run_main(self, samples, *args):
        """Run vr_main from a package copy with a fixture genesis, replacing
        sampling and sleeping; return the result and the number of sleeps."""
        package = self.root / "package"
        if not package.exists():
            shutil.copytree(SCRIPTS, package / "scripts")
            (package / "config").mkdir()
            (package / "config/l2reth-genesis.json").write_text('{"config":{"chainId":291}}')
        queue = self.root / "samples"
        queue.write_text("".join(f"{a} {b}\n" for a, b in samples))
        slept = self.root / "slept"
        slept.write_text("")
        body = f'''
sleep() {{ echo "$1" >> "{slept}"; }}
vr_sample() {{
  read -r VR_LOCAL_HEIGHT VR_REFERENCE_HEIGHT < <(head -n 1 "{queue}")
  sed -i 1d "{queue}"
}}
vr_main "$@"
'''
        result = call("verify-rpc.sh", body, *args, env=self.env, script_dir=package / "scripts")
        return result, len(slept.read_text().split())

    def test_three_samples_require_both_heads_to_advance(self):
        result, sleeps = self.run_main([(100, 102), (101, 103), (102, 104)], "--reference-url", "http://reference")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sleeps, 2)
        self.assertIn("PASS: 3 sample(s)", result.stdout)
        for samples in ([(100, 100)] * 3, [(100, 102), (101, 102), (102, 102)]):
            with self.subTest(samples=samples):
                result, _ = self.run_main(samples, "--reference-url", "http://reference")
                self.assert_fail(result, "advancement was not observed")

    def test_invalid_options_rejected(self):
        for args in (("--samples", "0"), ("--max-lag", "-1"), ("--interval", "soon")):
            with self.subTest(args=args):
                result, _ = self.run_main([], "--reference-url", "http://reference", *args)
                self.assert_fail(result, "max-lag/interval must be nonnegative")

    def test_reference_default(self):
        default = call("verify-rpc.sh", 'printf "%s" "$DEFAULT_REFERENCE"', env=self.env).stdout
        if NETWORK == "mainnet":
            self.assertEqual(default, "")
            result = run_script("verify-rpc.sh", env=self.env)
            self.assert_fail(result, "mainnet reference RPC is not published")
            self.assertFalse(self.log.exists())
        else:
            self.assertEqual(default, "https://rpc.testnet.dogeos.com")

    def test_leading_zero_block_number_parsed_as_decimal(self):
        for raw, expected in (("010", "10"), ("08", "8"), ("09", "9")):
            with self.subTest(block_number=raw):
                result = self.sample(block_number=raw)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"block {expected} hash match", result.stdout)


if __name__ == "__main__":
    unittest.main()
