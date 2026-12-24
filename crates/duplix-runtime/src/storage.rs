//! Transactional, opt-in execution storage. No screenshots, keys or audio.
//! A full snapshot includes all accepted facts, deduplication and the outbox.
use crate::adaptation::{Binding, Registry};
use duplix_shell::{Journal, Result, Shell};
use duplix_types::{Impact, Initial};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use std::path::Path;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    Memory,
    Journal,
    Full,
}

/// The authenticated subject comes from the local adapter. Neither the task
/// nor the command ID is a capability. Times are seconds since the Unix epoch.
pub struct Retention<'a> {
    pub command: &'a str,
    pub issued: i64,
    pub expires: i64,
}
pub struct Store {
    db: Connection,
}
// The snapshot must remember which independent records it requires. A missing
// association must never turn a previously governed Run into a standalone one.
type Link = Option<(String, i64, i64)>;
type Adoption = Option<(String, i64)>;
type Snapshot = (u8, Link, Adoption, Shell);
fn associations(db: &Connection, owner: &str, task: &str, run: &str) -> Result<(Link, Adoption)> {
    let link = db
        .query_row(
            "SELECT command,issued,expires FROM links WHERE owner=?1 AND task=?2",
            params![owner, task],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .optional()
        .map_err(io)?;
    let adoption = db
        .query_row(
            "SELECT proposal,generation FROM adoptions WHERE run=?1",
            [run],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(io)?;
    Ok((link, adoption))
}
pub struct Run {
    dependencies: (Link, Adoption),
    shell: Shell,
    version: i64,
    mode: Mode,
    owner: String,
}
fn prevent_reuse(db: &Connection, owner: &str, run: &str, command: Option<&str>) -> Result<()> {
    let used: bool = db
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM past_journals WHERE run=?1 OR (owner=?2 AND command=?3))",
            params![run, owner, command],
            |r| r.get(0),
        )
        .map_err(io)?;
    if used {
        return Err("retired identity");
    }
    Ok(())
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
            dependencies: (None, None),
            shell: Shell::new(initial)?,
            version: 0,
            mode: Mode::Memory,
            owner: String::new(),
        })
    }
}
impl Store {
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let mut db = Connection::open(path).map_err(io)?;
        db.execute_batch("PRAGMA synchronous=FULL; PRAGMA secure_delete=ON;")
            .map_err(io)?;
        // Each task may create a private database. Initialize the schema and
        // version atomically, without one durable sync per table.
        let tx = db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(io)?;
        let format: i64 = tx
            .pragma_query_value(None, "user_version", |r| r.get(0))
            .map_err(io)?;
        if !(0..=1).contains(&format) {
            return Err("unsupported storage version");
        }
        tx.execute_batch("CREATE TABLE IF NOT EXISTS runs(owner TEXT NOT NULL,task TEXT NOT NULL,run TEXT NOT NULL,
 version INTEGER NOT NULL,journal BLOB NOT NULL,snapshot BLOB,PRIMARY KEY(owner,task),UNIQUE(run));
 CREATE TABLE IF NOT EXISTS links(owner TEXT NOT NULL,task TEXT NOT NULL,command TEXT NOT NULL,
 issued INTEGER NOT NULL,expires INTEGER NOT NULL, PRIMARY KEY(owner,task), UNIQUE(owner,command));
 CREATE TABLE IF NOT EXISTS past_journals(owner TEXT NOT NULL,task TEXT NOT NULL,run TEXT PRIMARY KEY,
 command TEXT NOT NULL, issued INTEGER NOT NULL, expires INTEGER NOT NULL,journal BLOB NOT NULL,UNIQUE(owner,command));
 CREATE TABLE IF NOT EXISTS adoptions(run TEXT PRIMARY KEY,proposal TEXT NOT NULL,generation INTEGER NOT NULL);
 CREATE TABLE IF NOT EXISTS governance(id INTEGER PRIMARY KEY CHECK(id=1),version INTEGER NOT NULL,body BLOB NOT NULL);").map_err(io)?;
        if format == 0 {
            tx.pragma_update(None, "user_version", 1).map_err(io)?;
        }
        tx.commit().map_err(io)?;
        Ok(Self { db })
    }
    pub fn create(&mut self, owner: &str, initial: Initial, mode: Mode) -> Result<Run> {
        if mode == Mode::Memory {
            return Run::memory(initial);
        }
        if owner.is_empty() {
            return Err("missing owner");
        }
        self.create_inner(owner, initial, mode, None, None)
    }
    pub fn retain(
        &mut self,
        owner: &str,
        initial: Initial,
        mode: Mode,
        retention: Retention<'_>,
    ) -> Result<Run> {
        if mode == Mode::Memory
            || owner.is_empty()
            || retention.command.is_empty()
            || retention.issued < 0
            || retention.expires <= retention.issued
        {
            return Err("invalid retention");
        }
        self.create_inner(owner, initial, mode, Some(retention), None)
    }
    /// Lock the configuration writer through revision zero (or dispatch).
    /// The opt-in run database commits the adoption in its own journal. No
    /// task data is written to configuration storage in any retention mode.
    pub(crate) fn with_selection<T>(
        path: &str,
        stamp: &str,
        current: bool,
        body: impl FnOnce() -> Result<T>,
    ) -> Result<T> {
        let mut db = Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE)
            .map_err(io)?;
        db.busy_timeout(std::time::Duration::ZERO).map_err(io)?;
        let tx = db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(io)?;
        let format: i64 = tx
            .pragma_query_value(None, "user_version", |r| r.get(0))
            .map_err(io)?;
        if format != 1 {
            return Err("unsupported configuration");
        }
        let bytes: Vec<u8> = tx
            .query_row("SELECT body FROM governance WHERE id=1", [], |r| r.get(0))
            .map_err(io)?;
        let registry: Registry = serde_json::from_slice(&bytes).map_err(io)?;
        if !registry.allows(stamp, current) {
            return Err("configuration invalidated");
        }
        let result = body()?;
        tx.commit().map_err(io)?;
        Ok(result)
    }
    /// Revision zero and the adoption decision share a SQLite write lock.
    /// A concurrent change invalidates the prepared binding instead of mixing versions.
    pub fn create_bound(
        &mut self,
        owner: &str,
        initial: Initial,
        mode: Mode,
        scopes: &[&str],
        expected: &Binding,
    ) -> Result<Run> {
        if owner.is_empty() || initial.binding != expected.id || mode == Mode::Memory {
            return Err("invalid adoption");
        }
        self.create_inner(owner, initial, mode, None, Some((scopes, expected)))
    }
    fn create_inner(
        &mut self,
        owner: &str,
        initial: Initial,
        mode: Mode,
        retention: Option<Retention<'_>>,
        adopt: Option<(&[&str], &Binding)>,
    ) -> Result<Run> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(io)?;
        prevent_reuse(
            &tx,
            owner,
            &initial.run,
            retention.as_ref().map(|r| r.command),
        )?;
        if let Some((scopes, expected)) = adopt {
            let bytes: Vec<u8> = tx
                .query_row("SELECT body FROM governance WHERE id=1", [], |r| r.get(0))
                .map_err(io)?;
            let registry: Registry = serde_json::from_slice(&bytes).map_err(io)?;
            let (proposal, binding) = registry.selection(scopes)?;
            if binding != expected {
                return Err("binding changed");
            }
            tx.execute(
                "INSERT INTO adoptions VALUES(?1,?2,?3)",
                params![
                    initial.run,
                    proposal,
                    i64::try_from(registry.generation()).map_err(io)?
                ],
            )
            .map_err(io)?;
        }
        let shell = Shell::new(initial)?;
        let j = shell.journal();
        if let Some(r) = retention {
            tx.execute(
                "INSERT INTO links VALUES(?1,?2,?3,?4,?5)",
                params![owner, j.task, r.command, r.issued, r.expires],
            )
            .map_err(io)?;
        }
        let dependencies = associations(&tx, owner, &j.task, &j.run)?;
        let snap = if mode == Mode::Full {
            Some(serde_json::to_vec(&(1u8, &dependencies.0, &dependencies.1, &shell)).map_err(io)?)
        } else {
            None
        };
        tx.execute(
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
        tx.commit().map_err(io)?;
        Ok(Run {
            shell,
            dependencies,
            version: 0,
            mode,
            owner: owner.into(),
        })
    }
    pub(crate) fn read_only(path: impl AsRef<Path>) -> Result<Self> {
        let db = Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
            .map_err(io)?;
        let format: i64 = db
            .pragma_query_value(None, "user_version", |r| r.get(0))
            .map_err(io)?;
        if !(0..=1).contains(&format) {
            return Err("unsupported storage version");
        }
        Ok(Self { db })
    }
    pub fn inspect_file(path: impl AsRef<Path>, owner: &str, task: &str) -> Result<Journal> {
        Self::read_only(path)?.inspect(owner, task)
    }
    pub fn inspect(&self, owner: &str, task: &str) -> Result<Journal> {
        let (id, raw): (String, Vec<u8>) = self
            .db
            .query_row(
                "SELECT run,journal FROM runs WHERE owner=?1 AND task=?2",
                params![owner, task],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .map_err(io)?;
        let journal: Journal = serde_json::from_slice(&raw).map_err(io)?;
        if journal.task != task || journal.run != id {
            return Err("journal identity mismatch");
        }
        Ok(journal)
    }
    /// Expired and missing associations both require manual reconciliation.
    pub fn lookup(
        &self,
        owner: &str,
        task: &str,
        original: Option<&str>,
        now: i64,
    ) -> Result<Journal> {
        let (run, raw): (String, Vec<u8>) = self
            .db
            .query_row(
                "SELECT run,journal FROM runs JOIN links USING(owner,task)
          WHERE owner=?1 AND task=?2 AND (?3 IS NULL OR command=?3) AND issued<=?4 AND ?4<expires
          UNION ALL SELECT run,journal FROM past_journals
          WHERE owner=?1 AND task=?2 AND command=?3 AND issued<=?4 AND ?4<expires",
                params![owner, task, original, now],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .map_err(|_| "cannot verify")?;
        let j: Journal = serde_json::from_slice(&raw).map_err(io)?;
        if j.task != task || j.run != run {
            return Err("cannot verify");
        }
        Ok(j)
    }
    /// A new command may replace a journal-only writer only after a positive
    /// external non-execution receipt. Keep the old command queryable. The new
    /// Shell has no pending work, permits, approvals or events from its predecessor.
    pub fn retry_journal(
        &mut self,
        owner: &str,
        previous: &str,
        initial: Initial,
        retention: Retention<'_>,
    ) -> Result<Run> {
        if owner.is_empty()
            || previous.is_empty()
            || previous == initial.run
            || retention.command.is_empty()
            || retention.issued < 0
            || retention.issued >= retention.expires
        {
            return Err("invalid retry identity");
        }
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(io)?;
        prevent_reuse(&tx, owner, &initial.run, Some(retention.command))?;
        let raw: Vec<u8> = tx
            .query_row(
                "SELECT journal FROM runs JOIN links USING(owner,task)
             WHERE owner=?1 AND task=?2 AND run=?3 AND snapshot IS NULL AND command<>?4
             AND issued<=?5 AND ?5<expires AND NOT EXISTS(SELECT 1 FROM adoptions WHERE run=?3)",
                params![
                    owner,
                    initial.task,
                    previous,
                    retention.command,
                    retention.issued
                ],
                |r| r.get(0),
            )
            .map_err(|_| "cannot verify")?;
        let prior: Journal = serde_json::from_slice(&raw).map_err(io)?;
        if prior.task!=initial.task || prior.run!=previous || prior.attempts.is_empty()
            || prior.attempts.values().any(|a| a.status!=duplix_shell::Status::NotExecuted
                || !matches!(&a.impact, Some(i) if i.known==0 && i.uncertain==0 && i.remaining>0)){
            return Err("external effect not cleared");
        }
        let shell = Shell::new(initial)?;
        let j = shell.journal();
        let archived = tx
            .execute(
                "INSERT INTO past_journals SELECT owner,task,run,command,issued,expires,journal
            FROM runs JOIN links USING(owner,task) WHERE owner=?1 AND task=?2 AND run=?3",
                params![owner, j.task, previous],
            )
            .map_err(io)?;
        let linked = tx
            .execute(
                "UPDATE links SET command=?3,issued=?4,expires=?5 WHERE owner=?1 AND task=?2",
                params![
                    owner,
                    j.task,
                    retention.command,
                    retention.issued,
                    retention.expires
                ],
            )
            .map_err(io)?;
        let replaced = tx
            .execute(
                "UPDATE runs SET run=?3,version=0,journal=?4 WHERE owner=?1 AND run=?2",
                params![owner, previous, j.run, serde_json::to_vec(j).map_err(io)?],
            )
            .map_err(io)?;
        if (archived, linked, replaced) != (1, 1, 1) {
            return Err("retry conflict");
        }
        let dependencies = associations(&tx, owner, &j.task, &j.run)?;
        tx.commit().map_err(io)?;
        Ok(Run {
            dependencies,
            shell,
            version: 0,
            mode: Mode::Journal,
            owner: owner.into(),
        })
    }
    /// Reconciliation is deliberately separate from reopening a full Run.
    pub fn settle_log(
        &mut self,
        owner: &str,
        task: &str,
        run: &str,
        revision: u64,
        impact: Impact,
        now: i64,
    ) -> Result<()> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(io)?;
        let bytes:Vec<u8>=tx.query_row("SELECT journal FROM runs JOIN links USING(owner,task)
            WHERE owner=?1 AND task=?2 AND run=?3 AND snapshot IS NULL AND issued<=?4 AND ?4<expires",
            params![owner,task,run,now],|r|r.get(0)).map_err(io)?;
        let mut j: Journal = serde_json::from_slice(&bytes).map_err(io)?;
        if j.run != run || j.task != task {
            return Err("identity mismatch");
        }
        j.settle(revision, impact)?;
        tx.execute(
            "UPDATE runs SET journal=?1,version=version+1 WHERE run=?2",
            params![serde_json::to_vec(&j).map_err(io)?, run],
        )
        .map_err(io)?;
        tx.commit().map_err(io)
    }
    pub fn resume(&mut self, owner: &str, task: &str, binding: &str) -> Result<Run> {
        self.recover(owner, task, binding, None)
    }
    pub fn recover(
        &mut self,
        owner: &str,
        task: &str,
        binding: &str,
        authorization: Option<(&str, i64)>,
    ) -> Result<Run> {
        self.recover_checked(owner, task, binding, authorization, |_| Ok(()))
    }
    pub(crate) fn recover_checked(
        &mut self,
        owner: &str,
        task: &str,
        binding: &str,
        authorization: Option<(&str, i64)>,
        check: impl FnOnce(&Shell) -> Result<()>,
    ) -> Result<Run> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(io)?;
        let link: Option<(String, i64, i64)> = tx
            .query_row(
                "SELECT command,issued,expires FROM links WHERE owner=?1 AND task=?2",
                params![owner, task],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()
            .map_err(io)?;
        match (link, authorization) {
            (None, None) => {}
            (Some((command, issued, expires)), Some((id, now)))
                if id == command && issued <= now && now < expires => {}
            _ => return Err("recovery not authorized"),
        }
        let (version,snapshot,journal,run):(i64,Vec<u8>,Vec<u8>,String)=tx.query_row(
            "SELECT version,snapshot,journal,run FROM runs WHERE owner=?1 AND task=?2 AND snapshot IS NOT NULL",
            params![owner,task],
            |r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?))
        ).map_err(io)?;
        let (format, required_link, required_adoption, mut shell): Snapshot =
            serde_json::from_slice(&snapshot).map_err(io)?;
        let dependencies = associations(&tx, owner, task, &shell.journal().run)?;
        if format != 1 || dependencies != (required_link, required_adoption) {
            return Err("missing or changed recovery evidence");
        }
        shell.verify()?;
        if shell.state().initial().binding != binding
            || shell.journal().task != task
            || shell.journal().run != run
            || serde_json::to_vec(shell.journal()).map_err(io)? != journal
        {
            return Err("invalid recovery facts");
        }
        check(&shell)?;
        shell.retire_precrash_claim()?;
        // Fence every pre-crash writer. An outstanding dispatch never gets another start signal.
        tx.execute(
            "UPDATE runs SET version=version+1,snapshot=?3 WHERE owner=?1 AND task=?2",
            params![
                owner,
                task,
                serde_json::to_vec(&(1u8, &dependencies.0, &dependencies.1, &shell)).map_err(io)?
            ],
        )
        .map_err(io)?;
        tx.commit().map_err(io)?;
        Ok(Run {
            shell,
            dependencies,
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
                Some(
                    serde_json::to_vec(&(1u8, &run.dependencies.0, &run.dependencies.1, &next))
                        .map_err(io)?,
                )
            } else {
                None
            };
            let tx = self
                .db
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(io)?;
            let adopted = run.dependencies.1.as_ref();
            let fresh = &next.entries()[run.shell.entries().len()..];
            let dispatch = j.attempts.iter().any(|(id, a)| {
                a.status == duplix_shell::Status::Dispatching
                    && run
                        .shell
                        .journal()
                        .attempts
                        .get(id)
                        .is_none_or(|old| old.status != a.status)
            });
            let judgments = fresh
                .iter()
                .filter_map(|e| match &e.command.input.event {
                    duplix_shell::Event::Judgment { report, allow } => Some((report, *allow)),
                    _ => None,
                })
                .collect::<Vec<_>>();
            if dispatch && associations(&tx, &run.owner, &j.task, &j.run)? != run.dependencies {
                return Err("missing or changed dispatch evidence");
            }
            if (dispatch && adopted.is_some()) || !judgments.is_empty() {
                let bytes: Vec<u8> = tx
                    .query_row("SELECT body FROM governance WHERE id=1", [], |r| r.get(0))
                    .map_err(io)?;
                let registry: Registry = serde_json::from_slice(&bytes).map_err(io)?;
                if dispatch
                    && let Some((id, generation)) = adopted
                    && !registry.permits_adoption(id, *generation, &next.state().initial().binding)
                {
                    return Err("execution dependency revoked");
                }
                for (report, allow) in judgments {
                    if !allow
                        || !registry
                            .evaluation
                            .valid(report, &next.state().initial().binding)
                    {
                        return Err("judgment withdrawn");
                    }
                }
            }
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
    pub fn adoption(&self, owner: &str, run: &str) -> Result<(String, i64)> {
        self.db.query_row("SELECT proposal,generation FROM adoptions JOIN runs USING(run) WHERE owner=?1 AND run=?2",params![owner,run],|r|Ok((r.get(0)?,r.get(1)?))).map_err(io)
    }
    pub fn erase(&mut self, owner: &str, task: &str) -> Result<()> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(io)?;
        tx.execute(
            "DELETE FROM past_journals WHERE owner=?1 AND task=?2",
            params![owner, task],
        )
        .map_err(io)?;
        tx.execute(
            "DELETE FROM adoptions WHERE run IN (SELECT run FROM runs WHERE owner=?1 AND task=?2)",
            params![owner, task],
        )
        .map_err(io)?;
        tx.execute(
            "DELETE FROM links WHERE owner=?1 AND task=?2",
            params![owner, task],
        )
        .map_err(io)?;
        if tx
            .execute(
                "DELETE FROM runs WHERE owner=?1 AND task=?2",
                params![owner, task],
            )
            .map_err(io)?
            != 1
        {
            return Err("unknown task");
        }
        tx.commit().map_err(io)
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
