//! Which proxy leads to which server.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::sync::{mpsc, Notify};

use crate::net::{Proxy, Route, Target};
use crate::request::Origin;
use crate::session::Event;

/// How long the caller gets to answer [`Event::RouteNeeded`]. It may have to
/// download and run a proxy script.
pub(crate) const ANSWER_TIMEOUT: Duration = Duration::from_secs(15);

/// What the caller said so far. Shared with the [`crate::session::Session`],
/// so an answer gets in whatever the engine is busy with.
#[derive(Default)]
pub(crate) struct Answers {
    known: Mutex<HashMap<Origin, Vec<Option<Proxy>>>>,
    changed: Notify,
}

impl Answers {
    pub fn set(&self, origin: Origin, proxies: Vec<Option<Proxy>>) {
        self.known.lock().unwrap().insert(origin, proxies);
        self.changed.notify_waiters();
    }
}

pub(crate) struct Routes {
    answers: Arc<Answers>,
    events: mpsc::UnboundedSender<Event>,
    /// The one route that holds for every server.
    all: Option<Origin>,
}

impl Routes {
    pub fn new(start: &Target, route: Route, answers: Arc<Answers>, events: mpsc::UnboundedSender<Event>) -> Self {
        let home = Origin::of(start);
        answers.set(home.clone(), if route.proxies.is_empty() { vec![None] } else { route.proxies });
        Routes { answers, events, all: (!route.per_origin).then_some(home) }
    }

    fn key(&self, t: &Target) -> Origin {
        self.all.clone().unwrap_or_else(|| Origin::of(t))
    }

    /// The ways to reach `t`, in the order to try them. Asks the caller if it
    /// hasn't said. Empty: it doesn't know either, or didn't answer.
    pub async fn to(&self, t: &Target) -> Vec<Option<Proxy>> {
        let key = self.key(t);
        let answer = async {
            let mut asked = false;
            loop {
                let changed = self.answers.changed.notified();
                tokio::pin!(changed);
                // Listening before looking, so an answer in between isn't missed.
                changed.as_mut().enable();
                if let Some(p) = self.answers.known.lock().unwrap().get(&key) {
                    return p.clone();
                }
                if !asked {
                    asked = true;
                    let _ = self.events.send(Event::RouteNeeded { origin: key.to_string() });
                }
                changed.await;
            }
        };
        tokio::time::timeout(ANSWER_TIMEOUT, answer).await.unwrap_or_default()
    }

    /// `t` was reached the way it says, so that comes first from now on.
    pub fn worked(&self, t: &Target) {
        if let Some(p) = self.answers.known.lock().unwrap().get_mut(&self.key(t)) {
            if let Some(i) = p.iter().position(|p| *p == t.proxy) {
                p[..=i].rotate_right(1);
            }
        }
    }

    /// A server of this download is reached through a proxy.
    pub fn any_proxy(&self) -> bool {
        self.answers.known.lock().unwrap().values().any(|p| matches!(p.first(), Some(Some(_))))
    }
}
