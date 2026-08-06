#!/usr/bin/env bash
#
# Inspect the native payload architecture inside one extracted Burrito payload.
#
# Usage: scripts/release/inspect_native_artifacts.sh TARGET PAYLOAD_DIR ARTIFACT
#
# The script proves that the target-native host, Burrito wrapper, MuonTrap port
# executable, Exqlite NIF, and ERTS emulator match the claimed target. A release
# job must not claim a target whose host or native payload belongs to another
# operating system or architecture.

set -euo pipefail

target="${1:-}"
payload_root="${2:-}"
artifact="${3:-}"

if [ -z "$target" ] || [ -z "$payload_root" ] || [ -z "$artifact" ]; then
	echo "usage: scripts/release/inspect_native_artifacts.sh TARGET PAYLOAD_DIR ARTIFACT" >&2
	exit 64
fi

case "$target" in
darwin_arm64)
	expect_format="Mach-O"
	expect_arch="arm64"
	expect_host_os="Darwin"
	expect_host_arch="arm64"
	;;
linux_x86_64)
	expect_format="ELF"
	expect_arch="x86-64"
	expect_host_os="Linux"
	expect_host_arch="x86_64"
	;;
*)
	echo "unknown target ${target}" >&2
	exit 64
	;;
esac

failures=0

# Burrito extracts to PAYLOAD_DIR/.burrito/<release>_erts-<version>_<app version>.
payload="$(find "$payload_root" -maxdepth 2 -type d -name 'pretzel_erts-*' | head -1)"
muontrap_path=""
exqlite_path=""
erts_path=""

if [ -z "$payload" ]; then
	echo "MISSING  extracted payload under ${payload_root}" >&2
	failures=$((failures + 1))
else
	if [ -d "$payload/lib" ]; then
		muontrap_path="$(find "$payload/lib" -path '*/muontrap-*/priv/muontrap' -type f -print -quit)"
		exqlite_path="$(find "$payload/lib" -name 'sqlite3_nif.so' -type f -print -quit)"
	fi

	erts_path="$(find "$payload" -path '*/erts-*/bin/beam.smp' -type f -print -quit)"
fi

echo "==> inspecting target-native host and payload for ${target}"
echo "payload: ${payload:-missing}"
echo "expect:  ${expect_host_os} / ${expect_host_arch} / ${expect_format} / ${expect_arch}"

inspect_value() {
	local label="$1"
	local actual="$2"
	local expected="$3"

	if [ "$actual" != "$expected" ]; then
		echo "MISMATCH ${label}: expected ${expected}, got ${actual}" >&2
		failures=$((failures + 1))
		return
	fi

	echo "ok       ${label}: ${actual}"
}

inspect() {
	local label="$1"
	local path="$2"

	if [ -z "$path" ] || [ ! -f "$path" ]; then
		echo "MISSING  ${label}" >&2
		failures=$((failures + 1))
		return
	fi

	local description
	description="$(file -b "$path")"

	if [[ "$description" != *"$expect_format"* ]] || [[ "$description" != *"$expect_arch"* ]]; then
		echo "MISMATCH ${label}: ${description}" >&2
		failures=$((failures + 1))
		return
	fi

	echo "ok       ${label}: ${description}"
}

inspect_value "host operating system" "$(uname -s)" "$expect_host_os"
inspect_value "host architecture" "$(uname -m)" "$expect_host_arch"
inspect "burrito wrapper" "$artifact"
inspect "muontrap port" "$muontrap_path"
inspect "exqlite nif" "$exqlite_path"
inspect "erts emulator" "$erts_path"

if [ "$failures" -ne 0 ]; then
	echo "the native payload does not match ${target}: ${failures} problem(s)" >&2
	exit 1
fi

echo "the target-native host and payload match ${target}"
