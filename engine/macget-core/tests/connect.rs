//! Connecting when one of a host's addresses is dead.

use std::net::{SocketAddr, TcpStream};
use std::time::{Duration, Instant};

use macget_core::net::{connect_any, Link};
use socket2::{Domain, Socket, Type};

/// A local address whose SYNs go unanswered: a listener that never accepts,
/// with its backlog already full. Returns the listener (keep it alive), the
/// connections filling it, and the address.
fn blackhole() -> (Socket, Vec<TcpStream>, SocketAddr) {
    let l = Socket::new(Domain::IPV4, Type::STREAM, None).unwrap();
    l.bind(&"127.0.0.1:0".parse::<SocketAddr>().unwrap().into()).unwrap();
    l.listen(0).unwrap();
    let addr = l.local_addr().unwrap().as_socket().unwrap();
    let mut fill = Vec::new();
    // macOS caps the backlog at somaxconn (128) whatever listen() asks for.
    for _ in 0..1024 {
        match TcpStream::connect_timeout(&addr, Duration::from_millis(300)) {
            Ok(s) => fill.push(s),
            Err(_) => return (l, fill, addr),
        }
    }
    panic!("the backlog never filled after {} connections", fill.len());
}

#[tokio::test(flavor = "multi_thread")]
async fn a_dead_first_address_costs_a_stagger_not_the_timeout() {
    let (_l, _fill, dead) = blackhole();
    let good = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let good_addr = good.local_addr().unwrap();
    tokio::spawn(async move {
        loop {
            let _ = good.accept().await;
        }
    });

    let t = Instant::now();
    let tcp = tokio::time::timeout(Duration::from_secs(5), connect_any(&[dead, good_addr], &Link::default_route()))
        .await
        .expect("connect_any must not wait on the dead address")
        .unwrap();
    assert_eq!(tcp.peer_addr().unwrap(), good_addr);
    assert!(t.elapsed() < Duration::from_secs(2), "took {:?}", t.elapsed());
}

#[tokio::test(flavor = "multi_thread")]
async fn a_refused_address_moves_on_at_once() {
    // Bound but not listening: refused immediately.
    let closed = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let good = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let good_addr = good.local_addr().unwrap();
    tokio::spawn(async move {
        let _ = good.accept().await;
    });
    let t = Instant::now();
    let tcp = connect_any(&[closed, good_addr], &Link::default_route()).await.unwrap();
    assert_eq!(tcp.peer_addr().unwrap(), good_addr);
    assert!(t.elapsed() < macget_core::net::ADDRESS_STAGGER, "a refusal should not wait out the stagger: {:?}", t.elapsed());
}

#[tokio::test(flavor = "multi_thread")]
async fn every_address_failing_reports_an_error() {
    let a = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let b = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    assert!(connect_any(&[a, b], &Link::default_route()).await.is_err());
    assert!(connect_any(&[], &Link::default_route()).await.is_err());
}
