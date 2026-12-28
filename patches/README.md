# Patches for tokio (z/OS support)

## PR1.patch
Adds s390x-ibm-zos (z/OS) support so the crate cross-compiles with IBM's
cross rustc (Rust LOP->z/OS flow):

- libc: new src/unix/zos + src/new/zos modules (bindings for z/OS USS/LE),
  wired into the platform cfg tables; version bumped 0.2.186 -> 0.2.191 to
  satisfy downstream semver requirements.
- zeroize: optimization barrier uses core::hint::black_box on z/OS
  (the cross rustc cannot emit inline asm for z/OS - no HLASM on LoP).
- getrandom: use_file (/dev/urandom) backend for z/OS + errno via __errno().
- socket2: z/OS excluded from ip_mreqn/IP_RECVTOS (not on z/OS); IovLen is
  c_int (z/OS msg_iovlen is int); multicast cfg gating.
- mio: poll(2) selector + pipe waker for z/OS (z/OS has no epoll); accept()
  + fcntl fallbacks instead of accept4.
- tokio: ucred stub (no SO_PEERCRED on z/OS); Send workarounds for z/OS
  std::fs ReadDir/DirEntry (raw DIR* pointers, not Send in IBM's std).

Verified: cargo build for target s390x-ibm-zos with IBM cross rustc
(GSA rustcross v186, 260610) - see the port buildenv (pure-mode
cross-compile verification via the zopen Rust cross framework).

## smoke_test.sh — RUNTIME validation (added after the poll-constants fix)

Builds `test/tcp_probe` on LoP (cross rustc), collects GOFF objects, links
on z/OS, and RUNS it. Validates 5 stages: tokio basic runtime (spawn/mpsc/
timer/waker), std TCP, std UDP, tokio::net TCP echo, 8-way concurrent
tokio clients. Prints `SMOKE_TOTAL=1 ok` on pass. Invoked by buildenv's
`zopen_check` (set `RUST_SMOKE=0` to skip; falls back to compile-only if
LoP is unreachable).

### Fixes this test guards against (all found at runtime, Dec 2026)

1. **libc z/OS poll() constants were wrong** — vendored libc carried
   generic-UNIX values (POLLIN=1/POLLOUT=2/...) but real z/OS LE values
   are POLLIN=0x3, POLLPRI=0x10, POLLOUT=0x4, POLLRDNORM=0x1,
   POLLWRNORM=0x4, POLLRDBAND=0x2, POLLWRBAND=0x8, POLLERR=0x20,
   POLLHUP=0x40, POLLNVAL=0x80. Symptom: `TcpStream::connect` hung forever
   (poll asked for POLLRDBAND instead of POLLOUT).
2. **mio pipe waker**: z/OS was missing from `pipe::new_raw` cfg lists →
   `fd != -1` panic at runtime init. Fixed in the vendored mio.
3. **mio new_socket**: z/OS was missing from the O_NONBLOCK fcntl
   fallback list → blocking sockets. Fixed in the vendored mio.

The patched vendored crates in `rust-zos-patches` (libc/mio/socket2) carry
these fixes; the smoke test proves them at runtime on every build.
