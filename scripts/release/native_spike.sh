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

case "$target" in
darwin_arm64 | linux_x86_64) ;;
*)
	echo "usage: scripts/release/native_spike.sh TARGET" >&2
	echo "targets: darwin_arm64, linux_x86_64" >&2
	exit 64
	;;
esac

project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$project_root"

artifact="burrito_out/pretzel_${target}"
evidence_dir="docs/releases/evidence"
evidence="${evidence_dir}/native-spike-${target}.json"
state_dir="$(mktemp -d "${TMPDIR:-/tmp}/pretzel-native-spike-state-XXXXXX")"
install_dir="$(mktemp -d "${TMPDIR:-/tmp}/pretzel-native-spike-install-XXXXXX")"
trap 'rm -rf "$state_dir" "$install_dir"' EXIT

mkdir -p "$evidence_dir"
rm -f "$artifact" "$evidence"

# Burrito downloads a precompiled ERTS by default, and the public archive has no
# build for every pinned OTP release. A target-native job can use the pinned local
# Erlang installation. Cross-target release inputs are defined in Phase 7.
if [ -z "${PRETZEL_ERTS:-}" ]; then
	host_os="$(uname -s | tr '[:upper:]' '[:lower:]')"
	host_cpu="$(uname -m)"

	case "${host_os}-${host_cpu}" in
	darwin-arm64) host_target="darwin_arm64" ;;
	linux-x86_64) host_target="linux_x86_64" ;;
	*) host_target="unknown" ;;
	esac

	if [ "$target" = "$host_target" ]; then
		PRETZEL_ERTS="$(erl -noshell -eval 'io:format("~s", [code:root_dir()]), halt().')"
		export PRETZEL_ERTS
		echo "==> using the host Erlang installation as the ERTS input: ${PRETZEL_ERTS}"
	else
		echo "${target} requires a target-native host; found ${host_os}-${host_cpu}" >&2
		exit 78
	fi
fi

build_status=0
spike_status=70
inspection_status=0

echo "==> building ${target}"
MIX_ENV=prod BURRITO_TARGET="$target" mix release --overwrite || build_status=$?

if [ -f "$artifact" ]; then
	echo "==> inspecting ${artifact}"
	file "$artifact"
else
	echo "the release produced no artifact at ${artifact}" >&2
fi

# An empty install directory forces first-run extraction. Burrito reuses an
# existing payload when the application version is unchanged, so a shared install
# directory could inspect a previous build.
if [ "$build_status" -eq 0 ] && [ -x "$artifact" ]; then
	echo "==> running the packaged spike"
	spike_status=0
	PRETZEL_NATIVE_SPIKE=1 \
		PRETZEL_NATIVE_SPIKE_EVIDENCE="$project_root/$evidence" \
		PRETZEL_STATE_DIR="$state_dir" \
		PRETZEL_INSTALL_DIR="$install_dir" \
		BURRITO_TARGET="$target" \
		"./$artifact" || spike_status=$?
else
	echo "the packaged spike did not run because the build produced no executable" >&2
fi

# Inspection always runs after the build attempt. This records host and wrapper
# mismatches and reports each missing native payload component on failed builds.
"${project_root}/scripts/release/inspect_native_artifacts.sh" \
	"$target" \
	"$install_dir" \
	"$artifact" || inspection_status=$?

# Finalization always runs after the build, spike, and inspection attempts. It
# writes complete host and toolchain provenance before returning the gate result.
finalization_status=0
python3 "${project_root}/scripts/release/finalize_native_evidence.py" \
	"$evidence" \
	"$target" \
	"$artifact" \
	"$build_status" \
	"$spike_status" \
	"$inspection_status" || finalization_status=$?

if [ "$finalization_status" -ne 0 ]; then
	[ -f "$evidence" ] && cat "$evidence" >&2
	exit 1
fi

echo "artifact:     ${artifact}"
echo "evidence:     ${evidence}"
