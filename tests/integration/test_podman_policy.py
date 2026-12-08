#!/usr/bin/env python3
"""End-to-end integration tests for Podman build & push policy parity (Phase 2b Items 1 & 2)."""

import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import threading

BINARY = Path(sys.argv[1]).resolve()


def is_linux_elf(path: Path) -> bool:
    return path.read_bytes()[:4] == b"\x7fELF"


def elf_architecture(path: Path) -> str:
    header = path.read_bytes()[:20]
    if header[:4] != b"\x7fELF" or len(header) < 20:
        return "amd64"
    machine = int.from_bytes(header[18:20], "little")
    return {62: "amd64", 183: "arm64"}.get(machine, "amd64")


BINARY_IS_LINUX_ELF = is_linux_elf(BINARY)
BINARY_ARCH = elf_architecture(BINARY)


FAKE_PODMAN = r"""#!/usr/bin/env python3
import json
import os
from pathlib import Path
import shutil
import sys

argv = sys.argv[1:]
record = {"argv": argv}

if argv and argv[0] == "build":
    if "--file" in argv:
        derived = Path(argv[argv.index("--file") + 1])
        if derived.name == "Containerfile.chalk":
            record["derived"] = derived.read_text()
    for idx, tok in enumerate(argv):
        if tok == "--build-context" and idx + 1 < len(argv):
            val = argv[idx + 1].split("=", 1)[1]
            chalk_json = Path(val) / "chalk.json"
            if chalk_json.is_file():
                record["chalk_json"] = json.loads(chalk_json.read_text())
                break

with open(os.environ["PODMAN_POLICY_CALLS"], "a", encoding="utf-8") as stream:
    stream.write(json.dumps(record) + "\n")

if argv == ["--namespace", "build", "ps"]:
    sys.exit(0)

if argv == ["info", "--format", "json"]:
    print(json.dumps({
        "host": {
            "os": "linux",
            "arch": os.environ["PODMAN_POLICY_ARCH"],
            "serviceIsRemote": False,
            "buildahVersion": "1.45.2",
        },
        "version": {"Version": "6.1.4"},
    }))
    sys.exit(0)

cmd = list(argv)
while cmd and cmd[0].startswith("-"):
    cmd.pop(0)
if cmd[:2] in (["image", "build"], ["image", "push"], ["buildx", "build"]):
    cmd = cmd[1:]

# The manifest and config are readable, but the selected image cannot be
# materialized. A retry of the original tag can use the cache.
missing_ref = os.environ.get("PODMAN_POLICY_MISSING_LAYER_REF")
if missing_ref:
    if argv[:3] == ["image", "inspect", missing_ref]:
        print("[]")
        print(f"Error: {missing_ref}: image not known", file=sys.stderr)
        sys.exit(125)
    if (argv[0] == "pull" and argv[-1] == missing_ref) or (
        cmd[0] == "build" and (f"--from={missing_ref}" in cmd or
        any(line.startswith("FROM ") and missing_ref in line.split()
            for line in record.get("derived", "").splitlines()))
    ):
        print("error pulling image layer", file=sys.stderr)
        sys.exit(125)

if cmd and cmd[0] == "build":
    if "derived" in record and os.environ.get("PODMAN_POLICY_FAIL_DERIVED"):
        sys.exit(125)
    if "--iidfile" in cmd:
        Path(cmd[cmd.index("--iidfile") + 1]).write_text("sha256:" + "a" * 64 + "\n")
    sys.exit(0)

if argv[:2] == ["image", "inspect"]:
    fresh_ref = os.environ.get("PODMAN_POLICY_FRESH_REF")
    fresh_id = os.environ.get("PODMAN_POLICY_FRESH_ID")
    fresh = fresh_ref and argv[2] in (fresh_ref, fresh_id)
    digests = [fresh_ref] if fresh else ["docker.io/library/alpine@sha256:" + "b" * 64]
    if os.environ.get("PODMAN_POLICY_MULTI_DIGEST") and not fresh:
        digests.insert(0, "docker.io/library/alpine@sha256:" + "e" * 64)
    print(json.dumps([{
        "Id": fresh_id if fresh else "a" * 64,
        "Digest": fresh_ref.split("@")[1] if fresh else "sha256:" + "b" * 64,
        "RepoTags": ["local/app:1", "docker.io/library/alpine:3.20"],
        "RepoDigests": digests,
        "Os": "linux",
        "Architecture": os.environ["PODMAN_POLICY_ARCH"],
        "Config": {
            "User": "",
            "Entrypoint": ["/bin/sh"],
            "Cmd": ["-c", "echo ok"],
        },
    }]))
    sys.exit(0)

if argv and argv[0] == "create":
    print("policy-scan-container")
    sys.exit(0)

if argv[:2] == ["cp", "policy-scan-container:/chalk.json"]:
    mark_path = os.environ.get("PODMAN_POLICY_SCAN_MARK", "")
    if mark_path and Path(mark_path).is_file():
        shutil.copyfile(mark_path, argv[2])
        sys.exit(0)
    sys.exit(1)

if argv == ["rm", "--force", "policy-scan-container"]:
    sys.exit(0)

if cmd and cmd[0] == "push":
    sys.exit(0)

sys.stderr.write("unexpected fake podman call: " + repr(argv) + "\n")
sys.exit(99)
"""


def make_fake_podman(root: Path) -> Path:
    fake_dir = root / "fake-bin"
    fake_dir.mkdir(parents=True, exist_ok=True)
    exe = fake_dir / "podman"
    exe.write_text(FAKE_PODMAN, encoding="utf-8")
    exe.chmod(exe.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return fake_dir


def read_jsonl(path: Path) -> list[dict]:
    if not path.is_file():
        return []
    out = []
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        parsed = json.loads(line)
        if isinstance(parsed, list):
            out.extend(parsed)
        else:
            out.append(parsed)
    return out


def invoke(
    root: Path,
    fake_dir: Path,
    name: str,
    args: list[str],
    config_text: str,
    containerfile: str | None = None,
    extra_files: dict[str, str] | None = None,
    scan_mark: dict | None = None,
    extra_env: dict[str, str] | None = None,
) -> dict:
    case_dir = root / name
    home_dir = case_dir / "home"
    ctx_dir = case_dir / "ctx"
    home_dir.mkdir(parents=True, exist_ok=True)
    ctx_dir.mkdir(parents=True, exist_ok=True)

    if containerfile is not None:
        (ctx_dir / "Containerfile").write_text(containerfile, encoding="utf-8")
    for rel, content in (extra_files or {}).items():
        target = ctx_dir / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")

    calls_file = case_dir / "podman-calls.jsonl"
    policy_report = case_dir / "policy-report.jsonl"
    command_report = case_dir / "command-report.jsonl"
    summary_file = case_dir / "step-summary.md"
    summary_file.write_text("", encoding="utf-8")

    cfg_path = case_dir / "chalk.c4m"
    cfg_path.write_text(
        'log_format = "plain"\n'
        'podman_log_level = "error"\n'
        "custom_report.terminal_chalk_time.enabled = false\n"
        "custom_report.terminal_other_op.enabled = false\n"
        "skip_custom_reports = true\n"
        "policy.github_step_summary = true\n"
        "policy.github_step_summary_on_pass = true\n"
        "sink_config test_policy_sink {\n"
        "  enabled: true\n"
        '  sink: "file"\n'
        '  filename: env("PODMAN_POLICY_REPORT")\n'
        "  use_search_path: false\n"
        "}\n"
        "sink_config test_cmd_sink {\n"
        "  enabled: true\n"
        '  sink: "file"\n'
        '  filename: env("PODMAN_CMD_REPORT")\n'
        "  use_search_path: false\n"
        "}\n"
        'subscribe("policy", "test_policy_sink")\n'
        'subscribe("report", "test_cmd_sink")\n'
        'subscribe("fail", "test_cmd_sink")\n' + config_text,
        encoding="utf-8",
    )

    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith(("CHALK_", "POLICY_", "GITHUB_"))
    }
    env["HOME"] = str(home_dir)
    env["PATH"] = f"{fake_dir}:{os.environ.get('PATH', '')}"
    env["PODMAN_POLICY_CALLS"] = str(calls_file)
    env["PODMAN_POLICY_ARCH"] = BINARY_ARCH
    env["PODMAN_POLICY_REPORT"] = str(policy_report)
    env["PODMAN_CMD_REPORT"] = str(command_report)
    env["GITHUB_STEP_SUMMARY"] = str(summary_file)
    if scan_mark is not None:
        mark_file = case_dir / "scan-mark.json"
        mark_file.write_text(json.dumps(scan_mark), encoding="utf-8")
        env["PODMAN_POLICY_SCAN_MARK"] = str(mark_file)
    if extra_env:
        env.update(extra_env)

    resolved_args = [str(ctx_dir) if a == "__CTX__" else a for a in args]
    proc = subprocess.run(
        [
            str(BINARY),
            f"--config-file={cfg_path}",
            "podman",
            *resolved_args,
        ],
        cwd=ctx_dir,
        env=env,
        capture_output=True,
        text=True,
        timeout=60,
    )
    return {
        "returncode": proc.returncode,
        "stdout": proc.stdout,
        "stderr": proc.stderr,
        "calls": read_jsonl(calls_file),
        "policy_reports": read_jsonl(policy_report),
        "cmd_reports": read_jsonl(command_report),
        "summary": summary_file.read_text(encoding="utf-8"),
        "ctx_dir": ctx_dir,
    }


def policy_results(res: dict) -> list[dict]:
    out = []
    for rep in res["policy_reports"]:
        items = rep.get("_POLICY_RESULTS")
        if isinstance(items, list):
            out.extend(items)
    return out


def normalized_subcmd(argv: list[str]) -> list[str]:
    cmd = list(argv)
    while cmd and cmd[0].startswith("-"):
        cmd.pop(0)
    if cmd[:2] in (["image", "build"], ["image", "push"], ["buildx", "build"]):
        cmd = cmd[1:]
    return cmd


def build_calls(res: dict) -> list[dict]:
    return [
        c
        for c in res["calls"]
        if normalized_subcmd(c["argv"]) and normalized_subcmd(c["argv"])[0] == "build"
    ]


def push_calls(res: dict) -> list[dict]:
    return [
        c
        for c in res["calls"]
        if normalized_subcmd(c["argv"]) and normalized_subcmd(c["argv"])[0] == "push"
    ]


def golden_policy(
    mode: str = "enforce", on_error: str = "block", extra: str = ""
) -> str:
    return (
        "policy {\n"
        f'  mode: "{mode}"\n'
        f'  on_error: "{on_error}"\n'
        "  golden_images {\n"
        "    enabled: true\n"
        '    allowed: [("glob", "docker.io/library/alpine:*"), ("glob", "gcr.io/distroless/*")]\n'
        '    message: "Use an approved golden image"\n'
        "  }\n"
        "}\n" + extra
    )


def generate_self_signed_cert(path: Path) -> None:
    subprocess.run(
        [
            "openssl",
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-keyout",
            str(path.with_suffix(".key")),
            "-out",
            str(path),
            "-days",
            "1",
            "-nodes",
            "-subj",
            "/CN=Bad Self Signed",
        ],
        check=True,
        capture_output=True,
    )


def run_all() -> None:
    with tempfile.TemporaryDirectory(prefix="chalk-podman-policy-") as tmp:
        root = Path(tmp)
        fake_dir = make_fake_podman(root)

        # A namespace named "build" is an operand, even when policy is enabled.
        listed = invoke(
            root,
            fake_dir,
            "namespace_list",
            ["--namespace", "build", "ps"],
            golden_policy(),
        )
        assert listed["returncode"] == 0 and not policy_results(listed), listed
        assert any(
            c["argv"] == ["--namespace", "build", "ps"] for c in listed["calls"]
        ), listed

        unresolved = invoke(
            root,
            fake_dir,
            "unresolved_copy",
            ["build", "__CTX__"],
            golden_policy(),
            containerfile="FROM alpine:3.20\nENV TOOLS=$BASE_TOOLS\nCOPY --from=$TOOLS /bin/tool /bin/tool\n",
        )
        assert unresolved["returncode"] == 1 and not build_calls(unresolved), unresolved
        assert policy_results(unresolved)[0]["result"] == "blocked", unresolved
        assert "COPY --from" in unresolved["summary"], unresolved

        cached = invoke(
            root,
            fake_dir,
            "cache_target_uses_base_env",
            ["--context=default", "-D", "build", "__CTX__"],
            golden_policy(),
            containerfile="FROM alpine:3.20\nRUN --mount=type=cache,target=$HOME/.cache true\n",
        )
        assert cached["returncode"] == 0 and len(build_calls(cached)) == 1, cached
        assert policy_results(cached)[0]["result"] == "pass", cached

        if BINARY_IS_LINUX_ELF:
            audited = invoke(
                root,
                fake_dir,
                "audit_unknown_mount",
                ["build", "__CTX__"],
                golden_policy(mode="audit", on_error="allow"),
                containerfile="FROM alpine:3.20\nENV TOOLS=$BASE_TOOLS\nRUN --mount=from=$TOOLS,target=/t true\n",
            )
            assert (
                audited["returncode"] == 0 and "RUN --mount" in audited["summary"]
            ), audited
            pushed = invoke(
                root,
                fake_dir,
                "push_unknown_mount",
                ["push", "local/app:1"],
                golden_policy(),
                scan_mark=build_calls(audited)[0]["chalk_json"],
            )
            assert pushed["returncode"] == 1 and not push_calls(pushed), pushed
            assert policy_results(pushed)[0]["result"] == "blocked", pushed
            assert "RUN --mount" in pushed["summary"], pushed

        # 1. Observe (audit) mode violation: emits policy report + summary, exits 0, runs podman build
        res = invoke(
            root,
            fake_dir,
            "observe_violation",
            ["build", "-t", "local/app:1", "__CTX__"],
            golden_policy(mode="audit"),
            containerfile='FROM evil-registry.io/ubuntu:22.04\nCMD ["/bin/true"]\n',
        )
        assert res["returncode"] == 0, res
        assert len(build_calls(res)) == 1, res["calls"]
        results = policy_results(res)
        assert results and results[0]["result"] == "violation", res
        assert "evil-registry.io/ubuntu:22.04" in res["summary"], res["summary"]

        # 2. Enforce mode violation: exits 1, emits policy + fail report + summary, ZERO podman calls
        res = invoke(
            root,
            fake_dir,
            "enforce_golden_block",
            ["build", "-t", "local/app:1", "__CTX__"],
            golden_policy(mode="enforce"),
            containerfile='FROM evil-registry.io/ubuntu:22.04\nCMD ["/bin/true"]\n',
        )
        assert res["returncode"] == 1, res
        assert len(build_calls(res)) == 0, res["calls"]
        assert policy_results(res)[0]["result"] == "blocked", res
        assert len(res["cmd_reports"]) >= 1, res
        assert "Use an approved golden image" in res["summary"], res["summary"]

        # 3. Stage reachability (--skip-unused-stages default=true vs explicit false)
        unused_cf = (
            "FROM evil-registry.io/busybox:1 AS unused_debug\n"
            "RUN echo debug\n"
            "FROM alpine:3.20 AS prod\n"
            'CMD ["/bin/true"]\n'
        )
        res_skip = invoke(
            root,
            fake_dir,
            "skip_unused_default",
            ["build", "-t", "local/app:1", "__CTX__"],
            golden_policy(mode="enforce"),
            containerfile=unused_cf,
        )
        assert res_skip["returncode"] == 0, res_skip
        assert len(build_calls(res_skip)) == 1, res_skip["calls"]
        assert policy_results(res_skip)[0]["result"] == "pass", res_skip

        res_all = invoke(
            root,
            fake_dir,
            "skip_unused_false",
            ["build", "--skip-unused-stages=false", "-t", "local/app:1", "__CTX__"],
            golden_policy(mode="enforce"),
            containerfile=unused_cf,
        )
        assert res_all["returncode"] == 1, res_all
        assert len(build_calls(res_all)) == 0, res_all["calls"]
        assert policy_results(res_all)[0]["result"] == "blocked", res_all

        # 4. Item 1 (Ex. 1): Multi-stage FROM <banned> AS builder -> FROM scratch
        scratch_bad = (
            "FROM evil-registry.io/golang:1.22 AS builder\n"
            "RUN echo ok\n"
            "FROM scratch\n"
            "COPY --from=builder /bin/app /app\n"
        )
        res = invoke(
            root,
            fake_dir,
            "item1_scratch_blocked",
            ["build", "-t", "local/scratch:bad", "__CTX__"],
            golden_policy(mode="enforce"),
            containerfile=scratch_bad,
        )
        assert res["returncode"] == 1, res
        assert len(build_calls(res)) == 0, res["calls"]
        assert policy_results(res)[0]["result"] == "blocked", res
        assert "evil-registry.io/golang:1.22" in res["summary"], res["summary"]

        scratch_ok = (
            "FROM alpine:3.20 AS builder\n"
            "RUN echo ok\n"
            "FROM scratch\n"
            "COPY --from=builder /bin/app /app\n"
        )
        res = invoke(
            root,
            fake_dir,
            "item1_scratch_pass",
            ["build", "-t", "local/scratch:ok", "__CTX__"],
            golden_policy(mode="enforce"),
            containerfile=scratch_ok,
        )
        assert res["returncode"] == 0, res
        assert len(build_calls(res)) == 1, res["calls"]
        assert policy_results(res)[0]["result"] == "pass", res
        assert (
            res["summary"].strip() != ""
        ), "expected summary flushed before passthrough"

        # 5. Item 1 (Ex. 2): Uninstrumentable modes (--platform cross-arch, wrap_entrypoint=false, virtual_chalk=true)
        other_arch = "arm64" if BINARY_ARCH == "amd64" else "amd64"
        for label, extra_flags, extra_cfg in [
            ("cross_platform", ["--platform", f"linux/{other_arch}"], ""),
            ("wrap_disabled", [], "podman.wrap_entrypoint = false\n"),
            ("virtual_chalk", [], "virtual_chalk = true\n"),
        ]:
            bad = invoke(
                root,
                fake_dir,
                f"item1_{label}_blocked",
                ["build", *extra_flags, "-t", "local/app:1", "__CTX__"],
                golden_policy(mode="enforce", extra=extra_cfg),
                containerfile='FROM evil-registry.io/ubuntu:22.04\nCMD ["/bin/true"]\n',
            )
            assert bad["returncode"] == 1, (label, bad)
            assert len(build_calls(bad)) == 0, (label, bad["calls"])
            assert policy_results(bad)[0]["result"] == "blocked", (label, bad)

            ok = invoke(
                root,
                fake_dir,
                f"item1_{label}_pass",
                ["build", *extra_flags, "-t", "local/app:1", "__CTX__"],
                golden_policy(mode="enforce", extra=extra_cfg),
                containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
            )
            assert ok["returncode"] == 0, (label, ok)
            assert len(build_calls(ok)) == 1, (label, ok["calls"])
            assert policy_results(ok)[0]["result"] == "pass", (label, ok)

        # 6. Item 1 (Ex. 3): Unrecognized flag & -f - under policy.on_error block vs allow + secret redaction
        for label, extra_args in [
            (
                "unknown_flag",
                ["--build-arg", "TOP_SECRET=never-leak-777", "--totally-bogus-flag"],
            ),
            ("stdin_file", ["-f", "-"]),
        ]:
            blocked = invoke(
                root,
                fake_dir,
                f"item1_{label}_block",
                ["build", *extra_args, "__CTX__"],
                golden_policy(mode="enforce", on_error="block"),
                containerfile="FROM alpine:3.20\n",
            )
            assert blocked["returncode"] == 1, (label, blocked)
            assert len(build_calls(blocked)) == 0, (label, blocked["calls"])
            assert policy_results(blocked)[0]["result"] == "blocked", (label, blocked)
            assert "never-leak-777" not in json.dumps(
                blocked["policy_reports"]
            ), blocked
            assert "never-leak-777" not in json.dumps(blocked["cmd_reports"]), blocked
            assert "never-leak-777" not in blocked["summary"], blocked

            allowed = invoke(
                root,
                fake_dir,
                f"item1_{label}_allow",
                ["build", *extra_args, "__CTX__"],
                golden_policy(mode="enforce", on_error="allow"),
                containerfile="FROM alpine:3.20\n",
            )
            assert allowed["returncode"] == 0, (label, allowed)
            assert len(build_calls(allowed)) == 1, (label, allowed["calls"])
            assert policy_results(allowed)[0]["result"] == "error", (label, allowed)

        # 7. .containerignore precedence (certificates rule)
        cert_cfg = (
            "policy {\n"
            '  mode: "enforce"\n'
            "  certificates {\n"
            "    enabled: true\n"
            "    deny_self_signed: true\n"
            "  }\n"
            "}\n"
        )
        cert_case = root / "cert_src"
        cert_case.mkdir()
        cert_file = cert_case / "bad.pem"
        generate_self_signed_cert(cert_file)
        cert_pem = cert_file.read_text(encoding="utf-8")

        res_cert_block = invoke(
            root,
            fake_dir,
            "containerignore_cert_blocked",
            ["build", "__CTX__"],
            cert_cfg,
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
            extra_files={"certs/bad.pem": cert_pem},
        )
        assert res_cert_block["returncode"] == 1, res_cert_block
        assert len(build_calls(res_cert_block)) == 0, res_cert_block["calls"]

        res_cert_ignored = invoke(
            root,
            fake_dir,
            "containerignore_cert_ignored",
            ["build", "__CTX__"],
            cert_cfg,
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
            extra_files={
                "certs/bad.pem": cert_pem,
                ".dockerignore": "nothing_here\n",
                ".containerignore": "certs/\n",
            },
        )
        assert res_cert_ignored["returncode"] == 0, res_cert_ignored
        assert policy_results(res_cert_ignored)[0]["result"] == "pass", res_cert_ignored

        # 8. Additional rules smoke checks: registries + custom_check
        reg_cfg = (
            "policy {\n"
            '  mode: "enforce"\n'
            "  registries {\n"
            "    enabled: true\n"
            '    pull_allowed: [("glob", "docker.io/library/*"), ("glob", "ghcr.io/allowed/*"), ("glob", "gcr.io/distroless/*")]\n'
            '    push_allowed: [("glob", "ghcr.io/allowed/*")]\n'
            "  }\n"
            "}\n"
        )
        res_reg_pull = invoke(
            root,
            fake_dir,
            "registries_cache_from_blocked",
            ["build", "--cache-from", "type=registry,ref=evil.io/cache:1", "__CTX__"],
            reg_cfg,
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_reg_pull["returncode"] == 1, res_reg_pull
        assert len(build_calls(res_reg_pull)) == 0, res_reg_pull["calls"]
        assert policy_results(res_reg_pull)[0]["result"] == "blocked", res_reg_pull
        assert "`podman build` stopped" in res_reg_pull["summary"], res_reg_pull[
            "summary"
        ]
        assert "`docker build`" not in res_reg_pull["summary"], res_reg_pull["summary"]

        custom_cfg = (
            "func deny_custom(image: string, digest: string, stage: string, source: string) {\n"
            '  if contains(image, "forbidden") { return "denied by custom_check" }\n'
            '  return ""\n'
            "}\n"
            "policy {\n"
            '  mode: "enforce"\n'
            "  custom_check: func deny_custom\n"
            "}\n"
        )
        res_custom = invoke(
            root,
            fake_dir,
            "custom_check_blocked",
            ["build", "__CTX__"],
            custom_cfg,
            containerfile='FROM forbidden/app:1\nCMD ["/bin/true"]\n',
        )
        assert res_custom["returncode"] == 1, res_custom
        assert len(build_calls(res_custom)) == 0, res_custom["calls"]
        assert "denied by custom_check" in res_custom["summary"], res_custom["summary"]

        # 9. Item 2: Linux ELF instrumented build writes DOCKER_BASE_IMAGES, DOCKER_COPY_IMAGES, DOCKER_ADDITIONAL_CONTEXTS
        if BINARY_IS_LINUX_ELF:
            multi_cf = (
                "FROM alpine:3.20 AS builder\n"
                "COPY --from=gcr.io/distroless/static:nonroot /etc/passwd /tmp/p\n"
                "RUN --mount=type=bind,from=assets,target=/assets true\n"
                "FROM alpine:3.20 AS runtime\n"
                "COPY --from=builder /tmp/p /tmp/p\n"
                'CMD ["/bin/true"]\n'
            )
            res_mark = invoke(
                root,
                fake_dir,
                "item2_mark_written",
                [
                    "build",
                    "--build-context",
                    "assets=docker-image://gcr.io/distroless/base:latest",
                    "-t",
                    "local/app:marked",
                    "__CTX__",
                ],
                golden_policy(
                    mode="enforce",
                    extra=(
                        "mark_template.mark_default.key.DOCKER_ADDITIONAL_CONTEXTS.use"
                        " = true\n"
                    ),
                ),
                containerfile=multi_cf,
            )
            assert res_mark["returncode"] == 0, res_mark
            builds = build_calls(res_mark)
            assert len(builds) == 1 and "chalk_json" in builds[0], (
                builds,
                res_mark["stderr"],
            )
            mark = builds[0]["chalk_json"]
            assert "DOCKER_BASE_IMAGES" in mark, mark
            assert "DOCKER_COPY_IMAGES" in mark, mark
            assert mark.get("DOCKER_ADDITIONAL_CONTEXTS") == {
                "assets": "docker-image://gcr.io/distroless/base:latest"
            }, mark
            assert (
                mark["DOCKER_BASE_IMAGES"]["runtime"]["named_contexts"] == "resolved"
            ), mark

        # 10. Item 2: podman push enforcement (banned destination, banned builder/COPY in mark, compliant pass, unchalked on_error)
        compliant_mark = {
            "MAGIC": "dadfedabbadabbed",
            "CHALK_ID": "TEST-CHALK-ID-1",
            "METADATA_ID": "test-meta-1",
            "DOCKER_BASE_IMAGES": {
                "builder": {
                    "named_contexts": "resolved",
                    "built": "true",
                    "from": "alpine:3.20",
                    "uri": "alpine:3.20",
                    "repo": "alpine",
                    "name": "alpine",
                    "tag": "3.20",
                },
                "runtime": {
                    "named_contexts": "resolved",
                    "built": "true",
                    "from": "gcr.io/distroless/static:nonroot",
                    "uri": "gcr.io/distroless/static:nonroot",
                    "repo": "gcr.io/distroless/static",
                    "registry": "gcr.io",
                    "name": "distroless/static",
                    "tag": "nonroot",
                },
            },
            "DOCKER_COPY_IMAGES": {
                "builder": [
                    {
                        "from": "assets",
                        "named_context": "docker-image://gcr.io/distroless/base:latest",
                        "uri": "gcr.io/distroless/base:latest",
                        "repo": "gcr.io/distroless/base",
                        "registry": "gcr.io",
                        "name": "distroless/base",
                        "tag": "latest",
                        "mount": True,
                    }
                ]
            },
            "DOCKER_ADDITIONAL_CONTEXTS": {
                "assets": "docker-image://gcr.io/distroless/base:latest",
            },
        }

        # 10a. Banned destination registry blocks podman push <src> <dst>
        res_push_dst = invoke(
            root,
            fake_dir,
            "item2_push_banned_dest",
            ["push", "local/app:1", "evil-registry.io/org/app:1"],
            reg_cfg,
            scan_mark=compliant_mark,
        )
        assert res_push_dst["returncode"] == 1, res_push_dst
        assert len(push_calls(res_push_dst)) == 0, res_push_dst["calls"]
        assert policy_results(res_push_dst)[0]["result"] == "blocked", res_push_dst
        assert "`podman push` stopped" in res_push_dst["summary"], res_push_dst[
            "summary"
        ]
        assert "`docker push`" not in res_push_dst["summary"], res_push_dst["summary"]
        assert "evil-registry.io/org/app:1" in res_push_dst["summary"], res_push_dst[
            "summary"
        ]

        # 10b. Banned builder / COPY --from recorded in /chalk.json blocks podman push
        banned_copy_mark = json.loads(json.dumps(compliant_mark))
        banned_copy_mark["DOCKER_COPY_IMAGES"]["builder"].append(
            {
                "from": "evil-registry.io/tools:1.0",
                "uri": "evil-registry.io/tools:1.0",
                "repo": "evil-registry.io/tools",
                "registry": "evil-registry.io",
                "name": "tools",
                "tag": "1.0",
                "src": ["/tool"],
                "dest": "/usr/local/bin/tool",
            }
        )
        res_push_copy = invoke(
            root,
            fake_dir,
            "item2_push_banned_copy",
            ["push", "local/app:1", "ghcr.io/allowed/app:1"],
            golden_policy(mode="enforce"),
            scan_mark=banned_copy_mark,
        )
        assert res_push_copy["returncode"] == 1, res_push_copy
        assert len(push_calls(res_push_copy)) == 0, res_push_copy["calls"]
        assert policy_results(res_push_copy)[0]["result"] == "blocked", res_push_copy
        assert "evil-registry.io/tools:1.0" in res_push_copy["summary"], res_push_copy[
            "summary"
        ]

        # 10c. Compliant mark + allowed destination passes and runs podman push
        res_push_ok = invoke(
            root,
            fake_dir,
            "item2_push_pass",
            ["push", "local/app:1", "ghcr.io/allowed/app:1"],
            golden_policy(mode="enforce"),
            scan_mark=compliant_mark,
        )
        assert res_push_ok["returncode"] == 0, res_push_ok
        assert len(push_calls(res_push_ok)) == 1, res_push_ok["calls"]
        assert policy_results(res_push_ok)[0]["result"] == "pass", res_push_ok

        # 10d. Unchalked image push obeys policy.on_error (block vs allow)
        res_unchalked_block = invoke(
            root,
            fake_dir,
            "item2_push_unchalked_block",
            ["push", "local/unchalked:1", "ghcr.io/allowed/app:1"],
            golden_policy(mode="enforce", on_error="block"),
            scan_mark=None,
        )
        assert res_unchalked_block["returncode"] == 1, res_unchalked_block
        assert len(push_calls(res_unchalked_block)) == 0, res_unchalked_block["calls"]
        assert (
            policy_results(res_unchalked_block)[0]["result"] == "blocked"
        ), res_unchalked_block

        res_unchalked_allow = invoke(
            root,
            fake_dir,
            "item2_push_unchalked_allow",
            ["push", "local/unchalked:1", "ghcr.io/allowed/app:1"],
            golden_policy(mode="enforce", on_error="allow"),
            scan_mark=None,
        )
        assert res_unchalked_allow["returncode"] == 0, res_unchalked_allow
        assert len(push_calls(res_unchalked_allow)) == 1, res_unchalked_allow["calls"]
        assert (
            policy_results(res_unchalked_allow)[0]["result"] == "error"
        ), res_unchalked_allow

        # 11. Remaining built-in rules smoke matrix (packages, licenses, sast, secrets, dependency_review)
        #     so all 9 built-in rules are proven end-to-end through `./chalk podman`.
        sbom_mark = json.loads(json.dumps(compliant_mark))
        sbom_mark["SBOM"] = {
            "syft": {
                "bomFormat": "CycloneDX",
                "specVersion": "1.5",
                "components": [
                    {
                        "name": "evil-pkg",
                        "version": "1.0.0",
                        "purl": "pkg:npm/evil-pkg@1.0.0",
                        "licenses": [{"license": {"id": "GPL-3.0-only"}}],
                    }
                ],
            }
        }
        res_pkg = invoke(
            root,
            fake_dir,
            "rule_packages_blocked",
            ["push", "local/app:1", "ghcr.io/allowed/app:1"],
            (
                "policy {\n"
                '  config_json: """{"id":"pkg@1","mode":"enforce","packages":{"enabled":true,"denied":[["purl","pkg:npm/evil-pkg"]]}}"""\n'
                "}\n"
            ),
            scan_mark=sbom_mark,
        )
        assert res_pkg["returncode"] == 1, res_pkg
        assert len(push_calls(res_pkg)) == 0, res_pkg["calls"]
        assert policy_results(res_pkg)[0]["result"] == "blocked", res_pkg

        res_lic = invoke(
            root,
            fake_dir,
            "rule_licenses_blocked",
            ["push", "local/app:1", "ghcr.io/allowed/app:1"],
            (
                "policy {\n"
                '  config_json: """{"id":"lic@1","mode":"enforce","licenses":{"enabled":true,"denied":["GPL-3.0-only"]}}"""\n'
                "}\n"
            ),
            scan_mark=sbom_mark,
        )
        assert res_lic["returncode"] == 1, res_lic
        assert len(push_calls(res_lic)) == 0, res_lic["calls"]
        assert policy_results(res_lic)[0]["result"] == "blocked", res_lic

        sast_mark = json.loads(json.dumps(compliant_mark))
        sast_mark["SAST"] = {
            "semgrep": {
                "results": [
                    {
                        "check_id": "python.lang.security.audit.exec-detected",
                        "path": "app.py",
                        "start": {"line": 12},
                        "extra": {
                            "severity": "ERROR",
                            "message": "Detected exec()",
                        },
                    }
                ]
            }
        }
        res_sast = invoke(
            root,
            fake_dir,
            "rule_sast_blocked",
            ["push", "local/app:1", "ghcr.io/allowed/app:1"],
            (
                "policy {\n"
                '  config_json: """{"id":"sast@1","mode":"enforce","sast":{"enabled":true,"min_severity":"medium"}}"""\n'
                "}\n"
            ),
            scan_mark=sast_mark,
        )
        assert res_sast["returncode"] == 1, res_sast
        assert len(push_calls(res_sast)) == 0, res_sast["calls"]
        assert policy_results(res_sast)[0]["result"] == "blocked", res_sast

        secret_mark = json.loads(json.dumps(compliant_mark))
        secret_mark["SECRET_SCANNER"] = {
            "trufflehog": [
                {
                    "SourceMetadata": {
                        "Data": {"Filesystem": {"file": "app/.env", "line": 3}}
                    },
                    "DetectorName": "AWS",
                    "Verified": True,
                    "RawHash": "ab12",
                    "Redacted": "AKIA***",
                }
            ]
        }
        res_secret = invoke(
            root,
            fake_dir,
            "rule_secrets_blocked",
            ["push", "local/app:1", "ghcr.io/allowed/app:1"],
            (
                "policy {\n"
                '  config_json: """{"id":"sec@1","mode":"enforce","secrets":{"enabled":true,"check_push":true,"verified_only":true}}"""\n'
                "}\n"
            ),
            scan_mark=secret_mark,
        )
        assert res_secret["returncode"] == 1, res_secret
        assert len(push_calls(res_secret)) == 0, res_secret["calls"]
        assert policy_results(res_secret)[0]["result"] == "blocked", res_secret

        res_dep = invoke(
            root,
            fake_dir,
            "rule_dependency_review_smoke",
            ["build", "-t", "local/app:1", "__CTX__"],
            (
                "policy {\n"
                '  config_json: """{"id":"vuln@1","mode":"audit","vulnerabilities":{"enabled":true,"dependency_review":{"events":["pull_request"]}}}"""\n'
                "}\n"
            ),
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_dep["returncode"] == 0, res_dep
        assert policy_results(res_dep)[0]["id"] == "vuln@1", res_dep
        assert policy_results(res_dep)[0]["result"] == "pass", res_dep

        # 12. Review regression suite: transport push, help/flag bypasses, container-image://,
        #     aliases/global flags, SBOM scanner image, checkInput-only parse failure,
        #     URL credential redaction, and policy-only passthrough flush.
        # 12a. podman push <src> docker://<denied> blocked; docker://<allowed> & dir: allowed
        res_push_docker_deny = invoke(
            root,
            fake_dir,
            "reg_push_docker_transport_deny",
            ["push", "local/app:1", "docker://evil-registry.io/org/app:1"],
            (
                "policy {\n"
                '  mode: "enforce"\n'
                "  registries {\n"
                "    enabled: true\n"
                '    push_denied: [("glob", "evil-registry.io/*")]\n'
                "  }\n"
                "}\n"
            ),
            scan_mark=compliant_mark,
        )
        assert res_push_docker_deny["returncode"] == 1, res_push_docker_deny
        assert len(push_calls(res_push_docker_deny)) == 0, res_push_docker_deny["calls"]

        res_push_docker_allow = invoke(
            root,
            fake_dir,
            "reg_push_docker_transport_allow",
            ["push", "local/app:1", "docker://ghcr.io/allowed/app:1"],
            reg_cfg,
            scan_mark=compliant_mark,
        )
        assert res_push_docker_allow["returncode"] == 0, res_push_docker_allow
        assert len(push_calls(res_push_docker_allow)) == 1, res_push_docker_allow[
            "calls"
        ]

        res_push_dir = invoke(
            root,
            fake_dir,
            "reg_push_dir_transport",
            ["push", "local/app:1", "dir:/tmp/podman-out"],
            reg_cfg,
            scan_mark=compliant_mark,
        )
        assert res_push_dir["returncode"] == 0, res_push_dir
        assert len(push_calls(res_push_dir)) == 1, res_push_dir["calls"]

        # 12b. --help=false, --label -h, --noout build do not bypass enforcement
        for name, argv in [
            ("bypass_help_false", ["build", "--help=false", "__CTX__"]),
            ("bypass_label_dash_h", ["build", "--label", "-h", "__CTX__"]),
            ("bypass_noout", ["--noout", "build", "__CTX__"]),
        ]:
            res_bypass = invoke(
                root,
                fake_dir,
                name,
                argv,
                golden_policy(mode="enforce", on_error="block"),
                containerfile='FROM evil-registry.io/malware:1\nCMD ["/bin/true"]\n',
            )
            assert res_bypass["returncode"] == 1, (name, res_bypass)
            assert len(res_bypass["calls"]) == 0, (name, res_bypass["calls"])

        # 12c. container-image:// build context cannot bypass golden_images
        res_cimg = invoke(
            root,
            fake_dir,
            "reg_container_image_ctx_blocked",
            [
                "build",
                "--build-context",
                "base=container-image://evil-registry.io/malware:1",
                "__CTX__",
            ],
            golden_policy(mode="enforce", on_error="allow"),
            containerfile='FROM base\nCMD ["/bin/true"]\n',
        )
        assert res_cimg["returncode"] == 1, res_cimg
        assert len(build_calls(res_cimg)) == 0, res_cimg["calls"]

        # 12d. --sbom-scanner-image checked by pull_allowed
        res_sbom_scan = invoke(
            root,
            fake_dir,
            "reg_sbom_scanner_blocked",
            [
                "build",
                "--sbom-scanner-image",
                "evil-registry.io/scanner:1",
                "__CTX__",
            ],
            reg_cfg,
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_sbom_scan["returncode"] == 1, res_sbom_scan
        assert len(build_calls(res_sbom_scan)) == 0, res_sbom_scan["calls"]
        assert "--sbom-scanner-image" in res_sbom_scan["summary"], res_sbom_scan[
            "summary"
        ]

        # 12e. Aliases & leading global flags evaluate real policies (even with on_error=allow)
        for name, argv in [
            ("alias_image_build_deny", ["image", "build", "__CTX__"]),
            ("global_loglevel_build_deny", ["--log-level=error", "build", "__CTX__"]),
        ]:
            res_alias = invoke(
                root,
                fake_dir,
                name,
                argv,
                golden_policy(mode="enforce", on_error="allow"),
                containerfile='FROM evil-registry.io/malware:1\nCMD ["/bin/true"]\n',
            )
            assert res_alias["returncode"] == 1, (name, res_alias)
            assert len(res_alias["calls"]) == 0, (name, res_alias["calls"])

        res_global_ok = invoke(
            root,
            fake_dir,
            "global_loglevel_build_pass",
            ["--log-level=error", "build", "__CTX__"],
            golden_policy(mode="enforce", on_error="block"),
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_global_ok["returncode"] == 0, res_global_ok
        assert policy_results(res_global_ok)[0]["result"] == "pass", res_global_ok

        res_alias_push_deny = invoke(
            root,
            fake_dir,
            "alias_image_push_deny",
            ["image", "push", "local/app:1", "evil-registry.io/org/app:1"],
            reg_cfg,
            scan_mark=compliant_mark,
        )
        assert res_alias_push_deny["returncode"] == 1, res_alias_push_deny
        assert len(push_calls(res_alias_push_deny)) == 0, res_alias_push_deny["calls"]

        # 12f. checkInput-only rule (certificates) with on_error=block blocks on FROM ${UNSET}
        cert_block_cfg = (
            "policy {\n"
            '  mode: "enforce"\n'
            '  on_error: "block"\n'
            "  certificates {\n"
            "    enabled: true\n"
            "  }\n"
            "}\n"
        )
        res_cert_parse_err = invoke(
            root,
            fake_dir,
            "reg_cert_only_from_unset",
            ["build", "__CTX__"],
            cert_block_cfg,
            containerfile='FROM ${UNSET_BASE_VAR}\nCMD ["/bin/true"]\n',
        )
        assert res_cert_parse_err["returncode"] == 1, res_cert_parse_err
        assert len(build_calls(res_cert_parse_err)) == 0, res_cert_parse_err["calls"]
        assert (
            policy_results(res_cert_parse_err)[0]["result"] == "blocked"
        ), res_cert_parse_err

        # 12g. Confidential --build-context URL credentials do not leak into stderr, reports, or summary
        res_cred_ctx = invoke(
            root,
            fake_dir,
            "reg_build_context_cred_redacted",
            [
                "build",
                "--build-context",
                "assets=https://user:s3cret@git.example/repo.git?token=canary",
                "__CTX__",
            ],
            cert_block_cfg,
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_cred_ctx["returncode"] == 1, res_cred_ctx
        for blob in [
            res_cred_ctx["stderr"],
            res_cred_ctx["summary"],
            json.dumps(res_cred_ctx["policy_reports"]),
            json.dumps(res_cred_ctx["cmd_reports"]),
        ]:
            assert "s3cret" not in blob, blob
            assert "canary" not in blob, blob

        # 12h. Passthrough FROM scratch build flushes ONLY policy report (no premature command report)
        res_scratch_audit = invoke(
            root,
            fake_dir,
            "reg_scratch_policy_only_flush",
            ["build", "__CTX__"],
            golden_policy(mode="audit", on_error="block"),
            containerfile="FROM scratch\n",
        )
        assert res_scratch_audit["returncode"] == 0, res_scratch_audit
        assert len(res_scratch_audit["policy_reports"]) == 1, res_scratch_audit
        assert len(res_scratch_audit["cmd_reports"]) == 0, res_scratch_audit[
            "cmd_reports"
        ]

        # 12i. Native Buildah --cache-from / --cache-to syntax blocked by registries
        res_native_cache = invoke(
            root,
            fake_dir,
            "reg_native_cache_to_blocked",
            ["build", "--cache-to", "evil.io/cache", "__CTX__"],
            reg_cfg,
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_native_cache["returncode"] == 1, res_native_cache
        assert len(build_calls(res_native_cache)) == 0, res_native_cache["calls"]

        # 13. Round-2 consensus regressions:
        # 13a. Digest-based golden_images resolves from Podman's local RepoDigests
        #      without touching Docker, honoring --pull=missing / --pull=never.
        digest_allow_cfg = (
            "policy {\n"
            '  mode: "enforce"\n'
            '  on_error: "block"\n'
            "  golden_images {\n"
            "    enabled: true\n"
            f'    allowed: [("digest", "sha256:{"b" * 64}")]\n'
            "  }\n"
            "}\n"
        )
        res_digest_ok = invoke(
            root,
            fake_dir,
            "r2_digest_local_podman_pass",
            ["build", "--pull=missing", "__CTX__"],
            digest_allow_cfg,
            extra_env={"PODMAN_POLICY_MULTI_DIGEST": "1"},
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_digest_ok["returncode"] == 0, res_digest_ok
        assert policy_results(res_digest_ok)[0]["result"] == "pass", res_digest_ok

        if BINARY_IS_LINUX_ELF:
            mark = build_calls(res_digest_ok)[0]["chalk_json"]
            pushed = invoke(
                root,
                fake_dir,
                "push_verified_alternate_digest",
                ["push", "local/app:1"],
                digest_allow_cfg,
                scan_mark=mark,
            )
            assert pushed["returncode"] == 0 and len(push_calls(pushed)) == 1, pushed
            assert policy_results(pushed)[0]["result"] == "pass", pushed

        digest_wrong_cfg = (
            "policy {\n"
            '  mode: "enforce"\n'
            '  on_error: "block"\n'
            "  golden_images {\n"
            "    enabled: true\n"
            f'    allowed: [("digest", "sha256:{"f" * 64}")]\n'
            "  }\n"
            "}\n"
        )
        res_digest_deny = invoke(
            root,
            fake_dir,
            "r2_digest_local_podman_deny",
            ["build", "--pull=never", "__CTX__"],
            digest_wrong_cfg,
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_digest_deny["returncode"] == 1, res_digest_deny
        assert len(build_calls(res_digest_deny)) == 0, res_digest_deny["calls"]

        # 13b. Unlisted value flag before -h, -h=false, image --noout build, and
        #      build --help=false evaluate real Containerfile (even under on_error=allow).
        res_unsetenv_h = invoke(
            root,
            fake_dir,
            "r2_bypass_unsetenv_dash_h",
            ["build", "--unsetenv", "-h", "__CTX__"],
            golden_policy(mode="enforce", on_error="block"),
            containerfile='FROM evil-registry.io/malware:1\nCMD ["/bin/true"]\n',
        )
        assert res_unsetenv_h["returncode"] == 1, res_unsetenv_h
        assert len(build_calls(res_unsetenv_h)) == 0, res_unsetenv_h["calls"]

        for name, argv in [
            ("r2_help_false_real_eval", ["build", "--help=false", "__CTX__"]),
            ("r2_short_h_false_real_eval", ["-h=false", "build", "__CTX__"]),
            ("r2_image_noout_real_eval", ["image", "--noout", "build", "__CTX__"]),
        ]:
            res_deny = invoke(
                root,
                fake_dir,
                name,
                argv,
                golden_policy(mode="enforce", on_error="allow"),
                containerfile='FROM evil-registry.io/malware:1\nCMD ["/bin/true"]\n',
            )
            assert res_deny["returncode"] == 1, (name, res_deny)
            assert len(build_calls(res_deny)) == 0, (name, res_deny["calls"])

        res_help_false_ok = invoke(
            root,
            fake_dir,
            "r2_help_false_allowed_pass",
            ["build", "--help=false", "__CTX__"],
            golden_policy(mode="enforce", on_error="block"),
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_help_false_ok["returncode"] == 0, res_help_false_ok
        assert (
            policy_results(res_help_false_ok)[0]["result"] == "pass"
        ), res_help_false_ok

        # 13c. Alias build with -q redirects stdout policy sink away from stdout.
        stdout_policy_cfg = golden_policy(
            mode="enforce",
            on_error="block",
            extra=(
                "sink_config test_stdout_policy {\n"
                '  sink: "stdout"\n'
                "}\n"
                'subscribe("policy", "test_stdout_policy")\n'
            ),
        )
        res_alias_quiet = invoke(
            root,
            fake_dir,
            "r2_alias_quiet_stdout_clean",
            ["image", "build", "-q", "__CTX__"],
            stdout_policy_cfg,
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_alias_quiet["returncode"] == 0, res_alias_quiet
        assert res_alias_quiet["stdout"].strip() == "", res_alias_quiet["stdout"]

        # 13d. Positional remote build-context URL credentials are redacted in reports.
        res_pos_url = invoke(
            root,
            fake_dir,
            "r2_positional_url_redacted",
            ["build", "https://user:s3cret@git.example/repo.git?token=canary"],
            golden_policy(mode="enforce", on_error="block"),
        )
        assert res_pos_url["returncode"] == 1, res_pos_url
        for blob in [
            res_pos_url["stderr"],
            res_pos_url["summary"],
            json.dumps(res_pos_url["policy_reports"]),
            json.dumps(res_pos_url["cmd_reports"]),
        ]:
            assert "s3cret" not in blob, blob
            assert "canary" not in blob, blob

        # 13e. --sbom=syft without --sbom-scanner-image blocks under registries pull rules
        #      with on_error=block, while not blocking golden_images-only policies.
        reg_block_cfg = (
            "policy {\n"
            '  mode: "enforce"\n'
            '  on_error: "block"\n'
            "  registries {\n"
            "    enabled: true\n"
            '    pull_allowed: [("glob", "docker.io/library/*")]\n'
            "  }\n"
            "}\n"
        )
        res_sbom_preset_block = invoke(
            root,
            fake_dir,
            "r2_sbom_preset_registries_blocked",
            ["build", "--sbom=syft", "__CTX__"],
            reg_block_cfg,
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_sbom_preset_block["returncode"] == 1, res_sbom_preset_block
        assert len(build_calls(res_sbom_preset_block)) == 0, res_sbom_preset_block[
            "calls"
        ]

        res_sbom_preset_golden = invoke(
            root,
            fake_dir,
            "r2_sbom_preset_golden_pass",
            ["build", "--sbom=syft", "__CTX__"],
            golden_policy(mode="enforce", on_error="block"),
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_sbom_preset_golden["returncode"] == 0, res_sbom_preset_golden

        # 13f. --remote=false push still scans local mark and catches banned base image
        #      even under on_error=allow.
        res_remote_false_push = invoke(
            root,
            fake_dir,
            "r2_remote_false_push_scans_mark",
            ["--remote=false", "push", "local/app:1", "ghcr.io/allowed/app:1"],
            golden_policy(mode="enforce", on_error="allow"),
            scan_mark=banned_copy_mark,
        )
        assert res_remote_false_push["returncode"] == 1, res_remote_false_push
        assert len(push_calls(res_remote_false_push)) == 0, res_remote_false_push[
            "calls"
        ]

        # 14. Buildah v1.45.2 parity fixes:
        # 14a. --target release --skip-unused-stages=false stops at release and ignores
        #      a trailing debug stage after release.
        res_target_bound = invoke(
            root,
            fake_dir,
            "r4_target_stops_before_trailing_debug",
            ["build", "--target", "release", "--skip-unused-stages=false", "__CTX__"],
            golden_policy(mode="enforce", on_error="block"),
            containerfile=(
                "FROM alpine:3.20 AS release\n"
                'CMD ["/bin/true"]\n'
                "FROM evil-registry.io/debug:latest AS debug\n"
                'CMD ["/bin/true"]\n'
            ),
        )
        assert res_target_bound["returncode"] == 0, res_target_bound
        assert len(build_calls(res_target_bound)) == 1, res_target_bound["calls"]
        assert policy_results(res_target_bound)[0]["result"] == "pass", res_target_bound

        # 14b. # syntax=docker/dockerfile:1 does not trigger a Docker Hub pull-registry
        #      failure on Podman when internal-only allowlists are enforced, while
        #      --cache-from still enforces pull allowlists.
        internal_reg_cfg = (
            "policy {\n"
            '  mode: "enforce"\n'
            '  on_error: "block"\n'
            "  registries {\n"
            "    enabled: true\n"
            '    pull_allowed: [("glob", "internal.example/*")]\n'
            '    push_allowed: [("glob", "internal.example/*")]\n'
            "  }\n"
            "}\n"
        )
        res_syntax_ignored = invoke(
            root,
            fake_dir,
            "r4_syntax_directive_ignored_on_podman",
            ["build", "__CTX__"],
            internal_reg_cfg,
            containerfile=(
                "# syntax=docker/dockerfile:1\n"
                "FROM internal.example/app:1\n"
                'CMD ["/bin/true"]\n'
            ),
        )
        assert res_syntax_ignored["returncode"] == 0, res_syntax_ignored
        assert len(build_calls(res_syntax_ignored)) == 1, res_syntax_ignored["calls"]

        # 14c. Same --cache-from / --cache-to flags block with --layers=true and pass
        #      with --layers=false (Podman ignores cache flags when layers are disabled).
        res_cache_layers_on = invoke(
            root,
            fake_dir,
            "r4_cache_layers_enabled_blocks",
            [
                "build",
                "--layers=true",
                "--cache-from",
                "evil-registry.io/cache:in",
                "--cache-to",
                "evil-registry.io/cache:out",
                "__CTX__",
            ],
            internal_reg_cfg,
            containerfile='FROM internal.example/app:1\nCMD ["/bin/true"]\n',
        )
        assert res_cache_layers_on["returncode"] == 1, res_cache_layers_on
        assert len(build_calls(res_cache_layers_on)) == 0, res_cache_layers_on["calls"]

        res_cache_layers_off = invoke(
            root,
            fake_dir,
            "r4_cache_layers_disabled_passes",
            [
                "build",
                "--layers=false",
                "--cache-from",
                "evil-registry.io/cache:in",
                "--cache-to",
                "evil-registry.io/cache:out",
                "__CTX__",
            ],
            internal_reg_cfg,
            containerfile='FROM internal.example/app:1\nCMD ["/bin/true"]\n',
        )
        assert res_cache_layers_off["returncode"] == 0, res_cache_layers_off
        assert len(build_calls(res_cache_layers_off)) == 1, res_cache_layers_off[
            "calls"
        ]

        # 14d. Digest-only golden-image policy inspects ONLY reachable stages and never
        #      invokes `podman image inspect` for an unused stage base.
        digest_only_cfg = (
            "policy {\n"
            '  mode: "enforce"\n'
            '  on_error: "block"\n'
            "  golden_images {\n"
            "    enabled: true\n"
            f'    allowed: [("digest", "sha256:{"b" * 64}")]\n'
            "  }\n"
            "}\n"
        )
        res_unused_no_inspect = invoke(
            root,
            fake_dir,
            "r4_unused_stage_not_inspected",
            ["build", "--target", "release", "--pull=never", "__CTX__"],
            digest_only_cfg,
            containerfile=(
                "FROM unused-reg.example/unused:1 AS unused\n"
                "RUN echo unused\n"
                "FROM alpine:3.20 AS release\n"
                'CMD ["/bin/true"]\n'
                "FROM trailing-reg.example/debug:1 AS debug\n"
                'CMD ["/bin/true"]\n'
            ),
        )
        assert res_unused_no_inspect["returncode"] == 0, res_unused_no_inspect
        assert len(build_calls(res_unused_no_inspect)) == 1, res_unused_no_inspect[
            "calls"
        ]
        inspect_targets = [
            c["argv"][2]
            for c in res_unused_no_inspect["calls"]
            if c["argv"][:2] == ["image", "inspect"] and len(c["argv"]) >= 3
        ]
        assert any("alpine" in t for t in inspect_targets), inspect_targets
        assert not any(
            "unused-reg.example" in t for t in inspect_targets
        ), f"unexpected inspect of unused stage: {inspect_targets}"
        assert not any(
            "trailing-reg.example" in t for t in inspect_targets
        ), f"unexpected inspect of trailing stage: {inspect_targets}"

        # 15. Dec-7 review regressions:
        # 15a. Alternate store (--root / --connection) must not inspect default store
        #      for digest-based golden_images policies.
        res_alt_store = invoke(
            root,
            fake_dir,
            "r5_alt_store_no_default_inspect",
            ["--root", str(root / "alt-store"), "build", "--pull=missing", "__CTX__"],
            digest_only_cfg,
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_alt_store["returncode"] == 1, res_alt_store
        assert len(build_calls(res_alt_store)) == 0, res_alt_store["calls"]
        alt_inspects = [
            c["argv"]
            for c in res_alt_store["calls"]
            if c["argv"][:2] == ["image", "inspect"]
        ]
        assert (
            len(alt_inspects) == 0
        ), f"unexpected default-store inspect for --root: {alt_inspects}"

        # 15b. Containerfile.in preprocessing files route through policy.on_error.
        in_dir = root / "in_case"
        in_dir.mkdir()
        cf_in = in_dir / "Containerfile.in"
        cf_in.write_text('#include "base.inc"\nFROM alpine:3.20\n', encoding="utf-8")
        res_in_block = invoke(
            root,
            fake_dir,
            "r5_containerfile_in_blocks",
            ["build", "-f", str(cf_in), str(in_dir)],
            golden_policy(mode="enforce", on_error="block"),
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_in_block["returncode"] == 1, res_in_block
        assert len(build_calls(res_in_block)) == 0, res_in_block["calls"]
        assert policy_results(res_in_block)[0]["result"] == "blocked", res_in_block

        res_in_allow = invoke(
            root,
            fake_dir,
            "r5_containerfile_in_allows_on_error_allow",
            ["build", "-f", str(cf_in), str(in_dir)],
            golden_policy(mode="enforce", on_error="allow"),
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_in_allow["returncode"] == 0, res_in_allow
        assert len(build_calls(res_in_allow)) == 1, res_in_allow["calls"]

        # 15c. Implicit build context with `-f path/Containerfile` (no positional arg).
        imp_ok_dir = root / "implicit_ctx_ok"
        imp_ok_dir.mkdir()
        imp_ok_cf = imp_ok_dir / "Containerfile"
        imp_ok_cf.write_text('FROM alpine:3.20\nCMD ["/bin/true"]\n', encoding="utf-8")
        res_imp_ok = invoke(
            root,
            fake_dir,
            "r5_implicit_context_pass",
            ["build", "-f", str(imp_ok_cf)],
            golden_policy(mode="enforce", on_error="block"),
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_imp_ok["returncode"] == 0, res_imp_ok
        assert len(build_calls(res_imp_ok)) == 1, res_imp_ok["calls"]
        assert policy_results(res_imp_ok)[0]["result"] == "pass", res_imp_ok

        imp_bad_dir = root / "implicit_ctx_bad"
        imp_bad_dir.mkdir()
        imp_bad_cf = imp_bad_dir / "Containerfile"
        imp_bad_cf.write_text(
            'FROM evil.io/bad:1\nCMD ["/bin/true"]\n', encoding="utf-8"
        )
        res_imp_bad = invoke(
            root,
            fake_dir,
            "r5_implicit_context_block",
            ["build", "-f", str(imp_bad_cf)],
            golden_policy(mode="enforce", on_error="block"),
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_imp_bad["returncode"] == 1, res_imp_bad
        assert len(build_calls(res_imp_bad)) == 0, res_imp_bad["calls"]
        assert policy_results(res_imp_bad)[0]["result"] == "blocked", res_imp_bad

        # 15d. Cached local digest for a different platform must not be approved
        #      for cross-platform --platform or FROM --platform builds.
        other_arch = "arm64" if BINARY_ARCH == "amd64" else "amd64"
        res_cross_plat = invoke(
            root,
            fake_dir,
            "r5_cross_platform_rejects_host_cached_digest",
            ["build", "--platform", f"linux/{other_arch}", "--pull=never", "__CTX__"],
            digest_only_cfg,
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_cross_plat["returncode"] == 1, res_cross_plat
        assert len(build_calls(res_cross_plat)) == 0, res_cross_plat["calls"]
        assert policy_results(res_cross_plat)[0]["result"] == "blocked", res_cross_plat

        res_from_cross_plat = invoke(
            root,
            fake_dir,
            "r5_from_cross_platform_rejects_host_cached_digest",
            ["build", "--pull=never", "__CTX__"],
            digest_only_cfg,
            containerfile=(
                f"FROM --platform=linux/{other_arch} alpine:3.20\n"
                'CMD ["/bin/true"]\n'
            ),
        )
        assert res_from_cross_plat["returncode"] == 1, res_from_cross_plat
        assert len(build_calls(res_from_cross_plat)) == 0, res_from_cross_plat["calls"]
        assert (
            policy_results(res_from_cross_plat)[0]["result"] == "blocked"
        ), res_from_cross_plat

        # 15e. Matching platform with explicit `--platform` + `--pull=missing`:
        #      Buildah upgrades to `newer`, so a stale cached digest (`b*64`) must
        #      NOT be approved when the registry serves a newer digest.
        config_bytes = json.dumps({"os": "linux", "architecture": BINARY_ARCH}).encode(
            "utf-8"
        )
        config_digest = hashlib.sha256(config_bytes).hexdigest()
        manifest_bytes = json.dumps(
            {
                "schemaVersion": 2,
                "mediaType": "application/vnd.docker.distribution.manifest.v2+json",
                "config": {
                    "mediaType": "application/vnd.docker.container.image.v1+json",
                    "size": len(config_bytes),
                    "digest": f"sha256:{config_digest}",
                },
                "layers": [],
            }
        ).encode("utf-8")
        remote_digest = hashlib.sha256(manifest_bytes).hexdigest()
        assert remote_digest != "b" * 64

        manifest_auth = []

        class MockRegistryHandler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_HEAD(self):
                if self.path.startswith("/v2/alpine/manifests/"):
                    manifest_auth.append(self.headers.get("Authorization"))
                if self.path == "/v2/":
                    self.send_response(200)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                if self.path in (
                    "/v2/alpine/manifests/3.20",
                    f"/v2/alpine/manifests/sha256:{remote_digest}",
                ):
                    self.send_response(200)
                    self.send_header(
                        "Content-Type",
                        "application/vnd.docker.distribution.manifest.v2+json",
                    )
                    self.send_header("Docker-Content-Digest", f"sha256:{remote_digest}")
                    self.send_header("Content-Length", str(len(manifest_bytes)))
                    self.end_headers()
                    return
                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def do_GET(self):
                if self.path == "/v2/":
                    self.send_response(200)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                if self.path in (
                    "/v2/alpine/manifests/3.20",
                    f"/v2/alpine/manifests/sha256:{remote_digest}",
                ):
                    self.send_response(200)
                    self.send_header(
                        "Content-Type",
                        "application/vnd.docker.distribution.manifest.v2+json",
                    )
                    self.send_header("Docker-Content-Digest", f"sha256:{remote_digest}")
                    self.send_header("Content-Length", str(len(manifest_bytes)))
                    self.end_headers()
                    self.wfile.write(manifest_bytes)
                    return
                if self.path.startswith("/v2/alpine/blobs/"):
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(config_bytes)))
                    self.end_headers()
                    self.wfile.write(config_bytes)
                    return
                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def log_message(self, format, *args):
                return

        srv = ThreadingHTTPServer(("127.0.0.1", 0), MockRegistryHandler)
        port = srv.server_address[1]
        thread = threading.Thread(target=srv.serve_forever, daemon=True)
        thread.start()
        try:
            ref = f"127.0.0.1:{port}/alpine:3.20"
            config_dir = root / "team-docker-config"
            config_dir.mkdir()
            credential = base64.b64encode(b"fixture:team").decode()
            (config_dir / "config.json").write_text(
                json.dumps({"auths": {f"127.0.0.1:{port}": {"auth": credential}}}),
                encoding="utf-8",
            )
            configured = invoke(
                root,
                fake_dir,
                "global_config_registry_auth",
                [f"--config={config_dir}", "build", "--pull=always", "__CTX__"],
                digest_allow_cfg.replace("b" * 64, remote_digest),
                containerfile=f"FROM {ref}\n",
                extra_env={"DOCKER_CONFIG": str(root / "empty-config")},
            )
            assert policy_results(configured)[0]["result"] == "pass", configured
            assert f"Basic {credential}" in manifest_auth, manifest_auth
            # Policy allows ONLY stale cached `b*64`: must block because remote moved.
            res_stale_block = invoke(
                root,
                fake_dir,
                "r5_explicit_platform_missing_rejects_stale_cache",
                [
                    "build",
                    "--platform",
                    f"linux/{BINARY_ARCH}",
                    "--pull=missing",
                    "__CTX__",
                ],
                digest_only_cfg,
                containerfile=f'FROM {ref}\nCMD ["/bin/true"]\n',
            )
            assert res_stale_block["returncode"] == 1, res_stale_block
            assert len(build_calls(res_stale_block)) == 0, res_stale_block["calls"]
            assert (
                policy_results(res_stale_block)[0]["result"] == "blocked"
            ), res_stale_block

            # Policy allows ONLY fresh remote digest: must pass.
            remote_digest_cfg = (
                "policy {\n"
                '  mode: "enforce"\n'
                '  on_error: "block"\n'
                "  golden_images {\n"
                "    enabled: true\n"
                f'    allowed: [("digest", "sha256:{remote_digest}")]\n'
                "  }\n"
                "}\n"
            )
            res_fresh_pass = invoke(
                root,
                fake_dir,
                "r5_explicit_platform_missing_accepts_fresh_remote",
                [
                    "build",
                    "--platform",
                    f"linux/{BINARY_ARCH}",
                    "--pull=missing",
                    "__CTX__",
                ],
                remote_digest_cfg,
                containerfile=f'FROM {ref}\nCMD ["/bin/true"]\n',
                extra_env={
                    "PODMAN_POLICY_FRESH_REF": f"127.0.0.1:{port}/alpine@sha256:{remote_digest}",
                    "PODMAN_POLICY_FRESH_ID": config_digest,
                },
            )
            assert res_fresh_pass["returncode"] == 0, res_fresh_pass
            assert len(build_calls(res_fresh_pass)) == 1, res_fresh_pass["calls"]
            assert policy_results(res_fresh_pass)[0]["result"] == "pass", res_fresh_pass
            if BINARY_IS_LINUX_ELF:
                derived = build_calls(res_fresh_pass)[0]["derived"]
                assert derived.splitlines()[0] == "FROM " + config_digest, derived

            pinned = f"127.0.0.1:{port}/alpine@sha256:{remote_digest}"
            missing_layer = {"PODMAN_POLICY_MISSING_LAYER_REF": pinned}
            build_args = [
                "build",
                "--platform",
                f"linux/{BINARY_ARCH}",
                "--pull=missing",
                "--",
                "__CTX__",
            ]
            plain = f'FROM {ref}\nCMD ["/bin/true"]\n'
            for name, args, config, expect_pin in [
                ("enforce", build_args, remote_digest_cfg, True),
                (
                    "alias",
                    ["image", "build", "--pull=newer", "--", "__CTX__"],
                    remote_digest_cfg,
                    True,
                ),
                (
                    "audit",
                    build_args,
                    remote_digest_cfg.replace('"enforce"', '"audit"'),
                    False,
                ),
                (
                    "glob",
                    build_args,
                    remote_digest_cfg.replace(
                        "allowed: [", f'allowed: [("glob", "{ref}"), '
                    ),
                    False,
                ),
            ]:
                result = invoke(
                    root,
                    fake_dir,
                    f"missing_layer_{name}",
                    args,
                    config,
                    containerfile=(
                        f"FROM {ref} AS builder\nFROM scratch\nCOPY --from=builder /tool /tool\n"
                        if name == "alias"
                        else plain
                    ),
                    extra_env=missing_layer,
                )
                builds = build_calls(result)
                assert len(builds) == 1, result
                argv = builds[0]["argv"]
                assert (f"--from={pinned}" in argv) == expect_pin, argv
                if expect_pin:
                    assert argv.index(f"--from={pinned}") < argv.index("--"), argv
                assert result["returncode"] == (125 if expect_pin else 0), result
                if name == "enforce" and BINARY_IS_LINUX_ELF:
                    assert any(
                        call["argv"][0] == "pull" and call["argv"][-1] == pinned
                        for call in result["calls"]
                    ), result["calls"]

            if BINARY_IS_LINUX_ELF:
                result = invoke(
                    root,
                    fake_dir,
                    "failed_derived_build",
                    [
                        "build",
                        "--platform",
                        f"linux/{BINARY_ARCH}",
                        "--pull=missing",
                        "__CTX__",
                    ],
                    remote_digest_cfg,
                    containerfile=plain,
                    extra_env={
                        "PODMAN_POLICY_FRESH_REF": pinned,
                        "PODMAN_POLICY_FRESH_ID": config_digest,
                        "PODMAN_POLICY_FAIL_DERIVED": "1",
                    },
                )
                builds = build_calls(result)
                assert result["returncode"] == 0 and len(builds) == 2, result
                assert "derived" in builds[0] and "derived" not in builds[1], builds
                assert f"--from={pinned}" in builds[1]["argv"], builds

            if BINARY_IS_LINUX_ELF:
                # The builder and assets stages are independent external bases.
                # The selected release stage inherits runtime and precedes an
                # unused stage with the same tag. Only evaluated operands move.
                runtime = "registry.example/runtime@sha256:" + "c" * 64
                runtime_cfg = remote_digest_cfg.replace(
                    "allowed: [", f'allowed: [("digest", "{runtime}"), '
                )
                stages = (
                    f"FROM {ref} AS builder\n"
                    f"RUN echo {ref}\n"
                    f"FROM --platform=linux/{BINARY_ARCH} {ref} AS assets\n"
                    f"FROM {runtime} AS runtime\n"
                    "FROM runtime AS release\n"
                    "COPY --from=builder /tool /tool\n"
                    "COPY --from=assets /data /data\n"
                    'CMD ["/tool"]\n'
                    f"FROM {ref} AS unused\n"
                )
                args = ["build", "--pull=missing", "--target=release", "__CTX__"]
                for fail in (False, True):
                    result = invoke(
                        root,
                        fake_dir,
                        f"instrumented_builders_{fail}",
                        args,
                        runtime_cfg,
                        containerfile=stages,
                        extra_env=(
                            {"PODMAN_POLICY_MISSING_LAYER_REF": pinned} if fail else {}
                        ),
                    )
                    builds = build_calls(result)
                    assert len(builds) == 1 and "derived" in builds[0], result
                    derived = builds[0]["derived"]
                    assert [
                        line
                        for line in derived.splitlines()
                        if line.startswith("FROM ")
                    ] == [
                        f"FROM {pinned} AS builder",
                        f"FROM --platform=linux/{BINARY_ARCH} {pinned} AS assets",
                        "FROM " + "a" * 64 + " AS runtime",
                        "FROM runtime AS release",
                        f"FROM {ref} AS unused",
                    ], derived
                    assert f"RUN echo {ref}\n" in derived, derived
                    assert "COPY --from=assets /data /data\n" in derived, derived
                    assert result["returncode"] == (1 if fail else 0), result

                dynamic = f"ARG TOOL={ref}\n" + stages.replace(
                    f"FROM {ref} AS builder", "FROM $TOOL AS builder", 1
                )
                result = invoke(
                    root,
                    fake_dir,
                    "unbound_builder_operand",
                    args,
                    runtime_cfg,
                    containerfile=dynamic,
                )
                assert result["returncode"] == 1 and not build_calls(result), result

            # --from would replace the unused first stage, leaving the approved
            # second-stage root unbound. Refuse before executing the native build.
            result = invoke(
                root,
                fake_dir,
                "missing_layer_later_root",
                build_args,
                remote_digest_cfg,
                containerfile="FROM scratch AS unused\n" + plain,
                extra_env=missing_layer,
            )
            assert result["returncode"] == 1 and not build_calls(result), result

            # Buildah also refreshes a reachable builder in a multi-stage build
            # with no explicit platform. An early --target keeps single-stage semantics.
            stages = f"FROM {ref} AS builder\nFROM scratch\nCOPY --from=builder /tool /tool\n"
            for target_args, expected in [
                ([], "blocked"),
                (["--target", "builder"], "pass"),
            ]:
                result = invoke(
                    root,
                    fake_dir,
                    f"implicit_platform_builder_{expected}",
                    ["build", *target_args, "--pull=missing", "__CTX__"],
                    digest_only_cfg,
                    containerfile=stages,
                )
                assert policy_results(result)[0]["result"] == expected, result
                assert len(build_calls(result)) == (expected == "pass"), result
        finally:
            srv.shutdown()
            srv.server_close()

        # 15f. --build-arg TARGETPLATFORM sets default stage platform when --platform is omitted.
        res_target_arg_block = invoke(
            root,
            fake_dir,
            "r5_targetplatform_build_arg_rejects_host_cached_digest",
            [
                "build",
                "--build-arg",
                f"TARGETPLATFORM=linux/{other_arch}",
                "--pull=never",
                "__CTX__",
            ],
            digest_only_cfg,
            containerfile='FROM alpine:3.20\nCMD ["/bin/true"]\n',
        )
        assert res_target_arg_block["returncode"] == 1, res_target_arg_block
        assert len(build_calls(res_target_arg_block)) == 0, res_target_arg_block[
            "calls"
        ]
        assert (
            policy_results(res_target_arg_block)[0]["result"] == "blocked"
        ), res_target_arg_block

    print("ALL PODMAN POLICY INTEGRATION TESTS PASSED")


if __name__ == "__main__":
    run_all()
