use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use rusqlite::{params, Connection, OptionalExtension, Transaction};
use serde::{Deserialize, Serialize};
use thiserror::Error;

const SCHEMA_VERSION: &str = "1";

const SCHEMA_SQL: &str = r#"
CREATE TABLE IF NOT EXISTS meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS chapters (
    chapter_idx INTEGER PRIMARY KEY,
    title       TEXT NOT NULL,
    start_pos   INTEGER NOT NULL,
    end_pos     INTEGER NOT NULL,
    char_count  INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS scopes (
    id                INTEGER PRIMARY KEY AUTOINCREMENT,
    label             TEXT NOT NULL,
    start_chapter_idx INTEGER NOT NULL,
    end_chapter_idx   INTEGER,
    created_at        INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS scope_chapters (
    scope_id          INTEGER NOT NULL REFERENCES scopes(id) ON DELETE CASCADE,
    chapter_idx       INTEGER NOT NULL REFERENCES chapters(chapter_idx) ON DELETE CASCADE,
    status            TEXT NOT NULL DEFAULT 'pending',
    indexed_up_to_pos INTEGER NOT NULL DEFAULT 0,
    partial_text_len  INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (scope_id, chapter_idx)
);

CREATE TABLE IF NOT EXISTS entities (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    scope_id        INTEGER NOT NULL REFERENCES scopes(id) ON DELETE CASCADE,
    code            TEXT NOT NULL,
    canonical_name  TEXT NOT NULL,
    importance      TEXT NOT NULL DEFAULT 'supporting',
    first_seen_pos  INTEGER NOT NULL,
    chapter_idx     INTEGER NOT NULL,
    is_partial      INTEGER NOT NULL DEFAULT 0,
    UNIQUE(scope_id, code)
);

CREATE TABLE IF NOT EXISTS entity_aliases (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    scope_id    INTEGER NOT NULL REFERENCES scopes(id) ON DELETE CASCADE,
    entity_id   INTEGER NOT NULL REFERENCES entities(id) ON DELETE CASCADE,
    alias       TEXT NOT NULL,
    unlock_pos  INTEGER NOT NULL,
    chapter_idx INTEGER NOT NULL,
    is_partial  INTEGER NOT NULL DEFAULT 0,
    UNIQUE(entity_id, alias)
);

CREATE TABLE IF NOT EXISTS entity_identities (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    scope_id      INTEGER NOT NULL REFERENCES scopes(id) ON DELETE CASCADE,
    entity_id     INTEGER NOT NULL REFERENCES entities(id) ON DELETE CASCADE,
    unlock_pos    INTEGER NOT NULL,
    chapter_idx   INTEGER NOT NULL,
    identity_text TEXT NOT NULL,
    status        TEXT NOT NULL DEFAULT 'unknown',
    quote         TEXT NOT NULL DEFAULT '',
    is_partial    INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS events (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    scope_id    INTEGER NOT NULL REFERENCES scopes(id) ON DELETE CASCADE,
    unlock_pos  INTEGER NOT NULL,
    chapter_idx INTEGER NOT NULL,
    summary     TEXT NOT NULL,
    quote       TEXT NOT NULL DEFAULT '',
    is_partial  INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS event_participants (
    event_id  INTEGER NOT NULL REFERENCES events(id) ON DELETE CASCADE,
    entity_id INTEGER NOT NULL REFERENCES entities(id) ON DELETE CASCADE,
    PRIMARY KEY (event_id, entity_id)
);

CREATE TABLE IF NOT EXISTS testimonies (
    id                INTEGER PRIMARY KEY AUTOINCREMENT,
    scope_id          INTEGER NOT NULL REFERENCES scopes(id) ON DELETE CASCADE,
    unlock_pos        INTEGER NOT NULL,
    chapter_idx       INTEGER NOT NULL,
    speaker_entity_id INTEGER NOT NULL REFERENCES entities(id) ON DELETE CASCADE,
    topic             TEXT NOT NULL,
    claim             TEXT NOT NULL,
    quote             TEXT NOT NULL DEFAULT '',
    is_partial        INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS testimony_subjects (
    testimony_id INTEGER NOT NULL REFERENCES testimonies(id) ON DELETE CASCADE,
    entity_id    INTEGER NOT NULL REFERENCES entities(id) ON DELETE CASCADE,
    PRIMARY KEY (testimony_id, entity_id)
);

CREATE TABLE IF NOT EXISTS entity_merges (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    scope_id       INTEGER NOT NULL REFERENCES scopes(id) ON DELETE CASCADE,
    from_entity_id INTEGER NOT NULL REFERENCES entities(id) ON DELETE CASCADE,
    to_entity_id   INTEGER NOT NULL REFERENCES entities(id) ON DELETE CASCADE,
    reveal_pos     INTEGER NOT NULL,
    chapter_idx    INTEGER NOT NULL,
    reason         TEXT NOT NULL DEFAULT '',
    is_partial     INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS idx_entities_scope_pos     ON entities(scope_id, first_seen_pos);
CREATE INDEX IF NOT EXISTS idx_aliases_scope_pos      ON entity_aliases(scope_id, unlock_pos);
CREATE INDEX IF NOT EXISTS idx_identities_ent_pos     ON entity_identities(entity_id, unlock_pos);
CREATE INDEX IF NOT EXISTS idx_events_scope_pos       ON events(scope_id, unlock_pos);
CREATE INDEX IF NOT EXISTS idx_testimonies_scope_pos  ON testimonies(scope_id, unlock_pos);
CREATE INDEX IF NOT EXISTS idx_merges_scope_pos       ON entity_merges(scope_id, reveal_pos);
"#;

#[derive(Debug, Error)]
pub enum DbError {
    #[error("SQLite error: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("Invalid pragma name: {0}")]
    InvalidPragma(String),
    #[error("Scope chapter state not found for scope {scope_id}, chapter {chapter_idx}")]
    ScopeChapterNotFound { scope_id: i64, chapter_idx: i64 },
}

pub type Result<T> = std::result::Result<T, DbError>;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChapterRecord {
    pub chapter_idx: i64,
    pub title: String,
    pub start_pos: i64,
    pub end_pos: i64,
    pub char_count: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScopeRecord {
    pub id: i64,
    pub label: String,
    pub start_chapter_idx: i64,
    pub end_chapter_idx: Option<i64>,
    pub created_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScopeChapterState {
    pub status: String,
    pub indexed_up_to_pos: i64,
    pub partial_text_len: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PromptEntitySummary {
    pub id: i64,
    pub code: String,
    pub canonical_name: String,
    pub aliases: Vec<String>,
    pub latest_identity: String,
    pub latest_status: String,
}

/// SQLite storage layer with multi-scope isolation and FAT32-safe settings.
pub struct Database {
    conn: Connection,
}

/// Active SQLite transaction exposing the same read/write operations as [`Database`].
pub struct DbTx<'a> {
    tx: Transaction<'a>,
}

impl Database {
    /// Opens (or creates) a SQLite database at `path` with FAT32-compatible PRAGMAs and full schema.
    pub fn open(path: &Path) -> Result<Self> {
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                std::fs::create_dir_all(parent)?;
            }
        }
        let conn = Connection::open(path)?;
        Self::init_connection(conn)
    }

    /// Opens an in-memory SQLite database for testing.
    pub fn open_in_memory() -> Result<Self> {
        let conn = Connection::open_in_memory()?;
        Self::init_connection(conn)
    }

    fn init_connection(conn: Connection) -> Result<Self> {
        // Kindle /mnt/us uses FAT32/vfat without mmap-safe shared memory; WAL is forbidden.
        conn.execute_batch(
            "PRAGMA busy_timeout = 3000;\n\
             PRAGMA journal_mode = DELETE;\n\
             PRAGMA synchronous = NORMAL;\n\
             PRAGMA foreign_keys = ON;",
        )?;
        conn.execute_batch(SCHEMA_SQL)?;
        conn.execute(
            "INSERT OR IGNORE INTO meta (key, value) VALUES ('schema_version', ?1)",
            params![SCHEMA_VERSION],
        )?;
        Ok(Self { conn })
    }

    /// Starts an explicit SQLite transaction (`BEGIN DEFERRED`).
    pub fn begin_transaction(&mut self) -> Result<DbTx<'_>> {
        let tx = self.conn.transaction()?;
        Ok(DbTx { tx })
    }

    /// Runs `f` inside an atomic SQLite transaction, committing on `Ok` and rolling back on `Err`.
    pub fn with_transaction<F, T>(&mut self, f: F) -> Result<T>
    where
        F: FnOnce(&DbTx<'_>) -> Result<T>,
    {
        let tx = self.begin_transaction()?;
        let out = f(&tx)?;
        tx.commit()?;
        Ok(out)
    }

    /// Queries a single PRAGMA value as `String`.
    pub fn pragma_string(&self, name: &str) -> Result<String> {
        ops::pragma_string(&self.conn, name)
    }

    /// Queries a single PRAGMA value as `i64`.
    pub fn pragma_i64(&self, name: &str) -> Result<i64> {
        ops::pragma_i64(&self.conn, name)
    }

    fn as_conn(&self) -> &Connection {
        &self.conn
    }
}

impl<'a> DbTx<'a> {
    pub(crate) fn entity_name(&self, entity_id: i64) -> Result<String> {
        Ok(self.tx.query_row(
            "SELECT canonical_name FROM entities WHERE id = ?1",
            params![entity_id],
            |row| row.get(0),
        )?)
    }

    pub(crate) fn identity_at(&self, entity_id: i64, pos: i64) -> Result<(String, String)> {
        let identity = self
            .tx
            .query_row(
                "SELECT identity_text, status FROM entity_identities \
             WHERE entity_id = ?1 AND unlock_pos <= ?2 \
             ORDER BY unlock_pos DESC, id DESC LIMIT 1",
                params![entity_id, pos],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?;
        Ok(identity.unwrap_or_else(|| (String::new(), "unknown".to_owned())))
    }

    /// Commits the transaction.
    pub fn commit(self) -> Result<()> {
        self.tx.commit()?;
        Ok(())
    }

    /// Explicitly rolls back the transaction.
    pub fn rollback(self) -> Result<()> {
        self.tx.rollback()?;
        Ok(())
    }

    fn as_conn(&self) -> &Connection {
        &self.tx
    }
}

macro_rules! impl_db_ops {
    ($ty:ty) => {
        impl $ty {
            pub fn get_meta(&self, key: &str) -> Result<Option<String>> {
                ops::get_meta(self.as_conn(), key)
            }

            pub fn set_meta(&self, key: &str, value: &str) -> Result<()> {
                ops::set_meta(self.as_conn(), key, value)
            }

            pub fn upsert_chapters(&self, chapters: &[ChapterRecord]) -> Result<()> {
                ops::upsert_chapters(self.as_conn(), chapters)
            }

            pub fn list_chapters(&self) -> Result<Vec<ChapterRecord>> {
                ops::list_chapters(self.as_conn())
            }

            pub fn get_chapter(&self, chapter_idx: i64) -> Result<Option<ChapterRecord>> {
                ops::get_chapter(self.as_conn(), chapter_idx)
            }

            pub fn create_scope(
                &self,
                label: &str,
                start_chapter_idx: i64,
                end_chapter_idx: Option<i64>,
            ) -> Result<i64> {
                ops::create_scope(self.as_conn(), label, start_chapter_idx, end_chapter_idx)
            }

            pub fn get_scope(&self, scope_id: i64) -> Result<Option<ScopeRecord>> {
                ops::get_scope(self.as_conn(), scope_id)
            }

            pub fn delete_scope(&self, scope_id: i64) -> Result<bool> {
                ops::delete_scope(self.as_conn(), scope_id)
            }

            pub fn get_scope_chapter_state(
                &self,
                scope_id: i64,
                chapter_idx: i64,
            ) -> Result<ScopeChapterState> {
                ops::get_scope_chapter_state(self.as_conn(), scope_id, chapter_idx)
            }

            pub fn update_scope_chapter_state(
                &self,
                scope_id: i64,
                chapter_idx: i64,
                status: &str,
                indexed_up_to_pos: i64,
                partial_text_len: i64,
            ) -> Result<()> {
                ops::update_scope_chapter_state(
                    self.as_conn(),
                    scope_id,
                    chapter_idx,
                    status,
                    indexed_up_to_pos,
                    partial_text_len,
                )
            }

            pub fn next_entity_code(&self, scope_id: i64) -> Result<String> {
                ops::next_entity_code(self.as_conn(), scope_id)
            }

            pub fn find_entity_by_name_or_alias(
                &self,
                scope_id: i64,
                name: &str,
            ) -> Result<Option<i64>> {
                ops::find_entity_by_name_or_alias(self.as_conn(), scope_id, name)
            }

            pub fn find_entity_by_code(&self, scope_id: i64, code: &str) -> Result<Option<i64>> {
                ops::find_entity_by_code(self.as_conn(), scope_id, code)
            }

            #[allow(clippy::too_many_arguments)]
            pub fn insert_entity(
                &self,
                scope_id: i64,
                code: &str,
                canonical_name: &str,
                importance: &str,
                first_seen_pos: i64,
                chapter_idx: i64,
                is_partial: bool,
            ) -> Result<i64> {
                ops::insert_entity(
                    self.as_conn(),
                    scope_id,
                    code,
                    canonical_name,
                    importance,
                    first_seen_pos,
                    chapter_idx,
                    is_partial,
                )
            }

            pub fn insert_alias(
                &self,
                scope_id: i64,
                entity_id: i64,
                alias: &str,
                unlock_pos: i64,
                chapter_idx: i64,
                is_partial: bool,
            ) -> Result<i64> {
                ops::insert_alias(
                    self.as_conn(),
                    scope_id,
                    entity_id,
                    alias,
                    unlock_pos,
                    chapter_idx,
                    is_partial,
                )
            }

            #[allow(clippy::too_many_arguments)]
            pub fn insert_identity(
                &self,
                scope_id: i64,
                entity_id: i64,
                unlock_pos: i64,
                chapter_idx: i64,
                identity_text: &str,
                status: &str,
                quote: &str,
                is_partial: bool,
            ) -> Result<i64> {
                ops::insert_identity(
                    self.as_conn(),
                    scope_id,
                    entity_id,
                    unlock_pos,
                    chapter_idx,
                    identity_text,
                    status,
                    quote,
                    is_partial,
                )
            }

            #[allow(clippy::too_many_arguments)]
            pub fn insert_event(
                &self,
                scope_id: i64,
                unlock_pos: i64,
                chapter_idx: i64,
                summary: &str,
                quote: &str,
                participant_entity_ids: &[i64],
                is_partial: bool,
            ) -> Result<i64> {
                ops::insert_event(
                    self.as_conn(),
                    scope_id,
                    unlock_pos,
                    chapter_idx,
                    summary,
                    quote,
                    participant_entity_ids,
                    is_partial,
                )
            }

            #[allow(clippy::too_many_arguments)]
            pub fn insert_testimony(
                &self,
                scope_id: i64,
                unlock_pos: i64,
                chapter_idx: i64,
                speaker_entity_id: i64,
                topic: &str,
                claim: &str,
                quote: &str,
                subject_entity_ids: &[i64],
                is_partial: bool,
            ) -> Result<i64> {
                ops::insert_testimony(
                    self.as_conn(),
                    scope_id,
                    unlock_pos,
                    chapter_idx,
                    speaker_entity_id,
                    topic,
                    claim,
                    quote,
                    subject_entity_ids,
                    is_partial,
                )
            }

            #[allow(clippy::too_many_arguments)]
            pub fn insert_merge(
                &self,
                scope_id: i64,
                from_entity_id: i64,
                to_entity_id: i64,
                reveal_pos: i64,
                chapter_idx: i64,
                reason: &str,
                is_partial: bool,
            ) -> Result<i64> {
                ops::insert_merge(
                    self.as_conn(),
                    scope_id,
                    from_entity_id,
                    to_entity_id,
                    reveal_pos,
                    chapter_idx,
                    reason,
                    is_partial,
                )
            }

            pub fn list_entities_for_prompt(
                &self,
                scope_id: i64,
            ) -> Result<Vec<PromptEntitySummary>> {
                ops::list_entities_for_prompt(self.as_conn(), scope_id)
            }

            pub fn clear_partial_chapter(&self, scope_id: i64, chapter_idx: i64) -> Result<()> {
                ops::clear_partial_chapter(self.as_conn(), scope_id, chapter_idx)
            }
        }
    };
}

impl_db_ops!(Database);
impl_db_ops!(DbTx<'_>);

mod ops {
    use super::*;

    fn with_savepoint<T>(
        conn: &Connection,
        name: &str,
        f: impl FnOnce(&Connection) -> Result<T>,
    ) -> Result<T> {
        conn.execute_batch(&format!("SAVEPOINT {name};"))?;
        match f(conn) {
            Ok(val) => {
                conn.execute_batch(&format!("RELEASE SAVEPOINT {name};"))?;
                Ok(val)
            }
            Err(err) => {
                let _ = conn.execute_batch(&format!(
                    "ROLLBACK TO SAVEPOINT {name}; RELEASE SAVEPOINT {name};"
                ));
                Err(err)
            }
        }
    }

    pub fn pragma_string(conn: &Connection, name: &str) -> Result<String> {
        if name.is_empty() || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_') {
            return Err(DbError::InvalidPragma(name.to_string()));
        }
        let val: String = conn.query_row(&format!("PRAGMA {name};"), [], |row| row.get(0))?;
        Ok(val)
    }

    pub fn pragma_i64(conn: &Connection, name: &str) -> Result<i64> {
        if name.is_empty() || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_') {
            return Err(DbError::InvalidPragma(name.to_string()));
        }
        let val: i64 = conn.query_row(&format!("PRAGMA {name};"), [], |row| row.get(0))?;
        Ok(val)
    }

    pub fn get_meta(conn: &Connection, key: &str) -> Result<Option<String>> {
        let val = conn
            .query_row(
                "SELECT value FROM meta WHERE key = ?1",
                params![key],
                |row| row.get(0),
            )
            .optional()?;
        Ok(val)
    }

    pub fn set_meta(conn: &Connection, key: &str, value: &str) -> Result<()> {
        conn.execute(
            "INSERT INTO meta (key, value) VALUES (?1, ?2) \
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![key, value],
        )?;
        Ok(())
    }

    pub fn upsert_chapters(conn: &Connection, chapters: &[ChapterRecord]) -> Result<()> {
        with_savepoint(conn, "cb_upsert_chapters", |c| {
            // Use ON CONFLICT DO UPDATE rather than INSERT OR REPLACE to avoid cascading deletes on scope_chapters.
            let mut stmt = c.prepare(
                "INSERT INTO chapters (chapter_idx, title, start_pos, end_pos, char_count) \
                 VALUES (?1, ?2, ?3, ?4, ?5) \
                 ON CONFLICT(chapter_idx) DO UPDATE SET \
                     title = excluded.title, \
                     start_pos = excluded.start_pos, \
                     end_pos = excluded.end_pos, \
                     char_count = excluded.char_count",
            )?;
            for ch in chapters {
                stmt.execute(params![
                    ch.chapter_idx,
                    ch.title,
                    ch.start_pos,
                    ch.end_pos,
                    ch.char_count,
                ])?;
            }
            Ok(())
        })
    }

    pub fn list_chapters(conn: &Connection) -> Result<Vec<ChapterRecord>> {
        let mut stmt = conn.prepare(
            "SELECT chapter_idx, title, start_pos, end_pos, char_count \
             FROM chapters ORDER BY chapter_idx ASC",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok(ChapterRecord {
                chapter_idx: row.get(0)?,
                title: row.get(1)?,
                start_pos: row.get(2)?,
                end_pos: row.get(3)?,
                char_count: row.get(4)?,
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn get_chapter(conn: &Connection, chapter_idx: i64) -> Result<Option<ChapterRecord>> {
        let row = conn
            .query_row(
                "SELECT chapter_idx, title, start_pos, end_pos, char_count \
                 FROM chapters WHERE chapter_idx = ?1",
                params![chapter_idx],
                |row| {
                    Ok(ChapterRecord {
                        chapter_idx: row.get(0)?,
                        title: row.get(1)?,
                        start_pos: row.get(2)?,
                        end_pos: row.get(3)?,
                        char_count: row.get(4)?,
                    })
                },
            )
            .optional()?;
        Ok(row)
    }

    pub fn create_scope(
        conn: &Connection,
        label: &str,
        start_chapter_idx: i64,
        end_chapter_idx: Option<i64>,
    ) -> Result<i64> {
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs() as i64;
        with_savepoint(conn, "cb_create_scope", |c| {
            c.execute(
                "INSERT INTO scopes (label, start_chapter_idx, end_chapter_idx, created_at) \
                 VALUES (?1, ?2, ?3, ?4)",
                params![label, start_chapter_idx, end_chapter_idx, now],
            )?;
            let scope_id = c.last_insert_rowid();
            match end_chapter_idx {
                Some(end_idx) => {
                    c.execute(
                        "INSERT INTO scope_chapters \
                             (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) \
                         SELECT ?1, chapter_idx, 'pending', 0, 0 \
                         FROM chapters \
                         WHERE chapter_idx >= ?2 AND chapter_idx <= ?3 \
                         ORDER BY chapter_idx ASC",
                        params![scope_id, start_chapter_idx, end_idx],
                    )?;
                }
                None => {
                    c.execute(
                        "INSERT INTO scope_chapters \
                             (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) \
                         SELECT ?1, chapter_idx, 'pending', 0, 0 \
                         FROM chapters \
                         WHERE chapter_idx >= ?2 \
                         ORDER BY chapter_idx ASC",
                        params![scope_id, start_chapter_idx],
                    )?;
                }
            }
            Ok(scope_id)
        })
    }

    pub fn get_scope(conn: &Connection, scope_id: i64) -> Result<Option<ScopeRecord>> {
        let row = conn
            .query_row(
                "SELECT id, label, start_chapter_idx, end_chapter_idx, created_at \
                 FROM scopes WHERE id = ?1",
                params![scope_id],
                |row| {
                    Ok(ScopeRecord {
                        id: row.get(0)?,
                        label: row.get(1)?,
                        start_chapter_idx: row.get(2)?,
                        end_chapter_idx: row.get(3)?,
                        created_at: row.get(4)?,
                    })
                },
            )
            .optional()?;
        Ok(row)
    }

    pub fn delete_scope(conn: &Connection, scope_id: i64) -> Result<bool> {
        let affected = conn.execute("DELETE FROM scopes WHERE id = ?1", params![scope_id])?;
        Ok(affected > 0)
    }

    pub fn get_scope_chapter_state(
        conn: &Connection,
        scope_id: i64,
        chapter_idx: i64,
    ) -> Result<ScopeChapterState> {
        let state = conn
            .query_row(
                "SELECT status, indexed_up_to_pos, partial_text_len \
                 FROM scope_chapters WHERE scope_id = ?1 AND chapter_idx = ?2",
                params![scope_id, chapter_idx],
                |row| {
                    Ok(ScopeChapterState {
                        status: row.get(0)?,
                        indexed_up_to_pos: row.get(1)?,
                        partial_text_len: row.get(2)?,
                    })
                },
            )
            .optional()?;
        state.ok_or(DbError::ScopeChapterNotFound {
            scope_id,
            chapter_idx,
        })
    }

    pub fn update_scope_chapter_state(
        conn: &Connection,
        scope_id: i64,
        chapter_idx: i64,
        status: &str,
        indexed_up_to_pos: i64,
        partial_text_len: i64,
    ) -> Result<()> {
        conn.execute(
            "INSERT INTO scope_chapters \
                 (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) \
             VALUES (?1, ?2, ?3, ?4, ?5) \
             ON CONFLICT(scope_id, chapter_idx) DO UPDATE SET \
                 status = excluded.status, \
                 indexed_up_to_pos = excluded.indexed_up_to_pos, \
                 partial_text_len = excluded.partial_text_len",
            params![
                scope_id,
                chapter_idx,
                status,
                indexed_up_to_pos,
                partial_text_len
            ],
        )?;
        Ok(())
    }

    pub fn next_entity_code(conn: &Connection, scope_id: i64) -> Result<String> {
        let mut stmt = conn.prepare("SELECT code FROM entities WHERE scope_id = ?1")?;
        let rows = stmt.query_map(params![scope_id], |row| row.get::<_, String>(0))?;
        let mut max_num: i64 = 0;
        for row in rows {
            let code = row?;
            if let Some(num) = code.strip_prefix('E').and_then(|s| s.parse::<i64>().ok()) {
                if num > max_num {
                    max_num = num;
                }
            }
        }
        Ok(format!("E{}", max_num + 1))
    }

    pub fn find_entity_by_name_or_alias(
        conn: &Connection,
        scope_id: i64,
        name: &str,
    ) -> Result<Option<i64>> {
        let by_name: Option<i64> = conn
            .query_row(
                "SELECT id FROM entities \
                 WHERE scope_id = ?1 AND canonical_name = ?2 \
                 ORDER BY id ASC LIMIT 1",
                params![scope_id, name],
                |row| row.get(0),
            )
            .optional()?;
        if by_name.is_some() {
            return Ok(by_name);
        }

        let by_alias: Option<i64> = conn
            .query_row(
                "SELECT entity_id FROM entity_aliases \
                 WHERE scope_id = ?1 AND alias = ?2 \
                 ORDER BY unlock_pos ASC, id ASC LIMIT 1",
                params![scope_id, name],
                |row| row.get(0),
            )
            .optional()?;
        Ok(by_alias)
    }

    pub fn find_entity_by_code(
        conn: &Connection,
        scope_id: i64,
        code: &str,
    ) -> Result<Option<i64>> {
        let id = conn
            .query_row(
                "SELECT id FROM entities WHERE scope_id = ?1 AND code = ?2 LIMIT 1",
                params![scope_id, code],
                |row| row.get(0),
            )
            .optional()?;
        Ok(id)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn insert_entity(
        conn: &Connection,
        scope_id: i64,
        code: &str,
        canonical_name: &str,
        importance: &str,
        first_seen_pos: i64,
        chapter_idx: i64,
        is_partial: bool,
    ) -> Result<i64> {
        conn.execute(
            "INSERT INTO entities \
                 (scope_id, code, canonical_name, importance, first_seen_pos, chapter_idx, is_partial) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                scope_id,
                code,
                canonical_name,
                importance,
                first_seen_pos,
                chapter_idx,
                i64::from(is_partial),
            ],
        )?;
        Ok(conn.last_insert_rowid())
    }

    pub fn insert_alias(
        conn: &Connection,
        scope_id: i64,
        entity_id: i64,
        alias: &str,
        unlock_pos: i64,
        chapter_idx: i64,
        is_partial: bool,
    ) -> Result<i64> {
        // Ignore duplicate (entity_id, alias) so existing earlier/complete records stay intact.
        conn.execute(
            "INSERT OR IGNORE INTO entity_aliases \
                 (scope_id, entity_id, alias, unlock_pos, chapter_idx, is_partial) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                scope_id,
                entity_id,
                alias,
                unlock_pos,
                chapter_idx,
                i64::from(is_partial),
            ],
        )?;
        let id: i64 = conn.query_row(
            "SELECT id FROM entity_aliases WHERE entity_id = ?1 AND alias = ?2",
            params![entity_id, alias],
            |row| row.get(0),
        )?;
        Ok(id)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn insert_identity(
        conn: &Connection,
        scope_id: i64,
        entity_id: i64,
        unlock_pos: i64,
        chapter_idx: i64,
        identity_text: &str,
        status: &str,
        quote: &str,
        is_partial: bool,
    ) -> Result<i64> {
        conn.execute(
            "INSERT INTO entity_identities \
                 (scope_id, entity_id, unlock_pos, chapter_idx, identity_text, status, quote, is_partial) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![
                scope_id,
                entity_id,
                unlock_pos,
                chapter_idx,
                identity_text,
                status,
                quote,
                i64::from(is_partial),
            ],
        )?;
        Ok(conn.last_insert_rowid())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn insert_event(
        conn: &Connection,
        scope_id: i64,
        unlock_pos: i64,
        chapter_idx: i64,
        summary: &str,
        quote: &str,
        participant_entity_ids: &[i64],
        is_partial: bool,
    ) -> Result<i64> {
        with_savepoint(conn, "cb_insert_event", |c| {
            c.execute(
                "INSERT INTO events \
                     (scope_id, unlock_pos, chapter_idx, summary, quote, is_partial) \
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![
                    scope_id,
                    unlock_pos,
                    chapter_idx,
                    summary,
                    quote,
                    i64::from(is_partial),
                ],
            )?;
            let event_id = c.last_insert_rowid();
            let mut stmt = c.prepare(
                "INSERT OR IGNORE INTO event_participants (event_id, entity_id) VALUES (?1, ?2)",
            )?;
            for &entity_id in participant_entity_ids {
                stmt.execute(params![event_id, entity_id])?;
            }
            Ok(event_id)
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn insert_testimony(
        conn: &Connection,
        scope_id: i64,
        unlock_pos: i64,
        chapter_idx: i64,
        speaker_entity_id: i64,
        topic: &str,
        claim: &str,
        quote: &str,
        subject_entity_ids: &[i64],
        is_partial: bool,
    ) -> Result<i64> {
        with_savepoint(conn, "cb_insert_testimony", |c| {
            c.execute(
                "INSERT INTO testimonies \
                     (scope_id, unlock_pos, chapter_idx, speaker_entity_id, topic, claim, quote, is_partial) \
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                params![
                    scope_id,
                    unlock_pos,
                    chapter_idx,
                    speaker_entity_id,
                    topic,
                    claim,
                    quote,
                    i64::from(is_partial),
                ],
            )?;
            let testimony_id = c.last_insert_rowid();
            let mut stmt = c.prepare(
                "INSERT OR IGNORE INTO testimony_subjects (testimony_id, entity_id) VALUES (?1, ?2)",
            )?;
            for &entity_id in subject_entity_ids {
                stmt.execute(params![testimony_id, entity_id])?;
            }
            Ok(testimony_id)
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn insert_merge(
        conn: &Connection,
        scope_id: i64,
        from_entity_id: i64,
        to_entity_id: i64,
        reveal_pos: i64,
        chapter_idx: i64,
        reason: &str,
        is_partial: bool,
    ) -> Result<i64> {
        conn.execute(
            "INSERT INTO entity_merges \
                 (scope_id, from_entity_id, to_entity_id, reveal_pos, chapter_idx, reason, is_partial) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                scope_id,
                from_entity_id,
                to_entity_id,
                reveal_pos,
                chapter_idx,
                reason,
                i64::from(is_partial),
            ],
        )?;
        Ok(conn.last_insert_rowid())
    }

    pub fn list_entities_for_prompt(
        conn: &Connection,
        scope_id: i64,
    ) -> Result<Vec<PromptEntitySummary>> {
        // Order by id ASC to preserve a stable Prompt prefix for DeepSeek Context Caching.
        let mut ent_stmt = conn.prepare(
            "SELECT id, code, canonical_name FROM entities WHERE scope_id = ?1 ORDER BY id ASC",
        )?;
        let mut alias_stmt = conn.prepare(
            "SELECT alias FROM entity_aliases WHERE entity_id = ?1 ORDER BY unlock_pos ASC, id ASC",
        )?;
        let mut id_stmt = conn.prepare(
            "SELECT identity_text, status FROM entity_identities \
             WHERE entity_id = ?1 ORDER BY unlock_pos DESC, id DESC LIMIT 1",
        )?;

        let ent_rows = ent_stmt.query_map(params![scope_id], |row| {
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
            ))
        })?;

        let mut out = Vec::new();
        for ent in ent_rows {
            let (id, code, canonical_name) = ent?;
            let alias_rows = alias_stmt.query_map(params![id], |row| row.get::<_, String>(0))?;
            let mut aliases = Vec::new();
            for a in alias_rows {
                aliases.push(a?);
            }

            let latest: Option<(String, String)> = id_stmt
                .query_row(params![id], |row| Ok((row.get(0)?, row.get(1)?)))
                .optional()?;
            let (latest_identity, latest_status) =
                latest.unwrap_or_else(|| (String::new(), "unknown".to_string()));

            out.push(PromptEntitySummary {
                id,
                code,
                canonical_name,
                aliases,
                latest_identity,
                latest_status,
            });
        }
        Ok(out)
    }

    pub fn clear_partial_chapter(
        conn: &Connection,
        scope_id: i64,
        chapter_idx: i64,
    ) -> Result<()> {
        with_savepoint(conn, "cb_clear_partial", |c| {
            c.execute(
                "DELETE FROM event_participants \
                 WHERE event_id IN ( \
                     SELECT id FROM events WHERE scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1 \
                 ) OR entity_id IN ( \
                     SELECT id FROM entities WHERE scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1 \
                 )",
                params![scope_id, chapter_idx],
            )?;
            c.execute(
                "DELETE FROM testimony_subjects \
                 WHERE testimony_id IN ( \
                     SELECT id FROM testimonies WHERE scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1 \
                 ) OR entity_id IN ( \
                     SELECT id FROM entities WHERE scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1 \
                 )",
                params![scope_id, chapter_idx],
            )?;
            c.execute(
                "DELETE FROM entity_merges \
                 WHERE (scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1) \
                    OR from_entity_id IN ( \
                        SELECT id FROM entities WHERE scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1 \
                    ) \
                    OR to_entity_id IN ( \
                        SELECT id FROM entities WHERE scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1 \
                    )",
                params![scope_id, chapter_idx],
            )?;
            c.execute(
                "DELETE FROM testimonies \
                 WHERE (scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1) \
                    OR speaker_entity_id IN ( \
                        SELECT id FROM entities WHERE scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1 \
                    )",
                params![scope_id, chapter_idx],
            )?;
            c.execute(
                "DELETE FROM events WHERE scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1",
                params![scope_id, chapter_idx],
            )?;
            c.execute(
                "DELETE FROM entity_identities \
                 WHERE (scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1) \
                    OR entity_id IN ( \
                        SELECT id FROM entities WHERE scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1 \
                    )",
                params![scope_id, chapter_idx],
            )?;
            c.execute(
                "DELETE FROM entity_aliases \
                 WHERE (scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1) \
                    OR entity_id IN ( \
                        SELECT id FROM entities WHERE scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1 \
                    )",
                params![scope_id, chapter_idx],
            )?;
            c.execute(
                "DELETE FROM entities WHERE scope_id = ?1 AND chapter_idx = ?2 AND is_partial = 1",
                params![scope_id, chapter_idx],
            )?;
            Ok(())
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_open_initializes_schema_and_fat32_pragmas() {
        let dir = std::env::temp_dir().join(format!("cb_db_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let db_path = dir.join("casebook.sqlite");
        let db = Database::open(&db_path).unwrap();

        assert_eq!(
            db.pragma_string("journal_mode").unwrap().to_uppercase(),
            "DELETE"
        );
        assert_eq!(db.pragma_i64("synchronous").unwrap(), 1);
        assert_eq!(db.pragma_i64("busy_timeout").unwrap(), 3000);
        assert_eq!(db.pragma_i64("foreign_keys").unwrap(), 1);
        assert_eq!(
            db.get_meta("schema_version").unwrap().as_deref(),
            Some("1")
        );

        let table_count: i64 = db
            .conn
            .query_row(
                "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name IN (
                    'meta', 'chapters', 'scopes', 'scope_chapters',
                    'entities', 'entity_aliases', 'entity_identities',
                    'events', 'event_participants', 'testimonies',
                    'testimony_subjects', 'entity_merges'
                )",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(table_count, 12);

        let index_count: i64 = db
            .conn
            .query_row(
                "SELECT count(*) FROM sqlite_master WHERE type = 'index' AND name IN (
                    'idx_entities_scope_pos', 'idx_aliases_scope_pos',
                    'idx_identities_ent_pos', 'idx_events_scope_pos',
                    'idx_testimonies_scope_pos', 'idx_merges_scope_pos'
                )",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(index_count, 6);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_scope_isolation_and_cascade_delete() {
        let db = Database::open_in_memory().unwrap();
        db.upsert_chapters(&[
            ChapterRecord {
                chapter_idx: 1,
                title: "一".into(),
                start_pos: 0,
                end_pos: 1000,
                char_count: 1000,
            },
            ChapterRecord {
                chapter_idx: 2,
                title: "二".into(),
                start_pos: 1000,
                end_pos: 2000,
                char_count: 1000,
            },
        ])
        .unwrap();
        let s1 = db.create_scope("第一篇", 1, Some(1)).unwrap();
        let s2 = db.create_scope("第二篇", 2, Some(2)).unwrap();

        let e1 = db
            .insert_entity(s1, "E1", "林晚", "major", 100, 1, false)
            .unwrap();
        let e2 = db
            .insert_entity(s2, "E1", "周明远", "major", 1100, 2, false)
            .unwrap();
        assert_ne!(e1, e2);
        db.insert_identity(s1, e1, 100, 1, "法医", "alive", "法医林晚", false)
            .unwrap();

        db.delete_scope(s1).unwrap();
        assert!(db.list_entities_for_prompt(s1).unwrap().is_empty());
        assert_eq!(db.list_entities_for_prompt(s2).unwrap().len(), 1);
    }

    #[test]
    fn test_clear_partial_for_chapter_preserves_complete_rows() {
        let db = Database::open_in_memory().unwrap();
        db.upsert_chapters(&[
            ChapterRecord {
                chapter_idx: 1,
                title: "一".into(),
                start_pos: 0,
                end_pos: 1000,
                char_count: 1000,
            },
            ChapterRecord {
                chapter_idx: 2,
                title: "二".into(),
                start_pos: 1000,
                end_pos: 2000,
                char_count: 1000,
            },
        ])
        .unwrap();
        let s = db.create_scope("全书", 1, None).unwrap();
        let e1 = db
            .insert_entity(s, "E1", "林晚", "major", 100, 1, false)
            .unwrap();
        let _e2 = db
            .insert_entity(s, "E2", "临时路人", "minor", 1200, 2, true)
            .unwrap();
        db.insert_identity(s, e1, 1300, 2, "本章局部线索", "alive", "引文", true)
            .unwrap();

        db.clear_partial_chapter(s, 2).unwrap();
        let remaining = db.list_entities_for_prompt(s).unwrap();
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].code, "E1");
        assert_eq!(remaining[0].latest_identity, "");
        assert_eq!(remaining[0].latest_status, "unknown");
    }

    #[test]
    fn test_transaction_atomicity_and_full_schema_operations() {
        let mut db = Database::open_in_memory().unwrap();
        db.set_meta("epub_hash", "abc123").unwrap();
        assert_eq!(
            db.get_meta("epub_hash").unwrap().as_deref(),
            Some("abc123")
        );

        db.upsert_chapters(&[
            ChapterRecord {
                chapter_idx: 1,
                title: "第一章".into(),
                start_pos: 0,
                end_pos: 500,
                char_count: 500,
            },
            ChapterRecord {
                chapter_idx: 2,
                title: "第二章".into(),
                start_pos: 500,
                end_pos: 1200,
                char_count: 700,
            },
        ])
        .unwrap();
        assert_eq!(db.list_chapters().unwrap().len(), 2);
        assert_eq!(db.get_chapter(2).unwrap().unwrap().title, "第二章");

        let s = db.create_scope("主案卷", 1, None).unwrap();
        assert_eq!(db.get_scope(s).unwrap().unwrap().label, "主案卷");
        let st1 = db.get_scope_chapter_state(s, 1).unwrap();
        assert_eq!(st1.status, "pending");

        // Verify upsert_chapters preserves existing scope_chapters state
        db.update_scope_chapter_state(s, 1, "complete", 500, 0)
            .unwrap();
        db.upsert_chapters(&[ChapterRecord {
            chapter_idx: 1,
            title: "第一章（修订）".into(),
            start_pos: 0,
            end_pos: 510,
            char_count: 510,
        }])
        .unwrap();
        assert_eq!(
            db.get_scope_chapter_state(s, 1).unwrap().status,
            "complete"
        );

        // Verify rollback on error inside with_transaction
        let rollback_res: Result<()> = db.with_transaction(|tx| {
            let e = tx.insert_entity(s, "E1", "将被回滚", "minor", 10, 1, false)?;
            tx.insert_alias(s, e, "幽灵", 20, 1, false)?;
            Err(DbError::InvalidPragma("simulated".into()))
        });
        assert!(rollback_res.is_err());
        assert!(db.list_entities_for_prompt(s).unwrap().is_empty());

        // Verify atomic commit inside with_transaction across all tables
        db.with_transaction(|tx| {
            assert_eq!(tx.next_entity_code(s)?, "E1");
            let e1 = tx.insert_entity(s, "E1", "林晚", "major", 100, 1, false)?;
            tx.insert_alias(s, e1, "林法医", 120, 1, false)?;
            tx.insert_alias(s, e1, "林法医", 150, 1, false)?; // idempotent duplicate
            tx.insert_identity(s, e1, 130, 1, "市局法医", "alive", "法医林晚", false)?;

            let e2 = tx.insert_entity(s, "E2", "蒙面客", "supporting", 600, 2, true)?;
            assert_eq!(tx.next_entity_code(s)?, "E3");

            let e10 = tx.insert_entity(s, "E10", "周明远", "supporting", 650, 2, true)?;
            assert_eq!(tx.next_entity_code(s)?, "E11");

            tx.insert_event(s, 700, 2, "书房发现尸体", "推开书房门", &[e1, e10, e1], true)?;
            tx.insert_testimony(
                s,
                750,
                2,
                e10,
                "十点行踪",
                "一直在厨房擦银器",
                "我十点钟就在厨房",
                &[e2],
                true,
            )?;
            tx.insert_merge(s, e2, e10, 800, 2, "摘下帽檐正是周管家", true)?;
            tx.update_scope_chapter_state(s, 2, "partial", 800, 300)?;
            Ok(())
        })
        .unwrap();

        assert_eq!(
            db.find_entity_by_name_or_alias(s, "林法医").unwrap(),
            db.find_entity_by_code(s, "E1").unwrap()
        );
        let summary = db.list_entities_for_prompt(s).unwrap();
        assert_eq!(summary.len(), 3);
        assert_eq!(summary[0].code, "E1");
        assert_eq!(summary[0].aliases, vec!["林法医"]);
        assert_eq!(summary[0].latest_identity, "市局法医");

        // Clear partial chapter 2 and verify E2 and E10 (partial) + events/testimonies/merges are gone
        db.with_transaction(|tx| {
            tx.clear_partial_chapter(s, 2)?;
            tx.update_scope_chapter_state(s, 2, "pending", 0, 0)?;
            Ok(())
        })
        .unwrap();
        let after_clear = db.list_entities_for_prompt(s).unwrap();
        assert_eq!(after_clear.len(), 1);
        assert_eq!(after_clear[0].code, "E1");
        assert_eq!(
            db.get_scope_chapter_state(s, 2).unwrap().status,
            "pending"
        );
    }
}
