#!/usr/bin/env bash
# Builds Memcached <version> for this machine (ADR 0088): there are no
# upstream binaries for any OS. memcached.org's release tarball, checked
# against the SHA-1 it publishes beside it, with libevent built in:
#   Linux: fully static against musl, in an Alpine container (Docker), so
#          it runs on any distribution;
#   macOS: one universal binary (arm64 and x86_64), ad-hoc signed, linking
#          only libSystem, macOS 12 or newer.
# Checks: the version, the linking, and a real server answering on a
# loopback port. Packaged as
#   <out>/memcached-<version>-<linux-x86_64|linux-aarch64|macos-universal>.tar.gz
# holding memcached-<version>/{memcached,LICENSE,LICENSE.libevent}, and
# <out>/memcached-<version>-source.sha256.
#
# Usage: scripts/build-memcached.sh <version> <out-dir>
set -euo pipefail

v="${1:?usage: build-memcached.sh <version> <out-dir>}"
out="${2:?usage: build-memcached.sh <version> <out-dir>}"
[[ "$v" =~ ^1\.[0-9]+\.[0-9]+$ ]] || { echo "not a Memcached 1.x version: $v" >&2; exit 2; }
mkdir -p "$out"
out="$(cd "$out" && pwd)"

# libevent, pinned: its GitHub release and the SHA-256 of that file.
LIBEVENT=2.1.12-stable
LIBEVENT_SHA=92e6de1be9ec176428fd2367677e61ceffc2ee1cb119035037a27d346b0403bb
ALPINE=alpine:3.20

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
sha1() { if command -v sha1sum >/dev/null; then sha1sum "$1" | cut -d' ' -f1; else shasum -a 1 "$1" | cut -d' ' -f1; fi; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

curl -fsSL --retry 3 -o src.tar.gz "https://memcached.org/files/memcached-$v.tar.gz"
want="$(curl -fsSL --retry 3 "https://memcached.org/files/memcached-$v.tar.gz.sha1" | cut -d' ' -f1)"
[[ "$(sha1 src.tar.gz)" == "$want" ]] || { echo "memcached-$v.tar.gz does not match memcached.org's SHA-1" >&2; exit 1; }
curl -fsSL --retry 3 -o libevent.tar.gz "https://github.com/libevent/libevent/releases/download/release-$LIBEVENT/libevent-$LIBEVENT.tar.gz"
[[ "$(sha256 libevent.tar.gz)" == "$LIBEVENT_SHA" ]] || { echo "libevent does not match its SHA-256" >&2; exit 1; }
sha256 src.tar.gz >"$out/memcached-$v-source.sha256"

# build <prefix> [configure flags…]: libevent, then memcached against it,
# in $PWD; the binary ends up at ./memcached-$v/memcached.
cat >build.sh <<'BUILD'
set -eu
v="$1"; shift
tar -xzf libevent.tar.gz && tar -xzf src.tar.gz
(cd libevent-*-stable && ./configure --prefix="$PWD/../ev" --disable-shared --enable-static \
  --disable-openssl --disable-samples --disable-libevent-regress --disable-debug-mode $EV_HOST >/dev/null && make -j"$(nproc 2>/dev/null || sysctl -n hw.ncpu)" install >/dev/null)
(cd "memcached-$v" && ./configure --with-libevent="$PWD/../ev" --disable-dependency-tracking $MC_HOST >/dev/null && make -j"$(nproc 2>/dev/null || sysctl -n hw.ncpu)" memcached >/dev/null)
BUILD

case "$(uname -s)-$(uname -m)" in
Linux-x86_64) plat=linux-x86_64 ;;
Linux-aarch64 | Linux-arm64) plat=linux-aarch64 ;;
Darwin-*) plat=macos-universal ;;
*) echo "unsupported machine: $(uname -s) $(uname -m)" >&2; exit 2 ;;
esac

if [[ "$plat" == linux-* ]]; then
	# Static with musl: no glibc NSS, nothing to load at run time.
	docker run --rm -v "$work:/w" -w /w -e EV_HOST= -e MC_HOST= -e LDFLAGS=-static "$ALPINE" sh -c \
		"apk add --no-cache build-base linux-headers perl >/dev/null && sh build.sh $v && chown -R $(id -u):$(id -g) /w"
	bin="$work/memcached-$v/memcached"
	file "$bin" | grep -q "statically linked" || { echo "memcached is not static: $(file "$bin")" >&2; exit 1; }
else
	export MACOSX_DEPLOYMENT_TARGET=12.0
	for arch in arm64 x86_64; do
		mkdir "$arch" && cp src.tar.gz libevent.tar.gz build.sh "$arch/"
		host=aarch64-apple-darwin
		[[ "$arch" == x86_64 ]] && host=x86_64-apple-darwin
		(cd "$arch" && CC="clang -arch $arch" EV_HOST="--host=$host" MC_HOST="--host=$host" sh build.sh "$v")
	done
	mkdir -p "memcached-$v"
	lipo -create -output "memcached-$v/memcached" arm64/"memcached-$v"/memcached x86_64/"memcached-$v"/memcached
	bin="$work/memcached-$v/memcached"
	strip -x "$bin"
	codesign --force --sign - "$bin"
	codesign --verify "$bin"
	for arch in arm64 x86_64; do
		lipo "$bin" -verify_arch "$arch" || { echo "no $arch slice" >&2; exit 1; }
		if otool -arch "$arch" -L "$bin" | tail -n +2 | awk '{print $1}' | grep -v '^/usr/lib/libSystem' | grep -q .; then
			echo "memcached ($arch) links more than libSystem:" >&2
			otool -arch "$arch" -L "$bin" >&2
			exit 1
		fi
	done
	cp arm64/"memcached-$v"/COPYING "memcached-$v/" 2>/dev/null || true
	cp arm64/libevent-*-stable/LICENSE libevent-LICENSE
fi

got="$("$bin" -V | awk '{print $2}')"
[[ "$got" == "$v" ]] || { echo "built memcached $got, wanted $v" >&2; exit 1; }

# A real server: it answers "version" on a loopback port, TCP only.
port=$((20000 + RANDOM % 20000))
"$bin" -l 127.0.0.1 -p "$port" -U 0 -m 16 &
pid=$!
reply=""
for _ in $(seq 50); do
	if reply="$(printf 'version\r\nquit\r\n' | nc -w 2 127.0.0.1 "$port" 2>/dev/null | tr -d '\r')" && [[ -n "$reply" ]]; then break; fi
	sleep 0.2
done
kill "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
[[ "$reply" == "VERSION $v" ]] || { echo "memcached answered: '$reply'" >&2; exit 1; }

# The licences: Memcached's (BSD-3-Clause) and libevent's.
name="memcached-$v"
pkg="$work/pkg/$name"
mkdir -p "$pkg"
cp "$bin" "$pkg/"
cp "$work/memcached-$v/COPYING" "$pkg/LICENSE" 2>/dev/null || cp "$work"/*/"memcached-$v"/COPYING "$pkg/LICENSE"
if [[ -f libevent-LICENSE ]]; then cp libevent-LICENSE "$pkg/LICENSE.libevent"; else cp "$work"/libevent-*-stable/LICENSE "$pkg/LICENSE.libevent"; fi
tar -czf "$out/$name-$plat.tar.gz" -C "$work/pkg" "$name"
echo "built $out/$name-$plat.tar.gz ($(sha256 "$out/$name-$plat.tar.gz"))"
