//! Pure piece-scheduling decisions, ported from the Swift engine so the
//! benchmark compares *implementations*, not algorithms:
//!
//! | Rust                 | Swift                                   |
//! |----------------------|-----------------------------------------|
//! | [`plan`]             | `ChunkPlanner.plan`                     |
//! | [`next_split`]       | `ChunkSplitter.nextSplit`               |
//! | [`next_action`]      | `SlotFiller.nextAction`                 |
//! | [`should_demote`]    | `DemotionPolicy.shouldDemote`           |
//! | [`retry_delay_secs`] | `DownloadCoordinator.retryDelaySeconds` |
//! | [`link_quotas`] / [`next_link`] | `BondingPolicy.quotas` / `.nextLink` |
//!
//! All constants carry the Swift values.

pub const MAX_THREADS: usize = 16; // Download.maxThreadCount
pub const MIN_CHUNK_BYTES: u64 = 64 * 1024; // ChunkPlanner.minimumChunkBytes
pub const MAX_PLANNED_PIECES: usize = 256; // ChunkPlanner.maxPieces
pub const TARGET_PIECE_BYTES: u64 = 8 * 1024 * 1024; // ChunkPlanner.defaultTargetPieceBytes
pub const MIN_SPLIT_BYTES: u64 = 1024 * 1024; // ChunkSplitter.defaultMinimumSplitBytes
pub const MAX_PIECES_AFTER_SPLIT: usize = MAX_PLANNED_PIECES * 2; // SlotFiller.maxPieces
pub const DEMOTE_THRESHOLD: usize = 4; // DemotionPolicy.threshold
pub const DEMOTE_WINDOW_SECS: f64 = 10.0; // DemotionPolicy.windowSeconds
pub const PROGRESS_CUTOFF: u64 = 16 * 1024; // DemotionPolicy.progressCutoff
pub const HEALTHY_THROUGHPUT: f64 = 16.0 * 1024.0; // DemotionPolicy.healthyThroughputBytesPerSecond
pub const MAX_STRIKES: usize = 3; // LinkStrikes.threshold
pub const STRIKE_WINDOW: std::time::Duration = std::time::Duration::from_secs(30); // LinkStrikes.window
pub const MIN_SLOTS_PER_LINK: usize = 2; // BondingPolicy.minimumSlotsPerLink

/// A byte range `[start, end]` (inclusive, like Swift's `Chunk`) plus how many
/// bytes of it are already on disk.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Span {
    pub id: u64,
    pub start: u64,
    pub end: u64,
    pub written: u64,
}

impl Span {
    pub fn len(&self) -> u64 {
        self.end + 1 - self.start
    }
    pub fn remaining(&self) -> u64 {
        self.len().saturating_sub(self.written)
    }
    pub fn is_complete(&self) -> bool {
        self.written >= self.len()
    }
    pub fn next_offset(&self) -> u64 {
        self.start + self.written
    }
}

/// `ChunkPlanner.plan`. Ids are assigned `0..k` by the caller's id source.
pub fn plan(total: u64, requested_threads: usize, max_piece_bytes: Option<u64>, ids: &mut impl FnMut() -> u64) -> Vec<Span> {
    if total == 0 {
        // Swift returns a single empty chunk [0, -1]; the engine never plans 0 bytes.
        return Vec::new();
    }
    let max_by_min_size = (total / MIN_CHUNK_BYTES).max(1);
    let thread_clamped = requested_threads.clamp(1, MAX_THREADS) as u64;
    let mut piece_count = thread_clamped;
    if let Some(cap) = max_piece_bytes.filter(|c| *c > 0) {
        let by_piece_size = (total / cap).max(1);
        piece_count = thread_clamped.max(by_piece_size).min(MAX_PLANNED_PIECES as u64);
    }
    let k = piece_count.min(max_by_min_size);
    let size = total / k;
    (0..k)
        .map(|i| {
            let start = i * size;
            let end = if i == k - 1 { total - 1 } else { start + size - 1 };
            Span { id: ids(), start, end, written: 0 }
        })
        .collect()
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SplitDecision {
    pub original_index: usize,
    pub original_id: u64,
    pub shrunken: Span,
    pub new_piece: Span,
}

/// `ChunkSplitter.nextSplit`: halve the unfinished region of the piece with the
/// most bytes remaining; nil when nothing clears the floor.
pub fn next_split(pieces: &[Span], min_split_bytes: u64, ids: &mut impl FnMut() -> u64) -> Option<SplitDecision> {
    let idx = split_candidate(pieces, min_split_bytes)?;
    let p = &pieces[idx];
    let next = p.next_offset();
    let mid = next + p.remaining() / 2 - 1;
    Some(SplitDecision {
        original_index: idx,
        original_id: p.id,
        shrunken: Span { id: ids(), start: p.start, end: mid, written: p.written },
        new_piece: Span { id: ids(), start: mid + 1, end: p.end, written: 0 },
    })
}

/// Index of the incomplete piece with the most bytes remaining, if it clears
/// `max(2 × planning floor, split floor)`. First wins ties, as with Swift's
/// `max(by:)` (it only replaces on strictly-greater).
fn split_candidate(pieces: &[Span], min_split_bytes: u64) -> Option<usize> {
    let min_bytes = (2 * MIN_CHUNK_BYTES).max(min_split_bytes);
    let mut best: Option<usize> = None;
    for (i, p) in pieces.iter().enumerate() {
        if p.is_complete() || p.remaining() < min_bytes {
            continue;
        }
        if best.map_or(true, |b| p.remaining() > pieces[b].remaining()) {
            best = Some(i);
        }
    }
    best
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SlotAction {
    Spawn(u64),
    /// Split the piece with this id (the caller cancels its worker first, then
    /// recomputes with exact progress via [`next_split`]).
    Split(u64),
    None,
}

/// `SlotFiller.nextAction`.
pub fn next_action(pieces: &[Span], assigned: &dyn Fn(u64) -> bool, assigned_count: usize, cap: usize, min_split_bytes: u64, max_pieces: usize) -> SlotAction {
    if assigned_count >= cap {
        return SlotAction::None;
    }
    if let Some(p) = pieces.iter().find(|p| !p.is_complete() && !assigned(p.id)) {
        return SlotAction::Spawn(p.id);
    }
    if pieces.len() >= max_pieces {
        return SlotAction::None;
    }
    match split_candidate(pieces, min_split_bytes) {
        Some(i) => SlotAction::Split(pieces[i].id),
        None => SlotAction::None,
    }
}

/// `DemotionPolicy.shouldDemote`.
pub fn should_demote(failure_count: usize, throughput_bps: f64) -> bool {
    failure_count >= DEMOTE_THRESHOLD && throughput_bps >= HEALTHY_THROUGHPUT
}

/// `DownloadCoordinator.retryDelaySeconds` (no Retry-After support in the POC).
pub fn retry_delay_secs(attempt: u32, random01: f64) -> f64 {
    let exp = 1.0 * 2f64.powi(attempt.saturating_sub(1).min(30) as i32);
    let capped = exp.min(30.0);
    capped * (0.5 + 0.5 * random01.clamp(0.0, 1.0))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LinkQuota {
    pub link: usize,
    pub slots: usize,
}

/// `BondingPolicy.quotas`: empty means "don't bond".
pub fn link_quotas(link_count: usize, threads: usize) -> Vec<LinkQuota> {
    let threads = threads.clamp(1, MAX_THREADS);
    let fit = link_count.min(threads / MIN_SLOTS_PER_LINK);
    if fit < 2 {
        return Vec::new();
    }
    let (base, rem) = (threads / fit, threads % fit);
    (0..fit).map(|i| LinkQuota { link: i, slots: base + usize::from(i < rem) }).collect()
}

/// `BondingPolicy.nextLink`: most free slots, ties to the earlier link.
pub fn next_link(quotas: &[LinkQuota], occupied: &[usize]) -> Option<usize> {
    let mut best: Option<(usize, usize)> = None;
    for q in quotas {
        let free = q.slots.saturating_sub(occupied.get(q.link).copied().unwrap_or(0));
        if free == 0 {
            continue;
        }
        if best.map_or(true, |(_, f)| free > f) {
            best = Some((q.link, free));
        }
    }
    best.map(|(l, _)| l)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn counter() -> impl FnMut() -> u64 {
        let mut n = 0;
        move || {
            n += 1;
            n
        }
    }

    fn span(start: u64, end: u64, written: u64) -> Span {
        Span { id: start + 1_000_000_000, start, end, written }
    }

    // ChunkPlannerTests
    #[test]
    fn single_chunk_when_one_thread() {
        let c = plan(10_000_000, 1, None, &mut counter());
        assert_eq!(c.len(), 1);
        assert_eq!((c[0].start, c[0].end), (0, 9_999_999));
    }

    #[test]
    fn even_split_and_tail_absorbs_remainder() {
        let c = plan(1_000_001, 4, None, &mut counter());
        assert_eq!(c.len(), 4);
        assert_eq!(c[0].len(), 250_000);
        assert_eq!(c[3].len(), 250_001);
        assert_eq!(c.iter().map(Span::len).sum::<u64>(), 1_000_001);
    }

    #[test]
    fn threads_clamped_to_min_chunk_and_max_threads() {
        assert_eq!(plan(100 * 1024, 8, None, &mut counter()).len(), 1);
        assert_eq!(plan(1 << 30, 64, None, &mut counter()).len(), MAX_THREADS);
    }

    #[test]
    fn work_stealing_slices_into_8mb_pieces_capped_at_256() {
        let gb = 1u64 << 30;
        assert_eq!(plan(gb, 16, Some(TARGET_PIECE_BYTES), &mut counter()).len(), 128);
        assert_eq!(plan(4 * gb, 16, Some(TARGET_PIECE_BYTES), &mut counter()).len(), 256);
        // Never fewer pieces than threads.
        assert_eq!(plan(20 * 1024 * 1024, 16, Some(TARGET_PIECE_BYTES), &mut counter()).len(), 16);
    }

    // ChunkSplitterTests
    #[test]
    fn split_none_when_complete_or_too_small() {
        assert!(next_split(&[], MIN_SPLIT_BYTES, &mut counter()).is_none());
        assert!(next_split(&[span(0, 9_999_999, 10_000_000)], MIN_SPLIT_BYTES, &mut counter()).is_none());
        assert!(next_split(&[span(0, MIN_SPLIT_BYTES - 2, 0)], MIN_SPLIT_BYTES, &mut counter()).is_none());
        assert!(next_split(&[span(0, MIN_SPLIT_BYTES - 1, 0)], MIN_SPLIT_BYTES, &mut counter()).is_some());
        // Planner floor still binds when the explicit floor is lower.
        assert!(next_split(&[span(0, 2 * MIN_CHUNK_BYTES - 2, 0)], 1, &mut counter()).is_none());
    }

    #[test]
    fn split_picks_largest_remaining_and_halves_remaining() {
        let pieces = [span(0, 9_999_999, 9_000_000), span(10_000_000, 19_999_999, 4_000_000)];
        let d = next_split(&pieces, MIN_SPLIT_BYTES, &mut counter()).unwrap();
        assert_eq!(d.original_index, 1);
        assert_eq!(d.original_id, pieces[1].id);
        // remaining 6_000_000 from offset 14_000_000 → mid 16_999_999
        assert_eq!(d.shrunken.start, 10_000_000);
        assert_eq!(d.shrunken.end, 16_999_999);
        assert_eq!(d.shrunken.written, 4_000_000);
        assert_eq!(d.new_piece.start, 17_000_000);
        assert_eq!(d.new_piece.end, 19_999_999);
        assert_eq!(d.new_piece.written, 0);
        assert_eq!(d.shrunken.remaining(), 3_000_000);
        assert_eq!(d.new_piece.remaining(), 3_000_000);
        assert_ne!(d.shrunken.id, pieces[1].id);
        assert_ne!(d.new_piece.id, d.shrunken.id);
    }

    // SlotFillerTests
    #[test]
    fn slot_filler_prefers_steal_then_split_then_none() {
        let pieces = vec![span(0, 9_999_999, 0), span(10_000_000, 19_999_999, 0)];
        let first = pieces[0].id;
        let none_assigned = |_: u64| false;
        assert_eq!(next_action(&pieces, &none_assigned, 0, 4, MIN_SPLIT_BYTES, 512), SlotAction::Spawn(first));
        let all_assigned = |_: u64| true;
        assert_eq!(next_action(&pieces, &all_assigned, 2, 4, MIN_SPLIT_BYTES, 512), SlotAction::Split(first));
        // At the cap: nothing.
        assert_eq!(next_action(&pieces, &all_assigned, 4, 4, MIN_SPLIT_BYTES, 512), SlotAction::None);
        // At the piece ceiling: no split.
        assert_eq!(next_action(&pieces, &all_assigned, 2, 4, MIN_SPLIT_BYTES, 2), SlotAction::None);
    }

    // DemotionPolicyTests
    #[test]
    fn demotion_needs_failures_and_flowing_bytes() {
        assert!(!should_demote(3, 1e9));
        assert!(!should_demote(4, 0.0));
        assert!(should_demote(4, HEALTHY_THROUGHPUT));
    }

    #[test]
    fn retry_delay_is_exponential_capped_jittered() {
        assert_eq!(retry_delay_secs(1, 1.0), 1.0);
        assert_eq!(retry_delay_secs(1, 0.0), 0.5);
        assert_eq!(retry_delay_secs(3, 1.0), 4.0);
        assert_eq!(retry_delay_secs(10, 1.0), 30.0);
    }

    // BondingPolicyTests
    #[test]
    fn bonding_quotas() {
        assert!(link_quotas(1, 16).is_empty());
        assert!(link_quotas(2, 3).is_empty());
        assert_eq!(link_quotas(2, 16), vec![LinkQuota { link: 0, slots: 8 }, LinkQuota { link: 1, slots: 8 }]);
        assert_eq!(
            link_quotas(3, 7),
            vec![LinkQuota { link: 0, slots: 3 }, LinkQuota { link: 1, slots: 2 }, LinkQuota { link: 2, slots: 2 }]
        );
        // 5 threads only fit two links at >= 2 slots each.
        assert_eq!(link_quotas(3, 5), vec![LinkQuota { link: 0, slots: 3 }, LinkQuota { link: 1, slots: 2 }]);
        let q = link_quotas(2, 16);
        assert_eq!(next_link(&q, &[0, 0]), Some(0));
        assert_eq!(next_link(&q, &[3, 1]), Some(1));
        assert_eq!(next_link(&q, &[8, 8]), None);
    }
}
