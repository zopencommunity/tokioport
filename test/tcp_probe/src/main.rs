// TCP runtime probe for z/OS — validates networking layer by layer.
//
// Stages (each prints STAGE_n_OK / STAGE_n_FAIL):
//   1. std::net TCP echo (loopback)          — proves libc socket bindings
//   2. std::net UDP                          — proves datagram path
//   3. tokio::net TCP echo (multi-thread rt) — proves mio poll selector + waker
//   4. tokio::net concurrent clients         — proves event loop multiplexing
//
// Exit code = number of failed stages (0 = all good).

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream, UdpSocket};
use std::time::Duration;

fn stage1_std_tcp() -> Result<(), String> {
    let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| format!("bind: {e}"))?;
    let addr = listener.local_addr().map_err(|e| format!("local_addr: {e}"))?;
    let payload = b"ZOS_TCP_PROBE_STAGE1";

    let server = std::thread::spawn(move || -> Result<Vec<u8>, String> {
        let (mut sock, _) = listener.accept().map_err(|e| format!("accept: {e}"))?;
        // read the COMPLETE known payload before echoing (a single read
        // may return a partial segment)
        let mut payload = vec![0u8; 20]; // "ZOS_TCP_PROBE_STAGE1"
        sock.read_exact(&mut payload).map_err(|e| format!("read: {e}"))?;
        sock.write_all(&payload).map_err(|e| format!("write: {e}"))?;
        Ok(payload)
    });

    let mut cli = TcpStream::connect(addr).map_err(|e| format!("connect: {e}"))?;
    cli.set_nodelay(true).ok();
    cli.write_all(payload).map_err(|e| format!("cli write: {e}"))?;
    let mut got = vec![0u8; payload.len()];
    cli.read_exact(&mut got).map_err(|e| format!("cli read: {e}"))?;
    let echoed = server.join().map_err(|_| "server panicked".to_string())??;

    if got == payload && echoed == payload {
        Ok(())
    } else {
        Err(format!("echo mismatch: got {:?}", got))
    }
}

fn stage2_std_udp() -> Result<(), String> {
    let a = UdpSocket::bind("127.0.0.1:0").map_err(|e| format!("bind a: {e}"))?;
    let b = UdpSocket::bind("127.0.0.1:0").map_err(|e| format!("bind b: {e}"))?;
    let payload = b"ZOS_UDP_PROBE";
    a.send_to(payload, b.local_addr().map_err(|e| format!("la: {e}"))?)
        .map_err(|e| format!("send_to: {e}"))?;
    let mut buf = [0u8; 32];
    let (n, _) = b.recv_from(&mut buf).map_err(|e| format!("recv_from: {e}"))?;
    if &buf[..n] == payload {
        Ok(())
    } else {
        Err("udp echo mismatch".into())
    }
}

fn stage0_tokio_basic() -> Result<(), String> {
    println!("  stage0: building runtime...");
    let rt = tokio::runtime::Runtime::new().map_err(|e| format!("rt build: {e}"))?;
    println!("  stage0: runtime built, block_on...");
    rt.block_on(async {
        let (tx, mut rx) = tokio::sync::mpsc::channel(1);
        tokio::spawn(async move { tx.send(42).await.unwrap(); });
        let v = rx.recv().await;
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        v
    })
    .ok_or("mpsc recv failed".to_string())?;
    println!("  stage0: done");
    Ok(())
}

fn stage3_tokio_tcp() -> Result<(), String> {
    println!("  stage3: building runtime...");
    let rt = tokio::runtime::Runtime::new().map_err(|e| format!("rt build: {e}"))?;
    println!("  stage3: runtime built; binding...");
    rt.block_on(async {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|e| format!("tokio bind: {e}"))?;
        println!("  stage3: bound; accepting task...");;
            let addr = listener.local_addr().map_err(|e| format!("la: {e}"))?;

            let payload = b"ZOS_TOKIO_PROBE_STAGE3";

            let server = tokio::spawn(async move {
                use tokio::io::{AsyncReadExt, AsyncWriteExt};
                let (mut sock, _) = listener.accept().await?;
                // read the COMPLETE known payload before echoing
                let mut payload = vec![0u8; 22]; // "ZOS_TOKIO_PROBE_STAGE3"
                sock.read_exact(&mut payload).await?;
                sock.write_all(&payload).await?;
                sock.flush().await?;
                Ok::<_, std::io::Error>(())
            });

            let mut cli = tokio::net::TcpStream::connect(addr)
                .await
                .map_err(|e| format!("tokio connect: {e}"))?;
            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            cli.write_all(payload).await.map_err(|e| format!("w: {e}"))?;
            let mut got = vec![0u8; payload.len()];
            cli.read_exact(&mut got).await.map_err(|e| format!("r: {e}"))?;
            server.await.map_err(|e| format!("server join: {e}"))?
                .map_err(|e| format!("server io: {e}"))?;
            if got == payload { Ok(()) } else { Err(format!("mismatch {:?}", got)) }
        })
}

async fn echo_conn(mut sock: tokio::net::TcpStream) -> std::io::Result<()> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut buf = [0u8; 256];
    loop {
        let n = sock.read(&mut buf).await?;
        if n == 0 {
            return Ok(());
        }
        sock.write_all(&buf[..n]).await?;
    }
}

fn stage4_tokio_concurrent() -> Result<(), String> {
    tokio::runtime::Runtime::new()
        .map_err(|e| format!("rt build: {e}"))?
        .block_on(async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                .await
                .map_err(|e| format!("bind: {e}"))?;
            let addr = listener.local_addr().map_err(|e| format!("la: {e}"))?;

            let acc = tokio::spawn(async move {
                let mut tasks = vec![];
                for _ in 0..8 {
                    if let Ok((sock, _)) = listener.accept().await {
                        tasks.push(tokio::spawn(echo_conn(sock)));
                    }
                }
                for t in tasks {
                    let _ = t.await;
                }
            });

            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            let mut ok = 0;
            let mut jobs = vec![];
            for i in 0..8u8 {
                let a = addr;
                jobs.push(tokio::spawn(async move {
                    let mut c = tokio::net::TcpStream::connect(a).await?;
                    let msg = [b'0' + i; 16];
                    c.write_all(&msg).await?;
                    let mut got = [0u8; 16];
                    c.read_exact(&mut got).await?;
                    if got == msg { Ok(()) } else { Err(std::io::Error::other("mismatch")) }
                }));
            }
            for j in jobs {
                if j.await.map(|r| r.is_ok()).unwrap_or(false) {
                    ok += 1;
                }
            }
            acc.await.map_err(|e| format!("acc: {e}"))?;
            if ok == 8 { Ok(()) } else { Err(format!("only {ok}/8 concurrent echo ok")) }
        })
}


fn stage6_process() -> Result<(), String> {
    println!("  stage6: tokio::process...");
    let rt = tokio::runtime::Runtime::new().map_err(|e| format!("rt: {e}"))?;
    rt.block_on(async {
        // output capture
        let out = tokio::time::timeout(Duration::from_secs(10), tokio::process::Command::new("/bin/sh")
            .arg("-c").arg("echo PROC_STAGE6").output()).await
            .map_err(|_| "output() timeout".to_string())?
            .map_err(|e| e.to_string())?;
        if !out.status.success() || !String::from_utf8_lossy(&out.stdout).contains("PROC_STAGE6") {
            return Err("process output bad".to_string());
        }
        // spawn + wait
        let mut child = tokio::process::Command::new("/bin/sh")
            .arg("-c").arg("exit 0").stdout(std::process::Stdio::null())
            .spawn().map_err(|e| e.to_string())?;
        tokio::time::timeout(Duration::from_secs(10), child.wait()).await
            .map_err(|_| "wait() timeout".to_string())?
            .map_err(|e| e.to_string())?;
        Ok(())
    })
}

fn main() {
    let stages: [(&str, fn() -> Result<(), String>); 6] = [
        ("tokio_basic", stage0_tokio_basic),
        ("std_tcp", stage1_std_tcp),
        ("std_udp", stage2_std_udp),
        ("tokio_tcp", stage3_tokio_tcp),
        ("tokio_concurrent", stage4_tokio_concurrent),
        ("tokio_process", stage6_process),
    ];
    let mut failed = 0;
    for (i, (name, f)) in stages.iter().enumerate() {
        match f() {
            Ok(()) => println!("STAGE_{}_{}_OK", i + 1, name),
            Err(e) => {
                failed += 1;
                println!("STAGE_{}_{}_FAIL: {}", i + 1, name, e);
            }
        }
    }
    println!("TCP_PROBE_DONE failures={}", failed);
    std::process::exit(failed);
}
