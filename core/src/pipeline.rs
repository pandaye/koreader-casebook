use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

use serde::Serialize;
use thiserror::Error;

use crate::chunker::{
    split_chinese_chunks, TextChunk, DEFAULT_CHUNK_LIMIT, DEFAULT_MAX_SINGLE, DEFAULT_OVERLAP,
};
use crate::db::{ChapterRecord, Database, DbError, DbTx};
use crate::epub::{
    advance_pos, extract_text_range, ground_quote_in_book, locate_anchor_in_chapter, parse_epub,
    ChapterSpan, EpubError, ParsedBook,
};
use crate::llm::{extract_chunk, ApiConfig, ExtractionOutput, LlmError};
use crate::pos::{decode_pos, encode_pos, ground_quote, ground_quote_char_offset};

/// 流水线执行错误，携带用于 JSONL `error` 事件的结构化错误码与可选章节上下文。
#[derive(Debug, Error)]
pub enum PipelineError {
    #[error("database error: {0}")]
    Db(#[from] DbError),
    #[error("epub error: {0}")]
    Epub(#[from] EpubError),
    #[error("llm error: {0}")]
    Llm(#[from] LlmError),
    #[error("chapter {chapter_idx} llm error: {source}")]
    ChapterLlm {
        scope_id: i64,
        chapter_idx: i64,
        #[source]
        source: LlmError,
    },
    #[error("i/o error: {0}")]
    Io(#[from] std::io::Error),
    #[error("invalid arguments: {0}")]
    InvalidArgs(String),
    #[error("cancelled")]
    Cancelled {
        scope_id: Option<i64>,
        chapter_idx: Option<i64>,
        processed: usize,
    },
}

impl PipelineError {
    /// 返回面向 CLI JSONL 与 Lua 端侧状态机的稳定错误码。
    pub fn code(&self) -> &'static str {
        match self {
            PipelineError::Db(_) => "db",
            PipelineError::Epub(_) => "epub",
            PipelineError::Llm(e) => e.code(),
            PipelineError::ChapterLlm { source, .. } => source.code(),
            PipelineError::Io(_) => "io",
            PipelineError::InvalidArgs(_) => "invalid_args",
            PipelineError::Cancelled { .. } => "cancelled",
        }
    }

    /// 构造标准 JSONL `error` 事件对象。
    pub fn to_error_json(&self) -> serde_json::Value {
        let mut obj = serde_json::Map::new();
        obj.insert("event".to_string(), serde_json::json!("error"));
        match self {
            PipelineError::ChapterLlm {
                scope_id,
                chapter_idx,
                ..
            } => {
                obj.insert("scope_id".to_string(), serde_json::json!(scope_id));
                obj.insert("chapter_idx".to_string(), serde_json::json!(chapter_idx));
            }
            PipelineError::Cancelled {
                scope_id,
                chapter_idx,
                processed,
            } => {
                if let Some(sid) = scope_id {
                    obj.insert("scope_id".to_string(), serde_json::json!(sid));
                }
                if let Some(cidx) = chapter_idx {
                    obj.insert("chapter_idx".to_string(), serde_json::json!(cidx));
                }
                obj.insert("processed".to_string(), serde_json::json!(processed));
            }
            _ => {}
        }
        obj.insert("code".to_string(), serde_json::json!(self.code()));
        obj.insert(
            "message".to_string(),
            serde_json::json!(self.to_string()),
        );
        serde_json::Value::Object(obj)
    }
}

pub type Result<T> = std::result::Result<T, PipelineError>;

/// `inspect` 子命令的返回结果。
#[derive(Debug, Clone, Serialize)]
pub struct InspectResult {
    pub epub_hash: String,
    pub chapters: Vec<ChapterRecord>,
}

/// `analyze_partial` 的输入模式：主路径按 EPUB 截断坐标，兜底路径仅读本地 `--text-file`。
pub enum PartialSource<'a> {
    CutoffPos {
        book: &'a ParsedBook,
        cutoff_pos: i64,
    },
    TextFile {
        text_path: &'a Path,
    },
}

/// 解析 EPUB 目录与坐标并写入 SQLite `chapters` 与 `meta.epub_hash` / `meta.spine_char_counts`。
pub fn inspect(epub_path: &Path, db: &Database) -> Result<InspectResult> {
    let book = parse_epub(epub_path)?;
    let records: Vec<ChapterRecord> = book
        .chapters
        .iter()
        .map(|c| ChapterRecord {
            chapter_idx: c.chapter_idx,
            title: c.title.clone(),
            start_pos: c.start_pos,
            end_pos: c.end_pos,
            char_count: c.char_count,
        })
        .collect();
    let spine_counts: Vec<usize> = book.spines.iter().map(|s| s.char_count).collect();
    let spine_counts_json = serde_json::to_string(&spine_counts)
        .map_err(|e| PipelineError::InvalidArgs(format!("failed to serialize spine counts: {e}")))?;
    db.upsert_chapters(&records)?;
    db.set_meta("epub_hash", &book.epub_hash)?;
    db.set_meta("spine_char_counts", &spine_counts_json)?;
    Ok(InspectResult {
        epub_hash: book.epub_hash,
        chapters: records,
    })
}

/// 创建阅读 Scope 并初始化所属 `scope_chapters`。
pub fn create_scope(db: &Database, label: &str, start: i64, end: Option<i64>) -> Result<i64> {
    if label.trim().is_empty() {
        return Err(PipelineError::InvalidArgs(
            "scope label must not be empty".to_string(),
        ));
    }
    if let Some(end_idx) = end {
        if end_idx < start {
            return Err(PipelineError::InvalidArgs(format!(
                "invalid scope range: start {start} > end {end_idx}"
            )));
        }
    }
    Ok(db.create_scope(label, start, end)?)
}

/// 删除指定 Scope（级联清理其全部抽取记录）。
pub fn delete_scope(db: &Database, scope_id: i64) -> Result<()> {
    if !db.delete_scope(scope_id)? {
        return Err(PipelineError::InvalidArgs(format!(
            "scope {scope_id} not found"
        )));
    }
    Ok(())
}

/// 读取 `--anchor-file` 中的文本并在指定章内精确定位全局坐标（支持跨 Spine 章节）。
pub fn locate(
    book: &ParsedBook,
    chapter_idx: i64,
    anchor_file: &Path,
    chapter_pct: f64,
) -> Result<(i64, bool)> {
    let anchor = std::fs::read_to_string(anchor_file)?;
    Ok(locate_anchor_in_chapter(
        book,
        chapter_idx,
        &anchor,
        chapter_pct,
    )?)
}

fn normalize_importance(raw: &str) -> &'static str {
    match raw.trim() {
        "major" => "major",
        "minor" => "minor",
        _ => "supporting",
    }
}

fn normalize_status(raw: &str) -> &'static str {
    match raw.trim() {
        "alive" => "alive",
        "dead" => "dead",
        "missing" => "missing",
        _ => "unknown",
    }
}

fn resolve_entity_ref(
    tx: &DbTx<'_>,
    scope_id: i64,
    chapter_idx: i64,
    temp_map: &HashMap<String, i64>,
    raw_ref: &str,
) -> Result<Option<i64>> {
    let trimmed = raw_ref.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    if let Some(&id) = temp_map.get(trimmed) {
        return Ok(Some(id));
    }
    if let Some(id) = tx.find_entity_by_code(scope_id, trimmed)? {
        return Ok(Some(id));
    }
    eprintln!(
        "[casebook-core] warning: skipping unknown entity reference '{trimmed}' in scope {scope_id} chapter {chapter_idx}"
    );
    Ok(None)
}

fn resolve_unique_entity_list(
    tx: &DbTx<'_>,
    scope_id: i64,
    chapter_idx: i64,
    temp_map: &HashMap<String, i64>,
    refs: &[String],
) -> Result<Vec<i64>> {
    let mut ids = Vec::new();
    for raw in refs {
        if let Some(id) = resolve_entity_ref(tx, scope_id, chapter_idx, temp_map, raw)? {
            if !ids.contains(&id) {
                ids.push(id);
            }
        }
    }
    Ok(ids)
}

/// 将单次模型抽取结果落入 SQLite 事务：先防重映射实体，再按引文接地并跳过非法引用。
pub fn apply_extraction_result(
    tx: &DbTx<'_>,
    scope_id: i64,
    chapter_idx: i64,
    output: &ExtractionOutput,
    mut ground: impl FnMut(&str) -> i64,
    is_partial: bool,
) -> Result<()> {
    let mut temp_map: HashMap<String, i64> = HashMap::new();
    let mut identity_updates = Vec::new();

    for ne in &output.new_entities {
        let name = ne.name.trim();
        if name.is_empty() {
            continue;
        }
        let unlock_pos = ground(&ne.quote);
        let importance = normalize_importance(&ne.importance);

        let mut existing_id = tx.find_entity_by_name_or_alias(scope_id, name)?;
        if existing_id.is_none() {
            for alias in &ne.aliases {
                let a = alias.trim();
                if !a.is_empty() {
                    if let Some(found) = tx.find_entity_by_name_or_alias(scope_id, a)? {
                        existing_id = Some(found);
                        break;
                    }
                }
            }
        }

        let entity_id = if let Some(id) = existing_id {
            if name != tx.entity_name(id)? {
                tx.insert_alias(scope_id, id, name, unlock_pos, chapter_idx, is_partial)?;
            }
            id
        } else {
            let code = tx.next_entity_code(scope_id)?;
            tx.insert_entity(
                scope_id,
                &code,
                name,
                importance,
                unlock_pos,
                chapter_idx,
                is_partial,
            )?
        };

        identity_updates.push((
            unlock_pos,
            entity_id,
            ne.identity.trim(),
            normalize_status(&ne.status),
            ne.quote.as_str(),
        ));

        if !ne.temp_id.trim().is_empty() {
            temp_map.insert(ne.temp_id.trim().to_string(), entity_id);
        }

        for alias in &ne.aliases {
            let a = alias.trim();
            if !a.is_empty() && a != name {
                tx.insert_alias(scope_id, entity_id, a, unlock_pos, chapter_idx, is_partial)?;
            }
        }
    }

    for ar in &output.alias_reveals {
        let alias = ar.alias.trim();
        if alias.is_empty() {
            continue;
        }
        let Some(entity_id) =
            resolve_entity_ref(tx, scope_id, chapter_idx, &temp_map, &ar.entity_id)?
        else {
            continue;
        };
        let unlock_pos = ground(&ar.quote);
        tx.insert_alias(
            scope_id,
            entity_id,
            alias,
            unlock_pos,
            chapter_idx,
            is_partial,
        )?;
    }

    for iu in &output.identity_updates {
        let Some(entity_id) =
            resolve_entity_ref(tx, scope_id, chapter_idx, &temp_map, &iu.entity_id)?
        else {
            continue;
        };
        identity_updates.push((
            ground(&iu.quote),
            entity_id,
            iu.identity.trim(),
            normalize_status(&iu.status),
            iu.quote.as_str(),
        ));
    }

    // Apply both kinds of update in reading order before inheriting any missing fields.
    identity_updates.sort_by_key(|update| update.0);
    for (unlock_pos, entity_id, identity, status, quote) in identity_updates {
        if identity.is_empty() && status == "unknown" {
            continue;
        }
        let (prev_identity, prev_status) = tx.identity_at(entity_id, unlock_pos)?;
        let identity = if identity.is_empty() {
            &prev_identity
        } else {
            identity
        };
        let status = if status == "unknown" {
            &prev_status
        } else {
            status
        };
        if identity != prev_identity || status != prev_status {
            tx.insert_identity(
                scope_id,
                entity_id,
                unlock_pos,
                chapter_idx,
                identity,
                status,
                quote,
                is_partial,
            )?;
        }
    }

    for ev in &output.events {
        let summary = ev.summary.trim();
        if summary.is_empty() {
            continue;
        }
        let participant_ids =
            resolve_unique_entity_list(tx, scope_id, chapter_idx, &temp_map, &ev.participants)?;
        let unlock_pos = ground(&ev.quote);
        tx.insert_event(
            scope_id,
            unlock_pos,
            chapter_idx,
            summary,
            &ev.quote,
            &participant_ids,
            is_partial,
        )?;
    }

    for t in &output.testimonies {
        let claim = t.claim.trim();
        if claim.is_empty() {
            continue;
        }
        let Some(speaker_id) =
            resolve_entity_ref(tx, scope_id, chapter_idx, &temp_map, &t.speaker)?
        else {
            continue;
        };
        let subject_ids =
            resolve_unique_entity_list(tx, scope_id, chapter_idx, &temp_map, &t.subjects)?;
        let unlock_pos = ground(&t.quote);
        tx.insert_testimony(
            scope_id,
            unlock_pos,
            chapter_idx,
            speaker_id,
            t.topic.trim(),
            claim,
            &t.quote,
            &subject_ids,
            is_partial,
        )?;
    }

    for m in &output.merges {
        let Some(from_id) =
            resolve_entity_ref(tx, scope_id, chapter_idx, &temp_map, &m.from_entity_id)?
        else {
            continue;
        };
        let Some(to_id) =
            resolve_entity_ref(tx, scope_id, chapter_idx, &temp_map, &m.to_entity_id)?
        else {
            continue;
        };
        if from_id == to_id {
            continue;
        }
        let reveal_pos = ground(&m.quote);
        tx.insert_merge(
            scope_id,
            from_id,
            to_id,
            reveal_pos,
            chapter_idx,
            m.reason.trim(),
            is_partial,
        )?;
    }

    Ok(())
}

fn check_cancelled(
    cancel: &AtomicBool,
    scope_id: i64,
    chapter_idx: i64,
    processed: usize,
) -> Result<()> {
    if cancel.load(Ordering::SeqCst) {
        return Err(PipelineError::Cancelled {
            scope_id: Some(scope_id),
            chapter_idx: Some(chapter_idx),
            processed,
        });
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn process_chunks(
    tx: &DbTx<'_>,
    cfg: &ApiConfig,
    scope_id: i64,
    chapter_idx: i64,
    chunks: &[TextChunk],
    is_partial: bool,
    processed_so_far: usize,
    cancel: &AtomicBool,
    mut ground_chunk: impl FnMut(&TextChunk, &str) -> i64,
) -> Result<()> {
    for chunk in chunks {
        check_cancelled(cancel, scope_id, chapter_idx, processed_so_far)?;
        let entities = tx.list_entities_for_prompt(scope_id)?;
        let output = extract_chunk(cfg, &entities, &chunk.text);
        check_cancelled(cancel, scope_id, chapter_idx, processed_so_far)?;
        let output = output.map_err(|source| PipelineError::ChapterLlm {
            scope_id,
            chapter_idx,
            source,
        })?;
        apply_extraction_result(
            tx,
            scope_id,
            chapter_idx,
            &output,
            |quote| ground_chunk(chunk, quote),
            is_partial,
        )?;
    }
    Ok(())
}

fn validate_chapter_in_scope(
    db: &Database,
    scope_id: i64,
    chapter_idx: i64,
) -> Result<()> {
    let scope = db
        .get_scope(scope_id)?
        .ok_or_else(|| PipelineError::InvalidArgs(format!("scope {scope_id} not found")))?;
    let in_bounds = chapter_idx >= scope.start_chapter_idx
        && scope.end_chapter_idx.is_none_or(|end| chapter_idx <= end);
    if !in_bounds {
        return Err(PipelineError::InvalidArgs(format!(
            "chapter {chapter_idx} is outside scope {scope_id}"
        )));
    }
    Ok(())
}

/// 顺序整理 `[from_idx..=to_idx]` 内属于该 Scope 且未完成的整章内容，单章原子落库。
#[allow(clippy::too_many_arguments)]
pub fn sync_chapters(
    book: &ParsedBook,
    db: &mut Database,
    cfg: &ApiConfig,
    scope_id: i64,
    from_idx: i64,
    to_idx: i64,
    cancel: &AtomicBool,
    mut on_event: impl FnMut(&serde_json::Value),
) -> Result<usize> {
    if from_idx > to_idx {
        return Err(PipelineError::InvalidArgs(format!(
            "invalid chapter range: from {from_idx} > to {to_idx}"
        )));
    }
    let scope = db
        .get_scope(scope_id)?
        .ok_or_else(|| PipelineError::InvalidArgs(format!("scope {scope_id} not found")))?;

    let mut targets: Vec<&ChapterSpan> = book
        .chapters
        .iter()
        .filter(|ch| {
            ch.chapter_idx >= from_idx
                && ch.chapter_idx <= to_idx
                && ch.chapter_idx >= scope.start_chapter_idx
                && scope.end_chapter_idx.is_none_or(|end| ch.chapter_idx <= end)
        })
        .collect();
    targets.sort_by_key(|ch| ch.chapter_idx);

    let mut pending: Vec<&ChapterSpan> = Vec::new();
    for ch in targets {
        if db.get_chapter(ch.chapter_idx)?.is_none() {
            return Err(PipelineError::InvalidArgs(format!(
                "chapter {} metadata not found in database; run inspect first",
                ch.chapter_idx
            )));
        }
        match db.get_scope_chapter_state(scope_id, ch.chapter_idx) {
            Ok(state) if state.status == "complete" => continue,
            Ok(_) | Err(DbError::ScopeChapterNotFound { .. }) => pending.push(ch),
            Err(e) => return Err(e.into()),
        }
    }

    let total = pending.len();
    let mut processed = 0usize;

    for ch in pending {
        check_cancelled(cancel, scope_id, ch.chapter_idx, processed)?;

        let chapter_text = extract_text_range(book, ch.start_pos, ch.end_pos)?;
        let chunks = split_chinese_chunks(
            &chapter_text,
            DEFAULT_MAX_SINGLE,
            DEFAULT_CHUNK_LIMIT,
            DEFAULT_OVERLAP,
        );

        let tx = db.begin_transaction()?;
        tx.clear_partial_chapter(scope_id, ch.chapter_idx)?;

        if let Err(err) = process_chunks(
            &tx,
            cfg,
            scope_id,
            ch.chapter_idx,
            &chunks,
            false,
            processed,
            cancel,
            |chunk, quote| {
                let c_start = advance_pos(book, ch.start_pos, chunk.start_char);
                let c_end = advance_pos(book, ch.start_pos, chunk.end_char).min(ch.end_pos);
                ground_quote_in_book(book, c_start, c_end, quote)
            },
        ) {
            let _ = tx.rollback();
            return Err(err);
        }

        tx.update_scope_chapter_state(scope_id, ch.chapter_idx, "complete", ch.end_pos, 0)?;
        check_cancelled(cancel, scope_id, ch.chapter_idx, processed)?;
        tx.commit()?;

        processed += 1;
        on_event(&serde_json::json!({
            "event": "progress",
            "scope_id": scope_id,
            "chapter_idx": ch.chapter_idx,
            "title": ch.title,
            "done": processed,
            "total": total,
        }));
    }

    on_event(&serde_json::json!({
        "event": "done",
        "scope_id": scope_id,
        "processed": processed,
    }));

    Ok(processed)
}

fn fnv1a_prefix_signature(text: &str) -> String {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &b in text.as_bytes() {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    let char_len = text.chars().count();
    format!("{char_len}:{hash:016x}")
}

fn emit_partial_done(
    scope_id: i64,
    chapter_idx: i64,
    processed: usize,
    on_event: &mut impl FnMut(&serde_json::Value),
) {
    on_event(&serde_json::json!({
        "event": "done",
        "scope_id": scope_id,
        "chapter_idx": chapter_idx,
        "processed": processed,
    }));
}

fn get_scope_chapter_state_or_pending(
    db: &Database,
    scope_id: i64,
    chapter_idx: i64,
) -> Result<crate::db::ScopeChapterState> {
    match db.get_scope_chapter_state(scope_id, chapter_idx) {
        Ok(state) => Ok(state),
        Err(DbError::ScopeChapterNotFound { .. }) => Ok(crate::db::ScopeChapterState {
            status: "pending".to_string(),
            indexed_up_to_pos: 0,
            partial_text_len: 0,
        }),
        Err(e) => Err(e.into()),
    }
}

#[allow(clippy::too_many_arguments)]
fn analyze_partial_cutoff(
    db: &mut Database,
    cfg: &ApiConfig,
    scope_id: i64,
    chapter_idx: i64,
    book: &ParsedBook,
    cutoff_pos: i64,
    cancel: &AtomicBool,
    on_event: &mut impl FnMut(&serde_json::Value),
) -> Result<usize> {
    if db.get_chapter(chapter_idx)?.is_none() {
        return Err(PipelineError::InvalidArgs(format!(
            "chapter {chapter_idx} metadata not found in database; run inspect first"
        )));
    }
    let ch = book
        .chapters
        .iter()
        .find(|c| c.chapter_idx == chapter_idx)
        .ok_or(EpubError::ChapterNotFound(chapter_idx))?;

    let state = get_scope_chapter_state_or_pending(db, scope_id, chapter_idx)?;
    if state.status == "complete" {
        emit_partial_done(scope_id, chapter_idx, 0, on_event);
        return Ok(0);
    }

    let effective_cutoff = cutoff_pos.min(ch.end_pos);
    if effective_cutoff <= ch.start_pos {
        emit_partial_done(scope_id, chapter_idx, 0, on_event);
        return Ok(0);
    }

    let has_cutoff_partial = state.status == "partial"
        && state.indexed_up_to_pos > ch.start_pos
        && state.partial_text_len == 0;

    let (slice_start_pos, need_clear) = if has_cutoff_partial {
        let prev_indexed = state.indexed_up_to_pos.min(ch.end_pos);
        if effective_cutoff <= prev_indexed {
            emit_partial_done(scope_id, chapter_idx, 0, on_event);
            return Ok(0);
        }
        let new_chars = extract_text_range(book, prev_indexed, effective_cutoff)?
            .chars()
            .count();
        if new_chars < 100 {
            emit_partial_done(scope_id, chapter_idx, 0, on_event);
            return Ok(0);
        }
        let prefix_chars = extract_text_range(book, ch.start_pos, prev_indexed)?
            .chars()
            .count();
        let overlap_char = prefix_chars.saturating_sub(DEFAULT_OVERLAP);
        let slice_start = advance_pos(book, ch.start_pos, overlap_char);
        (slice_start, overlap_char == 0 || slice_start <= ch.start_pos)
    } else {
        (ch.start_pos, state.status == "partial")
    };

    let slice_text = extract_text_range(book, slice_start_pos, effective_cutoff)?;
    if slice_text.trim().is_empty() {
        emit_partial_done(scope_id, chapter_idx, 0, on_event);
        return Ok(0);
    }

    let chunks = split_chinese_chunks(
        &slice_text,
        DEFAULT_MAX_SINGLE,
        DEFAULT_CHUNK_LIMIT,
        DEFAULT_OVERLAP,
    );

    let tx = db.begin_transaction()?;
    if need_clear {
        tx.clear_partial_chapter(scope_id, chapter_idx)?;
    }

    if let Err(err) = process_chunks(
        &tx,
        cfg,
        scope_id,
        chapter_idx,
        &chunks,
        true,
        0,
        cancel,
        |chunk, quote| {
            let c_start = advance_pos(book, slice_start_pos, chunk.start_char);
            let c_end = advance_pos(book, slice_start_pos, chunk.end_char).min(effective_cutoff);
            ground_quote_in_book(book, c_start, c_end, quote)
        },
    ) {
        let _ = tx.rollback();
        return Err(err);
    }

    tx.update_scope_chapter_state(scope_id, chapter_idx, "partial", effective_cutoff, 0)?;
    check_cancelled(cancel, scope_id, chapter_idx, 0)?;
    tx.commit()?;

    on_event(&serde_json::json!({
        "event": "progress",
        "scope_id": scope_id,
        "chapter_idx": chapter_idx,
        "title": ch.title,
        "done": 1,
        "total": 1,
    }));
    emit_partial_done(scope_id, chapter_idx, 1, on_event);
    Ok(1)
}

fn advance_pos_by_counts(spine_counts: &[usize], start_pos: i64, char_offset: usize) -> i64 {
    if spine_counts.is_empty() {
        return start_pos.max(0);
    }
    if start_pos < 0 {
        return 0;
    }

    let (mut spine_idx, mut cur_off) = decode_pos(start_pos);
    if spine_idx >= spine_counts.len() {
        let last = spine_counts.len() - 1;
        return encode_pos(last, spine_counts[last]);
    }

    cur_off = cur_off.min(spine_counts[spine_idx]);
    let mut remaining = char_offset;

    loop {
        let avail = spine_counts[spine_idx].saturating_sub(cur_off);
        if remaining <= avail {
            return encode_pos(spine_idx, cur_off + remaining);
        }
        remaining -= avail;
        if spine_idx + 1 >= spine_counts.len() {
            return encode_pos(spine_idx, spine_counts[spine_idx]);
        }
        spine_idx += 1;
        cur_off = 0;
    }
}

#[allow(clippy::too_many_arguments)]
fn analyze_partial_text_file(
    db: &mut Database,
    cfg: &ApiConfig,
    scope_id: i64,
    chapter_idx: i64,
    text_path: &Path,
    cancel: &AtomicBool,
    on_event: &mut impl FnMut(&serde_json::Value),
) -> Result<usize> {
    // 零剧透铁律：绝不打开或读取 EPUB，仅从已缓存的 SQLite chapters / meta 读取章节边界与 Spine 长度元数据。
    let ch = db.get_chapter(chapter_idx)?.ok_or_else(|| {
        PipelineError::InvalidArgs(format!(
            "chapter {chapter_idx} metadata not found in database; run inspect first"
        ))
    })?;
    let state = get_scope_chapter_state_or_pending(db, scope_id, chapter_idx)?;
    if state.status == "complete" {
        emit_partial_done(scope_id, chapter_idx, 0, on_event);
        return Ok(0);
    }

    let text = std::fs::read_to_string(text_path)?;
    let chars: Vec<char> = text.chars().collect();
    let total_len = chars.len();
    if total_len == 0 || text.trim().is_empty() {
        emit_partial_done(scope_id, chapter_idx, 0, on_event);
        return Ok(0);
    }

    let meta_key = format!("partial_prefix_hash:{scope_id}:{chapter_idx}");
    let saved_hash = db.get_meta(&meta_key)?;
    let prev_len = usize::try_from(state.partial_text_len).unwrap_or(0);

    let (slice_start_char, need_clear) = if state.status == "partial" && prev_len > 0 {
        if total_len >= prev_len {
            let prefix: String = chars[..prev_len].iter().collect();
            let prefix_sig = fnv1a_prefix_signature(&prefix);
            if saved_hash.as_deref() == Some(prefix_sig.as_str()) {
                let new_chars = total_len - prev_len;
                if new_chars < 100 {
                    emit_partial_done(scope_id, chapter_idx, 0, on_event);
                    return Ok(0);
                }
                let slice_start = prev_len.saturating_sub(DEFAULT_OVERLAP);
                (slice_start, slice_start == 0)
            } else {
                (0, true)
            }
        } else {
            (0, true)
        }
    } else {
        (0, state.status == "partial")
    };

    let slice_text: String = chars[slice_start_char..total_len].iter().collect();
    let chunks = split_chinese_chunks(
        &slice_text,
        DEFAULT_MAX_SINGLE,
        DEFAULT_CHUNK_LIMIT,
        DEFAULT_OVERLAP,
    );

    let (start_spine, _) = decode_pos(ch.start_pos);
    let (end_spine, _) = decode_pos(ch.end_pos);
    let spine_counts: Option<Vec<usize>> = db
        .get_meta("spine_char_counts")?
        .and_then(|raw| serde_json::from_str::<Vec<usize>>(&raw).ok())
        .filter(|counts| start_spine < counts.len() && end_spine < counts.len());

    let new_indexed_pos = if let Some(ref counts) = spine_counts {
        advance_pos_by_counts(counts, ch.start_pos, total_len).min(ch.end_pos)
    } else if start_spine == end_spine {
        ch.start_pos.saturating_add(total_len as i64).min(ch.end_pos)
    } else {
        // 缺少 spine_char_counts 的跨 Spine 章节：保守回退到 ch.end_pos，绝不编码进前序 Spine。
        ch.end_pos
    };

    let tx = db.begin_transaction()?;
    if need_clear {
        tx.clear_partial_chapter(scope_id, chapter_idx)?;
    }

    if let Err(err) = process_chunks(
        &tx,
        cfg,
        scope_id,
        chapter_idx,
        &chunks,
        true,
        0,
        cancel,
        |chunk, quote| {
            if let Some(ref counts) = spine_counts {
                let c_start = advance_pos_by_counts(
                    counts,
                    ch.start_pos,
                    slice_start_char + chunk.start_char,
                )
                .min(ch.end_pos);
                let c_end = advance_pos_by_counts(
                    counts,
                    ch.start_pos,
                    slice_start_char + chunk.end_char,
                )
                .min(ch.end_pos);
                if decode_pos(c_start).0 == decode_pos(c_end).0 {
                    ground_quote(&chunk.text, c_start, c_end, quote)
                } else {
                    match ground_quote_char_offset(&chunk.text, quote) {
                        Some(char_end) => {
                            advance_pos_by_counts(counts, c_start, char_end).min(c_end)
                        }
                        None => c_end,
                    }
                }
            } else if start_spine == end_spine {
                let c_start = ch
                    .start_pos
                    .saturating_add((slice_start_char + chunk.start_char) as i64)
                    .min(ch.end_pos);
                let c_end = ch
                    .start_pos
                    .saturating_add((slice_start_char + chunk.end_char) as i64)
                    .min(ch.end_pos);
                ground_quote(&chunk.text, c_start, c_end, quote)
            } else {
                // 缺少 spine_char_counts 的跨 Spine 章节：保守回退为 ch.end_pos。
                ch.end_pos
            }
        },
    ) {
        let _ = tx.rollback();
        return Err(err);
    }

    tx.set_meta(&meta_key, &fnv1a_prefix_signature(&text))?;
    tx.update_scope_chapter_state(
        scope_id,
        chapter_idx,
        "partial",
        new_indexed_pos,
        total_len as i64,
    )?;
    check_cancelled(cancel, scope_id, chapter_idx, 0)?;
    tx.commit()?;

    on_event(&serde_json::json!({
        "event": "progress",
        "scope_id": scope_id,
        "chapter_idx": chapter_idx,
        "title": ch.title,
        "done": 1,
        "total": 1,
    }));
    emit_partial_done(scope_id, chapter_idx, 1, on_event);
    Ok(1)
}

/// 当前章增量整理：`CutoffPos` 严格截断至读者位置，`TextFile` 严格不读 EPUB 余下正文。
pub fn analyze_partial(
    db: &mut Database,
    cfg: &ApiConfig,
    scope_id: i64,
    chapter_idx: i64,
    source: PartialSource<'_>,
    cancel: &AtomicBool,
    mut on_event: impl FnMut(&serde_json::Value),
) -> Result<usize> {
    validate_chapter_in_scope(db, scope_id, chapter_idx)?;
    match source {
        PartialSource::CutoffPos { book, cutoff_pos } => analyze_partial_cutoff(
            db,
            cfg,
            scope_id,
            chapter_idx,
            book,
            cutoff_pos,
            cancel,
            &mut on_event,
        ),
        PartialSource::TextFile { text_path } => analyze_partial_text_file(
            db,
            cfg,
            scope_id,
            chapter_idx,
            text_path,
            cancel,
            &mut on_event,
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;
    use std::sync::{Arc, Mutex};
    use std::thread;
    use zip::write::SimpleFileOptions;
    use zip::ZipWriter;

    fn temp_dir(name: &str) -> std::path::PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "casebook_pipe_test_{name}_{}_{nanos}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_multi_spine_chapter_epub(path: &Path, part1: &str, part2: &str) {
        let file = std::fs::File::create(path).unwrap();
        let mut zip = ZipWriter::new(file);
        let opts = SimpleFileOptions::default();

        zip.start_file("META-INF/container.xml", opts).unwrap();
        zip.write_all(
            br#"<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>"#,
        )
        .unwrap();

        let opf = r#"<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata/>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="s1" href="s1.xhtml" media-type="application/xhtml+xml"/>
    <item id="s2" href="s2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="s1"/>
    <itemref idref="s2"/>
  </spine>
</package>"#;
        zip.start_file("OEBPS/content.opf", opts).unwrap();
        zip.write_all(opf.as_bytes()).unwrap();

        let nav = r#"<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <body>
    <nav epub:type="toc"><ol>
      <li><a href="s1.xhtml">跨文件第一章</a></li>
    </ol></nav>
  </body>
</html>"#;
        zip.start_file("OEBPS/nav.xhtml", opts).unwrap();
        zip.write_all(nav.as_bytes()).unwrap();

        let s1 = format!(r#"<html xmlns="http://www.w3.org/1999/xhtml"><body><p>{part1}</p></body></html>"#);
        let s2 = format!(r#"<html xmlns="http://www.w3.org/1999/xhtml"><body><p>{part2}</p></body></html>"#);
        zip.start_file("OEBPS/s1.xhtml", opts).unwrap();
        zip.write_all(s1.as_bytes()).unwrap();
        zip.start_file("OEBPS/s2.xhtml", opts).unwrap();
        zip.write_all(s2.as_bytes()).unwrap();
        zip.finish().unwrap();
    }

    fn spawn_single_mock(
        responses: Vec<String>,
    ) -> (String, Arc<Mutex<Vec<String>>>, thread::JoinHandle<()>) {
        spawn_mock_with_hook(responses, || {})
    }

    fn spawn_mock_with_hook(
        responses: Vec<String>,
        before_response: impl Fn() + Send + 'static,
    ) -> (String, Arc<Mutex<Vec<String>>>, thread::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let url = format!("http://{addr}/v1/chat/completions");
        let captured = Arc::new(Mutex::new(Vec::new()));
        let cap_c = Arc::clone(&captured);

        let handle = thread::spawn(move || {
            for resp_content in responses {
                let (mut stream, _) = listener.accept().unwrap();
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut content_length = 0usize;
                loop {
                    let mut line = String::new();
                    let n = reader.read_line(&mut line).unwrap();
                    if n == 0 || line == "\r\n" || line == "\n" {
                        break;
                    }
                    if let Some((k, v)) = line.split_once(':') {
                        if k.trim().eq_ignore_ascii_case("content-length") {
                            content_length = v.trim().parse().unwrap_or(0);
                        }
                    }
                }
                let mut buf = vec![0u8; content_length];
                if content_length > 0 {
                    reader.read_exact(&mut buf).unwrap();
                }
                cap_c
                    .lock()
                    .unwrap()
                    .push(String::from_utf8_lossy(&buf).to_string());

                let body = serde_json::json!({
                    "choices": [{ "message": { "content": resp_content } }]
                })
                .to_string();
                let http = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                before_response();
                stream.write_all(http.as_bytes()).unwrap();
                stream.flush().unwrap();
            }
        });
        (url, captured, handle)
    }

    #[test]
    fn test_cancellation_during_last_request_rolls_back_chapter() {
        let dir = temp_dir("cancel_last_request");
        let epub_path = dir.join("book.epub");
        let text_path = dir.join("partial.txt");
        let text = "陈医生从雨夜中走进大厅。";
        write_multi_spine_chapter_epub(&epub_path, text, "尾声");
        std::fs::write(&text_path, text).unwrap();
        let book = parse_epub(&epub_path).unwrap();
        let mut db = Database::open_in_memory().unwrap();
        inspect(&epub_path, &db).unwrap();
        let scope_id = create_scope(&db, "取消整理", 1, Some(1)).unwrap();
        let cancel = Arc::new(AtomicBool::new(false));
        let request_cancel = Arc::clone(&cancel);
        let response = serde_json::json!({
            "new_entities": [{"name": "陈医生", "quote": text}]
        })
        .to_string();
        let (base_url, requests, server) = spawn_mock_with_hook(vec![response; 3], move || {
            request_cancel.store(true, Ordering::SeqCst);
        });
        let cfg = ApiConfig {
            base_url,
            api_key: "test".into(),
            ..ApiConfig::default()
        };
        for source in [
            None,
            Some(PartialSource::CutoffPos {
                book: &book,
                cutoff_pos: book.chapters[0].end_pos,
            }),
            Some(PartialSource::TextFile {
                text_path: &text_path,
            }),
        ] {
            cancel.store(false, Ordering::SeqCst);
            let on_event = |event: &serde_json::Value| panic!("unexpected event: {event}");
            let result = match source {
                None => sync_chapters(&book, &mut db, &cfg, scope_id, 1, 1, &cancel, on_event),
                Some(source) => {
                    analyze_partial(&mut db, &cfg, scope_id, 1, source, &cancel, on_event)
                }
            };
            assert!(matches!(
                result,
                Err(PipelineError::Cancelled { processed: 0, .. })
            ));
            assert_eq!(
                db.get_scope_chapter_state(scope_id, 1).unwrap().status,
                "pending"
            );
            assert!(db.list_entities_for_prompt(scope_id).unwrap().is_empty());
            assert_eq!(
                db.get_meta(&format!("partial_prefix_hash:{scope_id}:1"))
                    .unwrap(),
                None
            );
        }
        server.join().unwrap();
        assert_eq!(requests.lock().unwrap().len(), 3);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn test_cross_spine_partial_and_small_delta_noop() {
        let dir = temp_dir("cross_spine_partial");
        let epub_path = dir.join("multi.epub");
        let db_path = dir.join("casebook.sqlite");

        let s1_text = format!("前段脊柱开头。{}", "风吹树叶响。".repeat(45));
        let s2_text = format!("跨脊柱第二段。{}", "夜色渐渐深沉。".repeat(45));
        write_multi_spine_chapter_epub(&epub_path, &s1_text, &s2_text);

        let book = parse_epub(&epub_path).unwrap();
        let mut db = Database::open(&db_path).unwrap();
        inspect(&epub_path, &db).unwrap();
        let scope_id = create_scope(&db, "跨脊柱", 1, Some(1)).unwrap();

        let empty_json = r#"{"new_entities":[],"alias_reveals":[],"identity_updates":[],"events":[],"testimonies":[],"merges":[]}"#.to_string();
        let ev_json = serde_json::json!({
            "new_entities": [{
                "temp_id": "T1",
                "name": "陈医生",
                "aliases": [],
                "importance": "major",
                "identity": "诊所医生",
                "status": "alive",
                "quote": "跨脊柱第二段"
            }],
            "alias_reveals": [],
            "identity_updates": [],
            "events": [],
            "testimonies": [],
            "merges": []
        })
        .to_string();

        let (url, captured, handle) = spawn_single_mock(vec![empty_json, ev_json]);
        let cfg = ApiConfig {
            api_key: "sk-test".to_string(),
            base_url: url,
            model: "deepseek-chat".to_string(),
            auto_sync_max_chapters: Some(2),
        };
        let cancel = AtomicBool::new(false);

        // 1) Partial ending inside spine 0
        let mid_pos = advance_pos(&book, book.chapters[0].start_pos, 260);
        let mut evs = Vec::new();
        let p1 = analyze_partial(
            &mut db,
            &cfg,
            scope_id,
            1,
            PartialSource::CutoffPos {
                book: &book,
                cutoff_pos: mid_pos,
            },
            &cancel,
            |e| evs.push(e.clone()),
        )
        .unwrap();
        assert_eq!(p1, 1);

        // 2) Small advance (< 100 chars) should skip API call
        let tiny_pos = advance_pos(&book, mid_pos, 50);
        let p_tiny = analyze_partial(
            &mut db,
            &cfg,
            scope_id,
            1,
            PartialSource::CutoffPos {
                book: &book,
                cutoff_pos: tiny_pos,
            },
            &cancel,
            |e| evs.push(e.clone()),
        )
        .unwrap();
        assert_eq!(p_tiny, 0);

        // 3) Advance across spine boundary into spine 1
        let cross_pos = encode_pos(1, 120);
        let p2 = analyze_partial(
            &mut db,
            &cfg,
            scope_id,
            1,
            PartialSource::CutoffPos {
                book: &book,
                cutoff_pos: cross_pos,
            },
            &cancel,
            |e| evs.push(e.clone()),
        )
        .unwrap();
        assert_eq!(p2, 1);
        handle.join().unwrap();

        let reqs = captured.lock().unwrap();
        assert_eq!(reqs.len(), 2);
        assert!(!reqs[1].contains("前段脊柱开头"));
        assert!(reqs[1].contains("跨脊柱第二段"));

        let ent_id = db.find_entity_by_code(scope_id, "E1").unwrap().unwrap();
        assert!(ent_id > 0);
        let st = db.get_scope_chapter_state(scope_id, 1).unwrap();
        assert_eq!(st.indexed_up_to_pos, cross_pos);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_text_file_prefix_change_clears_partial_and_reruns() {
        let dir = temp_dir("text_file_mismatch");
        let db_path = dir.join("casebook.sqlite");
        let txt_path = dir.join("partial.txt");

        let mut db = Database::open(&db_path).unwrap();
        db.upsert_chapters(&[ChapterRecord {
            chapter_idx: 1,
            title: "第一章".to_string(),
            start_pos: 0,
            end_pos: 2000,
            char_count: 2000,
        }])
        .unwrap();
        let scope_id = create_scope(&db, "兜底", 1, Some(1)).unwrap();

        let resp_old = serde_json::json!({
            "new_entities": [{
                "temp_id": "T1",
                "name": "旧人物",
                "aliases": [],
                "importance": "minor",
                "identity": "旧身份",
                "status": "alive",
                "quote": "旧段落开头"
            }],
            "alias_reveals": [],
            "identity_updates": [],
            "events": [],
            "testimonies": [],
            "merges": []
        })
        .to_string();
        let resp_new = serde_json::json!({
            "new_entities": [{
                "temp_id": "T1",
                "name": "新人物",
                "aliases": [],
                "importance": "major",
                "identity": "新身份",
                "status": "alive",
                "quote": "全新排版文本"
            }],
            "alias_reveals": [],
            "identity_updates": [],
            "events": [],
            "testimonies": [],
            "merges": []
        })
        .to_string();

        let (url, _cap, handle) = spawn_single_mock(vec![resp_old, resp_new]);
        let cfg = ApiConfig {
            api_key: "sk-test".to_string(),
            base_url: url,
            model: "deepseek-chat".to_string(),
            auto_sync_max_chapters: Some(2),
        };
        let cancel = AtomicBool::new(false);

        let text1: String = format!("旧段落开头{}", "甲".repeat(295));
        std::fs::write(&txt_path, &text1).unwrap();
        analyze_partial(
            &mut db,
            &cfg,
            scope_id,
            1,
            PartialSource::TextFile {
                text_path: &txt_path,
            },
            &cancel,
            |_| {},
        )
        .unwrap();
        assert!(db
            .find_entity_by_name_or_alias(scope_id, "旧人物")
            .unwrap()
            .is_some());

        // Prefix changed -> must clear old partial and re-run
        let text2: String = format!("全新排版文本{}", "乙".repeat(350));
        std::fs::write(&txt_path, &text2).unwrap();
        analyze_partial(
            &mut db,
            &cfg,
            scope_id,
            1,
            PartialSource::TextFile {
                text_path: &txt_path,
            },
            &cancel,
            |_| {},
        )
        .unwrap();
        handle.join().unwrap();

        assert!(db
            .find_entity_by_name_or_alias(scope_id, "旧人物")
            .unwrap()
            .is_none());
        assert!(db
            .find_entity_by_name_or_alias(scope_id, "新人物")
            .unwrap()
            .is_some());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_text_file_cross_spine_with_and_without_spine_counts() {
        let dir = temp_dir("text_file_cross_spine");
        let epub_path = dir.join("multi.epub");
        let db_path = dir.join("casebook.sqlite");
        let txt_path = dir.join("partial.txt");

        let s1_text = format!("前脊柱开头。{}", "甲".repeat(120));
        let s2_text = format!("后脊柱人物登场林晚。{}", "乙".repeat(80));
        write_multi_spine_chapter_epub(&epub_path, &s1_text, &s2_text);

        let book = parse_epub(&epub_path).unwrap();
        let ch1 = &book.chapters[0];
        let s1_len = book.spines[0].char_count;
        assert!(decode_pos(ch1.start_pos).0 != decode_pos(ch1.end_pos).0);

        let mut db = Database::open(&db_path).unwrap();
        inspect(&epub_path, &db).unwrap();
        let scope_id = create_scope(&db, "跨脊柱兜底", 1, Some(1)).unwrap();

        let partial_text = format!("{}后脊柱人物登场林晚。{}", book.spines[0].text, "乙".repeat(30));
        std::fs::write(&txt_path, &partial_text).unwrap();

        let resp_with_counts = serde_json::json!({
            "new_entities": [{
                "temp_id": "T1",
                "name": "林晚",
                "aliases": [],
                "importance": "major",
                "identity": "侦探",
                "status": "alive",
                "quote": "后脊柱人物登场林晚"
            }],
            "alias_reveals": [],
            "identity_updates": [],
            "events": [],
            "testimonies": [],
            "merges": []
        })
        .to_string();

        let (url, _cap, handle) =
            spawn_single_mock(vec![resp_with_counts.clone(), resp_with_counts]);
        let cfg = ApiConfig {
            api_key: "sk-test".to_string(),
            base_url: url,
            model: "deepseek-chat".to_string(),
            auto_sync_max_chapters: Some(2),
        };
        let cancel = AtomicBool::new(false);

        // 1) With spine_char_counts saved by inspect: quote in spine 1 lands accurately in spine 1
        analyze_partial(
            &mut db,
            &cfg,
            scope_id,
            1,
            PartialSource::TextFile {
                text_path: &txt_path,
            },
            &cancel,
            |_| {},
        )
        .unwrap();

        let expected_spine1_quote_pos = encode_pos(1, "后脊柱人物登场林晚".chars().count());
        let expected_indexed_pos =
            encode_pos(1, partial_text.chars().count() - s1_len);
        let st = db.get_scope_chapter_state(scope_id, 1).unwrap();
        assert_eq!(st.indexed_up_to_pos, expected_indexed_pos);
        assert_eq!(decode_pos(st.indexed_up_to_pos).0, 1);

        let conn = rusqlite::Connection::open(&db_path).unwrap();
        let ent_pos: i64 = conn
            .query_row(
                "SELECT first_seen_pos FROM entities WHERE scope_id = ?1 AND code = 'E1'",
                [scope_id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(ent_pos, expected_spine1_quote_pos);
        assert_eq!(decode_pos(ent_pos).0, 1);

        // 2) Without spine_char_counts: cross-spine chapter must fall back conservatively to ch.end_pos
        conn.execute("DELETE FROM meta WHERE key = 'spine_char_counts'", [])
            .unwrap();
        let scope2_id = create_scope(&db, "无计数兜底", 1, Some(1)).unwrap();
        analyze_partial(
            &mut db,
            &cfg,
            scope2_id,
            1,
            PartialSource::TextFile {
                text_path: &txt_path,
            },
            &cancel,
            |_| {},
        )
        .unwrap();
        handle.join().unwrap();

        let st2 = db.get_scope_chapter_state(scope2_id, 1).unwrap();
        assert_eq!(st2.indexed_up_to_pos, ch1.end_pos);
        let ent2_pos: i64 = conn
            .query_row(
                "SELECT first_seen_pos FROM entities WHERE scope_id = ?1 AND code = 'E1'",
                [scope2_id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(ent2_pos, ch1.end_pos);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_dedup_and_identity_update_preserve_existing_identity() {
        let mut db = Database::open_in_memory().unwrap();
        db.upsert_chapters(&[ChapterRecord {
            chapter_idx: 1,
            title: "第一章".to_string(),
            start_pos: 0,
            end_pos: 1000,
            char_count: 1000,
        }])
        .unwrap();
        let scope_id = create_scope(&db, "身份保护", 1, Some(1)).unwrap();

        let initial_out: ExtractionOutput = serde_json::from_value(serde_json::json!({
            "new_entities": [{
                "temp_id": "T1",
                "name": "林晚",
                "aliases": [],
                "importance": "major",
                "identity": "刑警队法医",
                "status": "alive",
                "quote": "林晚亮出证件"
            }]
        }))
        .unwrap();

        let dup_same_empty: ExtractionOutput = serde_json::from_value(serde_json::json!({
            "new_entities": [{
                "temp_id": "T1",
                "name": "林晚",
                "aliases": [],
                "importance": "major",
                "identity": "",
                "status": "alive",
                "quote": "林晚走进大厅"
            }],
            "identity_updates": [{
                "entity_id": "E1",
                "identity": "",
                "status": "alive",
                "quote": "林晚走进大厅"
            }]
        }))
        .unwrap();

        let status_only_update: ExtractionOutput = serde_json::from_value(serde_json::json!({
            "new_entities": [{
                "temp_id": "T1",
                "name": "林晚",
                "aliases": [],
                "importance": "major",
                "identity": "",
                "status": "missing",
                "quote": "林晚一夜未归"
            }],
            "identity_updates": [{
                "entity_id": "E1",
                "identity": "",
                "status": "dead",
                "quote": "次日发现林晚已遇害"
            }]
        }))
        .unwrap();

        db.with_transaction(|tx| {
            apply_extraction_result(tx, scope_id, 1, &initial_out, |_| 100, false)
                .expect("initial ok");
            apply_extraction_result(tx, scope_id, 1, &dup_same_empty, |_| 200, false)
                .expect("dup ok");
            let prompts = tx.list_entities_for_prompt(scope_id)?;
            assert_eq!(prompts.len(), 1);
            assert_eq!(prompts[0].latest_identity, "刑警队法医");
            assert_eq!(prompts[0].latest_status, "alive");

            apply_extraction_result(tx, scope_id, 1, &status_only_update, |_| 300, false)
                .expect("status update ok");
            let prompts_after = tx.list_entities_for_prompt(scope_id)?;
            assert_eq!(prompts_after[0].latest_identity, "刑警队法医");
            assert_eq!(prompts_after[0].latest_status, "dead");
            Ok(())
        })
        .unwrap();
    }

    #[test]
    fn test_identity_updates_inherit_only_from_their_reading_position() {
        let dir = temp_dir("identity_order");
        let db_path = dir.join("casebook.sqlite");
        let mut db = Database::open(&db_path).unwrap();
        db.upsert_chapters(&[ChapterRecord {
            chapter_idx: 1,
            title: "第一章".into(),
            start_pos: 0,
            end_pos: 400,
            char_count: 400,
        }])
        .unwrap();
        let scope_id = create_scope(&db, "身份揭晓", 1, Some(1)).unwrap();
        let out_of_order = serde_json::from_value(serde_json::json!({
            "new_entities": [{"temp_id": "T1", "name": "阿青", "quote": "阿青走进大厅"}],
            "identity_updates": [
                {"entity_id": "T1", "identity": "内鬼", "quote": "阿青是内鬼"},
                {"entity_id": "T1", "status": "missing", "quote": "阿青失踪"}
            ]
        }))
        .unwrap();
        let earlier = serde_json::from_value(serde_json::json!({
            "new_entities": [{"name": "阿青", "status": "alive", "quote": "有人看见阿青"}]
        }))
        .unwrap();

        db.with_transaction(|tx| {
            apply_extraction_result(
                tx,
                scope_id,
                1,
                &out_of_order,
                |quote| match quote {
                    "阿青走进大厅" => 100,
                    "阿青失踪" => 200,
                    "阿青是内鬼" => 300,
                    _ => unreachable!(),
                },
                false,
            )
            .unwrap();
            Ok(())
        })
        .unwrap();
        db.with_transaction(|tx| {
            apply_extraction_result(tx, scope_id, 1, &earlier, |_| 150, false).unwrap();
            Ok(())
        })
        .unwrap();

        let conn = rusqlite::Connection::open(&db_path).unwrap();
        let mut stmt = conn.prepare(
            "SELECT unlock_pos, identity_text, status FROM entity_identities ORDER BY unlock_pos",
        ).unwrap();
        let rows = stmt
            .query_map([], |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                ))
            })
            .unwrap()
            .collect::<rusqlite::Result<Vec<_>>>()
            .unwrap();
        assert_eq!(
            rows,
            [
                (150, String::new(), "alive".into()),
                (200, String::new(), "missing".into()),
                (300, "内鬼".into(), "missing".into()),
            ]
        );
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn test_small_initial_partial_under_200_clears_before_reextract() {
        let dir = temp_dir("small_initial_partial");
        let epub_path = dir.join("book.epub");
        let db_path = dir.join("casebook.sqlite");
        let txt_path = dir.join("partial.txt");

        let ch1_part1 = format!("林晚推门进来。{}", "风声在窗外作响。".repeat(15)); // 127 chars < 200
        let ch1_part2 = format!("周管家随后赶到。{}", "雨点敲打着屋檐。".repeat(20));
        let full_ch1 = format!("{ch1_part1}{ch1_part2}");
        write_multi_spine_chapter_epub(&epub_path, &full_ch1, "尾声内容");

        let resp1 = serde_json::json!({
            "new_entities": [{
                "temp_id": "T1",
                "name": "林晚",
                "aliases": [],
                "importance": "major",
                "identity": "侦探",
                "status": "alive",
                "quote": "林晚推门进来"
            }],
            "alias_reveals": [],
            "identity_updates": [],
            "events": [{
                "summary": "林晚推门进入老宅",
                "participants": ["T1"],
                "quote": "林晚推门进来"
            }],
            "testimonies": [],
            "merges": []
        })
        .to_string();

        let resp2 = serde_json::json!({
            "new_entities": [
                {
                    "temp_id": "T1",
                    "name": "林晚",
                    "aliases": [],
                    "importance": "major",
                    "identity": "侦探",
                    "status": "alive",
                    "quote": "林晚推门进来"
                },
                {
                    "temp_id": "T2",
                    "name": "周管家",
                    "aliases": [],
                    "importance": "supporting",
                    "identity": "管家",
                    "status": "alive",
                    "quote": "周管家随后赶到"
                }
            ],
            "alias_reveals": [],
            "identity_updates": [],
            "events": [
                {
                    "summary": "林晚推门进入老宅",
                    "participants": ["T1"],
                    "quote": "林晚推门进来"
                },
                {
                    "summary": "周管家赶到老宅",
                    "participants": ["T2"],
                    "quote": "周管家随后赶到"
                }
            ],
            "testimonies": [],
            "merges": []
        })
        .to_string();

        let (url, _cap, handle) = spawn_single_mock(vec![
            resp1.clone(),
            resp2.clone(),
            resp1,
            resp2,
        ]);
        let cfg = ApiConfig {
            api_key: "sk-test".to_string(),
            base_url: url,
            model: "deepseek-chat".to_string(),
            auto_sync_max_chapters: Some(2),
        };
        let cancel = AtomicBool::new(false);

        // A) --cutoff-pos path: 127 chars -> +168 chars
        let book = parse_epub(&epub_path).unwrap();
        let mut db = Database::open(&db_path).unwrap();
        inspect(&epub_path, &db).unwrap();
        let scope_cutoff = create_scope(&db, "截断路径", 1, Some(1)).unwrap();

        let cut1 = advance_pos(&book, book.chapters[0].start_pos, ch1_part1.chars().count());
        let cut2 = advance_pos(&book, book.chapters[0].start_pos, full_ch1.chars().count());
        analyze_partial(
            &mut db,
            &cfg,
            scope_cutoff,
            1,
            PartialSource::CutoffPos {
                book: &book,
                cutoff_pos: cut1,
            },
            &cancel,
            |_| {},
        )
        .unwrap();
        analyze_partial(
            &mut db,
            &cfg,
            scope_cutoff,
            1,
            PartialSource::CutoffPos {
                book: &book,
                cutoff_pos: cut2,
            },
            &cancel,
            |_| {},
        )
        .unwrap();

        let conn = rusqlite::Connection::open(&db_path).unwrap();
        let ev_cutoff: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM events WHERE scope_id = ?1",
                [scope_cutoff],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(
            ev_cutoff, 2,
            "cutoff-pos under-200 rerun must clear prior partial events without duplicates"
        );

        // B) --text-file path: 127 chars -> +168 chars
        let scope_txt = create_scope(&db, "文本兜底路径", 1, Some(1)).unwrap();
        std::fs::write(&txt_path, &ch1_part1).unwrap();
        analyze_partial(
            &mut db,
            &cfg,
            scope_txt,
            1,
            PartialSource::TextFile {
                text_path: &txt_path,
            },
            &cancel,
            |_| {},
        )
        .unwrap();
        std::fs::write(&txt_path, &full_ch1).unwrap();
        analyze_partial(
            &mut db,
            &cfg,
            scope_txt,
            1,
            PartialSource::TextFile {
                text_path: &txt_path,
            },
            &cancel,
            |_| {},
        )
        .unwrap();
        handle.join().unwrap();

        let ev_txt: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM events WHERE scope_id = ?1",
                [scope_txt],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(
            ev_txt, 2,
            "text-file under-200 rerun must clear prior partial events without duplicates"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_sync_chapters_validates_chapter_metadata_and_partial_handles_missing_scope_chapter() {
        let dir = temp_dir("precheck_and_missing_sc");
        let epub_path = dir.join("book.epub");
        let db_path = dir.join("casebook.sqlite");
        let txt_path = dir.join("partial.txt");

        let ch1_body = format!("林晚推门进来。{}", "风雨交加的夜晚。".repeat(25));
        let ch2_body = format!("周管家走进书房。{}", "壁炉火光摇曳。".repeat(25));
        write_multi_spine_chapter_epub(&epub_path, &ch1_body, &ch2_body);

        let book = parse_epub(&epub_path).unwrap();
        let mut db = Database::open(&db_path).unwrap();
        // Create scope BEFORE inspect so scope_chapters has NO pre-populated rows
        let scope_id = create_scope(&db, "缺失行测试", 1, Some(1)).unwrap();

        let resp_ok = r#"{"new_entities":[],"alias_reveals":[],"identity_updates":[],"events":[],"testimonies":[],"merges":[]}"#.to_string();
        let (url, captured, handle) = spawn_single_mock(vec![resp_ok.clone(), resp_ok]);
        let cfg = ApiConfig {
            api_key: "sk-test".to_string(),
            base_url: url,
            model: "deepseek-chat".to_string(),
            auto_sync_max_chapters: Some(2),
        };
        let cancel = AtomicBool::new(false);

        // 1) sync_chapters BEFORE chapters table populated -> must fail BEFORE calling LLM
        let err = sync_chapters(&book, &mut db, &cfg, scope_id, 1, 1, &cancel, |_| {})
            .expect_err("sync_chapters must reject missing chapter metadata before calling LLM");
        assert_eq!(err.code(), "invalid_args");
        assert_eq!(
            captured.lock().unwrap().len(),
            0,
            "sync_chapters must NOT call LLM when chapter metadata is missing"
        );

        // 2) Now run inspect (populates chapters, while scope_chapters STILL has no row for (scope_id, 1))
        inspect(&epub_path, &db).unwrap();

        // CutoffPos path must treat ScopeChapterNotFound as initial pending and succeed
        let cutoff = advance_pos(&book, book.chapters[0].start_pos, 180);
        let p_cut = analyze_partial(
            &mut db,
            &cfg,
            scope_id,
            1,
            PartialSource::CutoffPos {
                book: &book,
                cutoff_pos: cutoff,
            },
            &cancel,
            |_| {},
        )
        .expect("cutoff-pos analyze_partial should treat ScopeChapterNotFound as pending");
        assert_eq!(p_cut, 1);

        // TextFile path on a fresh scope created before inspect also treats ScopeChapterNotFound as pending
        let db2_path = dir.join("casebook2.sqlite");
        let mut db2 = Database::open(&db2_path).unwrap();
        let scope2_id = create_scope(&db2, "文本缺行测试", 1, Some(1)).unwrap();
        inspect(&epub_path, &db2).unwrap();
        std::fs::write(&txt_path, &ch1_body).unwrap();
        let p_txt = analyze_partial(
            &mut db2,
            &cfg,
            scope2_id,
            1,
            PartialSource::TextFile {
                text_path: &txt_path,
            },
            &cancel,
            |_| {},
        )
        .expect("text-file analyze_partial should treat ScopeChapterNotFound as pending");
        assert_eq!(p_txt, 1);

        handle.join().unwrap();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
