#!/usr/bin/env bash
# Builds Valkey <version> for macOS (ADR 0038): one universal binary
# (arm64 + x86_64) each for valkey-server and valkey-cli, TLS off and libc
# malloc so they link nothing but libSystem, ad-hoc signed (Apple silicon
# runs nothing unsigned), checked, then packaged as
#   <out>/valkey-<version>-macos-universal.tar.gz
# with the source archive's SHA-256 in <out>/valkey-<version>-source.sha256.
# The source is the GitHub tag archive, which has no published checksum:
# its hash is recorded (trust on first use).
#
# Usage: scripts/build-valkey-macos.sh <version> <out-dir>
set -euo pipefail

v="${1:?usage: build-valkey-macos.sh <version> <out-dir>}"
out="${2:?usage: build-valkey-macos.sh <version> <out-dir>}"
[[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "not a Valkey version: $v" >&2; exit 2; }
[[ "$(uname -s)" == Darwin ]] || { echo "this builds on macOS only" >&2; exit 2; }
mkdir -p "$out"
out="$(cd "$out" && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
src="$work/source.tar.gz"
curl -fsSL --retry 3 -o "$src" "https://github.com/valkey-io/valkey/archive/refs/tags/$v.tar.gz"
src_sha="$(shasum -a 256 "$src" | cut -d' ' -f1)"
echo "source: valkey $v, sha256 $src_sha"

export MACOSX_DEPLOYMENT_TARGET=12.0
for arch in arm64 x86_64; do
	mkdir -p "$work/$arch"
	tar -xzf "$src" -C "$work/$arch" --strip-components 1
	# CC carries -arch so the bundled libraries (lua, hiredis, ...) match.
	make -C "$work/$arch" -j"$(sysctl -n hw.ncpu)" \
		CC="clang -arch $arch" BUILD_TLS=no MALLOC=libc USE_SYSTEMD=no
done

name="valkey-$v-macos-universal"
pkg="$work/$name"
mkdir -p "$pkg/bin"
for b in valkey-server valkey-cli; do
	lipo -create "$work/arm64/src/$b" "$work/x86_64/src/$b" -output "$pkg/bin/$b"
	strip -S "$pkg/bin/$b"                # debug symbols only
	codesign --sign - --force "$pkg/bin/$b" # strip invalidated the linker's signature
done
for f in COPYING LICENSE LICENSE.md; do
	if [[ -f "$work/arm64/$f" ]]; then
		cp "$work/arm64/$f" "$pkg/LICENSE"
		break
	fi
done
[[ -f "$pkg/LICENSE" ]] || { echo "no licence file in the source" >&2; exit 1; }

# Checks: both architectures, nothing but libSystem, and a real PING.
for b in valkey-server valkey-cli; do
	archs="$(lipo -archs "$pkg/bin/$b")"
	[[ "$archs" == *arm64* && "$archs" == *x86_64* ]] || { echo "$b has only: $archs" >&2; exit 1; }
	for arch in arm64 x86_64; do
		libs="$(otool -arch "$arch" -L "$pkg/bin/$b" | tail -n +2 | awk '{print $1}')"
		if grep -v '^/usr/lib/libSystem' <<<"$libs" | grep -q .; then
			echo "$b ($arch) links more than libSystem:" >&2
			echo "$libs" >&2
			exit 1
		fi
	done
	codesign --verify "$pkg/bin/$b"
done

ping_check() { # <arch prefix...>: start a server on a free port, PING it, shut it down
	local port=$((20000 + RANDOM % 20000)) dir
	dir="$(mktemp -d)"
	"$@" "$pkg/bin/valkey-server" --port "$port" --bind 127.0.0.1 --dir "$dir" --save "" --daemonize no &
	local pid=$!
	for _ in $(seq 50); do
		if [[ "$("$@" "$pkg/bin/valkey-cli" -p "$port" PING 2>/dev/null)" == PONG ]]; then
			"$@" "$pkg/bin/valkey-cli" -p "$port" SHUTDOWN NOSAVE >/dev/null 2>&1 || true
			wait "$pid" || true
			rm -rf "$dir"
			return 0
		fi
		sleep 0.2
	done
	kill "$pid" 2>/dev/null || true
	rm -rf "$dir"
	return 1
}
ping_check || { echo "the arm64 server did not answer PING" >&2; exit 1; }
if arch -x86_64 /usr/bin/true 2>/dev/null; then
	ping_check arch -x86_64 || { echo "the x86_64 server did not answer PING (Rosetta)" >&2; exit 1; }
else
	echo "warning: no Rosetta on this machine; the x86_64 slice was not run" >&2
fi

tar -czf "$out/$name.tar.gz" -C "$work" "$name"
echo "$src_sha" >"$out/valkey-$v-source.sha256"
echo "built $out/$name.tar.gz ($(shasum -a 256 "$out/$name.tar.gz" | cut -d' ' -f1))"
