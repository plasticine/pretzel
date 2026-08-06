#!/usr/bin/env python3
"""Finalize one target-native package gate report, including failures."""

from __future__ import annotations

import datetime
import hashlib
import json
import os
import platform
import re
import subprocess
import sys
from pathlib import Path

GATE_SCHEMA = "pretzel.native_gate/1"
EXPECTED_HOSTS = {
    "darwin_arm64": ("Darwin", "arm64", "macos-14"),
    "linux_x86_64": ("Linux", "x86_64", "ubuntu-22.04"),
}
REQUIRED_CHECKS = {
    ("state_path", "outside_code_root"),
    ("muontrap", "captured_output"),
    ("muontrap", "native_cleanup"),
    ("exqlite", "migrate"),
    ("exqlite", "write_reopen_read"),
}
REQUIRED_ENVIRONMENT = {
    "architecture",
    "burrito",
    "elixir",
    "elui",
    "erlang",
    "erts",
    "exqlite",
    "muontrap",
    "os",
    "otp",
}
INSPECTED_COMPONENTS = [
    "host",
    "burrito_wrapper",
    "muontrap_port",
    "exqlite_nif",
    "erts_emulator",
]
PROJECT_ROOT = Path(__file__).resolve().parents[2]


def main(arguments: list[str]) -> int:
    if len(arguments) != 6:
        print(
            "usage: finalize_native_evidence.py "
            "EVIDENCE TARGET ARTIFACT BUILD_STATUS SPIKE_STATUS INSPECTION_STATUS",
            file=sys.stderr,
        )
        return 64

    evidence_path = Path(arguments[0])
    target = arguments[1]
    artifact_path = Path(arguments[2])

    try:
        statuses = {
            "build": int(arguments[3]),
            "spike": int(arguments[4]),
            "inspection": int(arguments[5]),
        }
    except ValueError:
        print("native gate statuses must be integers", file=sys.stderr)
        return 64

    report, load_problems = load_report(evidence_path)

    try:
        host = host_evidence()
        ci = ci_evidence()
        preflight = preflight_evidence()
        problems = load_problems + validate(
            report, target, artifact_path, statuses, host, ci, preflight
        )
        report["gate"] = gate_evidence(
            report, target, artifact_path, statuses, host, ci, preflight, problems
        )
        evidence_path.parent.mkdir(parents=True, exist_ok=True)
        evidence_path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"could not finalize native spike evidence: {error}", file=sys.stderr)
        return 1

    if problems:
        print("native package gate failed:", file=sys.stderr)

        for problem in problems:
            print(f"- {problem}", file=sys.stderr)

        return 1

    gate = report["gate"]
    print(f"target:       {target}")
    print(f"os:           {gate['host']['os_version']}")
    print(f"kernel:       {gate['host']['kernel']}")
    print(f"architecture: {gate['host']['architecture']}")
    print(f"libc:         {gate['host']['libc'] or 'not applicable'}")
    print(f"sha256:       {gate['artifact']['sha256']}")
    return 0


def load_report(path: Path) -> tuple[dict, list[str]]:
    if not path.is_file():
        return {}, [f"the packaged spike wrote no evidence to {path}"]

    try:
        report = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError) as error:
        return {}, [f"the packaged spike evidence is unreadable: {error}"]

    if not isinstance(report, dict):
        return {}, ["the packaged spike evidence is not a JSON object"]

    return report, []


def validate(
    report: dict,
    target: str,
    artifact_path: Path,
    statuses: dict,
    host: dict,
    ci: dict,
    preflight: dict,
) -> list[str]:
    problems = []

    for name, result in preflight.items():
        if result != "success":
            problems.append(f"the workflow {name} step ended with {result!r}")

    for stage, status in statuses.items():
        if status != 0:
            problems.append(f"the {stage} stage exited with status {status}")

    if target not in EXPECTED_HOSTS:
        problems.append(f"unknown Phase 1 target {target!r}")
    else:
        problems.extend(validate_host(target, host))
        problems.extend(validate_ci(target, ci))

    if report.get("schema") != "pretzel.native_spike/1":
        problems.append(f"unexpected spike schema {report.get('schema')!r}")

    if report.get("ok") is not True:
        problems.append(f"the packaged spike failed in {report.get('failed_component')!r}")

    artifact = report.get("artifact")

    if not isinstance(artifact, dict):
        problems.append("the packaged spike report has no artifact object")
    else:
        if artifact.get("packaged") is not True:
            problems.append("the spike did not run from a Burrito artifact")

        if artifact.get("target") != target:
            problems.append(
                f"the packaged artifact reported target {artifact.get('target')!r}, not {target!r}"
            )

    if not artifact_path.is_file():
        problems.append(f"the artifact does not exist at {artifact_path}")

    checks = report.get("checks")
    checks_by_name = {}

    if not isinstance(checks, list):
        problems.append("the packaged spike report has no check list")
    else:
        checks_by_name = {
            (check.get("component"), check.get("check")): check.get("result")
            for check in checks
            if isinstance(check, dict)
        }

    for component, check in sorted(REQUIRED_CHECKS):
        result = checks_by_name.get((component, check))

        if result is None:
            problems.append(f"the report omitted required check {component}/{check}")
        elif result != "ok":
            problems.append(f"{component}/{check}: {result}")

    paths = report.get("paths")

    if not isinstance(paths, dict):
        problems.append("the packaged spike report has no state paths")
    else:
        for name in ("state_dir", "database"):
            if not isinstance(paths.get(name), str) or not paths[name]:
                problems.append(f"the packaged spike report has no {name} path")

    environment = report.get("environment")

    if not isinstance(environment, dict):
        problems.append("the packaged spike report has no environment object")
    else:
        for name in sorted(REQUIRED_ENVIRONMENT):
            if not isinstance(environment.get(name), str) or not environment[name]:
                problems.append(f"the packaged spike report has no {name} version")

    return problems


def validate_host(target: str, host: dict) -> list[str]:
    expected_os, expected_architecture, _runner = EXPECTED_HOSTS[target]
    problems = []

    if host["operating_system"] != expected_os:
        problems.append(
            f"the host operating system is {host['operating_system']!r}, not {expected_os!r}"
        )

    if host["architecture"] != expected_architecture:
        problems.append(
            f"the host architecture is {host['architecture']!r}, not {expected_architecture!r}"
        )

    if target == "darwin_arm64" and version_tuple(host["os_version_id"]) < (14,):
        problems.append(f"macOS {host['os_version_id']} is older than macOS 14")

    if target == "linux_x86_64":
        if host["os_id"] != "ubuntu":
            problems.append(f"the Linux host is {host['os_id']!r}, not Ubuntu")
        elif version_tuple(host["os_version_id"]) < (22, 4):
            problems.append(f"Ubuntu {host['os_version_id']} is older than Ubuntu 22.04")

        if not host["libc"]:
            problems.append("the Linux host evidence has no libc version")

    return problems


def validate_ci(target: str, ci: dict) -> list[str]:
    if ci["provider"] != "github_actions":
        if os.environ.get("PRETZEL_REQUIRE_CI") == "1":
            return ["release-gate evidence did not run in GitHub Actions"]

        return []

    required = {
        "runner_label",
        "runner_name",
        "runner_os",
        "runner_architecture",
        "image_os",
        "image_version",
        "repository",
        "run_id",
        "run_attempt",
        "run_url",
    }
    problems = [f"the CI evidence has no {name}" for name in sorted(required - ci.keys())]
    expected_runner = EXPECTED_HOSTS[target][2]

    if ci.get("runner_label") != expected_runner:
        problems.append(
            f"the CI runner label is {ci.get('runner_label')!r}, not {expected_runner!r}"
        )

    return problems


def gate_evidence(
    report: dict,
    target: str,
    artifact_path: Path,
    statuses: dict,
    host: dict,
    ci: dict,
    preflight: dict,
    problems: list[str],
) -> dict:
    environment = report.get("environment")
    tool_versions = project_tool_versions()

    if isinstance(environment, dict):
        tool_versions.update(environment)

    return {
        "schema": GATE_SCHEMA,
        "result": "failed" if problems else "passed",
        "failure_reasons": problems,
        "recorded_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "target": target,
        "scope": (
            "release_gate"
            if os.environ.get("PRETZEL_REQUIRE_CI") == "1"
            else "local_preflight"
        ),
        "preflight": preflight,
        "stages": statuses,
        "host": host,
        "ci": ci,
        "tool_versions": tool_versions,
        "artifact": {
            "path": str(artifact_path),
            "sha256": sha256(artifact_path) if artifact_path.is_file() else None,
        },
        "inspected_components": INSPECTED_COMPONENTS,
    }


def project_tool_versions() -> dict:
    lock_path = PROJECT_ROOT / "mix.lock"
    mise_path = PROJECT_ROOT / ".mise.toml"
    lock = lock_path.read_text()
    mise = mise_path.read_text()

    versions = {
        "host_elixir": command("elixir", "--version"),
        "zig": zig_version(),
        "mix_lock_sha256": sha256(lock_path),
        "mise_config_sha256": sha256(mise_path),
    }

    for dependency in ("burrito", "exqlite", "muontrap"):
        match = re.search(
            rf'"{dependency}": \{{:hex, :{dependency}, "([^"]+)"', lock
        )

        if match:
            versions[dependency] = match.group(1)

    elui = re.search(r'"elui": \{:git, "[^"]+", "([0-9a-f]{40})"', lock)

    if elui:
        versions["elui_revision"] = elui.group(1)

    for tool in ("elixir", "erlang", "zig"):
        match = re.search(rf'^{tool} = "([^"]+)"$', mise, re.MULTILINE)

        if match:
            versions[f"configured_{tool}"] = match.group(1)

    return versions


def zig_version() -> str:
    return os.environ.get("PRETZEL_ZIG_VERSION") or command("zig", "version")


def preflight_evidence() -> dict:
    evidence = {
        "dependencies": os.environ.get("PRETZEL_DEPENDENCIES_RESULT"),
        "verification": os.environ.get("PRETZEL_VERIFICATION_RESULT"),
    }
    return {key: value for key, value in evidence.items() if value is not None}


def host_evidence() -> dict:
    system = platform.system()
    release = os_release() if system == "Linux" else {}
    version_id = (
        command("sw_vers", "-productVersion")
        if system == "Darwin"
        else release.get("VERSION_ID", "")
    )

    return {
        "operating_system": system,
        "os_id": "macos" if system == "Darwin" else release.get("ID"),
        "os_version": os_version(system, release, version_id),
        "os_version_id": version_id,
        "kernel": command("uname", "-srv"),
        "architecture": command("uname", "-m"),
        "libc": libc_version(system),
    }


def os_release() -> dict:
    values = {}

    for line in Path("/etc/os-release").read_text().splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            values[key] = value.strip().strip('"')

    return values


def os_version(system: str, release: dict, version_id: str) -> str:
    if system == "Darwin":
        return f"{command('sw_vers', '-productName')} {version_id}"

    if system == "Linux":
        return release.get("PRETTY_NAME") or release.get("NAME") or platform.platform()

    return platform.platform()


def libc_version(system: str) -> str | None:
    if system != "Linux":
        return None

    try:
        return command("getconf", "GNU_LIBC_VERSION")
    except (OSError, subprocess.CalledProcessError):
        name, version = platform.libc_ver()

        if name and version:
            return f"{name} {version}"

        return None


def ci_evidence() -> dict:
    github_actions = os.environ.get("GITHUB_ACTIONS") == "true"
    evidence = {
        "provider": "github_actions" if github_actions else "local",
        "runner_label": os.environ.get("PRETZEL_RUNNER_LABEL"),
        "runner_name": os.environ.get("RUNNER_NAME"),
        "runner_os": os.environ.get("RUNNER_OS"),
        "runner_architecture": os.environ.get("RUNNER_ARCH"),
        "image_os": os.environ.get("ImageOS"),
        "image_version": os.environ.get("ImageVersion"),
        "repository": os.environ.get("GITHUB_REPOSITORY"),
        "run_id": os.environ.get("GITHUB_RUN_ID"),
        "run_attempt": os.environ.get("GITHUB_RUN_ATTEMPT"),
    }

    if evidence["run_id"] and evidence["repository"]:
        evidence["run_url"] = (
            f"https://github.com/{evidence['repository']}/actions/runs/{evidence['run_id']}"
        )

    return {key: value for key, value in evidence.items() if value is not None}


def version_tuple(version: str) -> tuple[int, ...]:
    numbers = re.findall(r"\d+", version)
    return tuple(int(number) for number in numbers)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()

    with path.open("rb") as artifact:
        for chunk in iter(lambda: artifact.read(1024 * 1024), b""):
            digest.update(chunk)

    return digest.hexdigest()


def command(*arguments: str) -> str:
    completed = subprocess.run(arguments, check=True, capture_output=True, text=True)
    return completed.stdout.strip()


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
