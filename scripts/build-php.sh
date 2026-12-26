#!/usr/bin/env bash
# Builds static PHP <version> (CLI and FPM) for this machine with
# static-php-cli (ADR 0039): every extension that is safe to have on,
# built in (ADR 0185), and Xdebug, pcov and Swoole as shared extensions
# Tiffin loads when asked (ADR 0084); checked, then packaged as
#   <out>/php-<version>-<linux|macos>-<x86_64|aarch64>.tar.gz
# holding php-<version>-<os>-<arch>/{php,php-fpm,ext/,licenses/}.
#
# On Linux PHP is linked with glibc 2.17 (static-php-cli's CentOS 7
# image, through Docker) instead of fully static with musl: a static musl
# binary cannot load extensions. Everything else is still linked in.
#
# The master copy lives in the tiffin-desktop repo (build/registry-repo);
# scripts/publish-build-recipes.sh there copies it here.
#
# Usage: scripts/build-php.sh <version> <out-dir>
set -euo pipefail

v="${1:?usage: build-php.sh <version> <out-dir>}"
out="${2:?usage: build-php.sh <version> <out-dir>}"
[[ "$v" =~ ^8\.[0-9]+\.[0-9]+$ ]] || { echo "not a PHP 8 version: $v" >&2; exit 2; }
here="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$out"
out="$(cd "$out" && pwd)"

# Built in, so always on: everything static-php-cli can build that is safe
# to have on together (ADR 0185). readline is built with libedit (BSD), not
# GNU readline, whose GPL does not allow distributing the two linked
# together. Left out: imap (gone from PHP 8.4), oci8 and mcrypt (cannot be
# built), parallel (thread-safe PHP only), grpc (very large, and it
# conflicts with protobuf) and the profilers.
EXTENSIONS="amqp,apcu,ast,bcmath,brotli,bz2,calendar,ctype,curl,dba,dom,ds,event,exif,ffi,fileinfo,filter,ftp,gd,gettext,gmp,iconv,igbinary,imagick,intl,ldap,lz4,maxminddb,mbregex,mbstring,memcached,mongodb,msgpack,mysqli,mysqlnd,odbc,opcache,openssl,opentelemetry,pcntl,pdo,pdo_mysql,pdo_odbc,pdo_pgsql,pdo_sqlite,pgsql,phar,posix,protobuf,rdkafka,readline,redis,session,shmop,simplexml,snappy,soap,sockets,sodium,sqlite3,ssh2,sysvmsg,sysvsem,sysvshm,tidy,tokenizer,uuid,xlswriter,xml,xmlreader,xmlwriter,xsl,xz,yaml,zip,zlib,zstd"

# Beside PHP and off until asked for: Xdebug and pcov slow every request,
# and static-php-cli builds both only as shared extensions; Swoole changes
# how PHP runs (tiffin php ext enable swoole). Xdebug, pcov and mongodb are
# pinned to stable releases from PECL (static-php-cli would otherwise take
# Xdebug's newest tag, a pre-release at times), the versions Windows PHP
# gets too.
SHARED="xdebug pcov swoole"
XDEBUG_VERSION=3.5.3
PCOV_VERSION=1.0.12
MONGODB_VERSION=2.5.4
# brotli compiles its own copy of the library but finds static-php-cli's
# prebuilt headers first, so both must be the same brotli: 0.21.0 has 1.2.0,
# as the prebuilt one is. Its master (static-php-cli's default) has 1.2.1.
BROTLI_VERSION=0.21.0
# static-php-cli takes event from Bitbucket, which no longer has it (410
# since 2026-12); PECL has the same version.
EVENT_VERSION=3.1.4

# static-php-cli's spc, pinned, checked against the SHA-256 GitHub recorded;
# on Linux its source (for the glibc image), checked against ours.
SPC_VERSION=2.8.5
SPC_SRC_SHA=ce9e14581e22713ae275d027fa8b32ac7d8a0e7647360fb7f2027f1cb6beec69
case "$(uname -s)-$(uname -m)" in
Linux-x86_64) os=linux arch=x86_64 spc_sha=523ba4279c54c7a377156c0dd3a36adf92ee64b01e9a7f5e9e2ec084b8e458e5 ;;
Linux-aarch64 | Linux-arm64) os=linux arch=aarch64 spc_sha=675a3840dcdc4ed041fe20eaa54310ce019a9984c1c03951df9ec66df5795213 ;;
Darwin-x86_64) os=macos arch=x86_64 spc_sha=e8b798048f62ca4960764196543b60ae703f7174aa418824cf542aeec1d2cd6a ;;
Darwin-arm64) os=macos arch=aarch64 spc_sha=acf2f25d56d0cbf8e65aa82e5054fef555f7be7c5c38046c6e0819f266d83225 ;;
*) echo "unsupported machine: $(uname -s) $(uname -m)" >&2; exit 2 ;;
esac
# PHP 8.6 needs static-php-cli 3 (ADR 0185): its own Zig toolchain links
# with glibc 2.17, so no Docker image; brotli uses the shared library, so no
# pin. Swoole does not support 8.6 yet. Older series stay on 2.8.5.
spc3=
if [[ "$v" == 8.6.* ]]; then
	spc3=1
	SHARED="xdebug pcov"
	MONGODB_VERSION=2.6.0
	EVENT_VERSION=4.0.2 # supports 8.6
	# Their newest releases do not compile with 8.6 (or, Xdebug, refuse
	# it); these have upstream's fixes. Go back to releases once there are.
	XDEBUG_VERSION=3.6.0alpha1
	IGBINARY_COMMIT=2b1f5d62e3037b07c2a46499ac32091cdb41fb40
	MEMCACHED_COMMIT=f9c47538335df2040a0c2fc2a838ca65e59084fa
	MSGPACK_COMMIT=4a6890850a9065f9a211951df4fc39c5a4c498ab
	XLSWRITER_VERSION=3.0.0 # patched below
	SPC_VERSION=3.0.1
	case "$os-$arch" in
	linux-x86_64) spc_sha=5997fa626bd625b48e677fce87e5be64183b53f3ac8cb3445c8fa187a47dbdc0 ;;
	linux-aarch64) spc_sha=9f1b71dcc4c9e163e61af52b55a2872403cc7d011426a7e3269ec8212c4fad25 ;;
	macos-x86_64) spc_sha=172cc20a4d24cb6a838d353394d8d514f278bf4a337e67692f10abb2f4bc04f2 ;;
	macos-aarch64) spc_sha=a69cdcfa0386dcc95e1899a9dcc35af5cb50ee520fc522f36886214efbdf4a47 ;;
	esac
fi
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

work="$(mktemp -d)"
# spc shows only that make failed; the compiler's message is in its shell
# log, which goes with $work. Show the errors and the end of it.
show_failure() {
	local log
	for log in "$work/log/spc.shell.log" "$work/spc/log/spc.shell.log"; do
		[[ -r "$log" ]] || continue
		echo "=== errors in $log" >&2
		grep -nE -A 6 '(error|Error):|Undefined symbols|undefined reference|duplicate symbol|multiple definition|cannot find -l|library not found|\*\*\* ' "$log" | cut -c 1-400 | tail -n 150 >&2 || true
		echo "=== /usr/local in $log" >&2
		grep -oE -- '(-I|-isystem |-L)/usr/local[^ "]*' "$log" | sort | uniq -c >&2 || true
		echo "=== end of $log" >&2
		tail -n 60 "$log" | cut -c 1-400 >&2 || true
	done
}
# What was built, to look into: the machine is gone after the job. Not the
# shell log: it may hold the job's token, which GitHub hides only in its own.
keep_failed() {
	local f
	mkdir -p "$out/failed"
	for f in "${root:-$work/buildroot}/bin/php" "$work"/ext/*.so "$work/source/php-src/Makefile"; do
		[[ ! -f "$f" ]] || cp "$f" "$out/failed/" || true
	done
}
cleanup() {
	local status=$?
	# The Linux build's container writes as root: hand its files back first.
	if [[ "$os" == linux ]] && [[ -d "$work/spc/buildroot" ]]; then
		docker run --rm -v "$work/spc:/w" --entrypoint chown "cwcc-spc-gnu-$arch-v6" -R "$(id -u):$(id -g)" /w >/dev/null 2>&1 || true
	fi
	[[ "$status" -eq 0 ]] || { show_failure; keep_failed; }
	rm -rf "$work"
}
trap cleanup EXIT
cd "$work"

if [[ -n "$spc3" ]]; then
	# php_idate() returns its value through a pointer since 8.6: upstream's
	# fix (895ae9c8cf), which is in no release; its GitHub archive lacks the
	# bundled libexpat, PECL's has it.
	mkdir xlswriter
	curl -fsSL --retry 3 "https://pecl.php.net/get/xlswriter-$XLSWRITER_VERSION.tgz" | tar -xzf - -C xlswriter --strip-components 1 "xlswriter-$XLSWRITER_VERSION"
	perl -pi -e 's/int (\w+)\s*= php_idate\(\x27(\w)\x27, timestamp, 0\);/int $1; php_idate(\x27$2\x27, timestamp, 0, &$1);/' xlswriter/kernel/common.c
	[[ "$(grep -c 'timestamp, 0, &' xlswriter/kernel/common.c)" == 6 ]] || { echo "xlswriter: the 8.6 patch does not apply" >&2; exit 1; }
	cat >craft.yml <<CRAFT
php-version: "$v"
extensions: "$EXTENSIONS"
shared-extensions:
$(for e in $SHARED; do echo "  - $e"; done)
sapi:
  - cli
  - fpm
download-options:
  parallel: 4
  prefer-binary: true
  custom-url:
    - "ext-xdebug:https://github.com/xdebug/xdebug/archive/refs/tags/$XDEBUG_VERSION.tar.gz"
    - "ext-igbinary:https://github.com/igbinary/igbinary/archive/$IGBINARY_COMMIT.tar.gz"
    - "ext-memcached:https://github.com/php-memcached-dev/php-memcached/archive/$MEMCACHED_COMMIT.tar.gz"
    - "ext-msgpack:https://github.com/msgpack/msgpack-php/archive/$MSGPACK_COMMIT.tar.gz"
    - "ext-pcov:https://pecl.php.net/get/pcov-$PCOV_VERSION.tgz"
    - "ext-mongodb:https://pecl.php.net/get/mongodb-$MONGODB_VERSION.tgz"
    - "ext-event:https://pecl.php.net/get/event-$EVENT_VERSION.tgz"
  custom-local:
    - "ext-xlswriter:$work/xlswriter"
CRAFT
else
	cat >craft.yml <<CRAFT
php-version: "${v%.*}"
extensions: "$EXTENSIONS"
shared-extensions:
$(for e in $SHARED; do echo "  - $e"; done)
sapi:
  - cli
  - fpm
download-options:
  prefer-pre-built: true
  custom-url:
    - "xdebug:https://pecl.php.net/get/xdebug-$XDEBUG_VERSION.tgz"
    - "pcov:https://pecl.php.net/get/pcov-$PCOV_VERSION.tgz"
    - "mongodb:https://pecl.php.net/get/mongodb-$MONGODB_VERSION.tgz"
    - "ext-brotli:https://pecl.php.net/get/brotli-$BROTLI_VERSION.tgz"
    - "ext-event:https://pecl.php.net/get/event-$EVENT_VERSION.tgz"
CRAFT
fi

if [[ "$os" == linux && -z "$spc3" ]]; then
	curl -fsSL --retry 3 -o spc-src.tar.gz "https://github.com/crazywhalecc/static-php-cli/archive/refs/tags/$SPC_VERSION.tar.gz"
	[[ "$(sha256 spc-src.tar.gz)" == "$SPC_SRC_SHA" ]] || { echo "spc source does not match its SHA-256" >&2; exit 1; }
	mkdir spc && tar -xzf spc-src.tar.gz -C spc --strip-components 1
	cp craft.yml spc/
	# bin/spc-gnu-docker builds the CentOS 7 image once, then runs spc in
	# it. The image's downloads drop now and then: build it first, retried.
	for try in 1 2 3; do
		(cd spc && bin/spc-gnu-docker --version) && break
		[[ "$try" -lt 3 ]] || { echo "could not build static-php-cli's glibc image" >&2; exit 1; }
		sleep 30
	done
	(cd spc && bin/spc-gnu-docker craft)
	root="$work/spc/buildroot"
else
	curl -fsSL --retry 3 -o spc.tar.gz "https://github.com/crazywhalecc/static-php-cli/releases/download/$SPC_VERSION/spc-$os-$arch.tar.gz"
	[[ "$(sha256 spc.tar.gz)" == "$spc_sha" ]] || { echo "spc download does not match its SHA-256" >&2; exit 1; }
	tar -xzf spc.tar.gz
	chmod +x spc
	# Shared extensions need glibc, not version 3's default static musl.
	if [[ -n "$spc3" && "$os" == linux ]]; then
		export SPC_TARGET=native-native-gnu.2.17
		# PHP 8.6 takes a declaration in the headers as proof of this function,
		# and Zig's headers declare it for every glibc: it came with 2.35. PHP
		# then uses epoll_wait.
		export ac_cv_have_decl_epoll_pwait2=no
	fi
	# The full PHP is linked with unused code removed on a Mac: 1440 functions
	# that only extensions loaded later call, such as Xdebug, were gone.
	if [[ -n "$spc3" && "$os" == macos ]]; then
		export SPC_CMD_VAR_PHP_MAKE_EXTRA_LDFLAGS="-Wl,-export_dynamic"
	fi
	# Homebrew on Intel Macs is in /usr/local, where the compiler looks by
	# itself: curl was compiled with its older OpenSSL's headers, then did
	# not link with ours. Only on GitHub's throwaway machines.
	if [[ -n "$spc3" && "$os-$arch" == macos-x86_64 && -n "${GITHUB_ACTIONS:-}" ]]; then
		for f in $(brew list --formula | grep -E '^openssl(@|$)' || true); do brew unlink "$f"; done
		[[ ! -e /usr/local/include/openssl ]] || { echo "/usr/local/include/openssl is still there:" >&2; ls -ld /usr/local/include/openssl >&2; exit 1; }
	fi
	./spc doctor --auto-fix
	./spc craft
	root="$work/buildroot"
fi

php="$root/bin/php"
fpm="$root/bin/php-fpm"
mkdir -p "$work/ext"
for e in $SHARED; do
	so="$(find "$root" -name "$e.so" -type f -print -quit)"
	[[ -n "$so" ]] || { echo "no $e.so in the build" >&2; exit 1; }
	cp "$so" "$work/ext/$e.so"
done
built="$("$php" -n -r 'echo PHP_VERSION;')"
[[ "$built" == "$v" ]] || { echo "built PHP $built, wanted $v (php.net moved on?)" >&2; exit 1; }

# Checks: every extension, PDO SQLite, static linking, and FPM answering.
missing=""
IFS=, read -ra exts <<<"$EXTENSIONS"
for e in "${exts[@]}"; do
	case "$e" in
	opcache) probe='extension_loaded("Zend OPcache")' ;;
	mbregex) probe='function_exists("mb_ereg")' ;;
	*) probe="extension_loaded(\"$e\")" ;;
	esac
	"$php" -n -r "exit($probe ? 0 : 1);" || missing="$missing $e"
done
[[ -z "$missing" ]] || { echo "extensions missing:$missing" >&2; exit 1; }
"$php" -n -r '$d = new PDO("sqlite::memory:"); exit($d->query("SELECT 1")->fetchColumn() == 1 ? 0 : 1);'
# Built with their libraries, not only named: sodium encrypts, and readline
# is libedit's (GNU readline may not be shipped, see above).
"$php" -n -r '$k = sodium_crypto_secretbox_keygen(); $n = random_bytes(SODIUM_CRYPTO_SECRETBOX_NONCEBYTES); exit(sodium_crypto_secretbox_open(sodium_crypto_secretbox("ok", $n, $k), $n, $k) === "ok" ? 0 : 1);' || { echo "sodium does not work" >&2; exit 1; }
# Patched or from an unreleased commit for 8.6: they do their work, too.
"$php" -n -r 'class A { public $x = [1, "a"]; } $a = new A; exit(igbinary_unserialize(igbinary_serialize($a)) == $a && msgpack_unpack(msgpack_pack($a)) == $a ? 0 : 1);' || { echo "igbinary or msgpack does not work" >&2; exit 1; }
"$php" -n -d date.timezone=UTC -r '(new Vtiful\Kernel\Excel(["path" => $argv[1]]))->fileName("t.xlsx")->header(["d"])->insertDate(1, 0, 1700000000)->output(); $z = new ZipArchive; exit($z->open("$argv[1]/t.xlsx") === true && str_contains($z->getFromName("xl/worksheets/sheet1.xml"), "<v>45244.92") ? 0 : 1);' "$work" || { echo "xlswriter does not write a date" >&2; exit 1; }
"$php" -n -r 'exit(READLINE_LIB === "libedit" ? 0 : 1);' || { echo "readline is not built with libedit" >&2; exit 1; }
# Nothing complains at start: every command and request would show it.
noise="$("$php" -n -d display_errors=stderr -d display_startup_errors=1 -r '' 2>&1)"
[[ -z "$noise" ]] || { echo "PHP starts with messages: $noise" >&2; exit 1; }
# The shared extensions load into this PHP, and only when asked.
"$php" -n -r 'exit(extension_loaded("xdebug") || extension_loaded("pcov") || extension_loaded("swoole") ? 1 : 0);' || { echo "xdebug, pcov or swoole is built in" >&2; exit 1; }
"$php" -n -d "zend_extension=$work/ext/xdebug.so" -r 'exit(extension_loaded("xdebug") && function_exists("xdebug_info") ? 0 : 1);' || { echo "xdebug.so does not load" >&2; exit 1; }
got="$("$php" -n -d "zend_extension=$work/ext/xdebug.so" -r 'echo phpversion("xdebug");')"
[[ "$got" == "$XDEBUG_VERSION" ]] || { echo "built Xdebug $got, wanted $XDEBUG_VERSION" >&2; exit 1; }
"$php" -n -d "extension=$work/ext/pcov.so" -r 'exit(extension_loaded("pcov") && function_exists("pcov\\start") ? 0 : 1);' || { echo "pcov.so does not load" >&2; exit 1; }
[[ " $SHARED " != *" swoole "* ]] || "$php" -n -d "extension=$work/ext/swoole.so" -r 'exit(extension_loaded("swoole") && class_exists("Swoole\\Server") ? 0 : 1);' || { echo "swoole.so does not load" >&2; exit 1; }
got="$("$php" -n -r 'echo phpversion("mongodb");')"
[[ "$got" == "$MONGODB_VERSION" ]] || { echo "built mongodb $got, wanted $MONGODB_VERSION" >&2; exit 1; }
got="$("$php" -n -r 'echo phpversion("brotli");')"
[[ -n "$spc3" || "$got" == "$BROTLI_VERSION" ]] || { echo "built brotli $got, wanted $BROTLI_VERSION" >&2; exit 1; }
got="$("$php" -n -r 'echo phpversion("event");')"
[[ "$got" == "$EVENT_VERSION" ]] || { echo "built event $got, wanted $EVENT_VERSION" >&2; exit 1; }
if [[ "$os" == linux ]]; then
	# Linked with glibc and the C++ runtime only (ICU is C++; every glibc
	# system has it), no newer than CentOS 7's (glibc 2.17, GLIBCXX
	# 3.4.19): everything else is linked in.
	no_newer() { # <binary> <symbol prefix> <oldest allowed newest>
		local newest
		newest="$(objdump -T "$1" | grep -o "${2}_[0-9.]*" | sort -uV | tail -n 1 || true)" # none: no such symbols
		[[ -z "$newest" ]] || [[ "$(printf '%s\n%s_%s\n' "$newest" "$2" "$3" | sort -V | tail -n 1)" == "${2}_$3" ]] ||
			{ echo "$1 needs $newest (newer than ${2}_$3)" >&2; exit 1; }
	}
	for b in "$php" "$fpm" "$work"/ext/*.so; do
		libs="$(ldd "$b" | awk '{print $1}' | grep -vE '^(linux-vdso|/lib.*/ld-linux|ld-linux|libc|libm|libdl|libpthread|librt|libresolv|libutil|libgcc_s|libstdc\+\+)[.-]' | grep -v '^statically$' || true)"
		[[ -z "$libs" ]] || { echo "$b links more than glibc: $libs" >&2; exit 1; }
		no_newer "$b" GLIBC 2.17
		no_newer "$b" GLIBCXX 3.4.19
	done
else
	for b in "$php" "$fpm" "$work"/ext/*.so; do
		if otool -L "$b" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/Library/)' | grep -q .; then
			echo "$b links non-system libraries:" >&2
			otool -L "$b" >&2
			exit 1
		fi
	done
fi
port=$((20000 + RANDOM % 20000))
mkdir -p www
printf '<?php echo "fpm-ok ", PHP_VERSION, " intl=", extension_loaded("intl") ? "yes" : "no";' >www/index.php
cat >fpm.conf <<FPM
[global]
daemonize = no
error_log = /dev/stderr
[check]
listen = 127.0.0.1:$port
pm = static
pm.max_children = 1
FPM
"$fpm" -n -y fpm.conf &
fpm_pid=$!
reply=""
for _ in $(seq 50); do
	if reply="$("$php" -n "$here/fcgi-check.php" 127.0.0.1 "$port" "$work/www/index.php" 2>/dev/null)"; then break; fi
	sleep 0.2
done
kill "$fpm_pid" 2>/dev/null || true
wait "$fpm_pid" 2>/dev/null || true
[[ "$reply" == "fpm-ok $v intl=yes" ]] || { echo "php-fpm answered: '$reply'" >&2; exit 1; }

name="php-$v-$os-$arch"
mkdir -p "$name/licenses" "$name/ext"
cp "$php" "$fpm" "$name/"
cp "$work"/ext/*.so "$name/ext/"
# The binaries are shipped with every licence they include.
if [[ "$os" == linux && -z "$spc3" ]]; then
	(cd spc && bin/spc-gnu-docker dump-license --for-extensions="$EXTENSIONS,${SHARED// /,}" --dump-dir=/app/dist/licenses)
	cp -R spc/dist/licenses/. "$name/licenses/"
else
	./spc dump-license --for-extensions="$EXTENSIONS,${SHARED// /,}" --dump-dir="$work/$name/licenses"
fi
[[ -n "$(ls -A "$name/licenses")" ]] || { echo "no licences dumped" >&2; exit 1; }
tar -czf "$out/$name.tar.gz" "$name"
echo "built $out/$name.tar.gz ($(sha256 "$out/$name.tar.gz"))"
