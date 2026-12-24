//! An instance owns its work. No queued value borrows a host buffer.
use std::{
    collections::VecDeque,
    sync::{Condvar, Mutex},
    time::Duration,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Lane {
    Stop,
    Receipt,
    Work,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    Closed,
    Full,
    Timeout,
}

struct Pending<T> {
    lanes: [VecDeque<T>; 3],
    closed: bool,
}
impl<T> Pending<T> {
    fn idle(&self) -> bool {
        !self.closed && self.lanes.iter().all(VecDeque::is_empty)
    }
}
pub struct Inbox<T> {
    limit: usize,
    pending: Mutex<Pending<T>>,
    ready: Condvar,
}
impl<T> Inbox<T> {
    pub fn new(limit: usize) -> Self {
        assert_ne!(limit, 0);
        Self {
            limit,
            pending: Mutex::new(Pending {
                lanes: Default::default(),
                closed: false,
            }),
            ready: Condvar::new(),
        }
    }

    pub fn push(&self, lane: Lane, work: T) -> Result<(), Error> {
        let mut pending = self.pending.lock().map_err(|_| Error::Closed)?;
        if pending.closed {
            return Err(Error::Closed);
        }
        let items = &mut pending.lanes[lane as usize];
        if items.len() >= self.limit {
            return Err(Error::Full);
        }
        items.push_back(work);
        self.ready.notify_one();
        Ok(())
    }

    /// A timeout only ends this wait. Closing wakes all waiters and rejects new work.
    pub fn take(&self, timeout: Option<Duration>) -> Result<T, Error> {
        let pending = self.pending.lock().map_err(|_| Error::Closed)?;
        let mut pending = match timeout {
            None => self
                .ready
                .wait_while(pending, |p| p.idle())
                .map_err(|_| Error::Closed)?,
            Some(time) => {
                self.ready
                    .wait_timeout_while(pending, time, |p| p.idle())
                    .map_err(|_| Error::Closed)?
                    .0
            }
        };
        if pending.closed {
            return Err(Error::Closed);
        }
        pending
            .lanes
            .iter_mut()
            .find_map(VecDeque::pop_front)
            .ok_or(Error::Timeout)
    }

    pub fn close(&self) {
        let discarded = {
            let mut pending = self.pending.lock().unwrap_or_else(|e| e.into_inner());
            pending.closed = true;
            self.ready.notify_all();
            std::mem::take(&mut pending.lanes)
        };
        // Disconnect reply channels and release owned payloads outside the lock.
        drop(discarded);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{sync::Arc, thread};

    #[test]
    fn priority_fifo_timeout_and_close_wake() {
        let q = Arc::new(Inbox::new(2));
        assert_eq!(q.take(Some(Duration::from_millis(1))), Err(Error::Timeout));
        q.push(Lane::Work, 1).unwrap();
        q.push(Lane::Work, 2).unwrap();
        assert_eq!(q.push(Lane::Work, 3), Err(Error::Full));
        q.push(Lane::Receipt, 4).unwrap();
        q.push(Lane::Stop, 5).unwrap();
        for expected in [5, 4, 1, 2] {
            assert_eq!(q.take(None), Ok(expected));
        }
        let waiters: Vec<_> = (0..3)
            .map(|_| {
                let waiting = Arc::clone(&q);
                thread::spawn(move || waiting.take(None))
            })
            .collect();
        q.close();
        q.close();
        for waiting in waiters {
            assert_eq!(waiting.join().unwrap(), Err(Error::Closed));
        }
        assert_eq!(q.push(Lane::Stop, 6), Err(Error::Closed));
    }
}
