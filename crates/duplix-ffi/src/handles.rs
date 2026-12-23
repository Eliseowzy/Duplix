//! Native requests borrow bytes synchronously. Closing waits for any active
//! operation, then poisons old references without reusing their generation.
use duplix_protocol::{HostCommand, Request, VERSION};
use duplix_runtime::host::Host;
use std::{
    collections::BTreeMap,
    sync::{
        Arc, LazyLock, Mutex,
        atomic::{AtomicU64, Ordering},
    },
};

type Slot = Arc<Mutex<Option<Host>>>;
static HOSTS: LazyLock<Mutex<BTreeMap<u64, Slot>>> = LazyLock::new(Default::default);
static NEXT: AtomicU64 = AtomicU64::new(1);
pub fn request(input: Request) -> Option<Vec<u8>> {
    match input {
        Request::Settings {
            version: VERSION,
            path,
            change,
        } => {
            let view = duplix_runtime::adaptation::settings(&path, change).ok()?;
            serde_json::to_vec(&view).ok()
        }
        Request::Open {
            version: VERSION,
            initial,
            journal,
        } => {
            let mut host = match journal {
                Some(path) => Host::logged(initial, &path),
                None => Host::new(initial),
            }
            .ok()?;
            let handle = NEXT
                .try_update(Ordering::Relaxed, Ordering::Relaxed, |n| n.checked_add(1))
                .ok()?;
            let reply = host.command(handle, HostCommand::View).ok()?;
            HOSTS
                .lock()
                .ok()?
                .insert(handle, Arc::new(Mutex::new(Some(host))));
            serde_json::to_vec(&reply).ok()
        }
        Request::Inspect {
            version: VERSION,
            journal,
            task,
        } => {
            let j = duplix_runtime::storage::Store::inspect_file(journal, "local", &task).ok()?;
            serde_json::to_vec(&serde_json::json!({"run":j.run,"attempts":j.attempts.len(),"unsafe":j.unsafe_to_repeat()})).ok()
        }
        Request::Host {
            version: VERSION,
            handle,
            command,
        } => {
            let slot = HOSTS.lock().ok()?.get(&handle)?.clone();
            let reply = slot.lock().ok()?.as_mut()?.command(handle, command).ok()?;
            serde_json::to_vec(&reply).ok()
        }
        Request::Close {
            version: VERSION,
            handle,
        } => {
            let slot = HOSTS.lock().ok()?.remove(&handle)?;
            slot.lock().ok()?.take()?;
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
}
