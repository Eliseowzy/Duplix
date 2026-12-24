//! Native requests borrow bytes synchronously. Closing waits for any active
//! operation, then poisons old references without reusing their generation.
use duplix_protocol::{HostCommand, Request, VERSION};
use duplix_runtime::host::Host;
use std::{
    collections::{BTreeMap, BTreeSet},
    hash::{BuildHasher, RandomState},
    sync::{
        Arc, LazyLock, Mutex,
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
    },
};

const MAX_WAITERS: usize = 16;
const MAX_HOSTS: usize = 128;
struct Slot {
    task: String,
    host: Mutex<Option<Host>>,
    queued: AtomicUsize,
    stopping: AtomicUsize,
    closing: AtomicBool,
}
struct Count<'a>(&'a AtomicUsize);
impl Drop for Count<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}
impl Slot {
    fn send(&self, handle: u64, command: HostCommand) -> Option<Vec<u8>> {
        let urgent = matches!(&command, HostCommand::Revoke | HostCommand::Block { .. })
            || matches!(&command,HostCommand::Fact{event,..} if event["kind"]=="cancel");
        let cleanup = matches!(&command,HostCommand::Fact{event,..} if event["kind"]=="result" || event["kind"]=="cleaned");
        let counter = if urgent { &self.stopping } else { &self.queued };
        let pending = counter.fetch_add(1, Ordering::AcqRel);
        let _count = Count(counter);
        if self.closing.load(Ordering::Acquire) || (!urgent && !cleanup && pending >= MAX_WAITERS) {
            return None;
        }
        let mut slot = self.host.lock().ok()?;
        if self.closing.load(Ordering::Acquire)
            || (!urgent && !cleanup && self.stopping.load(Ordering::Acquire) != 0)
        {
            return None;
        }
        let reply = slot.as_mut()?.command(handle, command).ok()?;
        serde_json::to_vec(&reply).ok()
    }
}
static HOSTS: LazyLock<Mutex<BTreeMap<u64, Arc<Slot>>>> = LazyLock::new(Default::default);
static TASKS: LazyLock<Mutex<BTreeSet<String>>> = LazyLock::new(Default::default);
// Handle values never restart at 1 in a new process. These are generation
// identifiers within the trusted native boundary, never bearer credentials.
static NEXT: LazyLock<AtomicU64> =
    LazyLock::new(|| AtomicU64::new((RandomState::new().hash_one("duplix") >> 2) + 1));
fn register(
    task: String,
    restored: bool,
    create: impl FnOnce() -> Option<Host>,
) -> Option<Vec<u8>> {
    {
        let mut tasks = TASKS.lock().ok()?;
        if tasks.len() >= MAX_HOSTS || !tasks.insert(task.clone()) {
            return None;
        }
    }
    let result = (|| {
        let host = create()?;
        let handle = NEXT
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |n| n.checked_add(1))
            .ok()?;
        let reply = host.open_reply(handle, restored).ok()?;
        let bytes = serde_json::to_vec(&reply).ok()?;
        HOSTS.lock().ok()?.insert(
            handle,
            Arc::new(Slot {
                task: task.clone(),
                host: Mutex::new(Some(host)),
                queued: AtomicUsize::new(0),
                stopping: AtomicUsize::new(0),
                closing: AtomicBool::new(false),
            }),
        );
        Some(bytes)
    })();
    if result.is_none() {
        TASKS.lock().ok()?.remove(&task);
    }
    result
}
fn governed(binding: &str) -> bool {
    binding.starts_with("desktop/v1/") || binding.starts_with("review/v1/")
}
pub fn request(input: Request) -> Option<Vec<u8>> {
    match input {
        Request::ReviewPolicy {
            version: VERSION,
            path,
            change,
        } => {
            serde_json::to_vec(&duplix_runtime::adaptation::review_policy(&path, change).ok()?).ok()
        }
        Request::ReviewRows {
            version: VERSION,
            checklist,
            source,
            rows,
            complete,
        } => serde_json::to_vec(
            &duplix_runtime::evaluation::review_rows(checklist, source, rows, complete).ok()?,
        )
        .ok(),
        Request::Settings {
            version: VERSION,
            path,
            change,
        } => {
            let view = duplix_runtime::adaptation::settings(&path, change).ok()?;
            serde_json::to_vec(&view).ok()
        }
        Request::Adopt {
            version: VERSION,
            initial,
            configuration,
            journal,
            full,
        } => register(initial.task.clone(), false, || {
            Host::adopt(initial, configuration, journal, full).ok()
        }),
        Request::Open {
            version: VERSION,
            initial,
            journal,
        } if !governed(&initial.binding) => register(initial.task.clone(), false, || {
            match journal {
                Some(path) => Host::logged(initial, &path),
                None => Host::new(initial),
            }
            .ok()
        }),
        Request::Retain {
            version: VERSION,
            initial,
            path,
            full,
        } if !governed(&initial.binding) => register(initial.task.clone(), false, || {
            Host::retain(initial, &path, full).ok()
        }),
        Request::Recover {
            version: VERSION,
            path,
            task,
            run,
            binding,
            configuration,
        } => register(task.clone(), true, || match configuration {
            Some(config) => Host::resume_selected(config, &path, &task, &run, &binding).ok(),
            None if !governed(&binding) => Host::recover(&path, &task, &run, &binding).ok(),
            _ => None,
        }),
        Request::Inspect {
            version: VERSION,
            journal,
            task,
            original,
        } => {
            let j = match original {
                Some(command) => Host::lookup(&journal, &task, &command),
                None => duplix_runtime::storage::Store::inspect_file(journal, "local", &task),
            }
            .ok()?;
            if j.task != task {
                return None;
            }
            let details=j.attempts.iter().map(|(revision,a)|serde_json::json!({
                "revision":revision,"turn":a.turn,"index":a.index,"status":a.status,"reviewed":a.reviewed,
                "write":a.write,"impact":a.impact
            })).collect::<Vec<_>>();
            let mut view = serde_json::json!({"run":j.run,"attempts":j.attempts.len(),"unsafe":j.unsafe_to_repeat(),"details":details});
            if let Some(stamp) = j.adoption {
                view["adoption"] = stamp.into();
            }
            serde_json::to_vec(&view).ok()
        }
        Request::Host {
            version: VERSION,
            handle,
            command,
        } => {
            let slot = HOSTS.lock().ok()?.get(&handle)?.clone();
            slot.send(handle, command)
        }
        Request::Close {
            version: VERSION,
            handle,
        } => {
            let slot = HOSTS.lock().ok()?.remove(&handle)?;
            slot.closing.store(true, Ordering::Release);
            slot.host.lock().ok()?.take()?;
            TASKS.lock().ok()?.remove(&slot.task);
            Some(b"{}".to_vec())
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};
    fn send(v: Value) -> Option<Value> {
        serde_json::from_slice(&request(serde_json::from_value(v).ok()?)?).ok()
    }
    #[test]
    fn generations_and_version() {
        let open = json!({"op":"open","version":1,"initial":{"rules":1,"run":"r","task":"t","goal":"query","binding":"v","millis":90,"steps":2}});
        let mut stale = vec![];
        for _ in 0..100 {
            let h = send(open.clone()).unwrap()["handle"].clone();
            let view = json!({"op":"host","version":1,"handle":h,"command":{"op":"view"}});
            assert_eq!(send(view.clone()).unwrap()["revision"], 0);
            assert!(send(json!({"op":"close","handle":h,"version":2})).is_none());
            assert!(send(json!({"op":"close","handle":h,"version":1})).is_some());
            stale.push(view);
        }
        for v in stale {
            assert!(send(v).is_none())
        }
    }

    #[test]
    fn saturated_close_fences_waiters_and_task() {
        use std::{
            thread,
            time::{Duration, Instant},
        };
        let open = json!({"op":"open","version":1,"initial":{"rules":1,"run":"one","task":"queue","goal":"demo","binding":"v","millis":1000,"steps":5}});
        let handle = send(open.clone()).unwrap()["handle"].as_u64().unwrap();
        fn command(handle: u64, cmd: Value) -> Option<Value> {
            send(json!({"op":"host","version":1,"handle":handle,"command":cmd}))
        }
        fn fact(handle: u64, parent: u64, event: Value) -> Value {
            command(handle,json!({"op":"fact","id":parent.to_string(),"elapsed_ms":1,"parent":parent,"event":event})).unwrap()
        }
        let mut other = open.clone();
        other["initial"]["task"] = json!("pending-tool");
        other["initial"]["run"] = json!("two");
        let tool = send(other).unwrap()["handle"].as_u64().unwrap();
        for id in [handle, tool] {
            fact(id, 0, json!({"kind":"start"}));
            fact(
                id,
                1,
                json!({"kind":"tools","calls":[{"name":"type","arguments":{"text":"demo"},"id":"a"}],"superseded":false}),
            );
            let response = fact(id, 2, json!({"kind":"reviewed","required":id==handle}));
            assert_eq!(
                response["phase"],
                if id == handle {
                    "confirming"
                } else {
                    "executing"
                }
            );
        }
        command(tool, json!({"op":"claim","revision":3})).unwrap();
        command(tool, json!({"op":"dispatch","revision":3})).unwrap();
        let slot = HOSTS.lock().unwrap()[&handle].clone();
        let lock = slot.host.lock().unwrap();
        let view = json!({"op":"host","version":1,"handle":handle,"command":{"op":"view"}});
        struct Borrow {
            data: Vec<u8>,
            releases: Arc<AtomicUsize>,
        }
        impl Drop for Borrow {
            fn drop(&mut self) {
                self.releases.fetch_add(1, Ordering::AcqRel);
            }
        }
        let releases = Arc::new(AtomicUsize::new(0));
        let mut bytes = serde_json::to_vec(&json!({"op":"runtime","request":view})).unwrap();
        bytes.resize(360_000, b' ');
        let shared = Arc::new(Borrow {
            data: bytes,
            releases: releases.clone(),
        });
        let waiters: Vec<_> = (0..MAX_WAITERS)
            .map(|_| {
                let borrowed = shared.clone();
                thread::spawn(move || {
                    // SAFETY: Arc retains the immutable input through the synchronous FFI call.
                    let reply = unsafe {
                        crate::duplix_request(borrowed.data.as_ptr(), borrowed.data.len())
                    };
                    let empty = reply.data.is_null();
                    // SAFETY: unmodified reply, consumed once.
                    unsafe { crate::duplix_free(reply) };
                    empty
                })
            })
            .collect();
        let deadline = Instant::now() + Duration::from_secs(3);
        while slot.queued.load(Ordering::Acquire) != MAX_WAITERS {
            assert!(Instant::now() < deadline);
            thread::yield_now()
        }
        assert!(send(view.clone()).is_none());
        drop(shared);
        assert_eq!(releases.load(Ordering::Acquire), 0);
        let media_releases = Arc::new(AtomicUsize::new(0));
        let media = Arc::new(Borrow {
            data: serde_json::to_vec(
                &json!({"op":"frame","service":"Qwen Omni Realtime","frame":"A".repeat(480_000)}),
            )
            .unwrap(),
            releases: media_releases.clone(),
        });
        let borrower = media.clone();
        let (ready, started) = std::sync::mpsc::channel();
        let (release, done) = std::sync::mpsc::channel();
        let user = thread::spawn(move || {
            // SAFETY: the borrowed source outlives the synchronous request.
            let reply =
                unsafe { crate::duplix_request(borrower.data.as_ptr(), borrower.data.len()) };
            assert!(!reply.data.is_null());
            ready.send(()).unwrap();
            done.recv_timeout(Duration::from_secs(3)).unwrap();
            // SAFETY: this thread is the only consumer of the owned result.
            unsafe { crate::duplix_free(reply) };
            drop(borrower);
        });
        started.recv_timeout(Duration::from_secs(3)).unwrap();
        drop(media);
        let start = Instant::now();
        let cancel = fact(tool, 3, json!({"kind":"cancel"}));
        assert_eq!(cancel["phase"], "cleaning");
        assert_eq!(cancel["unsafe_to_repeat"], true);
        assert!(command(tool, json!({"op":"dispatch","revision":3})).is_none());
        fact(tool, 4, json!({"kind":"cleaned"}));
        assert!(start.elapsed() < Duration::from_millis(50));
        assert!(send(json!({"op":"close","handle":tool,"version":1})).is_some());
        assert_eq!(media_releases.load(Ordering::Acquire), 0);
        let closing =
            thread::spawn(move || send(json!({"op":"close","handle":handle,"version":1})));
        while !slot.closing.load(Ordering::Acquire) {
            assert!(Instant::now() < deadline);
            thread::yield_now()
        }
        assert!(send(open.clone()).is_none());
        drop(lock);
        for waiter in waiters {
            assert!(waiter.join().unwrap())
        }
        assert_eq!(releases.load(Ordering::Acquire), 1);
        assert!(closing.join().unwrap().is_some());
        let fresh = send(open).unwrap();
        assert_ne!(fresh["handle"], handle);
        assert!(send(view).is_none());
        assert!(
            command(
                tool,
                json!({"op":"fact","id":"late","parent":3,"attempt":3,"elapsed_ms":0,
            "event":{"kind":"result","status":"performed","message":"old"}})
            )
            .is_none()
        );
        assert_eq!(media_releases.load(Ordering::Acquire), 0);
        release.send(()).unwrap();
        user.join().unwrap();
        assert_eq!(media_releases.load(Ordering::Acquire), 1);
        fact(
            fresh["handle"].as_u64().unwrap(),
            0,
            json!({"kind":"start"}),
        );
        assert!(send(json!({"op":"close","handle":fresh["handle"],"version":1})).is_some());
        assert_eq!(slot.queued.load(Ordering::Acquire), 0);
    }
}
