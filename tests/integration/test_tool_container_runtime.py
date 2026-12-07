#!/usr/bin/env python3
"""Integration tests for container_exe() and podman_exe() in external tools.

Verifies that built-in external tools (syft, semgrep, trufflehog) resolve the
active container runtime instead of hardcoding `docker_exe()`:

1. On a Docker-free Podman host, `chalk insert` runs syft, semgrep, and
   trufflehog containers via `podman` without invoking `docker` or falling back
   to `install_syft`, and emits no "docker: no command found" warning.
2. On a mixed host (both `docker` and `podman` on PATH), `chalk podman build`
   runs `tool.syft` via `podman`, not `docker`.
3. On a mixed host, non-Podman invocations (`chalk insert`) continue to prefer
   `docker`, not `podman`.

Usage: python3 tests/integration/test_tool_container_runtime.py ./chalk
"""

import ctypes.util
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[2]
BINARY = Path(sys.argv.pop(1)).resolve() if len(sys.argv) > 1 else ROOT / "chalk"


def host_go_arch() -> str:
    machine = platform.machine().lower()
    if machine in ("x86_64", "amd64"):
        return "amd64"
    if machine in ("aarch64", "arm64"):
        return "arm64"
    return machine


def make_isolated_bin_dir(root: Path) -> Path:
    """Create a PATH directory with basic POSIX tools and no docker/podman/scanners."""
    bin_dir = root / "sysbin"
    bin_dir.mkdir(exist_ok=True)
    for cmd in (
        "sh",
        "bash",
        "env",
        "python3",
        "timeout",
        "uname",
        "mkdir",
        "rm",
        "cat",
        "codesign",
    ):
        found = shutil.which(cmd)
        if found:
            target = bin_dir / cmd
            if not target.exists():
                target.symlink_to(found)
    return bin_dir


STUB_RUNTIME_SCRIPT = """#!/usr/bin/env python3
import ctypes.util
import json
import os
from pathlib import Path
import sys

argv = sys.argv[1:]
runtime_name = os.path.basename(sys.argv[0])
log_path = os.environ.get(f"{runtime_name.upper()}_CALLS")
if log_path:
    with Path(log_path).open("a", encoding="utf-8") as stream:
        stream.write(json.dumps(argv) + "\\n")
env_log_path = os.environ.get(f"{runtime_name.upper()}_ENV_LOG")
if env_log_path:
    env_rec = {
        "argv": argv,
        "LD_PRELOAD": os.environ.get("LD_PRELOAD"),
        "CURIOSITY_ROOT": os.environ.get("CURIOSITY_ROOT"),
        "CURIOSITY_SOCKET_NAME": os.environ.get("CURIOSITY_SOCKET_NAME"),
    }
    with Path(env_log_path).open("a", encoding="utf-8") as stream:
        stream.write(json.dumps(env_rec) + "\\n")

if runtime_name == "docker":
    if argv == ["--version"]:
        sys.stdout.write("Docker version 27.0.0, build 0000000\\n")
        sys.exit(0)
    if argv == ["version"]:
        sys.stdout.write("Client: 27.0.0\\nServer:\\n Version: 27.0.0\\n")
        sys.exit(0)
    if argv == ["buildx", "version"]:
        sys.stdout.write("github.com/docker/buildx v0.14.0 0000000\\n")
        sys.exit(0)
    if argv == ["info"]:
        sys.stdout.write("Storage Driver: overlay2\\n")
        sys.exit(0)

if argv == ["info", "--format", "json"]:
    info = {
        "version": {"Version": "5.0.3"},
        "host": {
            "os": "linux",
            "arch": os.environ.get("STUB_GO_ARCH", "amd64"),
            "buildahVersion": "1.35.4",
            "serviceIsRemote": False,
        },
    }
    sys.stdout.write(json.dumps(info) + "\\n")
    sys.exit(0)

if argv[:2] == ["image", "inspect"]:
    image_id = "b" * 64
    digest = "sha256:" + ("d" * 64)
    inspected = [
        {
            "Id": image_id,
            "Os": "linux",
            "Architecture": os.environ.get("STUB_GO_ARCH", "amd64"),
            "Digest": digest,
            "RepoTags": ["stub/base:latest"],
            "RepoDigests": ["stub/base@" + digest],
            "Config": {
                "Entrypoint": ["/bin/sh"],
                "Cmd": ["-c", "true"],
                "Labels": {},
            },
        }
    ]
    sys.stdout.write(json.dumps(inspected) + "\\n")
    sys.exit(0)

if argv and argv[0] in ("create", "cp", "rm"):
    # Base image has no embedded chalk mark in this stub.
    sys.exit(0 if argv[0] == "rm" else 1)

if argv and argv[0] == "build":
    image_id = "c" * 64
    for idx, arg in enumerate(argv):
        if arg == "--iidfile" and idx + 1 < len(argv):
            Path(argv[idx + 1]).write_text("sha256:" + image_id + "\\n", encoding="utf-8")
        elif arg.startswith("--iidfile="):
            Path(arg.split("=", 1)[1]).write_text("sha256:" + image_id + "\\n", encoding="utf-8")
    sys.stdout.write(image_id + "\\n")
    sys.exit(0)

if argv and argv[0] == "run":
    joined = " ".join(argv)
    if "--entrypoint=/syft" in argv:
        sbom = {
            "bomFormat": "CycloneDX",
            "specVersion": "1.5",
            "version": 1,
            "components": [
                {
                    "type": "library",
                    "name": "stub-pkg",
                    "version": "1.0.0",
                    "purl": "pkg:generic/stub-pkg@1.0.0",
                }
            ],
        }
        sys.stdout.write(json.dumps(sbom) + "\\n")
        sys.exit(0)
    if "--entrypoint=semgrep" in argv:
        sarif = {
            "$schema": "https://json.schemastore.org/sarif-2.1.0.json",
            "version": "2.1.0",
            "runs": [{"tool": {"driver": {"name": "Semgrep", "rules": []}}, "results": []}],
        }
        sys.stdout.write(json.dumps(sarif) + "\\n")
        sys.exit(0)
    if "--entrypoint=trufflehog" in argv:
        sys.exit(0)
    sys.stderr.write(f"unexpected {runtime_name} run: {joined}\\n")
    sys.exit(2)

sys.stderr.write(f"unexpected {runtime_name} argv: {argv!r}\\n")
sys.exit(2)
"""


def write_stub(bin_dir: Path, name: str) -> Path:
    stub = bin_dir / name
    stub.write_text(STUB_RUNTIME_SCRIPT, encoding="utf-8")
    stub.chmod(0o755)
    return stub


def read_calls(path: Path) -> list[list[str]]:
    if not path.exists():
        return []
    return [
        json.loads(line)
        for line in path.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]


class ToolContainerRuntimeTests(unittest.TestCase):
    def setUp(self):
        assert BINARY.is_file(), f"chalk binary not found: {BINARY}"
        self.temp = tempfile.TemporaryDirectory(prefix="chalk-tool-runtime-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.sysbin = make_isolated_bin_dir(self.root)
        self.chalk = self.root / "chalk"
        shutil.copy2(BINARY, self.chalk)
        self.chalk.chmod(0o755)

    def load_config(self, c4m_text: str):
        cfg = self.root / "test.c4m"
        cfg.write_text(textwrap.dedent(c4m_text), encoding="utf-8")
        proc = subprocess.run(
            [
                str(self.chalk),
                "--no-color",
                "--no-use-external-config",
                "load",
                str(cfg),
            ],
            cwd=self.root,
            env={
                "HOME": str(self.home),
                "PATH": str(self.sysbin),
                "TMPDIR": str(self.root),
            },
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(
            proc.returncode, 0, f"chalk load failed:\n{proc.stdout}\n{proc.stderr}"
        )

    def test_docker_free_podman_runs_all_three_tools(self):
        podman_dir = self.root / "podman_only"
        podman_dir.mkdir()
        stub_podman = write_stub(podman_dir, "podman")
        podman_calls = self.root / "podman_calls.jsonl"

        self.load_config("""
            run_sbom_tools = true
            run_sast_tools = true
            run_secret_scanner_tools = true
            tool.syft.syft_prefer_docker = true
            tool.syft.syft_installer = ""
            tool.semgrep.semgrep_prefer_docker = true
            tool.trufflehog.trufflehog_prefer_docker = true
            tool.trufflehog.trufflehog_installer = ""
            mark_template.mark_default.key.SBOM.use = true
            mark_template.mark_default.key.SAST.use = true
            mark_template.mark_default.key.SECRET_SCANNER.use = true
            report_template.terminal_insert.key.SBOM.use = true
            report_template.terminal_insert.key.SAST.use = true
            report_template.terminal_insert.key.SECRET_SCANNER.use = true
            """)

        sample = self.root / "sample.sh"
        sample.write_text("#!/bin/sh\necho hello\n", encoding="utf-8")
        sample.chmod(0o755)

        env = {
            "HOME": str(self.home),
            "PATH": f"{podman_dir}{os.pathsep}{self.sysbin}",
            "TMPDIR": str(self.root),
            "PODMAN_CALLS": str(podman_calls),
            "STUB_GO_ARCH": host_go_arch(),
        }
        proc = subprocess.run(
            [
                str(self.chalk),
                "--no-color",
                "--no-use-external-config",
                "--log-level=trace",
                "insert",
                str(sample),
            ],
            cwd=self.root,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        combined = proc.stdout + "\n" + proc.stderr
        self.assertEqual(proc.returncode, 0, combined)

        calls = read_calls(podman_calls)
        entrypoints = {
            arg
            for argv in calls
            if argv and argv[0] == "run"
            for arg in argv
            if arg.startswith("--entrypoint=")
        }
        self.assertIn(
            "--entrypoint=/syft",
            entrypoints,
            f"syft did not run via podman: {calls}\n{combined}",
        )
        self.assertIn(
            "--entrypoint=semgrep",
            entrypoints,
            f"semgrep did not run via podman: {calls}\n{combined}",
        )
        self.assertIn(
            "--entrypoint=trufflehog",
            entrypoints,
            f"trufflehog did not run via podman: {calls}\n{combined}",
        )
        run_args = [arg for argv in calls if argv and argv[0] == "run" for arg in argv]
        for qualified in (
            "docker.io/anchore/syft",
            "docker.io/semgrep/semgrep",
            "docker.io/trufflesecurity/trufflehog",
        ):
            self.assertIn(
                qualified,
                run_args,
                f"expected fully qualified default image {qualified}, got {calls}\n{combined}",
            )

        self.assertIn(
            f"find_syft: using container runtime for running syft: {stub_podman}",
            combined,
        )
        self.assertIn(
            f"find_semgrep: using container runtime for running semgrep: {stub_podman}",
            combined,
        )
        self.assertIn(
            f"find_trufflehog: using container runtime for running trufflehog: {stub_podman}",
            combined,
        )
        self.assertNotIn("docker: no command found in PATH", combined)
        self.assertNotIn("Attempting to install syft", combined)

    def test_podman_path_with_spaces_runs_all_three_tools(self):
        podman_dir = self.root / "Podman Tools"
        podman_dir.mkdir()
        stub_podman = write_stub(podman_dir, "podman")
        podman_calls = self.root / "podman_spaces_calls.jsonl"

        self.load_config("""
            run_sbom_tools = true
            run_sast_tools = true
            run_secret_scanner_tools = true
            tool.syft.syft_prefer_docker = true
            tool.syft.syft_installer = ""
            tool.semgrep.semgrep_prefer_docker = true
            tool.trufflehog.trufflehog_prefer_docker = true
            tool.trufflehog.trufflehog_installer = ""
            mark_template.mark_default.key.SBOM.use = true
            mark_template.mark_default.key.SAST.use = true
            mark_template.mark_default.key.SECRET_SCANNER.use = true
            report_template.terminal_insert.key.SBOM.use = true
            report_template.terminal_insert.key.SAST.use = true
            report_template.terminal_insert.key.SECRET_SCANNER.use = true
            """)

        sample = self.root / "sample.sh"
        sample.write_text("#!/bin/sh\necho hello\n", encoding="utf-8")
        sample.chmod(0o755)

        env = {
            "HOME": str(self.home),
            "PATH": f"{podman_dir}{os.pathsep}{self.sysbin}",
            "TMPDIR": str(self.root),
            "PODMAN_CALLS": str(podman_calls),
            "STUB_GO_ARCH": host_go_arch(),
        }
        proc = subprocess.run(
            [
                str(self.chalk),
                "--no-color",
                "--no-use-external-config",
                "--log-level=trace",
                "insert",
                str(sample),
            ],
            cwd=self.root,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        combined = proc.stdout + "\n" + proc.stderr
        self.assertEqual(proc.returncode, 0, combined)

        calls = read_calls(podman_calls)
        entrypoints = {
            arg
            for argv in calls
            if argv and argv[0] == "run"
            for arg in argv
            if arg.startswith("--entrypoint=")
        }
        self.assertIn(
            "--entrypoint=/syft",
            entrypoints,
            f"syft did not run via spaced podman path: {calls}\n{combined}",
        )
        self.assertIn(
            "--entrypoint=semgrep",
            entrypoints,
            f"semgrep did not run via spaced podman path: {calls}\n{combined}",
        )
        self.assertIn(
            "--entrypoint=trufflehog",
            entrypoints,
            f"trufflehog did not run via spaced podman path: {calls}\n{combined}",
        )
        self.assertIn("stub-pkg", sample.read_text(encoding="utf-8"))
        self.assertIn(
            f"find_syft: using container runtime for running syft: {stub_podman}",
            combined,
        )
        self.assertIn(
            f"find_semgrep: using container runtime for running semgrep: {stub_podman}",
            combined,
        )
        self.assertIn(
            f"find_trufflehog: using container runtime for running trufflehog: {stub_podman}",
            combined,
        )

    def test_podman_scanner_strips_curiosity_env_preserves_other_preload(self):
        podman_dir = self.root / "podman_curiosity"
        podman_dir.mkdir()
        write_stub(podman_dir, "podman")
        podman_calls = self.root / "podman_curiosity_calls.jsonl"
        podman_env_log = self.root / "podman_curiosity_env.jsonl"

        self.load_config("""
            run_sbom_tools = true
            tool.syft.syft_prefer_docker = true
            tool.syft.syft_installer = ""
            mark_template.mark_default.key.SBOM.use = true
            """)

        sample = self.root / "sample.sh"
        sample.write_text("#!/bin/sh\necho hello\n", encoding="utf-8")
        sample.chmod(0o755)

        other_preload = (
            ctypes.util.find_library("m") or "libm.so.6"
            if platform.system() == "Linux"
            else "/usr/lib/libfoo.so"
        )
        env = {
            "HOME": str(self.home),
            "PATH": f"{podman_dir}{os.pathsep}{self.sysbin}",
            "TMPDIR": str(self.root),
            "PODMAN_CALLS": str(podman_calls),
            "PODMAN_ENV_LOG": str(podman_env_log),
            "STUB_GO_ARCH": host_go_arch(),
            "LD_PRELOAD": f"{other_preload}:/mnt/curiosity-123/co-monitor",
            "CURIOSITY_ROOT": "/mnt/curiosity-123",
            "CURIOSITY_SOCKET_NAME": "/mnt/curiosity-123/sock",
        }
        proc = subprocess.run(
            [
                str(self.chalk),
                "--no-color",
                "--no-use-external-config",
                "--log-level=trace",
                "insert",
                str(sample),
            ],
            cwd=self.root,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        combined = proc.stdout + "\n" + proc.stderr
        self.assertEqual(proc.returncode, 0, combined)

        env_records = read_calls(podman_env_log)
        run_records = [
            rec for rec in env_records if rec["argv"] and rec["argv"][0] == "run"
        ]
        self.assertTrue(run_records, f"expected podman run call, got {env_records}")
        for rec in run_records:
            self.assertIsNone(rec["CURIOSITY_ROOT"], rec)
            self.assertIsNone(rec["CURIOSITY_SOCKET_NAME"], rec)
            self.assertEqual(rec["LD_PRELOAD"], other_preload, rec)
        self.assertIn("stub-pkg", sample.read_text(encoding="utf-8"))

    def test_container_exe_during_config_load_prefers_podman_under_chalk_podman(self):
        mixed_dir = self.root / "mixed_config_load"
        mixed_dir.mkdir()
        write_stub(mixed_dir, "docker")
        stub_podman = write_stub(mixed_dir, "podman")

        cfg = self.root / "check_container_exe.c4m"
        cfg.write_text(
            'trace("config_load_container_exe=" + container_exe())\n',
            encoding="utf-8",
        )
        env = {
            "HOME": str(self.home),
            "PATH": f"{mixed_dir}{os.pathsep}{self.sysbin}",
            "TMPDIR": str(self.root),
            "STUB_GO_ARCH": host_go_arch(),
        }
        proc = subprocess.run(
            [
                str(self.chalk),
                "--no-color",
                "--config-file",
                str(cfg),
                "--log-level=trace",
                "podman",
                "info",
                "--format",
                "json",
            ],
            cwd=self.root,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        combined = proc.stdout + "\n" + proc.stderr
        self.assertEqual(proc.returncode, 0, combined)
        self.assertIn(f"config_load_container_exe={stub_podman}", combined)

    def test_mixed_host_non_podman_prefers_docker(self):
        mixed_dir = self.root / "mixed_insert"
        mixed_dir.mkdir()
        stub_docker = write_stub(mixed_dir, "docker")
        write_stub(mixed_dir, "podman")
        docker_calls = self.root / "docker_calls.jsonl"
        podman_calls = self.root / "podman_calls.jsonl"

        self.load_config("""
            run_sbom_tools = true
            tool.syft.syft_prefer_docker = true
            tool.syft.syft_installer = ""
            mark_template.mark_default.key.SBOM.use = true
            report_template.terminal_insert.key.SBOM.use = true
            """)

        sample = self.root / "sample.sh"
        sample.write_text("#!/bin/sh\necho hello\n", encoding="utf-8")
        sample.chmod(0o755)

        env = {
            "HOME": str(self.home),
            "PATH": f"{mixed_dir}{os.pathsep}{self.sysbin}",
            "TMPDIR": str(self.root),
            "DOCKER_CALLS": str(docker_calls),
            "PODMAN_CALLS": str(podman_calls),
            "STUB_GO_ARCH": host_go_arch(),
        }
        proc = subprocess.run(
            [
                str(self.chalk),
                "--no-color",
                "--no-use-external-config",
                "--log-level=trace",
                "insert",
                str(sample),
            ],
            cwd=self.root,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        combined = proc.stdout + "\n" + proc.stderr
        self.assertEqual(proc.returncode, 0, combined)

        d_calls = read_calls(docker_calls)
        p_calls = read_calls(podman_calls)
        self.assertTrue(
            any(
                argv and argv[0] == "run" and "--entrypoint=/syft" in argv
                for argv in d_calls
            ),
            f"expected docker to run syft, got docker={d_calls} podman={p_calls}\n{combined}",
        )
        self.assertEqual(
            p_calls,
            [],
            f"expected zero podman calls on non-podman insert, got {p_calls}",
        )
        self.assertIn(
            f"find_syft: using container runtime for running syft: {stub_docker}",
            combined,
        )

    @unittest.skipUnless(
        platform.system() == "Linux",
        "chalk podman build instrumentation is Linux-only",
    )
    def test_mixed_host_podman_build_prefers_podman_over_docker(self):
        mixed_dir = self.root / "mixed_podman_build"
        mixed_dir.mkdir()
        write_stub(mixed_dir, "docker")
        stub_podman = write_stub(mixed_dir, "podman")
        docker_calls = self.root / "docker_calls_podman_build.jsonl"
        podman_calls = self.root / "podman_calls_podman_build.jsonl"

        self.load_config("""
            podman_log_level = "trace"
            run_sbom_tools = true
            tool.syft.syft_prefer_docker = true
            tool.syft.syft_installer = ""
            mark_template.minimal.key.SBOM.use = true
            """)

        ctx = self.root / "ctx"
        ctx.mkdir()
        (ctx / "Containerfile").write_text(
            'FROM stub/base:latest\nWORKDIR /app\nCOPY app.txt /app/\nENTRYPOINT ["/bin/sh"]\n',
            encoding="utf-8",
        )
        (ctx / "app.txt").write_text("hello\n", encoding="utf-8")

        env = {
            "HOME": str(self.home),
            "PATH": f"{mixed_dir}{os.pathsep}{self.sysbin}",
            "TMPDIR": str(self.root),
            "DOCKER_CALLS": str(docker_calls),
            "PODMAN_CALLS": str(podman_calls),
            "STUB_GO_ARCH": host_go_arch(),
        }
        proc = subprocess.run(
            [
                str(self.chalk),
                "--no-color",
                "--no-use-external-config",
                "--log-level=trace",
                "podman",
                "build",
                "-t",
                "stub/out:latest",
                ".",
            ],
            cwd=ctx,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        combined = proc.stdout + "\n" + proc.stderr
        self.assertEqual(proc.returncode, 0, combined)

        d_calls = read_calls(docker_calls)
        p_calls = read_calls(podman_calls)
        docker_run_calls = [argv for argv in d_calls if argv and argv[0] == "run"]
        self.assertEqual(
            docker_run_calls,
            [],
            f"chalk podman build must not invoke `docker run` when podman is available, got docker={d_calls}\n{combined}",
        )
        self.assertTrue(
            any(
                argv and argv[0] == "run" and "--entrypoint=/syft" in argv
                for argv in p_calls
            ),
            f"expected podman to run syft during chalk podman build, got podman={p_calls}\n{combined}",
        )
        self.assertIn(
            f"find_syft: using container runtime for running syft: {stub_podman}",
            combined,
        )

    def test_scanner_container_overrides_are_preserved(self):
        podman_dir = self.root / "podman_overrides"
        podman_dir.mkdir()
        write_stub(podman_dir, "podman")
        podman_calls = self.root / "podman_override_calls.jsonl"

        self.load_config("""
            run_sbom_tools = true
            run_sast_tools = true
            run_secret_scanner_tools = true
            tool.syft.syft_prefer_docker = true
            tool.syft.syft_installer = ""
            tool.syft.syft_container = "ghcr.io/example/custom-syft:1"
            tool.semgrep.semgrep_prefer_docker = true
            tool.semgrep.semgrep_container = "ghcr.io/example/custom-semgrep:1"
            tool.trufflehog.trufflehog_prefer_docker = true
            tool.trufflehog.trufflehog_installer = ""
            tool.trufflehog.trufflehog_container = "ghcr.io/example/custom-trufflehog:1"
            mark_template.mark_default.key.SBOM.use = true
            mark_template.mark_default.key.SAST.use = true
            mark_template.mark_default.key.SECRET_SCANNER.use = true
            """)

        sample = self.root / "sample.sh"
        sample.write_text("#!/bin/sh\necho hello\n", encoding="utf-8")
        sample.chmod(0o755)

        env = {
            "HOME": str(self.home),
            "PATH": f"{podman_dir}{os.pathsep}{self.sysbin}",
            "TMPDIR": str(self.root),
            "PODMAN_CALLS": str(podman_calls),
            "STUB_GO_ARCH": host_go_arch(),
        }
        proc = subprocess.run(
            [
                str(self.chalk),
                "--no-color",
                "--no-use-external-config",
                "--log-level=trace",
                "insert",
                str(sample),
            ],
            cwd=self.root,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        combined = proc.stdout + "\n" + proc.stderr
        self.assertEqual(proc.returncode, 0, combined)

        calls = read_calls(podman_calls)
        run_args = [arg for argv in calls if argv and argv[0] == "run" for arg in argv]
        for override in (
            "ghcr.io/example/custom-syft:1",
            "ghcr.io/example/custom-semgrep:1",
            "ghcr.io/example/custom-trufflehog:1",
        ):
            self.assertIn(
                override,
                run_args,
                f"expected profile override {override} preserved, got {calls}\n{combined}",
            )


if __name__ == "__main__":
    unittest.main(verbosity=2)
