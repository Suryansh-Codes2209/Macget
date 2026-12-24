//! One torrent, from its link or file to the end of seeding.

use std::{
    collections::HashSet,
    net::SocketAddr,
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};

use librqbit::{
    torrent_from_bytes, AddTorrent, AddTorrentOptions, AddTorrentResponse, Magnet, ManagedTorrent,
    ManagedTorrentState, TorrentStats, TorrentStatsState,
};
use tokio::sync::{mpsc, watch};

use crate::{saved, Torrents};

#[derive(Clone, Debug, PartialEq)]
pub enum Source {
    Magnet(String),
    /// The contents of a `.torrent` file, or `Metadata::torrent` from an earlier run.
    File(Vec<u8>),
}

#[derive(Clone, Debug, PartialEq)]
pub struct Spec {
    pub source: Source,
    /// Where the file goes, or the folder that holds the files.
    pub folder: PathBuf,
    /// Numbers of the files to download, from 1. `None`: all.
    pub files: Option<Vec<usize>>,
    /// The data in `folder` is ours. Without it, a file that is already there
    /// fails the torrent instead of being written over.
    pub resume: bool,
    /// On a resume, read everything on disk again.
    pub verify: bool,
    /// Added to the torrent's own, but never to a private torrent.
    pub public_trackers: Vec<String>,
    pub max_peers: Option<usize>,
    /// Stop seeding once this many times the size was uploaded. `None`: no limit.
    pub seed_ratio: Option<f64>,
    /// Stop seeding after this long. `None`: no limit. The first limit reached counts.
    pub seed_time: Option<Duration>,
    /// Uploaded by earlier runs.
    pub uploaded: u64,
    /// Peers to try besides those that trackers and the DHT name.
    pub peers: Vec<SocketAddr>,
}

impl Spec {
    pub fn new(source: Source, folder: PathBuf) -> Self {
        Self {
            source,
            folder,
            files: None,
            resume: false,
            verify: false,
            public_trackers: vec![],
            max_peers: None,
            seed_ratio: None,
            seed_time: None,
            uploaded: 0,
            peers: vec![],
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Command {
    /// Numbers of the files to download, from 1.
    SetFiles(Vec<usize>),
    /// Pause, or stop seeding. Ends with `Event::Stopped`.
    Stop,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct File {
    /// From 1, in the torrent's order. Padding is left out but keeps its number.
    pub index: usize,
    pub path: PathBuf,
    pub length: u64,
    pub selected: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Metadata {
    pub name: String,
    pub info_hash: String,
    pub total: u64,
    pub private: bool,
    pub files: Vec<File>,
    /// A `.torrent` to start from next time, so a magnet isn't looked up twice.
    pub torrent: Vec<u8>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    /// Reading what is on disk; `bytes` is how far it got.
    Checking,
    Downloading,
    /// Everything is here; uploading until a limit is reached.
    Seeding,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Progress {
    pub state: State,
    pub bytes: u64,
    /// Of the chosen files.
    pub total: u64,
    /// Including earlier runs.
    pub uploaded: u64,
    /// Bytes per second.
    pub download_speed: u64,
    pub upload_speed: u64,
    pub peers: u32,
    /// Of `peers`, those that have everything.
    pub seeders: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FailureKind {
    /// Not a magnet link or torrent file we can read.
    BadTorrent,
    /// No tracker, DHT or peer to ask about a magnet link.
    NoSources,
    /// The same torrent is already running.
    Duplicate,
    /// A file that isn't ours is in the way.
    FileExists,
    Disk,
    Internal,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Event {
    /// Asking peers what a magnet link contains.
    Resolving,
    Metadata(Metadata),
    /// Every 250 ms. The first one means the files in the folder are this
    /// torrent's: before it, a failure left them alone, and a resume would not be safe.
    Progress(Progress),
    /// Downloaded, and a seeding limit was reached.
    Done { uploaded: u64 },
    /// `Command::Stop`. What was downloaded stays, for a resume.
    Stopped { uploaded: u64 },
    Failed { kind: FailureKind, message: String },
}

impl Event {
    pub fn is_terminal(&self) -> bool {
        matches!(self, Event::Done { .. } | Event::Stopped { .. } | Event::Failed { .. })
    }
}

/// A running torrent. Dropping it stops it.
pub struct Torrent {
    commands: mpsc::UnboundedSender<Command>,
    events: mpsc::UnboundedReceiver<Event>,
}

impl Torrent {
    /// `None` after the terminal event.
    pub async fn next_event(&mut self) -> Option<Event> {
        self.events.recv().await
    }

    /// For sending commands from elsewhere.
    pub fn commands(&self) -> mpsc::UnboundedSender<Command> {
        self.commands.clone()
    }

    pub fn send(&self, c: Command) {
        let _ = self.commands.send(c);
    }

    pub fn stop(&self) {
        self.send(Command::Stop);
    }
}

type Failure = (FailureKind, String);

pub(crate) fn start(engine: Arc<Torrents>, spec: Spec) -> Torrent {
    let (commands, rx) = mpsc::unbounded_channel();
    let (tx, events) = mpsc::unbounded_channel();
    // Held until the end: `Torrents::close` waits for it.
    let close = engine.close.subscribe();
    tokio::spawn(async move {
        let run = Run { engine, spec, events: tx.clone(), commands: rx, close: close.clone() };
        // In a task of its own, so that a crash is an event too.
        let end = tokio::spawn(run.run()).await.unwrap_or_else(|e| {
            Err((FailureKind::Internal, format!("the torrent engine crashed: {e}")))
        });
        let _ = tx.send(end.unwrap_or_else(|(kind, message)| Event::Failed { kind, message }));
        drop(close);
    });
    Torrent { commands, events }
}

struct Run {
    engine: Arc<Torrents>,
    spec: Spec,
    events: mpsc::UnboundedSender<Event>,
    commands: mpsc::UnboundedReceiver<Command>,
    close: watch::Receiver<bool>,
}

/// The torrent as it will be added.
struct Plan {
    metadata: Metadata,
    output_folder: PathBuf,
    /// All files, padding too, in order.
    paths: Vec<PathBuf>,
    /// From 0.
    only_files: Option<Vec<usize>>,
    peers: Vec<SocketAddr>,
}

impl Run {
    /// The next command. Closing the engine, or dropping the `Torrent`, is a stop.
    async fn command(&mut self) -> Command {
        tokio::select! {
            c = self.commands.recv() => c.unwrap_or(Command::Stop),
            _ = self.close.wait_for(|c| *c) => Command::Stop,
        }
    }

    fn emit(&self, e: Event) {
        let _ = self.events.send(e);
    }

    async fn run(mut self) -> Result<Event, Failure> {
        let stopped = Event::Stopped { uploaded: self.spec.uploaded };
        let (torrent, peers) = match self.spec.source.clone() {
            Source::File(b) => (b, self.spec.peers.clone()),
            Source::Magnet(m) => match self.resolve(&m).await? {
                Some(r) => r,
                None => return Ok(stopped),
            },
        };
        let plan = plan(&self.spec, torrent, peers)?;
        self.emit(Event::Metadata(plan.metadata.clone()));
        let handle = self.add(&plan).await?;
        // Always one: it says that what is in the folder is ours from here on.
        self.emit(Event::Progress(progress(&handle.stats(), self.spec.uploaded)));
        let end = self.watch(&handle).await;
        // Resumable, unless there is nothing left to download.
        self.release(&plan, &handle, !matches!(end, Ok(Event::Done { .. }))).await;
        end
    }

    /// Gets a magnet's details from its peers, for as long as that takes.
    /// `None`: stopped.
    async fn resolve(&mut self, link: &str) -> Result<Option<(Vec<u8>, Vec<SocketAddr>)>, Failure> {
        let bad = |e: anyhow::Error| (FailureKind::BadTorrent, format!("{e:#}"));
        let magnet = Magnet::parse(link).map_err(bad)?;
        if magnet.as_id20().is_none() {
            return Err((FailureKind::BadTorrent, "this link is for BitTorrent v2 only".into()));
        }
        // Whether it is private can't be known yet, and finding out needs peers.
        let mut url = url::Url::parse(link).map_err(|e| bad(e.into()))?;
        url.query_pairs_mut()
            .extend_pairs(self.spec.public_trackers.iter().map(|t| ("tr", t)));
        if !self.engine.options.dht
            && magnet.trackers.is_empty()
            && self.spec.public_trackers.is_empty()
            && self.spec.peers.is_empty()
        {
            return Err((FailureKind::NoSources, "nobody to ask about this link".into()));
        }
        self.emit(Event::Resolving);
        let session = self.engine.session.clone();
        let peers = self.spec.peers.clone();
        let look_up = async {
            loop {
                let options = AddTorrentOptions {
                    list_only: true,
                    initial_peers: Some(peers.clone()),
                    ..Default::default()
                };
                let add = AddTorrent::from_url(url.to_string());
                match session.add_torrent(add, Some(options)).await {
                    Ok(AddTorrentResponse::ListOnly(l)) => return l,
                    // Known peers that all failed: they may be back later.
                    _ => tokio::time::sleep(Duration::from_secs(5)).await,
                }
            }
        };
        tokio::pin!(look_up);
        let found = loop {
            tokio::select! {
                l = &mut look_up => break l,
                c = async {
                    tokio::select! {
                        c = self.commands.recv() => c.unwrap_or(Command::Stop),
                        _ = self.close.wait_for(|c| *c) => Command::Stop,
                    }
                } => match c {
                    Command::Stop => return Ok(None),
                    Command::SetFiles(f) => self.spec.files = Some(f),
                },
            }
        };
        if self.spec.files.is_none() {
            self.spec.files = found.only_files.map(|f| f.iter().map(|i| i + 1).collect());
        }
        let info = torrent_from_bytes(&found.torrent_bytes).map_err(|e| bad(e.into()))?;
        // Strangers may have named these peers: a private torrent only uses its tracker's.
        let private = info.info.data.private;
        let peers = if private { self.spec.peers.clone() } else { found.seen_peers };
        // With the link's own trackers only, not the ones added above.
        Ok(Some((torrent_file(info.info.raw_bytes.as_ref(), &magnet.trackers), peers)))
    }

    async fn add(&self, plan: &Plan) -> Result<Arc<ManagedTorrent>, Failure> {
        let hash = &plan.metadata.info_hash;
        let mut have = None;
        if !self.spec.resume {
            if let Some(f) = plan.paths.iter().find(|p| p.symlink_metadata().is_ok()) {
                let name = f.file_name().unwrap_or_default().to_string_lossy();
                return Err((FailureKind::FileExists, format!("“{name}” is already in this folder")));
            }
        } else if let (Some(folder), false) = (&self.engine.options.folder, self.spec.verify) {
            have = saved::load(folder, hash, &plan.paths);
        }
        let options = AddTorrentOptions {
            overwrite: self.spec.resume,
            output_folder: Some(plan.output_folder.to_string_lossy().into_owned()),
            only_files: plan.only_files.clone(),
            initial_peers: Some(plan.peers.clone()),
            peer_limit: self.spec.max_peers,
            trackers: (!plan.metadata.private).then(|| self.spec.public_trackers.clone()),
            have_pieces: have,
            ..Default::default()
        };
        let add = AddTorrent::from_bytes(plan.metadata.torrent.clone());
        match self.engine.session.add_torrent(add, Some(options)).await {
            Ok(AddTorrentResponse::Added(_, h)) => Ok(h),
            Ok(_) => Err((FailureKind::Duplicate, "this torrent is already running".into())),
            Err(e) => Err(failure(&e)),
        }
    }

    /// Reports until a stop, a failure, or the end of seeding.
    async fn watch(&mut self, handle: &Arc<ManagedTorrent>) -> Result<Event, Failure> {
        let mut tick = tokio::time::interval(Duration::from_millis(250));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut seeding_since = None;
        let mut new_files: Option<HashSet<usize>> = None;
        loop {
            tokio::select! {
                _ = tick.tick() => {}
                c = self.command() => match c {
                    Command::Stop => {
                        let uploaded = self.spec.uploaded + handle.stats().uploaded_bytes;
                        return Ok(Event::Stopped { uploaded });
                    }
                    Command::SetFiles(files) => {
                        new_files = Some(files.iter().filter_map(|i| i.checked_sub(1)).collect());
                    }
                },
            }
            // Refused while the disk is being checked.
            if handle.live().is_some() {
                if let Some(files) = new_files.take().filter(|f| !f.is_empty()) {
                    let _ = self.engine.session.update_only_files(handle, &files).await;
                }
            }
            let stats = handle.stats();
            if let TorrentStatsState::Error = stats.state {
                return Err(handle.with_state(|s| match s {
                    ManagedTorrentState::Error(e) => failure(e),
                    _ => (FailureKind::Internal, stats.error.clone().unwrap_or_default()),
                }));
            }
            let p = progress(&stats, self.spec.uploaded);
            let (state, uploaded, total) = (p.state, p.uploaded, p.total);
            self.emit(Event::Progress(p));
            if state != State::Seeding {
                seeding_since = None;
                continue;
            }
            let since = *seeding_since.get_or_insert_with(Instant::now);
            let ratio = self.spec.seed_ratio.is_some_and(|r| uploaded as f64 >= r * total as f64);
            if ratio || self.spec.seed_time.is_some_and(|t| since.elapsed() >= t) {
                return Ok(Event::Done { uploaded });
            }
        }
    }

    /// Takes the torrent out of the session. After this nothing writes to its files.
    async fn release(&self, plan: &Plan, handle: &Arc<ManagedTorrent>, resumable: bool) {
        let session = &self.engine.session;
        let _ = session.pause(handle).await;
        let have = handle.have_pieces().filter(|_| resumable);
        let _ = session.delete(handle.id().into(), false).await;
        let chosen: Option<HashSet<usize>> = handle.only_files().map(|f| f.into_iter().collect());
        let folder = self.engine.options.folder.clone();
        let (hash, paths) = (plan.metadata.info_hash.clone(), plan.paths.clone());
        let _ = tokio::task::spawn_blocking(move || {
            // librqbit creates every file. Take back the empty ones nobody asked for.
            for (i, p) in paths.iter().enumerate() {
                let unwanted = chosen.as_ref().is_some_and(|c| !c.contains(&i));
                if unwanted && p.metadata().is_ok_and(|m| m.is_file() && m.len() == 0) {
                    let _ = std::fs::remove_file(p);
                }
            }
            let Some(folder) = folder else { return };
            match have {
                Some(have) => saved::save(&folder, &hash, &paths, &have),
                None if !resumable => saved::forget(&folder, &hash),
                // Stopped during the check: what was saved last time still holds.
                None => {}
            }
        })
        .await;
    }
}

fn progress(s: &TorrentStats, uploaded_before: u64) -> Progress {
    let live = s.live.as_ref();
    Progress {
        state: match s.state {
            TorrentStatsState::Live if s.finished => State::Seeding,
            TorrentStatsState::Live => State::Downloading,
            _ => State::Checking,
        },
        bytes: s.progress_bytes,
        total: s.total_bytes,
        uploaded: uploaded_before + s.uploaded_bytes,
        download_speed: live.map_or(0, |l| l.download_speed.as_bytes()),
        upload_speed: live.map_or(0, |l| l.upload_speed.as_bytes()),
        peers: live.map_or(0, |l| l.snapshot.peer_stats.live),
        seeders: live.map_or(0, |l| l.snapshot.peer_stats.live_seeders),
    }
}

fn failure(e: &anyhow::Error) -> Failure {
    match e.chain().find_map(|c| c.downcast_ref::<std::io::Error>()) {
        Some(io) => (FailureKind::Disk, io.to_string()),
        None => (FailureKind::Internal, format!("{e:#}")),
    }
}

/// A `.torrent` around `info`. The info hash covers `info` alone, so it stays the same.
fn torrent_file(info: &[u8], trackers: &[String]) -> Vec<u8> {
    let mut out = b"d".to_vec();
    if !trackers.is_empty() {
        out.extend(b"13:announce-listl");
        for t in trackers {
            // Each in a tier of its own keeps their order.
            out.extend(format!("l{}:{t}e", t.len()).into_bytes());
        }
        out.extend(b"e");
    }
    out.extend(b"4:info");
    out.extend(info);
    out.extend(b"e");
    out
}

fn plan(spec: &Spec, torrent: Vec<u8>, peers: Vec<SocketAddr>) -> Result<Plan, Failure> {
    let bad = |m: String| (FailureKind::BadTorrent, m);
    let parsed = torrent_from_bytes(&torrent).map_err(|e| bad(format!("{e:#}")))?;
    let info_hash = parsed.info_hash.as_string();
    let info = parsed.info.data;
    let (private, many) = (info.private, info.files.is_some());
    // This also refuses file names that would leave the folder.
    let info = info.validate().map_err(|e| bad(format!("{e:#}")))?;
    let name = info.name().map(|n| n.into_owned()).unwrap_or_default();
    // It does not look at the folder's name.
    let usable = |n: &str| Path::new(n).components().count() == 1 && !n.contains(['/', '\\', '\0']) && n != ".." && n != ".";
    let name = if usable(&name) { name } else { info_hash.clone() };
    let output_folder = if many { spec.folder.join(&name) } else { spec.folder.clone() };

    let count = info.iter_file_details().count();
    // Choosing nothing would download nothing; take it as everything.
    let chosen = spec.files.as_ref().filter(|f| !f.is_empty());
    if let Some(i) = chosen.and_then(|f| f.iter().find(|i| **i < 1 || **i > count)) {
        return Err(bad(format!("this torrent has no file number {i}")));
    }
    let (mut files, mut paths) = (vec![], vec![]);
    for (i, f) in info.iter_file_details().enumerate() {
        let path = output_folder.join(f.filename.to_pathbuf());
        if f.attrs().padding {
            paths.push(PathBuf::new());
            continue;
        }
        paths.push(path.clone());
        files.push(File {
            index: i + 1,
            path,
            length: f.len,
            selected: chosen.is_none_or(|c| c.contains(&(i + 1))),
        });
    }
    let total = info.lengths().total_length();
    let only_files = chosen.map(|f| f.iter().map(|i| i - 1).collect());
    drop(info);
    Ok(Plan {
        metadata: Metadata { name, info_hash, total, private, files, torrent },
        output_folder,
        paths,
        only_files,
        peers,
    })
}
