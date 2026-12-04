"""How the scripts run their tools from the toolbox image on a host."""
from pathlib import Path
import tarfile
import tempfile
import unittest

from shell import NETWORK_DIR, SCRIPTS, call, environment, gnu_path, run_script, write_executable

IMAGE = "test/toolbox:1"

# A docker stand-in. Every call is logged; `run`/`exec` execute the command
# locally, as the image would (with DOGEOS_IN_TOOLBOX=1).
FAKE_DOCKER = f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$TEST_DIR/docker.log"
case "$1" in
  image) [ -z "${{TEST_NO_IMAGE:-}}" ] ;;
  pull) exit 1 ;;
  build) exit 0 ;;
  exec)
    [ -z "${{TEST_HELPER_DEAD:-}}" ] || exit 1
    shift
    [ "$1" != -i ] || shift
    shift
    DOGEOS_IN_TOOLBOX=1 exec "$@" ;;
  run)
    while [ "$1" != "{IMAGE}" ]; do shift; done
    shift
    DOGEOS_IN_TOOLBOX=1 exec "$@" ;;
esac
"""


class ToolboxTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        bindir = self.dir / "bin"
        write_executable(bindir / "docker", FAKE_DOCKER)
        self.env = environment({"TEST_DIR": str(self.dir), "DOGEOS_TOOLBOX_IMAGE": IMAGE,
                                "DOGEOS_IN_TOOLBOX": "", "TMPDIR": str(self.dir)},
                               bindir=gnu_path(bindir))

    def docker_calls(self):
        log = self.dir / "docker.log"
        return log.read_text().splitlines() if log.exists() else []

    def sh(self, body, *args, stdin=None):
        return call("lib/toolbox.sh", 'fail() { echo "ERROR: $*" >&2; exit 1; }\n' + body, *args,
                    env=self.env, stdin=stdin)

    def test_tools_run_in_one_hardened_helper_without_the_docker_socket(self):
        result = self.sh('toolbox_start; jqx -nc "{a: 1}"; printf "{}" | jqx -c .; tb true')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.split(), ['{"a":1}', "{}"])
        runs = [c for c in self.docker_calls() if c.startswith("run ")]
        self.assertEqual(len(runs), 1, runs)
        helper = runs[0]
        for flag in ("--cap-drop ALL", "--security-opt no-new-privileges", "--user "):
            self.assertIn(flag, helper)
        self.assertIn(f"target={NETWORK_DIR},readonly", helper)
        self.assertNotIn("docker.sock", " ".join(self.docker_calls()))
        execs = [c for c in self.docker_calls() if c.startswith("exec ")]
        self.assertTrue(any(c.startswith("exec -i ") and c.endswith(" jq -c .") for c in execs), execs)
        self.assertTrue(any(not c.startswith("exec -i ") and " jq -nc " in c for c in execs), execs)

    def test_tools_without_stdin_leave_the_callers_input_alone(self):
        body = 'toolbox_start; while read -r line; do jqx -n 1 >/dev/null; tb true; echo "got $line"; done'
        result = self.sh(body, stdin="a\nb\n")
        self.assertEqual(result.stdout.split("\n")[:2], ["got a", "got b"], result.stderr)

    def test_steps_mount_only_named_paths(self):
        data = self.dir / "data"
        data.mkdir()
        result = self.sh('toolbox_run --mount "$1:ro" --mount "$2" -- true', data, self.dir / "out")
        self.assertEqual(result.returncode, 0, result.stderr)
        run = [c for c in self.docker_calls() if c.startswith("run ")][0]
        self.assertIn(f"source={data},target={data},readonly", run)
        self.assertIn(f"source={self.dir / 'out'},target={self.dir / 'out'} ", run)
        self.assertIn("--network none", run)

    def test_validator_reexecutes_in_the_image_with_its_archive_read_only(self):
        archive = self.dir / "a.tar.gz"
        with tarfile.open(archive, "w:gz") as out:
            info = tarfile.TarInfo("l2reth")
            info.type = tarfile.DIRTYPE
            out.addfile(info)
        result = run_script("validate-data-archive.sh", "a.tar.gz", "--component", "l2reth",
                            "--network", NETWORK_DIR.name, env=self.env, cwd=self.dir)
        run = [c for c in self.docker_calls() if c.startswith("run ")]
        self.assertEqual(len(run), 1, self.docker_calls())
        self.assertIn(f"source={archive},target={archive},readonly", run[0])
        self.assertIn(f"bash {SCRIPTS}/validate-data-archive.sh {archive} --component l2reth --network", run[0])
        # The validator itself ran (in "the image") and rejected the archive.
        self.assertRegex(result.stderr, "missing|must be a directory")

    def test_unpublished_tag_is_built_but_a_digest_pin_is_not(self):
        self.env["TEST_NO_IMAGE"] = "1"
        result = self.sh("toolbox_image")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(any(c.startswith(f"build -q -t {IMAGE} ") for c in self.docker_calls()))
        (self.dir / "docker.log").unlink()
        self.env["DOGEOS_TOOLBOX_IMAGE"] = IMAGE + "@sha256:" + "0" * 64
        result = self.sh("toolbox_image")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cannot pull the toolbox image", result.stderr)
        self.assertFalse(any(c.startswith("build") for c in self.docker_calls()))

    def test_inside_the_image_tools_run_directly(self):
        self.env["DOGEOS_IN_TOOLBOX"] = "1"
        result = self.sh('toolbox_start; jqx -nc 1; toolbox_run --mount /x -- echo direct')
        self.assertEqual(result.stdout.split(), ["1", "direct"], result.stderr)
        self.assertEqual(self.docker_calls(), [])

    def test_proxy_env_forwarded_only_when_networked(self):
        self.env["https_proxy"] = "http://user:secret@proxy.invalid:8080"
        self.env["NO_PROXY"] = "127.0.0.1,localhost"
        result = self.sh('toolbox_run --network host -- true; toolbox_run --network none -- true')
        self.assertEqual(result.returncode, 0, result.stderr)
        runs = [c for c in self.docker_calls() if c.startswith("run ")]
        self.assertEqual(len(runs), 2, runs)
        self.assertIn("-e https_proxy", runs[0])
        self.assertIn("-e NO_PROXY", runs[0])
        self.assertNotIn("secret", runs[0])
        self.assertNotIn("-e https_proxy", runs[1])
        self.assertNotIn("-e NO_PROXY", runs[1])

    def test_mount_path_with_comma_rejected(self):
        result = self.sh('toolbox_run --mount "/tmp/dir,readonly=false" -- true')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("commas", result.stderr)
        self.assertEqual([c for c in self.docker_calls() if c.startswith("run ")], [])

    def test_toolbox_check_fails_when_helper_exits(self):
        result = self.sh('toolbox_start; TEST_HELPER_DEAD=1 toolbox_check')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no longer running", result.stderr)


if __name__ == "__main__":
    unittest.main()
