#!/usr/bin/env bash
# smoke_test.sh — RUNTIME validation for the tokio z/OS port.
#
# Unlike the compile-only verification, this builds the tcp_probe test
# binary on LoP (cross rustc s390x-ibm-zos), collects the GOFF objects,
# links them on z/OS, and RUNS them. PASS requires all 5 stages:
#   1 tokio_basic  (runtime, spawn, mpsc, timer, waker)
#   2 std_tcp      3 std_udp
#   4 tokio_tcp    (tokio::net echo server + client)
#   5 tokio_concurrent (8 concurrent tokio clients)
#
# Exit 0 = PASS. Prints "SMOKE_TOTAL=1 ok" (zopen_check_results greps this).
#
# Requires: passwordless ssh to the LoP host (LOP_HOST), the IBM cross
# rustc + cargo 1.86 + llvm there, z/OS clang++ + zoslib here.
set -uo pipefail

MYDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"   # port root
PORT_DIR="$MYDIR"
# Site-local overrides (gitignored; never commit): LOP_HOST, LOP_RUSTC,
# LOP_CARGO, LOP_LLVM_BIN, RUSTZP, RUSTLIBC_HOME/MIO_HOME/SOCKET2_HOME/
# TOKIO_HOME, SSHBIN, PYBIN, B64BIN, GTAR, ZOS_CLANG, ZOS_CLANGXX,
# ZOSLIB_HOME, LOP_SUPPORT_DIR
[ -f "$PORT_DIR/lop-env.local" ] && . "$PORT_DIR/lop-env.local"
LOP_HOST="${LOP_HOST:?set LOP_HOST (LoP cross host) or source lop-env.local}"
RUSTZP="${RUSTZP:-}"    # patched libc/mio/socket2 dir (optional)
# z/OS ssh client cannot do the mlkem768x25519 hybrid KEX — force classic.
# (zopen-build resets PATH: resolve every helper explicitly)
SSHBIN="${SSHBIN:-$(command -v ssh)}"
PYBIN="${PYBIN:-$(command -v python3)}"
B64BIN="${B64BIN:-$(command -v base64)}"
GTAR="${GTAR:-$(command -v tar)}"
[ -n "$PYBIN" ] && [ -x "$PYBIN" ] || { echo "python3 not found (set PYBIN)" >&2; exit 1; }
SSH="$SSHBIN -n -o BatchMode=yes -o HostKeyAlgorithms=rsa-sha2-256 -o KexAlgorithms=curve25519-sha256 -o ConnectTimeout=15"
SSH_PIPE="$SSHBIN -o BatchMode=yes -o HostKeyAlgorithms=rsa-sha2-256 -o KexAlgorithms=curve25519-sha256 -o ConnectTimeout=15"   # data-carrying (stdin used)
LOP_RUSTC="${LOP_RUSTC:?set LOP_RUSTC or source lop-env.local}"
LOP_CARGO="${LOP_CARGO:?set LOP_CARGO or source lop-env.local}"
LOP_LLVM_AR="${LOP_LLVM_AR:-${LOP_LLVM_BIN:-}/llvm-ar}"
LOP_LLC="${LOP_LLC:-${LOP_LLVM_BIN:-}/llc}"
LOP_WORK="tokio-smoke-$$"
CC="${ZOS_CLANG:?set ZOS_CLANG or source lop-env.local}"
CLANGXX="${ZOS_CLANGXX:?set ZOS_CLANGXX or source lop-env.local}"
ZOSLIB_HOME="${ZOSLIB_HOME:-$(ls -dt "${ZOPEN_PKGINSTALL:-${ZOPEN_PKGS_ROOT:-/usr/local/zopen}/usr/local/zopen}/zoslib"/zoslib-*/lib 2>/dev/null | head -1 | xargs -r dirname)}"
LS_SUPPORT="${LOP_SUPPORT_DIR:?set LOP_SUPPORT_DIR (lop-support shims) or source lop-env.local}"
LOCAL_WORK="${TMPDIR:-/tmp}/tokio-smoke-$$"

fail() { echo "SMOKE_TOTAL=1 failed"; echo "[smoke] FAIL: $*" >&2; exit 1; }

[ -n "${ZOSLIB_HOME:-}" ] && [ -d "${ZOSLIB_HOME}" ] || fail "zoslib not found"
[ -d "$LS_SUPPORT" ] || fail "lop-support shims not found ($LS_SUPPORT)"

echo "[smoke] stage 1: connectivity"
$SSH "$LOP_HOST" "echo ok" > /tmp/smoke-null.$$ 2>&1 || fail "cannot reach LoP host $LOP_HOST"
$SSH "$LOP_HOST" "test -x $LOP_RUSTC && test -x $LOP_CARGO" > /tmp/smoke-null.$$ 2>&1 || fail "LoP cross toolchain missing"

SMOKE_CRATES=""
echo "[smoke] stage 2: assemble + push sources"
rm -rf "$LOCAL_WORK"; mkdir -p "$LOCAL_WORK/vendor"
cp -r "$PORT_DIR/test/tcp_probe" "$LOCAL_WORK/probe"
# vendored patched crates (tokio from this port's own clone; libc/mio/socket2
# from env override or the zopen-installed share/rust-zos copies)
zos_crate() { # $1=zopen pkg, $2=crate, $3=env var; accepts prefix or crate dir
  _zc_d=""
  eval "_zc_d="\${$3:-}""
  if [ -n "$_zc_d" ]; then
    [ -f "$_zc_d/Cargo.toml" ] && { echo "$_zc_d"; return 0; }
    [ -f "$_zc_d/share/rust-zos/$2/Cargo.toml" ] && { echo "$_zc_d/share/rust-zos/$2"; return 0; }
  fi
  _zc_root="${ZOPEN_PKGINSTALL:-${ZOPEN_PKGS_ROOT:-/usr/local/zopen}/usr/local/zopen}"
  _zc_d="$(ls -dt "${_zc_root}/$1"/*/share/rust-zos/$2 2>/dev/null | head -1)"
  [ -n "$_zc_d" ] && [ -f "$_zc_d/Cargo.toml" ] && echo "$_zc_d"
}
for pair in "rustlibc:libc:RUSTLIBC_HOME" "mio:mio:MIO_HOME" "socket2:socket2:SOCKET2_HOME"; do
  name="$(echo "${pair%%:*}" | sed 's/^rustlibc$/libc/')"
  src="$(zos_crate "${pair%%:*}" "$name" "${pair##*:}")"
  [ -n "$src" ] && [ -d "$src" ] || fail "vendored source missing for $name (set ${pair##*:} or install its zopen port)"
  mkdir -p "$LOCAL_WORK/vendor/$name"
  (cd "$src" && "$GTAR" cf - --exclude=.git --exclude=target .) | (cd "$LOCAL_WORK/vendor/$name" && "$GTAR" xf -)
  SMOKE_CRATES="$SMOKE_CRATES $name"
done
SMOKE_CRATES="$SMOKE_CRATES libc"   # always verify the z/OS-patched libc
# tokio itself: this port's own patched clone
mkdir -p "$LOCAL_WORK/vendor/tokio"
(cd "$PORT_DIR/tokio/tokio" && "$GTAR" cf - --exclude=.git --exclude=target .) | (cd "$LOCAL_WORK/vendor/tokio" && "$GTAR" xf -)
rm -rf "$LOCAL_WORK/probe/vendor"   # use the freshly assembled ones
# tokio's Cargo.toml inherits workspace.lints from its upstream workspace — strip it
$PYBIN - "$LOCAL_WORK/vendor/tokio/Cargo.toml" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("[lints]\nworkspace = true\n", "")
open(p, "w").write(s)
PYEOF
$PYBIN - "$LOCAL_WORK" <<'EOF'
import sys, tarfile, os
root = sys.argv[1]
out = os.path.join(root, 'smoke-src.tgz')
with tarfile.open(out, 'w:gz') as t:
    t.add(os.path.join(root, 'probe'), arcname='probe')
    t.add(os.path.join(root, 'vendor'), arcname='vendor')
print(out)
EOF
$B64BIN "$LOCAL_WORK/smoke-src.tgz" | $SSH_PIPE "$LOP_HOST" "rm -rf ~/$LOP_WORK && mkdir -p ~/$LOP_WORK && base64 -d > ~/$LOP_WORK/src.tgz && tar xzf ~/$LOP_WORK/src.tgz -C ~/$LOP_WORK" || fail "push to LoP failed"

echo "[smoke] stage 3: cross-build on LoP (final link failure on LoP is expected)"
$SSH "$LOP_HOST" "cd ~/$LOP_WORK && mv -f vendor probe/vendor 2>/dev/null; cd ~/$LOP_WORK/probe && export RUSTC=$LOP_RUSTC && $LOP_CARGO build --release --target s390x-ibm-zos 2>&1 | tail -3" || true

# HARDENED: the || true above only tolerates the expected LoP host-link
# failure. Verify every vendored crate produced an rlib -- a half-built
# tree (e.g. registry libc sneaking in and failing) links a broken
# binary that crashes at exec.
_chk_out="$($SSH "$LOP_HOST" "cd ~/$LOP_WORK/probe && for c in $SMOKE_CRATES; do ls target/s390x-ibm-zos/release/deps/lib\$c-*.rlib >/dev/null 2>&1 || { echo REAL_BUILD_FAILURE_missing_rlib_for_\$c; exit 1; }; done; ls target/s390x-ibm-zos/release/deps/*rcgu.o >/dev/null 2>&1 || { echo REAL_BUILD_FAILURE_no_bin_rcgu; exit 1; }; echo RLIBS_OK" 2>&1)"
echo "$_chk_out" | grep -q RLIBS_OK || { echo "[smoke] rlib check output: $_chk_out" >&2; fail "LoP build incomplete (vendored crate rlib missing -- see above)"; }

echo "[smoke] stage 4: collect GOFF objects on LoP"
$SSH "$LOP_HOST" "
set -e
R=~/$LOP_WORK/probe/target/s390x-ibm-zos/release
SYSROOT=\$($LOP_RUSTC --print sysroot)
W=~/$LOP_WORK/collect; rm -rf \$W; mkdir -p \$W/objflat
i=0
for lib in \$(find \$R -name '*.rlib'); do
  d=\$W/x\$i; mkdir -p \$d; (cd \$d && $LOP_LLVM_AR x \"\$lib\" 2>/dev/null || true); i=\$((i+1))
done
find \$R -name 'tcp_probe*rcgu.o' -exec cp {} \$W/objflat/ \;
for lib in \$SYSROOT/lib/rustlib/s390x-ibm-zos/lib/*.rlib; do
  d=\$W/x\$i; mkdir -p \$d; (cd \$d && $LOP_LLVM_AR x \"\$lib\" 2>/dev/null || true); i=\$((i+1))
done
for sk_d in \$W/x*; do
  for f in \$sk_d/*.o; do
    [ -f \"\$f\" ] || continue
    m=\$(xxd -p -l 2 \"\$f\" 2>/dev/null || echo xx)
    if [ \"\$m\" = \"4243\" ]; then
      $LOP_LLC -mtriple=s390x-ibm-zos -filetype=obj -relocation-model=pic -o \$W/objflat/\$(basename \$sk_d)_\$(basename \$f) \"\$f\" 2>/dev/null || true
    elif [ \"\$m\" = \"03f0\" ]; then
      cp \"\$f\" \$W/objflat/\$(basename \$sk_d)_\$(basename \$f)
    fi
  done
done
rm -rf \$W/x*
[ \"\$(ls \$W/objflat/*.o 2>/dev/null | wc -l)\" -gt 0 ] || { echo NO_OBJECTS; exit 1; }
tar czf ~/$LOP_WORK/objects.tar.gz --owner=0 --group=0 --numeric-owner -C \$W/objflat .
echo COLLECT_OK" 2>&1 | grep -E "COLLECT_OK|NO_OBJECTS" | grep -q COLLECT_OK || fail "GOFF collection failed"

echo "[smoke] stage 5: transfer objects (base64)"
$SSH "$LOP_HOST" "base64 ~/$LOP_WORK/objects.tar.gz" 2>/dev/null | $B64BIN -d > "$LOCAL_WORK/objects.tar.gz" || fail "transfer failed"

echo "[smoke] stage 6: link on z/OS"
mkdir -p "$LOCAL_WORK/link"; cd "$LOCAL_WORK/link" || fail "cd"
$PYBIN -c "import gzip,shutil; shutil.copyfileobj(gzip.open('$LOCAL_WORK/objects.tar.gz'), open('$LOCAL_WORK/link/obj.tar','wb'))"
"$GTAR" xf obj.tar || fail "untar"
chtag -r *.o 2>/dev/null
cat > rust_alloc_shims.c <<'EOC'
#define _XOPEN_SOURCE 600
#include <stdlib.h>
#include <string.h>
void *__rust_alloc(unsigned long size, unsigned long align) {
    void *p = 0;
    if (posix_memalign(&p, align > 8 ? align : 8, size) != 0) return 0;
    return p;
}
void __rust_dealloc(void *ptr, unsigned long s, unsigned long a) { free(ptr); }
void *__rust_alloc_zeroed(unsigned long size, unsigned long align) {
    void *p = __rust_alloc(size, align);
    if (p) memset(p, 0, size);
    return p;
}
void *__rust_realloc(void *ptr, unsigned long s, unsigned long a, unsigned long n) {
    void *p = __rust_alloc(n, a);
    if (p) { memcpy(p, ptr, s < n ? s : n); free(ptr); }
    return p;
}
/* std alloc-error markers: unit statics in Rust -> DATA symbols here
 * (function definitions are rejected by the binder). No-ops. */
char __rust_no_alloc_shim_is_unstable;
char __rust_alloc_error_handler_should_panic;
void __rust_alloc_error_handler(void) {}
EOC
$CC -mzos-target=zosv2r5 -march=z13 -fzos-le-char-mode=ascii -c rust_alloc_shims.c || fail "alloc shim"
$CC -mzos-target=zosv2r5 -march=z13 -fzos-le-char-mode=ascii -Wno-macro-redefined -D_ALL_SOURCE -c "$LS_SUPPORT/zos_shims.c" || fail "zos shim"
$CC -mzos-target=zosv2r5 -march=z13 -fzos-le-char-mode=ascii -c "$LS_SUPPORT/user_shims.c" || fail "user shim"
$CC -mzos-target=zosv2r5 -march=z13 -fzos-le-char-mode=ascii -c "$LS_SUPPORT/mlock_shims.c" || fail "mlock shim"
$CC -mzos-target=zosv2r5 -march=z13 -fzos-le-char-mode=ascii -c "$LS_SUPPORT/unwind_shims.c" || fail "unwind shim"
$CLANGXX -mzos-target=zosv2r5 -march=z13 -fzos-le-char-mode=ascii -o tcp_probe *.o -L"$ZOSLIB_HOME/lib" -lzoslib 2>/dev/null || fail "binder link"
[ -f tcp_probe ] || fail "no binary"

echo "[smoke] stage 7: RUN on z/OS"
export LIBPATH="$ZOSLIB_HOME/lib"
touch out.txt; chtag -b out.txt
"${TIMEOUT_BIN:-$(command -v timeout)}" 120 ./tcp_probe > out.txt 2>&1
rc=$?
cat out.txt
[ "$rc" -eq 0 ] || fail "tcp_probe exit=$rc"
"$PYBIN" -c "import sys; sys.exit(0 if b'TCP_PROBE_DONE failures=0' in open('out.txt','rb').read() else 1)" || fail "probe reported failures"
STAGES=$("$PYBIN" -c "print(sum(1 for l in open('out.txt','rb').read().splitlines() if l.startswith(b'STAGE_') and l.endswith(b'_OK')))")
[ "$STAGES" -ge 6 ] || fail "expected 6 OK stages, got $STAGES"

echo "SMOKE_TOTAL=1 ok"
exit 0
