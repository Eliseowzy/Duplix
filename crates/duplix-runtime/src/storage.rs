//! Transactional, opt-in execution storage. No screenshots, keys or audio.
//! A full snapshot includes all accepted facts, deduplication and the outbox.
use duplix_shell::{Journal, Result, Shell};
use duplix_types::Initial;
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use std::path::Path;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    Memory,
    Journal,
    Full,
}

pub struct Store {
    db: Connection,
}
pub struct Run {
    shell: Shell,
    version: i64,
    mode: Mode,
    owner: String,
}
fn io<T>(_: T) -> &'static str {
    "storage failure"
}
impl Run {
    pub(crate) fn memory_writer(&mut self) -> Result<&mut Shell> {
        if self.mode != Mode::Memory {
            return Err("persistent writer required");
        }
        Ok(&mut self.shell)
    }
    pub fn shell(&self) -> &Shell {
        &self.shell
    }
    pub fn memory(initial: Initial) -> Result<Self> {
        Ok(Self {
            shell: Shell::new(initial)?,
            version: 0,
            mode: Mode::Memory,
            owner: String::new(),
        })
    }
}
impl Store {
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let db = Connection::open(path).map_err(io)?;
        db.execute_batch("PRAGMA synchronous=FULL; PRAGMA secure_delete=ON;
 CREATE TABLE IF NOT EXISTS runs(owner TEXT NOT NULL,task TEXT NOT NULL,run TEXT NOT NULL,
 version INTEGER NOT NULL,journal BLOB NOT NULL,snapshot BLOB,PRIMARY KEY(owner,task),UNIQUE(run));
 CREATE TABLE IF NOT EXISTS governance(id INTEGER PRIMARY KEY CHECK(id=1),version INTEGER NOT NULL,body BLOB NOT NULL);").map_err(io)?;
        Ok(Self { db })
    }
    pub fn create(&mut self, owner: &str, initial: Initial, mode: Mode) -> Result<Run> {
        if mode == Mode::Memory {
            return Run::memory(initial);
        }
        if owner.is_empty() {
            return Err("missing owner");
        }
        let shell = Shell::new(initial)?;
        let j = shell.journal();
        let snap = if mode == Mode::Full {
            Some(serde_json::to_vec(&shell).map_err(io)?)
        } else {
            None
        };
        self.db
            .execute(
                "INSERT INTO runs VALUES(?1,?2,?3,0,?4,?5)",
                params![
                    owner,
                    j.task,
                    j.run,
                    serde_json::to_vec(j).map_err(io)?,
                    snap
                ],
            )
            .map_err(io)?;
        Ok(Run {
            shell,
            version: 0,
            mode,
            owner: owner.into(),
        })
    }
    pub fn inspect_file(path: impl AsRef<Path>, owner: &str, task: &str) -> Result<Journal> {
        let db = Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
            .map_err(io)?;
        Self { db }.inspect(owner, task)
    }
    pub fn inspect(&self, owner: &str, task: &str) -> Result<Journal> {
        let raw: Vec<u8> = self
            .db
            .query_row(
                "SELECT journal FROM runs WHERE owner=?1 AND task=?2",
                params![owner, task],
                |r| r.get(0),
            )
            .map_err(io)?;
        serde_json::from_slice(&raw).map_err(io)
    }
    pub fn resume(&mut self, owner: &str, task: &str, binding: &str) -> Result<Run> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(io)?;
        let (version,snapshot,journal):(i64,Vec<u8>,Vec<u8>)=tx.query_row(
            "SELECT version,snapshot,journal FROM runs WHERE owner=?1 AND task=?2 AND snapshot IS NOT NULL",
            params![owner,task],
            |r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))
        ).map_err(io)?;
        let shell: Shell = serde_json::from_slice(&snapshot).map_err(io)?;
        shell.verify()?;
        if shell.state().initial().binding != binding
            || shell.journal().task != task
            || serde_json::to_vec(shell.journal()).map_err(io)? != journal
        {
            return Err("invalid recovery facts");
        }
        // Fence every pre-crash writer. An outstanding dispatch never gets another start signal.
        tx.execute(
            "UPDATE runs SET version=version+1 WHERE owner=?1 AND task=?2",
            params![owner, task],
        )
        .map_err(io)?;
        tx.commit().map_err(io)?;
        Ok(Run {
            shell,
            mode: Mode::Full,
            version: version + 1,
            owner: owner.into(),
        })
    }
    pub fn update<T>(
        &mut self,
        run: &mut Run,
        change: impl FnOnce(&mut Shell) -> Result<T>,
    ) -> Result<T> {
        let mut next = run.shell.clone();
        let output = change(&mut next)?;
        if run.mode != Mode::Memory {
            let j = next.journal();
            let snapshot = if run.mode == Mode::Full {
                Some(serde_json::to_vec(&next).map_err(io)?)
            } else {
                None
            };
            let tx = self
                .db
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(io)?;
            let n=tx.execute("UPDATE runs SET version=version+1,journal=?1,snapshot=?2 WHERE owner=?3 AND run=?4 AND version=?5",params![serde_json::to_vec(j).map_err(io)?,snapshot,run.owner,j.run,run.version]).map_err(io)?;
            if n != 1 {
                return Err("stale writer");
            }
            tx.commit().map_err(io)?;
        }
        run.version += 1;
        run.shell = next;
        Ok(output)
    }
    pub fn erase(&mut self, owner: &str, task: &str) -> Result<()> {
        if self
            .db
            .execute(
                "DELETE FROM runs WHERE owner=?1 AND task=?2",
                params![owner, task],
            )
            .map_err(io)?
            != 1
        {
            return Err("unknown task");
        }
        Ok(())
    }
    pub(crate) fn governance(&mut self) -> Result<(i64, Vec<u8>)> {
        Ok(self
            .db
            .query_row("SELECT version,body FROM governance WHERE id=1", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .optional()
            .map_err(io)?
            .unwrap_or_default())
    }
    pub(crate) fn publish(&mut self, version: i64, body: Vec<u8>) -> Result<()> {
        let n = if version == 0 {
            self.db
                .execute("INSERT INTO governance VALUES(1,1,?1)", [body])
        } else {
            self.db.execute(
                "UPDATE governance SET version=version+1,body=?1 WHERE version=?2",
                params![body, version],
            )
        }
        .map_err(io)?;
        if n != 1 {
            return Err("configuration conflict");
        }
        Ok(())
    }
}
