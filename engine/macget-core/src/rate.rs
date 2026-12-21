//! The process-wide speed limit: one token bucket shared by every session,
//! like Swift's `RateLimiter`. Workers charge it as body bytes arrive; when
//! the bucket is in debt the worker sleeps that debt off (at most 5 s per
//! charge). The bucket holds at most one second of tokens, so an idle spell
//! can't bank a long burst.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Bytes per second; 0 = unlimited. Read without the lock on the fast path.
static RATE: AtomicU64 = AtomicU64::new(0);
static BUCKET: Mutex<Option<(f64, Instant)>> = Mutex::new(None);

/// Sets the shared limit in bytes per second; `None` or 0 removes it.
pub fn set_rate_limit(bytes_per_sec: Option<u64>) {
    let rate = bytes_per_sec.unwrap_or(0);
    let mut b = BUCKET.lock().unwrap();
    RATE.store(rate, Ordering::Release);
    *b = (rate > 0).then(|| (rate as f64, Instant::now()));
}

/// The current limit, if any.
pub fn rate_limit() -> Option<u64> {
    Some(RATE.load(Ordering::Acquire)).filter(|r| *r > 0)
}

/// How long to wait after charging `n` bytes: pure, for tests.
fn charge(tokens: &mut f64, last: &mut Instant, now: Instant, rate: u64, n: u64) -> Duration {
    let rate = rate as f64;
    *tokens = (*tokens + now.saturating_duration_since(*last).as_secs_f64() * rate).min(rate);
    *last = now;
    *tokens -= n as f64;
    if *tokens < 0.0 {
        Duration::from_secs_f64((-*tokens / rate).min(5.0))
    } else {
        Duration::ZERO
    }
}

/// Charges `n` bytes and waits off any debt. Free when unlimited.
pub(crate) async fn consume(n: u64) {
    let rate = RATE.load(Ordering::Acquire);
    if rate == 0 || n == 0 {
        return;
    }
    let wait = {
        let mut b = BUCKET.lock().unwrap();
        let Some((tokens, last)) = b.as_mut() else { return };
        charge(tokens, last, Instant::now(), rate, n)
    };
    if !wait.is_zero() {
        tokio::time::sleep(wait).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn debt_becomes_a_wait_and_refills_at_the_rate() {
        let t0 = Instant::now();
        let (mut tokens, mut last) = (1000.0, t0);
        assert_eq!(charge(&mut tokens, &mut last, t0, 1000, 500), Duration::ZERO);
        assert_eq!(charge(&mut tokens, &mut last, t0, 1000, 1000), Duration::from_millis(500));
        // 1 s later the debt (-500) is paid and 500 tokens are back.
        assert_eq!(charge(&mut tokens, &mut last, t0 + Duration::from_secs(1), 1000, 500), Duration::ZERO);
    }

    #[test]
    fn idle_time_banks_at_most_one_second() {
        let t0 = Instant::now();
        let (mut tokens, mut last) = (0.0, t0);
        let wait = charge(&mut tokens, &mut last, t0 + Duration::from_secs(60), 1000, 2000);
        assert_eq!(wait, Duration::from_secs(1));
    }

    #[test]
    fn one_wait_is_capped_at_five_seconds() {
        let t0 = Instant::now();
        let (mut tokens, mut last) = (0.0, t0);
        assert_eq!(charge(&mut tokens, &mut last, t0, 10, 1_000_000), Duration::from_secs(5));
    }
}
