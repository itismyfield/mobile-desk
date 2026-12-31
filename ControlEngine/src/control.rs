use crate::{Result, Status};
use std::{
    sync::atomic::{AtomicU8, Ordering},
    time::Duration,
};
use tokio::sync::Notify;

pub fn now() -> u64 {
    #[cfg(target_os = "linux")]
    let id = libc::CLOCK_BOOTTIME;
    #[cfg(target_vendor = "apple")]
    let id = libc::CLOCK_MONOTONIC_RAW;
    let mut t = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: t is writable for one timespec and the clock id is platform-defined.
    if unsafe { libc::clock_gettime(id, &mut t) } != 0 {
        return u64::MAX;
    }
    (t.tv_sec as u64)
        .saturating_mul(1_000_000_000)
        .saturating_add(t.tv_nsec as u64)
}

#[derive(Default, Debug)]
pub struct Cancel {
    state: AtomicU8,
    notify: Notify,
}

impl Cancel {
    pub fn cancel(&self) {
        if self
            .state
            .compare_exchange(0, 1, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
        {
            self.notify.notify_waiters();
        }
    }

    pub fn cancelled(&self) -> bool {
        self.state.load(Ordering::Acquire) == 1
    }

    pub(crate) fn finish(&self) -> bool {
        self.state.swap(2, Ordering::AcqRel) == 1
    }

    pub async fn wait(&self) {
        let wake = self.notify.notified();
        if !self.cancelled() {
            wake.await
        }
    }
}

#[derive(Clone, Copy, Debug, PartialOrd, Ord, PartialEq, Eq)]
pub struct Deadline(pub(crate) u64);

impl Deadline {
    pub fn after(ns: u64) -> Self {
        Self(now().saturating_add(ns))
    }
    pub(crate) fn cap(self, ms: u64) -> Self {
        self.min(Self::after(ms * 1_000_000))
    }

    pub(crate) fn check_at(self, at: u64, stop: &Cancel) -> Result<()> {
        if stop.cancelled() {
            Err(Status::Cancelled)
        } else if at >= self.0 {
            Err(Status::Expired)
        } else {
            Ok(())
        }
    }

    pub fn check(self, stop: &Cancel) -> Result<()> {
        self.check_at(now(), stop)
    }

    pub(crate) async fn elapsed(self) {
        loop {
            let left = self.0.saturating_sub(now());
            if left == 0 {
                return;
            }
            tokio::time::sleep(Duration::from_nanos(left.min(100_000_000))).await;
        }
    }

    pub(crate) async fn run<T>(
        self,
        stop: &Cancel,
        work: impl Future<Output = Result<T>>,
    ) -> Result<T> {
        self.check(stop)?;
        tokio::select! {
            biased;
            _=stop.wait()=>Err(Status::Cancelled),
            _=self.elapsed()=>Err(Status::Expired),
            result=work=>{self.check(stop)?;result}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn exclusive_deadline_and_stop() {
        let stop = Cancel::default();
        for (at, expected) in [
            (9, Ok(())),
            (10, Err(Status::Expired)),
            (11, Err(Status::Expired)),
        ] {
            assert_eq!(Deadline(10).check_at(at, &stop), expected);
        }
        let pending =
            Deadline::after(1_000_000_000).run(&stop, std::future::pending::<Result<()>>());
        let (r, _) = tokio::join!(pending, async {
            tokio::task::yield_now().await;
            let start = std::time::Instant::now();
            stop.cancel();
            stop.cancel();
            assert!(start.elapsed() <= Duration::from_millis(5));
        });
        assert_eq!(r, Err(Status::Cancelled));
    }
}
