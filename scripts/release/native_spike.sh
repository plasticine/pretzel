#!/usr/bin/env bash
#
# Build one Burrito target and run the packaged MuonTrap and Exqlite spike.
#
# Usage: scripts/release/native_spike.sh TARGET
#
# The script writes the release-gate evidence to
# docs/releases/evidence/native-spike-TARGET.json and exits nonzero when a native
# component fails. It runs the artifact from a temporary state directory, so the
# database never uses the Burrito extraction directory.

set -euo pipefail

target="${1:-}"

if [ -z "$target" ]; then
  echo "usage: scripts/release/native_spike.sh TARGET" >&2
  echo "targets: darwin_arm64, linux_x86_64" >&2
  exit 64
fi

project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$project_root"

artifact="burrito_out/pretzel_${target}"
evidence_dir="docs/releases/evidence"
evidence="${evidence_dir}/native-spike-${target}.json"

# Burrito downloads a precompiled ERTS by default, and the public archive has no
# build for every pinned OTP release. A host-native target can use the pinned local
# Erlang installation. A cross target needs an explicit PRETZEL_ERTS input.
if [ -z "${PRETZEL_ERTS:-}" ]; then
  host_os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  host_cpu="$(uname -m)"

  case "${host_os}-${host_cpu}" in
    darwin-arm64) host_target="darwin_arm64" ;;
    darwin-x86_64) host_target="darwin_x86_64" ;;
    linux-aarch64 | linux-arm64) host_target="linux_arm64" ;;
    linux-x86_64) host_target="linux_x86_64" ;;
    *) host_target="unknown" ;;
  esac

  if [ "$target" = "$host_target" ]; then
    PRETZEL_ERTS="$(erl -noshell -eval 'io:format("~s", [code:root_dir()]), halt().')"
    export PRETZEL_ERTS
    echo "==> using the host Erlang installation as the ERTS input: ${PRETZEL_ERTS}"
  else
    echo "set PRETZEL_ERTS to a mirrored ERTS input for cross target ${target}" >&2
    exit 78
  fi
fi

echo "==> building ${target}"
MIX_ENV=prod BURRITO_TARGET="$target" mix release --overwrite

if [ ! -x "$artifact" ]; then
  echo "the release produced no executable at ${artifact}" >&2
  exit 70
fi

echo "==> inspecting ${artifact}"
file "$artifact"

state_dir="$(mktemp -d "${TMPDIR:-/tmp}/pretzel-native-spike-state-XXXXXX")"
install_dir="$(mktemp -d "${TMPDIR:-/tmp}/pretzel-native-spike-install-XXXXXX")"
trap 'rm -rf "$state_dir" "$install_dir"' EXIT

mkdir -p "$evidence_dir"
rm -f "$evidence"

# An empty install directory forces first-run extraction. Burrito reuses an
# existing payload when the application version is unchanged, so a shared install
# directory would measure a previous build.
#
# The wrapper prints its progress to standard output, so the spike writes the
# evidence to its own file.
echo "==> running the packaged spike"
status=0
PRETZEL_NATIVE_SPIKE=1 \
  PRETZEL_NATIVE_SPIKE_EVIDENCE="$project_root/$evidence" \
  PRETZEL_STATE_DIR="$state_dir" \
  PRETZEL_INSTALL_DIR="$install_dir" \
  BURRITO_TARGET="$target" \
  "./$artifact" || status=$?

if [ "$status" -ne 0 ]; then
  echo "the packaged spike failed with status ${status}" >&2
  [ -f "$evidence" ] && cat "$evidence" >&2
  exit "$status"
fi

if [ ! -f "$evidence" ]; then
  echo "the packaged spike wrote no evidence to ${evidence}" >&2
  exit 70
fi

# The artifact must report a passing run from inside a Burrito payload. A run that
# reports packaged=false proves nothing about the release.
python3 - "$evidence" "$target" <<'PYTHON'
import json
import sys

path, target = sys.argv[1], sys.argv[2]

with open(path) as handle:
    report = json.load(handle)

problems = []

if report.get("schema") != "pretzel.native_spike/1":
    problems.append(f"unexpected schema {report.get('schema')!r}")

if report.get("ok") is not True:
    problems.append(f"the spike failed in {report.get('failed_component')!r}")

if report.get("artifact", {}).get("packaged") is not True:
    problems.append("the spike did not run from a Burrito artifact")

for check in report.get("checks", []):
    if check.get("result") != "ok":
        problems.append(
            f"{check.get('component')}/{check.get('check')}: {check.get('result')}"
        )

if problems:
    for problem in problems:
        print(f"native spike evidence rejected: {problem}", file=sys.stderr)
    sys.exit(1)

environment = report["environment"]
print(f"target:       {target}")
print(f"os:           {environment['os']}")
print(f"architecture: {environment['architecture']}")
print(f"elixir:       {environment['elixir']} / otp {environment['otp']}")
print(f"muontrap:     {environment['muontrap']}")
print(f"exqlite:      {environment['exqlite']}")
print(f"checks:       {len(report['checks'])} passed")
PYTHON

checksum="$(shasum -a 256 "$artifact" | awk '{print $1}')"
echo "artifact:     ${artifact}"
echo "sha256:       ${checksum}"
echo "evidence:     ${evidence}"
