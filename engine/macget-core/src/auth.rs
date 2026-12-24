//! Answering a server or proxy that wants a password: Basic (RFC 7617) and
//! Digest (RFC 7616, and RFC 2069 for old servers).

use std::sync::{Arc, Mutex};

use hyper::header::HeaderValue;
use sha2::{Digest as _, Sha256};

use crate::request::Credential;

/// A user name and password, and how the other side wants them. Copies share
/// what it asked for, and count together how often its nonce was used.
#[derive(Debug, Clone)]
pub struct Login {
    credential: Credential,
    asked: Arc<Mutex<Option<Asked>>>,
}

impl PartialEq for Login {
    fn eq(&self, other: &Self) -> bool {
        self.credential == other.credential
    }
}

impl Eq for Login {}

#[derive(Debug, Clone)]
enum Asked {
    Basic,
    Digest(Digest),
}

/// What a 401 or 407 means.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    /// Send the request again: it is signed now, or with a fresh nonce.
    Retry,
    /// The user name or password is wrong.
    Refused,
    /// Only schemes this doesn't speak, such as NTLM.
    Unsupported,
}

impl Login {
    pub fn new(credential: Credential) -> Self {
        Login { credential, asked: Arc::default() }
    }

    pub fn credential(&self) -> &Credential {
        &self.credential
    }

    /// The same password towards the same server from another address. A nonce
    /// may be tied to the address that got it, so that isn't taken along.
    pub fn fork(&self) -> Self {
        let asked = self.asked.lock().unwrap().clone().filter(|a| matches!(a, Asked::Basic));
        Login { credential: self.credential.clone(), asked: Arc::new(Mutex::new(asked)) }
    }

    /// The header value for a request, once the other side said what it wants.
    pub fn sign(&self, method: &str, uri: &str) -> Option<HeaderValue> {
        match self.asked.lock().unwrap().as_mut()? {
            Asked::Basic => self.basic(),
            Asked::Digest(d) => {
                d.uses += 1;
                secret(&d.answer(&self.credential, method, uri, d.uses, &cnonce()))
            }
        }
    }

    pub fn basic(&self) -> Option<HeaderValue> {
        secret(&crate::request::basic(&self.credential.user, &self.credential.password))
    }

    /// Reads a refusal. `sent`: what [`Login::sign`] or [`Login::basic`] put on
    /// the request. `offers`: the values of the `...-Authenticate` headers.
    ///
    /// A password is only refused once: another try can lock an account.
    pub fn on_refused<'a>(&self, sent: Option<&HeaderValue>, offers: impl IntoIterator<Item = &'a str>) -> Verdict {
        let offers = Offers::read(offers);
        let mut asked = self.asked.lock().unwrap();
        let Some(new) = offers.digest else {
            return match sent {
                _ if !offers.basic => Verdict::Unsupported,
                None => {
                    *asked = Some(Asked::Basic);
                    Verdict::Retry
                }
                // Also after Digest: whoever sits in between could be asking.
                Some(_) => Verdict::Refused,
            };
        };
        let now = match &*asked {
            Some(Asked::Digest(d)) => Some(d.nonce.as_str()),
            _ => None,
        };
        let used = sent.and_then(|v| std::str::from_utf8(v.as_bytes()).ok()).and_then(|v| {
            challenges(v).into_iter().find(|c| c.scheme.eq_ignore_ascii_case("digest"))?.param("nonce").map(str::to_string)
        });
        match (&used, now) {
            // Another request got a fresh nonce meanwhile.
            (used, Some(now)) if used.as_deref() != Some(now) => return Verdict::Retry,
            (Some(_), _) if !new.stale => return Verdict::Refused,
            _ => {}
        }
        *asked = Some(Asked::Digest(new));
        Verdict::Retry
    }
}

/// Whether one of the `offers` is a scheme [`Login`] speaks.
pub fn is_supported<'a>(offers: impl IntoIterator<Item = &'a str>) -> bool {
    let offers = Offers::read(offers);
    offers.basic || offers.digest.is_some()
}

/// Marked, so [`crate::request::Policy`] can tell it from a header the caller
/// gave, and HTTP/2 keeps it out of its compression table.
fn secret(value: &str) -> Option<HeaderValue> {
    let mut v = HeaderValue::from_bytes(value.as_bytes()).ok()?;
    v.set_sensitive(true);
    Some(v)
}

struct Offers {
    /// Or nothing at all, which leaves only this to try.
    basic: bool,
    /// The strongest one.
    digest: Option<Digest>,
}

impl Offers {
    fn read<'a>(values: impl IntoIterator<Item = &'a str>) -> Self {
        let all: Vec<_> = values.into_iter().flat_map(challenges).collect();
        Offers {
            basic: all.is_empty() || all.iter().any(|c| c.scheme.eq_ignore_ascii_case("basic")),
            digest: all.iter().filter_map(Digest::read).max_by_key(|d| d.hash),
        }
    }
}

struct Challenge<'a> {
    scheme: &'a str,
    params: Vec<(&'a str, String)>,
}

impl Challenge<'_> {
    fn param(&self, name: &str) -> Option<&str> {
        self.params.iter().find(|(n, _)| n.eq_ignore_ascii_case(name)).map(|(_, v)| v.as_str())
    }
}

/// Splits `Digest realm="a, b", nonce="n", Basic realm="c"`. Commas separate
/// both the schemes and their parameters.
fn challenges(value: &str) -> Vec<Challenge<'_>> {
    let mut out: Vec<Challenge> = Vec::new();
    let (mut quoted, mut escaped) = (false, false);
    let items = value.split(|c| {
        match c {
            _ if escaped => escaped = false,
            '\\' if quoted => escaped = true,
            '"' => quoted = !quoted,
            ',' if !quoted => return true,
            _ => {}
        }
        false
    });
    for item in items.map(str::trim).filter(|i| !i.is_empty()) {
        let (word, rest) = item.split_at(item.find([' ', '\t', '=']).unwrap_or(item.len()));
        let rest = rest.trim_start();
        let param = if rest.starts_with('=') && !out.is_empty() {
            item
        } else {
            out.push(Challenge { scheme: word, params: Vec::new() });
            rest
        };
        if let (Some((name, v)), Some(c)) = (param.split_once('='), out.last_mut()) {
            c.params.push((name.trim(), unquote(v.trim())));
        }
    }
    out
}

fn unquote(v: &str) -> String {
    let Some(inner) = v.strip_prefix('"').and_then(|v| v.strip_suffix('"')) else { return v.to_string() };
    let mut out = String::with_capacity(inner.len());
    let mut chars = inner.chars();
    while let Some(c) = chars.next() {
        out.extend(if c == '\\' { chars.next() } else { Some(c) });
    }
    out
}

fn quote(v: &str) -> String {
    format!("\"{}\"", v.replace('\\', "\\\\").replace('"', "\\\""))
}

/// The stronger one is greater.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Hash {
    Md5,
    Sha256,
}

impl Hash {
    fn hex(self, text: &str) -> String {
        let hex = |bytes: &[u8]| bytes.iter().map(|b| format!("{b:02x}")).collect();
        match self {
            Hash::Md5 => hex(&md5::Md5::digest(text)),
            Hash::Sha256 => hex(&Sha256::digest(text)),
        }
    }
}

#[derive(Debug, Clone)]
struct Digest {
    realm: String,
    nonce: String,
    opaque: Option<String>,
    /// As the server wrote it, to be sent back.
    algorithm: Option<String>,
    hash: Hash,
    /// The `-sess` variants.
    session: bool,
    /// `qop=auth`. Without it: RFC 2069.
    qop: bool,
    /// The last answer was right but its nonce too old.
    stale: bool,
    uses: u32,
}

impl Digest {
    /// `None`: another scheme, or a variant this doesn't do.
    fn read(c: &Challenge) -> Option<Self> {
        if !c.scheme.eq_ignore_ascii_case("digest") {
            return None;
        }
        let algorithm = c.param("algorithm").map(str::to_string);
        let (hash, session) = match algorithm.as_deref().unwrap_or("MD5").to_ascii_uppercase().as_str() {
            "MD5" => (Hash::Md5, false),
            "MD5-SESS" => (Hash::Md5, true),
            "SHA-256" => (Hash::Sha256, false),
            "SHA-256-SESS" => (Hash::Sha256, true),
            _ => return None,
        };
        let qop = c.param("qop").map(|q| q.split(',').any(|q| q.trim().eq_ignore_ascii_case("auth")));
        if qop == Some(false) {
            return None; // Only `auth-int`, which signs the body as well.
        }
        Some(Digest {
            realm: c.param("realm")?.to_string(),
            nonce: c.param("nonce")?.to_string(),
            opaque: c.param("opaque").map(str::to_string),
            algorithm,
            hash,
            session,
            qop: qop.is_some(),
            stale: c.param("stale").is_some_and(|s| s.eq_ignore_ascii_case("true")),
            uses: 0,
        })
    }

    fn answer(&self, who: &Credential, method: &str, uri: &str, uses: u32, cnonce: &str) -> String {
        let Digest { realm, nonce, .. } = self;
        let h = |text: String| self.hash.hex(&text);
        let mut a1 = h(format!("{}:{realm}:{}", who.user, who.password));
        if self.session {
            a1 = h(format!("{a1}:{nonce}:{cnonce}"));
        }
        let a2 = h(format!("{method}:{uri}"));
        let response = if self.qop { h(format!("{a1}:{nonce}:{uses:08x}:{cnonce}:auth:{a2}")) } else { h(format!("{a1}:{nonce}:{a2}")) };
        let mut out = format!(
            "Digest username={}, realm={}, nonce={}, uri={}, response=\"{response}\"",
            quote(&who.user),
            quote(realm),
            quote(nonce),
            quote(uri)
        );
        if let Some(a) = &self.algorithm {
            out += &format!(", algorithm={a}");
        }
        if let Some(o) = &self.opaque {
            out += &format!(", opaque={}", quote(o));
        }
        if self.qop {
            out += &format!(", qop=auth, nc={uses:08x}");
        }
        if self.qop || self.session {
            out += &format!(", cnonce=\"{cnonce}\"");
        }
        out
    }
}

/// A value the server can't foresee.
fn cnonce() -> String {
    let mut bytes = [0u8; 16];
    // Without randomness the answer is still right, only easier to replay.
    let _ = getrandom::getrandom(&mut bytes);
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn login(user: &str, password: &str) -> Login {
        Login::new(Credential { user: user.into(), password: password.into() })
    }

    fn digest(challenge: &str) -> Digest {
        Digest::read(&challenges(challenge)[0]).unwrap()
    }

    /// The examples of RFC 7616, section 3.9.1.
    #[test]
    fn answers_like_rfc_7616() {
        let who = Credential { user: "Mufasa".into(), password: "Circle of Life".into() };
        for (algorithm, response) in [
            ("MD5", "8ca523f5e9506fed4657c9700eebdbec"),
            ("SHA-256", "753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1"),
        ] {
            let d = digest(&format!(
                "Digest realm=\"http-auth@example.org\", qop=\"auth, auth-int\", algorithm={algorithm}, nonce=\"7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v\", opaque=\"FQhe/qaU925kfnzjCev0ciny7QMkPqMAFRtzCUYo5tdS\""
            ));
            let a = d.answer(&who, "GET", "/dir/index.html", 1, "f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ");
            for part in [
                format!("response=\"{response}\""),
                format!("algorithm={algorithm},"),
                "qop=auth, nc=00000001, cnonce=\"f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ\"".into(),
                "opaque=\"FQhe/qaU925kfnzjCev0ciny7QMkPqMAFRtzCUYo5tdS\"".into(),
            ] {
                assert!(a.contains(&part), "{part} in {a}");
            }
        }
    }

    #[test]
    fn without_qop_the_old_form_is_used() {
        let who = Credential { user: "Mufasa".into(), password: "Circle Of Life".into() };
        let a = digest("Digest realm=\"testrealm@host.com\", nonce=\"dcd98b7102dd2f0e8b11d0f600bfb0c093\"").answer(&who, "GET", "/dir/index.html", 1, "c");
        assert!(a.contains("response=\"670fd8c2df070c60b045671b8b24ff02\""), "{a}");
        assert!(!a.contains("cnonce") && !a.contains("nc=") && !a.contains("algorithm"), "{a}");
    }

    #[test]
    fn reads_several_challenges_from_one_header() {
        let all = challenges("Negotiate, NTLM abc==, Digest realm=\"a, \\\"b\\\"\", nonce = \"n\",qop=auth, Basic realm=\"c\"");
        assert_eq!(all.iter().map(|c| c.scheme).collect::<Vec<_>>(), ["Negotiate", "NTLM", "Digest", "Basic"]);
        assert_eq!((all[2].param("Realm"), all[2].param("nonce"), all[2].param("qop")), (Some("a, \"b\""), Some("n"), Some("auth")));
        assert_eq!(quote("a \"b\" \\"), "\"a \\\"b\\\" \\\\\"");
        for odd in ["", ",", "=", "\"", "Digest", "Digest =", "Digest realm=\"x", "a=b"] {
            challenges(odd);
            assert!(Offers::read([odd]).digest.is_none(), "{odd}");
        }
    }

    #[test]
    fn picks_the_strongest_scheme_and_does_not_fall_back() {
        let l = login("u", "p");
        assert_eq!(l.sign("GET", "/"), None);
        let offers = ["Basic realm=\"r\"", "Digest realm=\"r\", nonce=\"n\", algorithm=MD5", "Digest realm=\"r\", nonce=\"n\", algorithm=SHA-256", "Digest realm=\"r\", nonce=\"n\", algorithm=SHA-512-256"];
        assert_eq!(l.on_refused(None, offers), Verdict::Retry);
        let sent = l.sign("GET", "/").unwrap();
        assert!(sent.to_str().unwrap().contains("algorithm=SHA-256"));
        assert_eq!(l.on_refused(Some(&sent), offers), Verdict::Refused);
        // Someone in between who wants the password itself.
        assert_eq!(l.on_refused(Some(&sent), ["Basic realm=\"r\""]), Verdict::Refused);
        for unknown in ["NTLM", "Digest realm=\"r\", nonce=\"n\", qop=\"auth-int\"", "Digest realm=\"r\", nonce=\"n\", algorithm=X"] {
            assert_eq!(login("u", "p").on_refused(None, [unknown]), Verdict::Unsupported, "{unknown}");
        }
    }

    #[test]
    fn a_stale_nonce_is_replaced_once_for_everyone() {
        let l = login("u", "p");
        let ask = |n: &str, stale: bool| format!("Digest realm=\"r\", nonce=\"{n}\", qop=\"auth\", stale={stale}");
        assert_eq!(l.on_refused(None, [ask("1", false).as_str()]), Verdict::Retry);
        let (a, b) = (l.sign("GET", "/").unwrap(), l.clone().sign("GET", "/").unwrap());
        assert!(a.to_str().unwrap().contains("nc=00000001") && b.to_str().unwrap().contains("nc=00000002"));
        assert_eq!(l.on_refused(Some(&a), [ask("2", true).as_str()]), Verdict::Retry);
        // The second one hears a nonce of its own; the first stays in use.
        assert_eq!(l.on_refused(Some(&b), [ask("3", true).as_str()]), Verdict::Retry);
        assert!(l.sign("GET", "/").unwrap().to_str().unwrap().contains("nonce=\"2\""));
        assert_eq!(l.fork().sign("GET", "/"), None);
    }

    #[test]
    fn debug_shows_no_password() {
        let l = login("u", "hunter2");
        l.on_refused(None, ["Basic"]);
        assert!(!format!("{l:?} {:?}", l.sign("GET", "/")).contains("hunter2"));
        assert!(!format!("{:?}", l.sign("GET", "/")).contains("dTpodW50ZXIy"));
    }
}
