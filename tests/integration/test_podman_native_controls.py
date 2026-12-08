#!/usr/bin/env python3
"""Verify wrapping controls on a disposable local native Podman engine."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tarfile
import uuid

from podman_compatibility_probe import DEFAULT_BASE_IMAGE

binary = Path(sys.argv[1]).resolve()
engine = shutil.which("podman")
assert engine, "a local Podman engine is required"
output = Path("artifacts/podman/native-controls.json")
output.parent.mkdir(parents=True, exist_ok=True)
record = {"passed": False, "cases": [], "commands": [], "cleanup": []}
images = []
containers = []


def save():
    output.write_text(json.dumps(record, indent=2) + "\n")


def run(args, *, required=True, **kwargs):
    result = subprocess.run(args, capture_output=True, text=True, timeout=180, **kwargs)
    record["commands"].append(
        {
            "argv": args,
            "status": result.returncode,
            "stdout": result.stdout,
            "stderr": result.stderr,
        }
    )
    save()
    if required:
        assert result.returncode == 0, record["commands"][-1]
    return result


def check_reserved_paths(root, prefix, env, ledger):
    context = root / "reserved-paths"
    context.mkdir()
    (context / "Containerfile").write_text(
        f"FROM {DEFAULT_BASE_IMAGE}\n"
        "COPY --chmod=0755 app /chalk\n"
        "COPY customer.json /chalk.json\n"
        'ENTRYPOINT ["/chalk"]\nCMD ["default"]\n'
    )
    (context / "app").write_text(
        '#!/bin/sh\nprintf "reserved application %s: " "$*"\ncat /chalk.json\n'
    )
    (context / "customer.json").write_text("customer json\n")
    image = "localhost/chalk-reserved-paths:" + uuid.uuid4().hex
    images.append(image)
    argv = ["build", "--pull=never", "--tag", image, str(context)]
    ledger.write_text("")
    result = run([*prefix, "podman", *argv], env=env)
    stderr = result.stderr
    assert "podman: reserved Chalk paths are occupied or unreadable" in stderr, stderr
    assert "retrying the original build without instrumentation." in stderr, stderr
    assert "Build succeeded; Chalk did not instrument this build." in stderr, stderr
    builds = [
        call
        for line in ledger.read_text().splitlines()
        if (call := json.loads(line))[:1] == ["build"]
    ]
    assert len(builds) == 2 and "--build-context" in builds[0], builds
    assert builds[1] == argv, builds
    startup = run([engine, "run", "--rm", "--network=none", image]).stdout
    assert startup == "reserved application default: customer json\n", startup
    record["cases"].append(
        {
            "name": "reserved-paths-native-retry",
            "passed": True,
            "builds": builds,
            "startup": startup,
        }
    )
    save()


def check_descendant_users(root, prefix, env, ledger):
    context = root / "descendant-users"
    context.mkdir()
    recipe = context / "Containerfile"
    (context / "start.sh").write_text(
        'echo application "$(id -u):$(id -g)" "${CALLER_HOOK:-direct}"\n'
    )
    startup = 'ENTRYPOINT ["/bin/sh", "/start.sh"]\n'

    def build(contents, format_args, wrapped):
        recipe.write_text(contents)
        image = "localhost/chalk-descendant-user:" + uuid.uuid4().hex
        images.append(image)
        argv = ["build", "--pull=never", *format_args, "--tag", image, str(context)]
        if wrapped:
            ledger.write_text("")
            result = run([*prefix, "podman", *argv], env=env)
            builds = [
                call
                for line in ledger.read_text().splitlines()
                if (call := json.loads(line))[:1] == ["build"]
            ]
            assert len(builds) == 1 and "--build-context" in builds[0], (
                builds,
                result.stderr,
            )
            assert [arg for arg in builds[0] if arg.startswith("--format")] == [
                arg for arg in format_args if arg.startswith("--format")
            ], builds
        else:
            run([engine, *argv])
        assert recipe.read_text() == contents
        return image

    def image_state(image):
        inspection = json.loads(run([engine, "image", "inspect", image]).stdout)[0]
        output = run([engine, "run", "--rm", "--network=none", image]).stdout.strip()
        return inspection["ManifestType"], output

    def image_mark(image):
        return json.loads(
            run(
                [
                    engine,
                    "run",
                    "--rm",
                    "--network=none",
                    "--entrypoint",
                    "/bin/cat",
                    image,
                    "/chalk.json",
                ]
            ).stdout
        )

    users = [
        ("literal", "USER 10011:10012\n", "application 10011:10012 direct"),
        (
            "variable",
            "ARG APP_USER=10021:10022\nUSER $APP_USER\n",
            "application 10021:10022 direct",
        ),
        (
            "deferred",
            "USER 10031:10032\nONBUILD USER 10033:10034\nONBUILD ENV CALLER_HOOK=applied\n",
            "application 10033:10034 applied",
        ),
    ]
    for user_case, instructions, expected in users:
        parent_recipe = f"FROM {DEFAULT_BASE_IMAGE}\nCOPY start.sh /start.sh\n{instructions}{startup}"
        for fmt, flags, manifest_type in [
            ("default", [], None),
            ("oci", ["--format", "oci"], "application/vnd.oci.image.manifest.v1+json"),
            (
                "docker",
                ["--format=docker"],
                "application/vnd.docker.distribution.manifest.v2+json",
            ),
        ]:
            parent_flags = ["--format=docker"] if user_case == "deferred" else flags
            native_parent = build(parent_recipe, parent_flags, False)
            parent = build(parent_recipe, parent_flags, True)
            assert image_state(parent) == image_state(native_parent), (user_case, fmt)
            child_recipe = f"FROM {parent}\n"
            native_child = build(child_recipe, flags, False)
            child = build(child_recipe, flags, True)
            native_type, native_startup = image_state(native_child)
            wrapped_type, wrapped_startup = image_state(child)
            assert native_type == wrapped_type, (
                user_case,
                fmt,
                native_type,
                wrapped_type,
            )
            if manifest_type:
                assert native_type == manifest_type, (user_case, fmt, native_type)
            assert native_startup == wrapped_startup == expected, (
                user_case,
                fmt,
                expected,
                native_startup,
                wrapped_startup,
            )
            parent_mark = image_mark(parent)
            native_mark = image_mark(native_child)
            child_mark = image_mark(child)
            assert native_mark == parent_mark, (user_case, fmt)
            assert parent_mark["CHALK_ID"] and child_mark["CHALK_ID"], (user_case, fmt)
            assert child_mark["CHALK_ID"] != parent_mark["CHALK_ID"], (user_case, fmt)
            assert (
                child_mark["DOCKER_BASE_IMAGE_CHALK"]["CHALK_ID"]
                == parent_mark["CHALK_ID"]
            )
            record["cases"].append(
                {
                    "name": f"{user_case}-user-{fmt}-descendant",
                    "passed": True,
                    "native_format": native_type,
                    "wrapped_format": wrapped_type,
                    "native_startup": native_startup,
                    "wrapped_startup": wrapped_startup,
                    "parent_chalk_id": parent_mark["CHALK_ID"],
                    "native_child_chalk_id": native_mark["CHALK_ID"],
                    "wrapped_child_chalk_id": child_mark["CHALK_ID"],
                    "wrapped_child_parent_chalk_id": child_mark[
                        "DOCKER_BASE_IMAGE_CHALK"
                    ]["CHALK_ID"],
                }
            )
            save()


def check_policy_stage_bindings(root, env):
    context = root / "policy-stages"
    context.mkdir()
    tag = "localhost/chalk-policy-builder:" + uuid.uuid4().hex
    run([engine, "tag", DEFAULT_BASE_IMAGE, tag])
    images.append(tag)
    info = json.loads(run([engine, "image", "inspect", tag]).stdout)[0]
    digests = {name.split("@")[1] for name in info["RepoDigests"]}
    assert digests, info
    digests.add(DEFAULT_BASE_IMAGE.split("@")[1])
    allowed = ", ".join(f'("digest", "{digest}")' for digest in sorted(digests))
    config = root / "digest-policy.c4m"
    config.write_text(
        'policy {\n  mode: "enforce"\n  on_error: "block"\n'
        "  golden_images {\n    enabled: true\n"
        f"    allowed: [{allowed}]\n  }}\n}}\n"
    )
    (context / "marker").write_text("approved builder\n")
    (context / "Containerfile").write_text(
        f"FROM {tag} AS builder\nCOPY marker /marker\n"
        f"FROM {DEFAULT_BASE_IMAGE} AS final\nCOPY --from=builder /marker /marker\n"
        'CMD ["/bin/cat", "/marker"]\n'
    )
    image = "localhost/chalk-policy-result:" + uuid.uuid4().hex
    images.append(image)
    derived = root / "policy.Containerfile"
    run(
        [
            str(binary),
            f"--config-file={config}",
            "--use-embedded-config",
            "--no-run-sbom-tools",
            "--no-run-sast-tools",
            "--skip-command-report",
            "podman",
            "build",
            "--pull=never",
            "--tag",
            image,
            str(context),
        ],
        env={**env, "PODMAN_NATIVE_CAPTURE_FILE": str(derived)},
    )
    assert derived.read_text().splitlines()[0] == f"FROM {info['Id']} AS builder"
    marker = run(
        [
            engine,
            "run",
            "--rm",
            "--network=none",
            "--entrypoint",
            "/bin/sh",
            image,
            "-ec",
            "test -s /chalk.json && cat /marker",
        ]
    ).stdout
    assert marker == "approved builder\n", marker
    record["cases"].append({"name": "instrumented-builder-digest", "passed": True})
    save()


def check_image_labels(root: Path, binary: Path, env: dict[str, str], ledger: Path):
    context = root / "image-labels"
    context.mkdir()
    recipe = (
        f"FROM {DEFAULT_BASE_IMAGE}\n"
        "ARG TOKEN=secret-label-value\n"
        'CMD ["/bin/true"]\n'
    )
    (context / "Containerfile").write_text(recipe)
    run(["git", "-C", str(context), "init", "-b", "main"])
    run(["git", "-C", str(context), "config", "user.name", "Podman Tester"])
    run(["git", "-C", str(context), "config", "user.email", "podman@example.com"])
    run(
        [
            "git",
            "-C",
            str(context),
            "remote",
            "add",
            "origin",
            "https://example.com/crashappsec/podman-labels.git",
        ]
    )
    run(["git", "-C", str(context), "add", "Containerfile"])
    run(["git", "-C", str(context), "commit", "-m", "initial"])
    commit_sha = run(["git", "-C", str(context), "rev-parse", "HEAD"]).stdout.strip()

    enabled_cfg = context / "labels-enabled.c4m"
    enabled_cfg.write_text(
        'docker.custom_labels: {"team": "platform"}\n'
        'outconf.build.mark_template = "mark_large"\n'
    )
    enabled_image = "localhost/chalk-podman-labels-on-" + uuid.uuid4().hex
    images.append(enabled_image)
    ledger.write_text("")
    run(
        [
            str(binary),
            "--config-file=" + str(enabled_cfg),
            "--use-embedded-config",
            "--no-color",
            "--no-run-sbom-tools",
            "--no-run-sast-tools",
            "--skip-command-report",
            "--skip-custom-reports",
            "podman",
            "build",
            "--pull=never",
            "--build-arg",
            "TOKEN=secret-label-value",
            "--tag",
            enabled_image,
            str(context),
        ],
        env=env,
    )
    enabled_container = run(
        [engine, "create", "--entrypoint", "/bin/true", enabled_image]
    ).stdout.strip()
    containers.append(enabled_container)
    enabled_mark_path = context / "labels-enabled-mark.json"
    run([engine, "cp", enabled_container + ":/chalk.json", str(enabled_mark_path)])
    enabled_mark_raw = enabled_mark_path.read_text()
    assert "secret-label-value" not in enabled_mark_raw, enabled_mark_raw
    enabled_mark = json.loads(enabled_mark_raw)
    assert "DOCKER_CHALK_ADDED_LABELS" not in enabled_mark, enabled_mark
    assert "DOCKER_FILE_CHALKED" not in enabled_mark, enabled_mark
    enabled_labels = (
        json.loads(run([engine, "image", "inspect", enabled_image]).stdout)[0][
            "Config"
        ].get("Labels")
        or {}
    )
    assert enabled_labels.get("run.crashoverride.team") == "platform", enabled_labels
    assert enabled_labels.get("run.crashoverride.branch") == "main", enabled_labels
    assert (
        enabled_labels.get("run.crashoverride.commit-id") == commit_sha
    ), enabled_labels
    assert (
        enabled_labels.get("run.crashoverride.origin-uri")
        == "https://example.com/crashappsec/podman-labels.git"
    ), enabled_labels
    assert "Podman Tester" in (
        enabled_labels.get("run.crashoverride.author") or ""
    ), enabled_labels

    disabled_cfg = context / "labels-disabled.c4m"
    disabled_cfg.write_text('docker.label_template = ""\n')
    disabled_image = "localhost/chalk-podman-labels-off-" + uuid.uuid4().hex
    images.append(disabled_image)
    ledger.write_text("")
    run(
        [
            str(binary),
            "--config-file=" + str(disabled_cfg),
            "--use-embedded-config",
            "--no-color",
            "--no-run-sbom-tools",
            "--no-run-sast-tools",
            "--skip-command-report",
            "--skip-custom-reports",
            "podman",
            "build",
            "--pull=never",
            "--tag",
            disabled_image,
            str(context),
        ],
        env=env,
    )
    disabled_labels = (
        json.loads(run([engine, "image", "inspect", disabled_image]).stdout)[0][
            "Config"
        ].get("Labels")
        or {}
    )
    unexpected = [k for k in disabled_labels if k.startswith("run.crashoverride.")]
    assert not unexpected, (unexpected, disabled_labels)

    record["cases"].append(
        {
            "name": "image-labels-parity",
            "passed": True,
            "enabled_labels": enabled_labels,
            "disabled_labels": disabled_labels,
        }
    )
    save()


try:
    info = json.loads(run([engine, "info", "--format", "json"]).stdout)
    record["engine"] = info
    run([engine, "pull", "--quiet", DEFAULT_BASE_IMAGE])
    with tempfile.TemporaryDirectory(prefix="podman-native-controls-") as directory:
        root = Path(directory)
        proxy = root / "bin"
        proxy.mkdir()
        ledger = root / "engine.jsonl"
        (proxy / "podman").write_text(
            f"#!{sys.executable}\nimport json,os,shutil,sys\n"
            "with open(os.environ['PODMAN_NATIVE_CONTROL_LEDGER'], 'a') as out:\n"
            " out.write(json.dumps(sys.argv[1:]) + '\\n')\n"
            "capture = os.environ.get('PODMAN_NATIVE_CAPTURE_FILE')\n"
            "if capture and sys.argv[1:2] == ['build'] and '--file' in sys.argv:\n"
            " shutil.copyfile(sys.argv[sys.argv.index('--file') + 1], capture)\n"
            "os.execv(os.environ['PODMAN_NATIVE_CONTROL_ENGINE'], "
            "[os.environ['PODMAN_NATIVE_CONTROL_ENGINE'], *sys.argv[1:]])\n"
        )
        (proxy / "podman").chmod(0o755)
        env = dict(
            os.environ,
            PATH=str(proxy) + os.pathsep + os.environ["PATH"],
            PODMAN_NATIVE_CONTROL_LEDGER=str(ledger),
            PODMAN_NATIVE_CONTROL_ENGINE=engine,
        )
        cases = [
            ("default", "", "", '["/bin/echo", "hello"]', '["tail"]', True),
            ("virtual", "", "", '["/bin/echo", "hello"]', '["tail"]', False),
            (
                "explicit-on",
                "podman.wrap_entrypoint = true\n",
                "",
                '["/bin/echo", "hello"]',
                '["tail"]',
                True,
            ),
            (
                "off-docker-on",
                "podman.wrap_entrypoint = false\ndocker.wrap_entrypoint = true\n",
                "",
                '["/bin/echo", "hello"]',
                '["tail"]',
                False,
            ),
            (
                "on-docker-off",
                "docker.wrap_entrypoint = false\n",
                "",
                '["/bin/echo", "hello"]',
                '["tail"]',
                True,
            ),
            ("non-root", "", "1000:1000", '["/bin/echo", "hello"]', '["tail"]', True),
            ("cmd-only", "", "", None, '["/bin/echo", "cmd-only"]', True),
            (
                "already-wrapped",
                "",
                "",
                '["/chalk", "exec", "--heartbeat", "--", "/bin/echo", "already"]',
                '["tail"]',
                True,
            ),
        ]
        for name, settings, user, entrypoint, cmd, wrapped in cases:
            context = root / name
            context.mkdir()
            recipe = f"FROM {DEFAULT_BASE_IMAGE}\n"
            if user:
                recipe += f"USER {user}\n"
            if entrypoint:
                recipe += f"ENTRYPOINT {entrypoint}\n"
            recipe += f"CMD {cmd}\n"
            (context / "Containerfile").write_text(recipe)
            config = context / "settings.c4m"
            config.write_text(settings)
            image = "localhost/chalk-native-control-" + uuid.uuid4().hex
            images.append(image)
            argv = ["build", "--pull=never", "--tag", image, str(context)]
            ledger.write_text("")
            prefix = [
                str(binary),
                "--config-file=" + str(config),
                "--use-embedded-config",
                "--no-color",
                "--no-run-sbom-tools",
                "--no-run-sast-tools",
                "--skip-command-report",
                "--skip-custom-reports",
            ]
            virtual_flags = ["--virtual"] if name == "virtual" else []
            result = run([*prefix, *virtual_flags, "podman", *argv], env=env)
            if virtual_flags:
                assert (
                    result.stderr.splitlines().count(
                        "chalk: Running the native Podman build. "
                        "Chalk did not produce a virtual mark."
                    )
                    == 1
                ), result.stderr
            calls = [json.loads(line) for line in ledger.read_text().splitlines()]
            builds = [call for call in calls if call[:1] == ["build"]]
            assert len(builds) == 1, (name, calls)
            assert ("--build-context" in builds[0]) is wrapped, (name, builds)
            if not wrapped:
                assert calls == [argv], calls
            config_image = json.loads(run([engine, "image", "inspect", image]).stdout)[
                0
            ]["Config"]
            assert config_image.get("User", "") == user, (name, config_image)
            effective = (config_image.get("Entrypoint") or []) + (
                config_image.get("Cmd") or []
            )
            original = (json.loads(entrypoint) if entrypoint else []) + json.loads(cmd)
            if not wrapped or name == "already-wrapped":
                assert effective == original, (name, effective, original)
            else:
                assert (
                    effective[:2] == ["/chalk", "exec"]
                    and "--heartbeat" not in effective
                ), name
                separator = effective.index("--")
                application = effective[separator + 1 :]
                if "--exec-command-name" in effective[:separator]:
                    executable_at = effective.index("--exec-command-name") + 1
                    application = [effective[executable_at], *application]
                assert application == original, (name, application, original)
            container = run(
                [engine, "create", "--entrypoint", "/bin/true", image]
            ).stdout.strip()
            containers.append(container)
            mark_path = context / "extracted-mark.json"
            extracted = run(
                [engine, "cp", container + ":/chalk.json", str(mark_path)],
                required=wrapped,
            )
            archive = context / "image.tar"
            run(
                [
                    engine,
                    "save",
                    "--format",
                    "docker-archive",
                    "--output",
                    str(archive),
                    image,
                ]
            )
            with tarfile.open(archive) as saved:
                manifest = json.load(saved.extractfile("manifest.json"))
                image_config = json.load(saved.extractfile(manifest[0]["Config"]))
            hooks = image_config.get("config", {}).get("OnBuild") or []
            assert not hooks, (name, hooks)
            if wrapped:
                mark = json.loads(mark_path.read_text())
                assert mark.get("CHALK_ID"), (name, mark)
            else:
                assert extracted.returncode != 0
                assert (
                    run(
                        [
                            engine,
                            "cp",
                            container + ":/chalk",
                            str(context / "unexpected-chalk"),
                        ],
                        required=False,
                    ).returncode
                    != 0
                )
            record["cases"].append(
                {
                    "name": name,
                    "passed": True,
                    "image": image,
                    "wrapped": wrapped,
                    "calls": calls,
                    "config": config_image,
                }
            )
            save()
        for case_name, opener, declaration in [
            ("custom-escape", "RUN cat `\n<<EOF", "# escape=`\n"),
            ("vertical-tab", "RUN\vcat <<EOF", ""),
            ("form-feed", "RUN\fcat <<EOF", ""),
            ("carriage-return", "RUN cat\r<<EOF", ""),
            ("inline-hash", "RUN echo ok # <<EOF", ""),
        ]:
            escaped = root / case_name
            escaped.mkdir()
            escaped_recipe = (
                f"{declaration}FROM {DEFAULT_BASE_IMAGE}\n{opener}\n"
                'ENTRYPOINT ["/forged"]\nEOF\nCMD ["/bin/true"]\n'
            )
            (escaped / "Containerfile").write_text(escaped_recipe)
            native_image = "localhost/chalk-native-escape-" + uuid.uuid4().hex
            wrapped_image = "localhost/chalk-wrapped-escape-" + uuid.uuid4().hex
            native = run(
                [engine, "build", "--pull=never", "--tag", native_image, str(escaped)],
                required=False,
            )
            if native.returncode == 0:
                images.append(native_image)
            escaped_args = [
                "build",
                "--pull=never",
                "--tag",
                wrapped_image,
                str(escaped),
            ]
            ledger.write_text("")
            passthrough = run(
                [*prefix, "podman", *escaped_args], env=env, required=False
            )
            calls = [json.loads(line) for line in ledger.read_text().splitlines()]
            assert calls == [escaped_args], calls
            assert passthrough.returncode == native.returncode, "heredoc native status"
            assert (escaped / "Containerfile").read_bytes() == escaped_recipe.encode()
            if passthrough.returncode == 0:
                images.append(wrapped_image)
                original_config = json.loads(
                    run([engine, "image", "inspect", native_image]).stdout
                )[0]["Config"]
                actual_config = json.loads(
                    run([engine, "image", "inspect", wrapped_image]).stdout
                )[0]["Config"]
                for key in ("Entrypoint", "Cmd", "User", "OnBuild"):
                    assert actual_config.get(key) == original_config.get(key), key
            record["cases"].append(
                {
                    "name": case_name + "-native-passthrough",
                    "passed": True,
                    "native_status": native.returncode,
                    "calls": calls,
                }
            )
            save()
        check_reserved_paths(root, prefix, env, ledger)
        check_descendant_users(root, prefix, env, ledger)
        check_image_labels(root, binary, env, ledger)
        check_policy_stage_bindings(root, env)
    record["passed"] = True
finally:
    for container in containers:
        result = run([engine, "rm", "--force", container], required=False)
        record["cleanup"].append({"container": container, "status": result.returncode})
    for image in images:
        result = run([engine, "rmi", "--force", image], required=False)
        record["cleanup"].append({"image": image, "status": result.returncode})
    save()
print(f"{len(record['cases'])} native Podman wrapping cases passed")
