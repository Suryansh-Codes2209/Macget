//! Encrypted peer connections ("MSE/PE"). Added by MacGet, not part of upstream librqbit.
//!
//! It hides BitTorrent traffic from networks that slow it down, and reaches
//! peers that accept nothing else. It is NOT a security feature: the RC4 key
//! comes from an unauthenticated exchange plus the torrent's info hash.
//!
//! Spec: <https://wiki.vuze.com/w/Message_Stream_Encryption>. A is the side
//! that connects, B the one that accepts, S the shared secret, SKEY the info hash:
//!
//! ```text
//! 1 A->B: Ya, PadA
//! 2 B->A: Yb, PadB
//! 3 A->B: HASH('req1', S), HASH('req2', SKEY) xor HASH('req3', S),
//!         ENCRYPT(VC, crypto_provide, len(PadC), PadC, len(IA)), ENCRYPT(IA)
//! 4 B->A: ENCRYPT(VC, crypto_select, len(PadD), PadD), payload
//! ```

use std::{
    io::{self, IoSliceMut},
    pin::Pin,
    sync::LazyLock,
    task::{Context, Poll, ready},
};

use librqbit_core::hash_id::Id20;
use num_bigint::BigUint;
use sha1w::{ISha1, Sha1};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use crate::{
    type_aliases::{BoxAsyncReadVectored, BoxAsyncWrite},
    vectored_traits::AsyncReadVectored,
};

/// Whether connections to peers are encrypted.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum EncryptionMode {
    /// Plain connections only, as upstream does.
    #[default]
    Disabled,
    /// Accept both. Connect plainly, and again with encryption if the peer hangs up on that.
    Allow,
    /// Encrypted connections only, in both directions.
    Require,
}

const KEY_LEN: usize = 96;
const MAX_PAD: usize = 512;
const VC: [u8; 8] = [0; 8];
const PLAIN: u32 = 1;
const RC4: u32 = 2;
const BT_PREFIX: &[u8; 20] = b"\x13BitTorrent protocol";

static PRIME: LazyLock<BigUint> = LazyLock::new(|| {
    BigUint::parse_bytes(
        b"FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74\
          020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F1437\
          4FE1356D6D51C245E485B576625E7EC6F44C42E9A63A36210000000000090563",
        16,
    )
    .expect("valid prime")
});

fn bad(msg: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, msg)
}

fn hash(parts: &[&[u8]]) -> [u8; 20] {
    let mut h = Sha1::new();
    for p in parts {
        h.update(p);
    }
    h.finish()
}

fn xor(a: [u8; 20], b: [u8; 20]) -> [u8; 20] {
    std::array::from_fn(|i| a[i] ^ b[i])
}

struct Rc4 {
    s: [u8; 256],
    i: u8,
    j: u8,
}

impl Rc4 {
    fn new(key: &[u8]) -> Self {
        let mut s: [u8; 256] = std::array::from_fn(|i| i as u8);
        let mut j = 0u8;
        for i in 0..256 {
            j = j.wrapping_add(s[i]).wrapping_add(key[i % key.len()]);
            s.swap(i, j as usize);
        }
        Self { s, i: 0, j: 0 }
    }

    /// The stream for one direction. The spec drops the first 1024 bytes.
    fn for_direction(name: &[u8; 4], secret: &[u8], skey: &Id20) -> Self {
        let mut c = Self::new(&hash(&[name, secret, &skey.0]));
        c.apply(&mut [0u8; 1024]);
        c
    }

    /// Encrypts or decrypts in place; RC4 does the same for both.
    fn apply(&mut self, data: &mut [u8]) {
        for b in data {
            self.i = self.i.wrapping_add(1);
            let si = self.s[self.i as usize];
            self.j = self.j.wrapping_add(si);
            let sj = self.s[self.j as usize];
            self.s[self.i as usize] = sj;
            self.s[self.j as usize] = si;
            *b ^= self.s[si.wrapping_add(sj) as usize];
        }
    }
}

struct KeyPair {
    private: BigUint,
    public: [u8; KEY_LEN],
}

fn to_key(n: &BigUint) -> [u8; KEY_LEN] {
    let bytes = n.to_bytes_be();
    let mut out = [0; KEY_LEN];
    out[KEY_LEN - bytes.len()..].copy_from_slice(&bytes);
    out
}

impl KeyPair {
    fn new() -> Self {
        let private = BigUint::from_bytes_be(&rand::random::<[u8; 20]>());
        let public = to_key(&BigUint::from(2u8).modpow(&private, &PRIME));
        Self { private, public }
    }

    fn secret(&self, theirs: &[u8]) -> io::Result<[u8; KEY_LEN]> {
        let theirs = BigUint::from_bytes_be(theirs);
        // 0, 1 and P-1 give a secret anyone can guess; no real client sends them.
        if theirs <= BigUint::from(1u8) || theirs >= &*PRIME - 1u8 {
            return Err(bad("encryption: bad public key"));
        }
        Ok(to_key(&theirs.modpow(&self.private, &PRIME)))
    }

    /// The first message of either side: the public key and a random pad.
    fn hello(&self) -> Vec<u8> {
        let pad: [u8; MAX_PAD] = rand::random();
        let len = rand::random::<u16>() as usize % (MAX_PAD + 1);
        [&self.public[..], &pad[..len]].concat()
    }
}

/// Reads ahead into a buffer, so what follows the handshake isn't lost.
struct Reader {
    inner: BoxAsyncReadVectored,
    buf: Vec<u8>,
}

impl Reader {
    /// Reads until at least `n` bytes are buffered.
    async fn fill(&mut self, n: usize) -> io::Result<()> {
        while self.buf.len() < n {
            let mut chunk = [0u8; 2048];
            let got = self.inner.read(&mut chunk).await?;
            if got == 0 {
                return Err(io::ErrorKind::UnexpectedEof.into());
            }
            self.buf.extend_from_slice(&chunk[..got]);
        }
        Ok(())
    }

    async fn take(&mut self, n: usize) -> io::Result<Vec<u8>> {
        self.fill(n).await?;
        let rest = self.buf.split_off(n);
        Ok(std::mem::replace(&mut self.buf, rest))
    }

    async fn take_decrypted(&mut self, n: usize, cipher: &mut Rc4) -> io::Result<Vec<u8>> {
        let mut data = self.take(n).await?;
        cipher.apply(&mut data);
        Ok(data)
    }

    /// Drops everything up to and including `marker`, which follows a pad.
    async fn skip_past(&mut self, marker: &[u8]) -> io::Result<()> {
        let mut from = 0;
        loop {
            if let Some(p) = self.buf[from..].windows(marker.len()).position(|w| w == marker) {
                if from + p > MAX_PAD {
                    return Err(bad("encryption: pad too long"));
                }
                self.buf.drain(..from + p + marker.len());
                return Ok(());
            }
            if self.buf.len() >= MAX_PAD + marker.len() {
                return Err(bad("encryption: marker not found"));
            }
            from = (self.buf.len() + 1).saturating_sub(marker.len());
            self.fill(self.buf.len() + 1).await?;
        }
    }

    /// The reader for what comes after the handshake. `first` was already received and decrypted.
    fn finish(self, first: Vec<u8>, mut cipher: Option<Rc4>) -> BoxAsyncReadVectored {
        let mut rest = self.buf;
        if let Some(c) = cipher.as_mut() {
            c.apply(&mut rest);
        }
        let mut ahead = first;
        ahead.append(&mut rest);
        if ahead.is_empty() && cipher.is_none() {
            return self.inner;
        }
        Box::new(MseRead {
            inner: self.inner,
            ahead,
            pos: 0,
            cipher,
        })
    }
}

fn finish_write(inner: BoxAsyncWrite, cipher: Option<Rc4>) -> BoxAsyncWrite {
    match cipher {
        None => inner,
        Some(cipher) => Box::new(MseWrite {
            inner,
            cipher,
            pending: Vec::new(),
            pos: 0,
        }),
    }
}

fn u32_at(b: &[u8], at: usize) -> u32 {
    u32::from_be_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]])
}

fn u16_at(b: &[u8], at: usize) -> usize {
    u16::from_be_bytes([b[at], b[at + 1]]) as usize
}

/// Side A. `first` (the BitTorrent handshake) travels inside the encrypted one.
pub(crate) async fn connect(
    reader: BoxAsyncReadVectored,
    mut writer: BoxAsyncWrite,
    skey: Id20,
    first: &[u8],
    mode: EncryptionMode,
) -> io::Result<(BoxAsyncReadVectored, BoxAsyncWrite)> {
    let mut rd = Reader {
        inner: reader,
        buf: Vec::new(),
    };
    let keys = KeyPair::new();
    writer.write_all(&keys.hello()).await?;
    let secret = keys.secret(&rd.take(KEY_LEN).await?)?;

    let mut enc = Rc4::for_direction(b"keyA", &secret, &skey);
    let mut dec = Rc4::for_direction(b"keyB", &secret, &skey);
    let provide = match mode {
        EncryptionMode::Require => RC4,
        _ => RC4 | PLAIN,
    };

    let first_len = u16::try_from(first.len()).map_err(|_| bad("encryption: first too long"))?;
    let mut body = VC.to_vec();
    body.extend_from_slice(&provide.to_be_bytes());
    body.extend_from_slice(&0u16.to_be_bytes()); // len(PadC)
    body.extend_from_slice(&first_len.to_be_bytes());
    body.extend_from_slice(first);
    enc.apply(&mut body);
    let mut msg = hash(&[b"req1", &secret]).to_vec();
    msg.extend_from_slice(&xor(
        hash(&[b"req2", &skey.0]),
        hash(&[b"req3", &secret]),
    ));
    msg.append(&mut body);
    writer.write_all(&msg).await?;
    writer.flush().await?;

    let mut marker = VC;
    dec.apply(&mut marker);
    rd.skip_past(&marker).await?;
    let head = rd.take_decrypted(6, &mut dec).await?;
    let (select, pad) = (u32_at(&head, 0), u16_at(&head, 4));
    if pad > MAX_PAD {
        return Err(bad("encryption: pad too long"));
    }
    rd.take_decrypted(pad, &mut dec).await?;
    if select & provide == 0 || !matches!(select, PLAIN | RC4) {
        return Err(bad("encryption: peer chose a method we didn't offer"));
    }
    let (enc, dec) = if select == RC4 {
        (Some(enc), Some(dec))
    } else {
        (None, None)
    };
    Ok((rd.finish(Vec::new(), dec), finish_write(writer, enc)))
}

/// Side B: works out whether the peer speaks plainly or encrypted.
/// `find` returns the torrent whose info hash passes the test.
pub(crate) async fn accept(
    reader: BoxAsyncReadVectored,
    mut writer: BoxAsyncWrite,
    mode: EncryptionMode,
    find: impl FnOnce(&dyn Fn(&Id20) -> bool) -> Option<Id20>,
) -> io::Result<(BoxAsyncReadVectored, BoxAsyncWrite)> {
    if mode == EncryptionMode::Disabled {
        return Ok((reader, writer));
    }
    let mut rd = Reader {
        inner: reader,
        buf: Vec::new(),
    };
    rd.fill(BT_PREFIX.len()).await?;
    if rd.buf.starts_with(BT_PREFIX) {
        if mode == EncryptionMode::Require {
            return Err(bad("encryption: the peer's connection is plain"));
        }
        return Ok((rd.finish(Vec::new(), None), writer));
    }

    let theirs = rd.take(KEY_LEN).await?;
    let keys = KeyPair::new();
    let secret = keys.secret(&theirs)?;
    writer.write_all(&keys.hello()).await?;
    writer.flush().await?;

    rd.skip_past(&hash(&[b"req1", &secret])).await?;
    let mut masked = [0u8; 20];
    masked.copy_from_slice(&rd.take(20).await?);
    let wanted = xor(masked, hash(&[b"req3", &secret]));
    let skey = find(&|id| hash(&[b"req2", &id.0]) == wanted)
        .ok_or_else(|| bad("encryption: no such torrent"))?;

    let mut dec = Rc4::for_direction(b"keyA", &secret, &skey);
    let mut enc = Rc4::for_direction(b"keyB", &secret, &skey);
    let head = rd.take_decrypted(14, &mut dec).await?;
    let (provide, pad) = (u32_at(&head, 8), u16_at(&head, 12));
    if head[..8] != VC || pad > MAX_PAD {
        return Err(bad("encryption: bad handshake"));
    }
    let tail = rd.take_decrypted(pad + 2, &mut dec).await?;
    let first = rd.take_decrypted(u16_at(&tail, pad), &mut dec).await?;

    let select = if provide & RC4 != 0 {
        RC4
    } else if provide & PLAIN != 0 && mode == EncryptionMode::Allow {
        PLAIN
    } else {
        return Err(bad("encryption: no common method"));
    };
    let mut reply = VC.to_vec();
    reply.extend_from_slice(&select.to_be_bytes());
    reply.extend_from_slice(&0u16.to_be_bytes()); // len(PadD)
    enc.apply(&mut reply);
    writer.write_all(&reply).await?;
    writer.flush().await?;

    let (enc, dec) = if select == RC4 {
        (Some(enc), Some(dec))
    } else {
        (None, None)
    };
    Ok((rd.finish(first, dec), finish_write(writer, enc)))
}

struct MseRead {
    inner: BoxAsyncReadVectored,
    /// Received during the handshake, already decrypted.
    ahead: Vec<u8>,
    pos: usize,
    cipher: Option<Rc4>,
}

impl MseRead {
    fn copy_ahead(&mut self, out: &mut [u8]) -> usize {
        let left = &self.ahead[self.pos..];
        let n = left.len().min(out.len());
        out[..n].copy_from_slice(&left[..n]);
        self.pos += n;
        if self.pos == self.ahead.len() {
            self.ahead = Vec::new();
            self.pos = 0;
        }
        n
    }
}

impl AsyncRead for MseRead {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if !this.ahead.is_empty() {
            let n = this.copy_ahead(buf.initialize_unfilled());
            buf.advance(n);
            return Poll::Ready(Ok(()));
        }
        let before = buf.filled().len();
        ready!(Pin::new(&mut this.inner).poll_read(cx, buf))?;
        if let Some(c) = this.cipher.as_mut() {
            c.apply(&mut buf.filled_mut()[before..]);
        }
        Poll::Ready(Ok(()))
    }
}

impl AsyncReadVectored for MseRead {
    fn poll_read_vectored(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        vec: &mut [IoSliceMut<'_>],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        if !this.ahead.is_empty() {
            let mut n = 0;
            for s in vec.iter_mut() {
                n += this.copy_ahead(s);
            }
            return Poll::Ready(Ok(n));
        }
        let n = ready!(Pin::new(&mut this.inner).poll_read_vectored(cx, vec))?;
        if let Some(c) = this.cipher.as_mut() {
            let mut left = n;
            for s in vec.iter_mut() {
                let k = left.min(s.len());
                c.apply(&mut s[..k]);
                left -= k;
            }
        }
        Poll::Ready(Ok(n))
    }
}

/// Encrypts a chunk, and reports it written only once all of it is with the
/// socket: the callers don't flush, so nothing may stay behind here. As with
/// any `AsyncWrite`, after `Pending` the caller must offer the same data again,
/// because the cipher has already moved past it. `write_all` does.
struct MseWrite {
    inner: BoxAsyncWrite,
    cipher: Rc4,
    pending: Vec<u8>,
    pos: usize,
}

const WRITE_CHUNK: usize = 32 * 1024;

impl AsyncWrite for MseWrite {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        data: &[u8],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        if data.is_empty() {
            return Poll::Ready(Ok(0));
        }
        if this.pending.is_empty() {
            this.pending
                .extend_from_slice(&data[..data.len().min(WRITE_CHUNK)]);
            this.cipher.apply(&mut this.pending);
        }
        while this.pos < this.pending.len() {
            let n = ready!(Pin::new(&mut this.inner).poll_write(cx, &this.pending[this.pos..]))?;
            if n == 0 {
                return Poll::Ready(Err(io::ErrorKind::WriteZero.into()));
            }
            this.pos += n;
        }
        let n = this.pending.len();
        this.pending.clear();
        this.pos = 0;
        Poll::Ready(Ok(n))
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_shutdown(cx)
    }
}
