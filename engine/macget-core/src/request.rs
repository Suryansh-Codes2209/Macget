//! What goes on every request of one download: the caller's headers, the
//! user agent, the sign-in and cookies, and the rules for when they
//! may cross to another origin. Mirrors the Swift pinned transport's rules
//! (`ChunkWorker.swift`): `Authorization` and `Cookie` go only to the origin
//! the download started at, and https never downgrades to http.
//!
//! Nothing here logs a header value.

use std::sync::Mutex;

use hyper::header::{self, HeaderMap, HeaderName, HeaderValue};

use crate::auth::{self, Login, Verdict};
use crate::net::Target;

/// A user name and password. `Debug` never prints the password.
#[derive(Clone, PartialEq, Eq)]
pub struct Credential {
    pub user: String,
    pub password: String,
}

impl std::fmt::Debug for Credential {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Credential").field("user", &self.user).field("password", &"<redacted>").finish()
    }
}

/// Request headers from the caller, e.g. captured from the browser.
/// `Debug` prints names only.
#[derive(Clone, Default, PartialEq, Eq)]
pub struct Headers(pub Vec<(String, String)>);

impl std::fmt::Debug for Headers {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_list().entries(self.0.iter().map(|(n, _)| n)).finish()
    }
}

/// scheme + host + port.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Origin {
    tls: bool,
    host: String,
    port: u16,
}

impl Origin {
    pub fn of(t: &Target) -> Self {
        Origin { tls: t.tls, host: t.host.to_ascii_lowercase(), port: t.port }
    }
}

/// `https://host:port`, the port always there.
impl std::fmt::Display for Origin {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let scheme = if self.tls { "https" } else { "http" };
        if self.host.contains(':') {
            write!(f, "{scheme}://[{}]:{}", self.host, self.port)
        } else {
            write!(f, "{scheme}://{}:{}", self.host, self.port)
        }
    }
}

/// Headers the engine sets itself, or that would break ranged transfers
/// (`Accept-Encoding`: a compressed body has no stable byte offsets).
fn reserved(name: &HeaderName) -> bool {
    use header::*;
    [HOST, RANGE, IF_RANGE, CONNECTION, CONTENT_LENGTH, TRANSFER_ENCODING, TE, UPGRADE, ACCEPT_ENCODING, PROXY_AUTHORIZATION, EXPECT]
        .contains(name)
        || name.as_str() == "keep-alive"
        || name.as_str() == "proxy-connection"
}

/// What a 401 means for this download.
#[derive(Debug, PartialEq, Eq)]
pub enum Challenge {
    /// We hold a password it hasn't refused yet: send the request again, signed.
    Retry,
    /// Ask the user for (other) credentials.
    AuthRequired,
    /// A scheme the engine doesn't speak (NTLM, ...).
    Unsupported,
}

#[derive(Debug, Clone)]
struct Cookie {
    name: String,
    value: String,
    domain: String,
    host_only: bool,
    secure: bool,
}

/// One download's cookies, in memory only. Paths are not tracked: every
/// cookie goes to every path of its domain, which only ever widens what a
/// download's own redirect chain set.
#[derive(Debug, Clone, Default)]
struct Jar(Vec<Cookie>);

impl Jar {
    fn store(&mut self, t: &Target, set_cookie: &str) {
        let host = t.host.to_ascii_lowercase();
        let mut parts = set_cookie.split(';');
        let Some((name, value)) = parts.next().and_then(|nv| nv.split_once('=')) else { return };
        let (name, value) = (name.trim().to_string(), value.trim().to_string());
        if name.is_empty() {
            return;
        }
        let (mut domain, mut host_only, mut secure, mut delete) = (host.clone(), true, false, false);
        for attr in parts {
            let (k, v) = attr.split_once('=').map(|(k, v)| (k.trim(), v.trim())).unwrap_or((attr.trim(), ""));
            match k.to_ascii_lowercase().as_str() {
                "domain" => {
                    let d = v.trim_start_matches('.').to_ascii_lowercase();
                    // A host may only set cookies for itself or a parent domain.
                    if d.is_empty() || !(host == d || host.ends_with(&format!(".{d}"))) {
                        return;
                    }
                    domain = d;
                    host_only = false;
                }
                "secure" => secure = true,
                "max-age" => delete = v.parse::<i64>().map(|n| n <= 0).unwrap_or(false),
                _ => {}
            }
        }
        self.0.retain(|c| !(c.name == name && c.domain == domain && c.host_only == host_only));
        if !delete {
            self.0.push(Cookie { name, value, domain, host_only, secure });
        }
    }

    fn header_for(&self, t: &Target) -> Option<String> {
        let host = t.host.to_ascii_lowercase();
        let v: Vec<String> = self
            .0
            .iter()
            .filter(|c| !c.secure || t.tls)
            .filter(|c| if c.host_only { host == c.domain } else { host == c.domain || host.ends_with(&format!(".{}", c.domain)) })
            .map(|c| format!("{}={}", c.name, c.value))
            .collect();
        (!v.is_empty()).then(|| v.join("; "))
    }
}

/// The request policy of one download, shared by the probe and every worker.
#[derive(Debug)]
pub struct Policy {
    user_agent: String,
    headers: Vec<(HeaderName, HeaderValue)>,
    login: Option<Login>,
    /// Where `Authorization` and the caller's `Cookie` may go.
    home: Origin,
    jar: Mutex<Jar>,
}

impl Policy {
    /// Invalid header names or values are dropped, as are [`reserved`] ones.
    pub fn new(home: &Target, user_agent: &str, headers: &Headers, credential: Option<Credential>) -> Self {
        let mut user_agent = user_agent.to_string();
        let mut list = Vec::new();
        for (n, v) in &headers.0 {
            let (Ok(name), Ok(value)) = (HeaderName::from_bytes(n.trim().as_bytes()), HeaderValue::from_str(v.trim())) else { continue };
            if reserved(&name) {
                continue;
            }
            if name == header::USER_AGENT {
                user_agent = v.trim().to_string();
                continue;
            }
            list.push((name, value));
        }
        Policy { user_agent, headers: list, login: credential.map(Login::new), home: Origin::of(home), jar: Mutex::default() }
    }

    /// The same policy with cookies of its own from here on. An extra link has
    /// another address, and a server may tie the cookies it sets to that.
    pub fn fork(&self) -> Policy {
        Policy {
            user_agent: self.user_agent.clone(),
            headers: self.headers.clone(),
            login: self.login.as_ref().map(Login::fork),
            home: self.home.clone(),
            jar: Mutex::new(self.jar.lock().unwrap().clone()),
        }
    }

    /// Adds every policy header for a request to `t`.
    pub fn apply(&self, mut rb: hyper::http::request::Builder, t: &Target) -> hyper::http::request::Builder {
        let home = Origin::of(t) == self.home;
        rb = rb.header(header::USER_AGENT, self.user_agent.as_str()).header(header::ACCEPT, "*/*");
        let captured = self.headers.iter().any(|(n, _)| *n == header::AUTHORIZATION);
        let signed = self.login.as_ref().filter(|_| home).and_then(|login| {
            let method = rb.method_ref().map_or("GET", |m| m.as_str()).to_string();
            // Before the server asked, only over TLS, where nobody else sees it.
            login.sign(&method, &t.path_and_query()).or_else(|| login.basic().filter(|_| t.tls && !captured))
        });
        let mut cookie: Option<String> = None;
        for (n, v) in &self.headers {
            if *n == header::AUTHORIZATION && (!home || signed.is_some()) {
                continue;
            }
            if *n == header::COOKIE {
                if home {
                    cookie = v.to_str().ok().map(str::to_string);
                }
                continue;
            }
            rb = rb.header(n, v);
        }
        if let Some(jar) = self.jar.lock().unwrap().header_for(t) {
            cookie = Some(match cookie {
                Some(c) => format!("{c}; {jar}"),
                None => jar,
            });
        }
        if let Some(c) = cookie {
            rb = rb.header(header::COOKIE, c);
        }
        if let Some(a) = signed {
            rb = rb.header(header::AUTHORIZATION, a);
        }
        rb
    }

    /// Remembers a response's `Set-Cookie`s.
    pub fn store_cookies(&self, t: &Target, h: &HeaderMap) {
        let mut jar = self.jar.lock().unwrap();
        for v in h.get_all(header::SET_COOKIE) {
            if let Ok(s) = v.to_str() {
                jar.store(t, s);
            }
        }
    }

    /// Decides what a 401 from `t` means. `sent`: the request's `Authorization`.
    pub fn on_unauthorized(&self, t: &Target, sent: Option<&HeaderValue>, h: &HeaderMap) -> Challenge {
        let offers = h.get_all(header::WWW_AUTHENTICATE).iter().filter_map(|v| v.to_str().ok());
        match &self.login {
            Some(login) if Origin::of(t) == self.home => match login.on_refused(sent.filter(|v| v.is_sensitive()), offers) {
                Verdict::Retry => Challenge::Retry,
                Verdict::Refused => Challenge::AuthRequired,
                Verdict::Unsupported => Challenge::Unsupported,
            },
            _ if auth::is_supported(offers) => Challenge::AuthRequired,
            _ => Challenge::Unsupported,
        }
    }
}

/// Where a redirect's `Location` points, resolved against `from`.
pub fn redirect_target(from: &Target, location: &str) -> anyhow::Result<Target> {
    let loc = location.trim();
    let abs = if loc.starts_with("http://") || loc.starts_with("https://") {
        loc.to_string()
    } else if let Some(rest) = loc.strip_prefix("//") {
        format!("{}://{rest}", if from.tls { "https" } else { "http" })
    } else {
        let scheme = if from.tls { "https" } else { "http" };
        let path = if loc.starts_with('/') {
            loc.to_string()
        } else {
            let base = from.uri.path();
            let dir = &base[..base.rfind('/').map_or(0, |i| i + 1)];
            format!("{}{loc}", if dir.is_empty() { "/" } else { dir })
        };
        format!("{scheme}://{}{path}", from.authority())
    };
    Ok(Target::parse(&abs)?.via(from.proxy.clone()))
}

/// `Basic <base64(user:password)>`.
pub fn basic(user: &str, password: &str) -> String {
    const A: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let input = format!("{user}:{password}");
    let mut out = String::from("Basic ");
    for c in input.as_bytes().chunks(3) {
        let n = (c[0] as u32) << 16 | (*c.get(1).unwrap_or(&0) as u32) << 8 | *c.get(2).unwrap_or(&0) as u32;
        for i in 0..4 {
            if i <= c.len() {
                out.push(A[(n >> (18 - 6 * i) & 63) as usize] as char);
            } else {
                out.push('=');
            }
        }
    }
    out
}

/// Whether a connect error is a rejected server certificate.
pub fn is_certificate_error(e: &anyhow::Error) -> bool {
    e.chain().any(|c| {
        let r = c.downcast_ref::<rustls::Error>().or_else(|| {
            c.downcast_ref::<std::io::Error>().and_then(|io| io.get_ref()).and_then(|inner| inner.downcast_ref::<rustls::Error>())
        });
        matches!(r, Some(rustls::Error::InvalidCertificate(_)))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn t(u: &str) -> Target {
        Target::parse(u).unwrap()
    }

    fn headers_of(p: &Policy, target: &Target) -> HeaderMap {
        p.apply(hyper::Request::builder().uri("/"), target).body(()).unwrap().headers().clone()
    }

    #[test]
    fn basic_encodes_like_rfc_7617() {
        assert_eq!(basic("Aladdin", "open sesame"), "Basic QWxhZGRpbjpvcGVuIHNlc2FtZQ==");
        assert_eq!(basic("user", "pass"), "Basic dXNlcjpwYXNz");
        assert_eq!(basic("a", ""), "Basic YTo=");
    }

    #[test]
    fn redirects_resolve_absolute_scheme_relative_and_relative() {
        let from = t("https://a.example/dir/file.bin?x=1");
        assert_eq!(redirect_target(&from, "http://b.example/z").unwrap().absolute(), "http://b.example/z");
        assert_eq!(redirect_target(&from, "//c.example/y").unwrap().absolute(), "https://c.example/y");
        assert_eq!(redirect_target(&from, "/root?q").unwrap().absolute(), "https://a.example/root?q");
        assert_eq!(redirect_target(&from, "other.bin").unwrap().absolute(), "https://a.example/dir/other.bin");
    }

    #[test]
    fn secrets_stay_on_the_home_origin() {
        let home = t("https://a.example/f");
        let headers = Headers(vec![("Cookie".into(), "sid=1".into()), ("Referer".into(), "https://a.example/".into()), ("Authorization".into(), "Bearer x".into())]);
        let p = Policy::new(&home, "ua", &headers, Some(Credential { user: "u".into(), password: "p".into() }));
        let h = headers_of(&p, &home);
        assert_eq!(h[header::COOKIE], "sid=1");
        assert!(h.get(header::AUTHORIZATION).is_some());
        for other in ["https://b.example/f", "https://a.example:8443/f", "http://a.example/f"] {
            let h = headers_of(&p, &t(other));
            assert!(h.get(header::COOKIE).is_none(), "{other}");
            assert!(h.get(header::AUTHORIZATION).is_none(), "{other}");
            assert_eq!(h[header::REFERER], "https://a.example/", "{other}");
        }
    }

    #[test]
    fn reserved_headers_are_dropped_and_user_agent_wins() {
        let home = t("https://a.example/f");
        let headers = Headers(vec![("Range".into(), "bytes=0-".into()), ("Accept-Encoding".into(), "gzip".into()), ("User-Agent".into(), "Browser/1".into())]);
        let h = headers_of(&Policy::new(&home, "ua", &headers, None), &home);
        assert!(h.get(header::RANGE).is_none() && h.get(header::ACCEPT_ENCODING).is_none());
        assert_eq!(h[header::USER_AGENT], "Browser/1");
    }

    #[test]
    fn basic_over_http_only_after_a_challenge() {
        let home = t("http://a.example/f");
        let p = Policy::new(&home, "ua", &Headers::default(), Some(Credential { user: "u".into(), password: "p".into() }));
        assert!(headers_of(&p, &home).get(header::AUTHORIZATION).is_none());
        let mut challenge = HeaderMap::new();
        challenge.insert(header::WWW_AUTHENTICATE, HeaderValue::from_static("Basic realm=\"x\""));
        assert_eq!(p.on_unauthorized(&home, None, &challenge), Challenge::Retry);
        let sent = headers_of(&p, &home).remove(header::AUTHORIZATION);
        assert!(sent.is_some());
        // A second 401 means the credential is wrong.
        assert_eq!(p.on_unauthorized(&home, sent.as_ref(), &challenge), Challenge::AuthRequired);
    }

    /// Digest replaces the Basic sent on the off chance, and stays at home.
    #[test]
    fn digest_over_https() {
        let home = t("https://a.example/f?q");
        let p = Policy::new(&home, "ua", &Headers::default(), Some(Credential { user: "u".into(), password: "p".into() }));
        let sent = headers_of(&p, &home).remove(header::AUTHORIZATION).unwrap();
        assert!(sent.as_bytes().starts_with(b"Basic "));
        let mut asks = HeaderMap::new();
        asks.insert(header::WWW_AUTHENTICATE, HeaderValue::from_static("Digest realm=\"x\", nonce=\"n\""));
        assert_eq!(p.on_unauthorized(&home, Some(&sent), &asks), Challenge::Retry);
        let sent = headers_of(&p, &home).remove(header::AUTHORIZATION).unwrap();
        assert!(sent.to_str().unwrap().contains("uri=\"/f?q\""), "{sent:?}");
        assert_eq!(p.on_unauthorized(&home, Some(&sent), &asks), Challenge::AuthRequired);
        let other = t("https://b.example/f");
        assert!(headers_of(&p, &other).get(header::AUTHORIZATION).is_none());
        assert_eq!(p.on_unauthorized(&other, None, &asks), Challenge::AuthRequired);
    }

    /// A header captured in the browser goes first; the password takes over
    /// when the server refuses it.
    #[test]
    fn a_captured_authorization_is_tried_before_the_password() {
        let home = t("https://a.example/f");
        let headers = Headers(vec![("Authorization".into(), "Basic eDp5".into())]);
        let p = Policy::new(&home, "ua", &headers, Some(Credential { user: "u".into(), password: "p".into() }));
        let sent = headers_of(&p, &home).remove(header::AUTHORIZATION).unwrap();
        assert_eq!(sent, "Basic eDp5");
        assert_eq!(p.on_unauthorized(&home, Some(&sent), &HeaderMap::new()), Challenge::Retry);
        let h = headers_of(&p, &home);
        assert_eq!(h.get_all(header::AUTHORIZATION).iter().collect::<Vec<_>>(), [&basic("u", "p")]);
    }

    #[test]
    fn jar_scopes_cookies_by_domain_and_secure() {
        let mut jar = Jar::default();
        let a = t("https://cdn.a.example/f");
        jar.store(&a, "host=1; Path=/; HttpOnly");
        jar.store(&a, "wide=2; Domain=.a.example");
        jar.store(&a, "sec=3; Secure");
        jar.store(&a, "evil=4; Domain=b.example");
        assert_eq!(jar.header_for(&a).as_deref(), Some("host=1; wide=2; sec=3"));
        assert_eq!(jar.header_for(&t("https://www.a.example/")).as_deref(), Some("wide=2"));
        assert_eq!(jar.header_for(&t("http://cdn.a.example/")).as_deref(), Some("host=1; wide=2"));
        assert_eq!(jar.header_for(&t("https://b.example/")), None);
        jar.store(&a, "host=gone; Max-Age=0");
        assert_eq!(jar.header_for(&a).as_deref(), Some("wide=2; sec=3"));
    }

    #[test]
    fn certificate_errors_are_recognised_through_io_errors() {
        let tls = rustls::Error::InvalidCertificate(rustls::CertificateError::UnknownIssuer);
        let e = anyhow::Error::new(std::io::Error::new(std::io::ErrorKind::InvalidData, tls)).context("connect");
        assert!(is_certificate_error(&e));
        assert!(!is_certificate_error(&anyhow::anyhow!("connection refused")));
    }

    #[test]
    fn debug_never_shows_secrets() {
        let c = Credential { user: "u".into(), password: "hunter2".into() };
        let h = Headers(vec![("Cookie".into(), "sid=secret".into())]);
        let s = format!("{c:?} {h:?}");
        assert!(!s.contains("hunter2") && !s.contains("secret"), "{s}");
    }
}
