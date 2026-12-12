use std::collections::HashMap;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

use roxmltree::{Document, Node, ParsingOptions};
use thiserror::Error;
use zip::ZipArchive;

use crate::pos::{decode_pos, encode_pos, ground_quote_char_offset, locate_anchor_char_offset};

#[derive(Debug, Error)]
pub enum EpubError {
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("ZIP error: {0}")]
    Zip(#[from] zip::result::ZipError),
    #[error("XML parse error: {0}")]
    Xml(#[from] roxmltree::Error),
    #[error("Invalid EPUB: {0}")]
    InvalidEpub(String),
    #[error("Chapter not found: {0}")]
    ChapterNotFound(i64),
    #[error("Invalid text range: [{start_pos}, {end_pos})")]
    InvalidRange { start_pos: i64, end_pos: i64 },
}

pub type Result<T> = std::result::Result<T, EpubError>;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SpineDoc {
    pub spine_index: usize,
    pub href: String,
    pub text: String,
    pub char_count: usize,
    pub anchors: HashMap<String, usize>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChapterSpan {
    pub chapter_idx: i64,
    pub title: String,
    pub start_pos: i64,
    pub end_pos: i64,
    pub char_count: i64,
}

#[derive(Debug, Clone)]
pub struct ParsedBook {
    pub epub_hash: String,
    pub spines: Vec<SpineDoc>,
    pub chapters: Vec<ChapterSpan>,
}

struct ManifestItem {
    href: String,
    media_type: String,
}

struct RawTocEntry {
    title: String,
    href: String,
    is_leaf: bool,
}

struct ResolvedTocEntry {
    title: String,
    start_pos: i64,
    is_leaf: bool,
    order: usize,
}

struct ArchiveIndex {
    exact: HashMap<String, usize>,
    decoded: HashMap<String, usize>,
}

impl ArchiveIndex {
    fn build<R: Read + Seek>(archive: &ZipArchive<R>) -> Self {
        let mut exact = HashMap::new();
        let mut decoded = HashMap::new();
        for i in 0..archive.len() {
            if let Some(name) = archive.name_for_index(i) {
                let norm = normalize_archive_path(name);
                exact.entry(norm.clone()).or_insert(i);
                let dec = normalize_archive_path(&percent_decode(&norm));
                decoded.entry(dec).or_insert(i);
            }
        }
        Self { exact, decoded }
    }

    fn read_string<R: Read + Seek>(
        &self,
        archive: &mut ZipArchive<R>,
        path: &str,
    ) -> Result<String> {
        let norm = normalize_archive_path(path);
        let idx = self
            .exact
            .get(&norm)
            .or_else(|| self.decoded.get(&norm))
            .copied()
            .ok_or_else(|| EpubError::InvalidEpub(format!("missing archive entry: {norm}")))?;
        let mut entry = archive.by_index(idx)?;
        let mut bytes = Vec::new();
        entry.read_to_end(&mut bytes)?;
        let s = match String::from_utf8(bytes) {
            Ok(text) => text,
            Err(err) => String::from_utf8_lossy(err.as_bytes()).into_owned(),
        };
        Ok(s.strip_prefix('\u{FEFF}').unwrap_or(&s).to_string())
    }
}

/// Parses an EPUB file into linear spines and TOC-derived chapters with monotonic coordinates.
pub fn parse_epub(path: &Path) -> Result<ParsedBook> {
    let mut file = File::open(path)?;
    let epub_hash = compute_epub_hash(&mut file)?;
    file.seek(SeekFrom::Start(0))?;

    let mut archive = ZipArchive::new(file)?;
    let index = ArchiveIndex::build(&archive);

    let container_xml = index.read_string(&mut archive, "META-INF/container.xml")?;
    let opf_path = parse_container_opf_path(&container_xml)?;
    let opf_dir = parent_dir(&opf_path);
    let opf_xml = index.read_string(&mut archive, &opf_path)?;

    let (manifest, nav_href, ncx_id_from_spine, ncx_href_from_media_type, spine_idrefs) =
        with_parsed_xml(&opf_xml, |opf_doc| {
            let mut manifest: HashMap<String, ManifestItem> = HashMap::new();
            let mut nav_href: Option<String> = None;
            let mut ncx_id_from_spine: Option<String> = None;
            let mut ncx_href_from_media_type: Option<String> = None;
            let mut spine_idrefs: Vec<String> = Vec::new();

            for node in opf_doc.descendants().filter(|n| n.is_element()) {
                match node.tag_name().name() {
                    "item" => {
                        if let (Some(id), Some(href)) =
                            (node.attribute("id"), node.attribute("href"))
                        {
                            let (resolved, _) = resolve_href(&opf_dir, href);
                            let media_type = node.attribute("media-type").unwrap_or("").to_string();
                            let properties = node.attribute("properties").unwrap_or("");
                            if properties.split_whitespace().any(|p| p == "nav")
                                && nav_href.is_none()
                            {
                                nav_href = Some(resolved.clone());
                            }
                            if media_type == "application/x-dtbncx+xml"
                                && ncx_href_from_media_type.is_none()
                            {
                                ncx_href_from_media_type = Some(resolved.clone());
                            }
                            manifest.insert(
                                id.to_string(),
                                ManifestItem {
                                    href: resolved,
                                    media_type,
                                },
                            );
                        }
                    }
                    "spine" => {
                        if let Some(toc_id) = node.attribute("toc") {
                            ncx_id_from_spine = Some(toc_id.to_string());
                        }
                    }
                    "itemref" => {
                        if node.attribute("linear") == Some("no") {
                            continue;
                        }
                        if let Some(idref) = node.attribute("idref") {
                            spine_idrefs.push(idref.to_string());
                        }
                    }
                    _ => {}
                }
            }

            Ok((
                manifest,
                nav_href,
                ncx_id_from_spine,
                ncx_href_from_media_type,
                spine_idrefs,
            ))
        })?;

    let mut spines = Vec::new();
    let mut spine_map: HashMap<String, usize> = HashMap::new();

    for idref in spine_idrefs {
        let Some(item) = manifest.get(&idref) else {
            continue;
        };
        if !is_document_media_type(&item.media_type, &item.href) {
            continue;
        }
        let Ok(xhtml) = index.read_string(&mut archive, &item.href) else {
            continue;
        };
        let (text, char_count, anchors) = extract_xhtml_text(&xhtml);
        let spine_index = spines.len();
        spine_map.insert(item.href.clone(), spine_index);
        spines.push(SpineDoc {
            spine_index,
            href: item.href.clone(),
            text,
            char_count,
            anchors,
        });
    }

    if spines.is_empty() {
        return Err(EpubError::InvalidEpub("no readable spine items".into()));
    }

    let ncx_href = ncx_id_from_spine
        .and_then(|id| manifest.get(&id).map(|m| m.href.clone()))
        .or(ncx_href_from_media_type);

    let mut chapters = Vec::new();
    if let Some(ref href) = nav_href {
        if let Ok(nav_xml) = index.read_string(&mut archive, href) {
            let nav_dir = parent_dir(href);
            if let Ok(raw_toc) = parse_nav_toc(&nav_xml) {
                chapters = build_chapters_from_toc(&raw_toc, &nav_dir, &spines, &spine_map);
            }
        }
    }

    if chapters.is_empty() {
        if let Some(ref href) = ncx_href {
            if let Ok(ncx_xml) = index.read_string(&mut archive, href) {
                let ncx_dir = parent_dir(href);
                if let Ok(raw_toc) = parse_ncx_toc(&ncx_xml) {
                    chapters = build_chapters_from_toc(&raw_toc, &ncx_dir, &spines, &spine_map);
                }
            }
        }
    }

    if chapters.is_empty() {
        chapters = build_chapters_from_spines(&spines);
    }

    Ok(ParsedBook {
        epub_hash,
        spines,
        chapters,
    })
}

/// Extracts the full plain text of chapter `chapter_idx` (1-based).
pub fn extract_chapter_text(book: &ParsedBook, chapter_idx: i64) -> Result<String> {
    let ch = book
        .chapters
        .iter()
        .find(|c| c.chapter_idx == chapter_idx)
        .ok_or(EpubError::ChapterNotFound(chapter_idx))?;
    extract_text_range(book, ch.start_pos, ch.end_pos)
}

/// Extracts text strictly within `[start_pos, end_pos)`, never reading past `end_pos`.
pub fn extract_text_range(book: &ParsedBook, start_pos: i64, end_pos: i64) -> Result<String> {
    if start_pos < 0 || end_pos < start_pos {
        return Err(EpubError::InvalidRange { start_pos, end_pos });
    }
    if start_pos == end_pos {
        return Ok(String::new());
    }

    let (start_spine, start_char) = decode_pos(start_pos);
    let (end_spine, end_char) = decode_pos(end_pos);
    if start_spine >= book.spines.len() {
        return Err(EpubError::InvalidRange { start_pos, end_pos });
    }

    let last_spine = end_spine.min(book.spines.len() - 1);
    let mut out = String::new();
    for (s_idx, spine) in book
        .spines
        .iter()
        .enumerate()
        .take(last_spine + 1)
        .skip(start_spine)
    {
        let from_char = if s_idx == start_spine {
            start_char.min(spine.char_count)
        } else {
            0
        };
        let to_char = if s_idx == end_spine {
            end_char.min(spine.char_count)
        } else {
            spine.char_count
        };
        if from_char < to_char {
            out.push_str(slice_chars(&spine.text, from_char, to_char));
        }
    }

    Ok(out)
}

/// Advances `start_pos` by `char_offset` Unicode characters across spine boundaries.
///
/// If `char_offset` reaches or exceeds the end of the book, clamps to the final spine's end.
pub fn advance_pos(book: &ParsedBook, start_pos: i64, char_offset: usize) -> i64 {
    if book.spines.is_empty() {
        return start_pos.max(0);
    }
    if start_pos < 0 {
        return 0;
    }

    let (mut spine_idx, mut cur_off) = decode_pos(start_pos);
    if spine_idx >= book.spines.len() {
        let last = book.spines.len() - 1;
        return encode_pos(last, book.spines[last].char_count);
    }

    cur_off = cur_off.min(book.spines[spine_idx].char_count);
    let mut remaining = char_offset;

    loop {
        let avail = book.spines[spine_idx].char_count.saturating_sub(cur_off);
        if remaining <= avail {
            return encode_pos(spine_idx, cur_off + remaining);
        }
        remaining -= avail;
        if spine_idx + 1 >= book.spines.len() {
            return encode_pos(spine_idx, book.spines[spine_idx].char_count);
        }
        spine_idx += 1;
        cur_off = 0;
    }
}

/// Grounds `quote` within `[start_pos, end_pos]` across arbitrary spine boundaries.
///
/// Zero-spoiler invariant: falls back conservatively to `end_pos` whenever `quote`
/// is missing, ambiguous, or the range is invalid.
pub fn ground_quote_in_book(book: &ParsedBook, start_pos: i64, end_pos: i64, quote: &str) -> i64 {
    let Ok(chunk_text) = extract_text_range(book, start_pos, end_pos) else {
        return end_pos;
    };
    match ground_quote_char_offset(&chunk_text, quote) {
        Some(char_end) => advance_pos(book, start_pos, char_end).min(end_pos),
        None => end_pos,
    }
}

/// Locates `anchor` inside chapter `chapter_idx` (supporting multi-spine chapters).
pub fn locate_anchor_in_chapter(
    book: &ParsedBook,
    chapter_idx: i64,
    anchor: &str,
    chapter_pct: f64,
) -> Result<(i64, bool)> {
    let ch = book
        .chapters
        .iter()
        .find(|c| c.chapter_idx == chapter_idx)
        .ok_or(EpubError::ChapterNotFound(chapter_idx))?;
    let chapter_text = extract_text_range(book, ch.start_pos, ch.end_pos)?;
    let (char_offset, matched) = locate_anchor_char_offset(&chapter_text, anchor, chapter_pct);
    let pos = advance_pos(book, ch.start_pos, char_offset).min(ch.end_pos);
    Ok((pos, matched))
}

fn slice_chars(s: &str, from_char: usize, to_char: usize) -> &str {
    if from_char >= to_char {
        return "";
    }
    let mut start_byte = s.len();
    let mut end_byte = s.len();
    for (idx, (byte_idx, _)) in s.char_indices().enumerate() {
        if idx == from_char {
            start_byte = byte_idx;
        }
        if idx == to_char {
            end_byte = byte_idx;
            break;
        }
    }
    if start_byte >= end_byte {
        ""
    } else {
        &s[start_byte..end_byte]
    }
}

fn compute_epub_hash(file: &mut File) -> Result<String> {
    const WINDOW: usize = 64 * 1024;
    let len = file.metadata()?.len();
    let mut hash: u64 = 0xcbf29ce484222325;
    let mut mix = |bytes: &[u8]| {
        for &b in bytes {
            hash ^= u64::from(b);
            hash = hash.wrapping_mul(0x100000001b3);
        }
    };

    mix(&len.to_le_bytes());

    file.seek(SeekFrom::Start(0))?;
    let mut buf = vec![0u8; WINDOW];
    let head_read = read_up_to(file, &mut buf)?;
    mix(&buf[..head_read]);

    if len > WINDOW as u64 {
        let tail_start = len.saturating_sub(WINDOW as u64);
        file.seek(SeekFrom::Start(tail_start))?;
        let tail_read = read_up_to(file, &mut buf)?;
        mix(&buf[..tail_read]);
    }

    Ok(format!("{len:016x}-{hash:016x}"))
}

fn read_up_to(file: &mut File, buf: &mut [u8]) -> Result<usize> {
    let mut total = 0;
    while total < buf.len() {
        let n = file.read(&mut buf[total..])?;
        if n == 0 {
            break;
        }
        total += n;
    }
    Ok(total)
}

fn with_parsed_xml<T>(xml: &str, f: impl FnOnce(&Document<'_>) -> Result<T>) -> Result<T> {
    let opts = ParsingOptions {
        allow_dtd: true,
        ..Default::default()
    };
    if let Ok(doc) = Document::parse_with_options(xml, opts) {
        return f(&doc);
    }
    let replaced = replace_common_html_entities(xml);
    let opts2 = ParsingOptions {
        allow_dtd: true,
        ..Default::default()
    };
    let doc = Document::parse_with_options(&replaced, opts2)?;
    f(&doc)
}

fn parse_container_opf_path(container_xml: &str) -> Result<String> {
    with_parsed_xml(container_xml, |doc| {
        let mut fallback: Option<String> = None;
        for node in doc.descendants().filter(|n| n.is_element()) {
            if node.tag_name().name() == "rootfile" {
                if let Some(full_path) = node.attribute("full-path") {
                    if node.attribute("media-type") == Some("application/oebps-package+xml") {
                        return Ok(normalize_archive_path(&percent_decode(full_path)));
                    }
                    if fallback.is_none() {
                        fallback = Some(normalize_archive_path(&percent_decode(full_path)));
                    }
                }
            }
        }
        fallback.ok_or_else(|| EpubError::InvalidEpub("missing rootfile in container.xml".into()))
    })
}

fn is_document_media_type(media_type: &str, href: &str) -> bool {
    let mime = media_type
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    if mime.is_empty() {
        let lower = href.trim().to_ascii_lowercase();
        return lower.ends_with(".xhtml") || lower.ends_with(".html") || lower.ends_with(".htm");
    }
    matches!(
        mime.as_str(),
        "application/xhtml+xml" | "text/html" | "application/xml"
    )
}

fn parent_dir(path: &str) -> String {
    match path.rsplit_once('/') {
        Some((dir, _)) => dir.to_string(),
        None => String::new(),
    }
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    match String::from_utf8(out) {
        Ok(s) => s,
        Err(err) => String::from_utf8_lossy(err.as_bytes()).into_owned(),
    }
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn normalize_archive_path(raw: &str) -> String {
    let replaced = raw.replace('\\', "/");
    let mut stack: Vec<&str> = Vec::new();
    for part in replaced.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                stack.pop();
            }
            p => stack.push(p),
        }
    }
    stack.join("/")
}

fn resolve_href(base_dir: &str, raw_href: &str) -> (String, Option<String>) {
    let trimmed = raw_href.trim();
    let (path_part, frag_part) = match trimmed.split_once('#') {
        Some((p, f)) => (p.trim(), Some(percent_decode(f.trim())).filter(|s| !s.is_empty())),
        None => (trimmed, None),
    };
    let decoded_path = percent_decode(path_part);
    let combined = if decoded_path.starts_with('/') || base_dir.is_empty() {
        decoded_path
    } else if decoded_path.is_empty() {
        base_dir.to_string()
    } else {
        format!("{base_dir}/{decoded_path}")
    };
    (normalize_archive_path(&combined), frag_part)
}

struct XhtmlTextBuilder {
    text: String,
    char_count: usize,
    pending_space: bool,
    anchors: HashMap<String, usize>,
}

impl XhtmlTextBuilder {
    fn new() -> Self {
        Self {
            text: String::new(),
            char_count: 0,
            pending_space: false,
            anchors: HashMap::new(),
        }
    }

    fn ensure_newline(&mut self) {
        self.pending_space = false;
        if !self.text.is_empty() && !self.text.ends_with('\n') {
            self.text.push('\n');
            self.char_count += 1;
        }
    }

    fn push_newline(&mut self) {
        self.pending_space = false;
        self.text.push('\n');
        self.char_count += 1;
    }

    fn push_text(&mut self, s: &str) {
        for ch in s.chars() {
            if matches!(ch, ' ' | '\t' | '\r' | '\n') {
                self.pending_space = true;
            } else {
                if self.pending_space
                    && !self.text.is_empty()
                    && !self.text.ends_with('\n')
                    && !self.text.ends_with(' ')
                {
                    self.text.push(' ');
                    self.char_count += 1;
                }
                self.pending_space = false;
                self.text.push(ch);
                self.char_count += 1;
            }
        }
    }
}

fn is_block_tag(tag: &str) -> bool {
    matches!(
        tag,
        "p" | "div"
            | "h1"
            | "h2"
            | "h3"
            | "h4"
            | "h5"
            | "h6"
            | "li"
            | "blockquote"
            | "section"
            | "article"
            | "header"
            | "footer"
            | "main"
            | "aside"
            | "nav"
            | "pre"
            | "tr"
            | "dt"
            | "dd"
            | "figcaption"
            | "figure"
            | "table"
    )
}

fn is_skipped_tag(tag: &str) -> bool {
    matches!(tag, "head" | "script" | "style" | "noscript")
}

fn extract_xhtml_text(raw_xhtml: &str) -> (String, usize, HashMap<String, usize>) {
    if let Ok(parsed) = with_parsed_xml(raw_xhtml, |doc| {
        let mut builder = XhtmlTextBuilder::new();
        visit_xhtml_node(doc.root(), &mut builder);
        Ok((builder.text, builder.char_count, builder.anchors))
    }) {
        return parsed;
    }

    // Fallback tag-stripper for malformed HTML (entities already replaced inside helper)
    let replaced = replace_common_html_entities(raw_xhtml);
    fallback_extract_html(&replaced)
}

fn visit_xhtml_node(node: Node<'_, '_>, builder: &mut XhtmlTextBuilder) {
    if node.is_element() {
        let tag = node.tag_name().name().to_ascii_lowercase();
        if is_skipped_tag(&tag) {
            return;
        }
        let is_block = is_block_tag(&tag);
        if is_block {
            builder.ensure_newline();
        }
        if let Some(id) = node
            .attribute("id")
            .or_else(|| node.attribute(("http://www.w3.org/XML/1998/namespace", "id")))
        {
            let id = id.trim();
            if !id.is_empty() {
                builder
                    .anchors
                    .entry(id.to_string())
                    .or_insert(builder.char_count);
            }
        }
        if tag == "br" || tag == "hr" {
            builder.push_newline();
            return;
        }
        for child in node.children() {
            visit_xhtml_node(child, builder);
        }
        if is_block {
            builder.ensure_newline();
        }
    } else if node.is_root() {
        for child in node.children() {
            visit_xhtml_node(child, builder);
        }
    } else if node.is_text() {
        if let Some(t) = node.text() {
            builder.push_text(t);
        }
    }
}

fn replace_common_html_entities(input: &str) -> String {
    input
        .replace("&nbsp;", "\u{00A0}")
        .replace("&mdash;", "—")
        .replace("&ndash;", "–")
        .replace("&ldquo;", "“")
        .replace("&rdquo;", "”")
        .replace("&lsquo;", "‘")
        .replace("&rsquo;", "’")
        .replace("&hellip;", "…")
        .replace("&middot;", "·")
        .replace("&copy;", "©")
        .replace("&reg;", "®")
        .replace("&trade;", "™")
        .replace("&bull;", "•")
        .replace("&laquo;", "«")
        .replace("&raquo;", "»")
        .replace("&ensp;", "\u{2002}")
        .replace("&emsp;", "\u{2003}")
        .replace("&thinsp;", "\u{2009}")
}

fn fallback_extract_html(input: &str) -> (String, usize, HashMap<String, usize>) {
    let mut builder = XhtmlTextBuilder::new();
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut i = 0;

    while i < len {
        let Some(rel_lt) = input[i..].find('<') else {
            builder.push_text(&input[i..]);
            break;
        };
        if rel_lt > 0 {
            builder.push_text(&input[i..i + rel_lt]);
        }
        let tag_start = i + rel_lt;

        if input[tag_start..].starts_with("<!--") {
            if let Some(end_comment) = input[tag_start + 4..].find("-->") {
                i = tag_start + 4 + end_comment + 3;
            } else {
                break;
            }
            continue;
        }

        let Some(tag_end) = find_tag_close(input, tag_start + 1) else {
            break;
        };
        let inner = input[tag_start + 1..tag_end].trim();
        i = tag_end + 1;

        if inner.is_empty() || inner.starts_with('!') || inner.starts_with('?') {
            continue;
        }

        let is_closing = inner.starts_with('/');
        let body = if is_closing {
            inner[1..].trim_start()
        } else {
            inner
        };
        let self_closing = !is_closing && body.ends_with('/');
        let tag_name = body
            .split(|c: char| c.is_whitespace() || c == '/')
            .next()
            .unwrap_or("")
            .to_ascii_lowercase();

        if tag_name.is_empty() {
            continue;
        }

        if !is_closing && !self_closing && is_skipped_tag(&tag_name) {
            i = skip_until_closing_tag(input, i, &tag_name);
            continue;
        }

        if is_block_tag(&tag_name) {
            builder.ensure_newline();
        }

        if !is_closing {
            if let Some(id) = extract_attr_id(body) {
                builder.anchors.entry(id).or_insert(builder.char_count);
            }
            if tag_name == "br" || tag_name == "hr" {
                builder.push_newline();
            }
        }
    }

    (builder.text, builder.char_count, builder.anchors)
}

fn find_tag_close(input: &str, mut pos: usize) -> Option<usize> {
    let bytes = input.as_bytes();
    let mut quote: Option<u8> = None;
    while pos < bytes.len() {
        let b = bytes[pos];
        match quote {
            Some(q) if b == q => quote = None,
            Some(_) => {}
            None if b == b'"' || b == b'\'' => quote = Some(b),
            None if b == b'>' => return Some(pos),
            None => {}
        }
        pos += 1;
    }
    None
}

fn skip_until_closing_tag(input: &str, mut pos: usize, tag_name: &str) -> usize {
    // Raw-text elements (<script>, <style>) may contain unescaped '<' like `if (1 < 2)`;
    // scan directly for the closing `</script>` / `</style>` rather than parsing inner tags.
    if tag_name == "script" || tag_name == "style" {
        let lower = input[pos..].to_ascii_lowercase();
        let needle = format!("</{tag_name}");
        let mut search_from = 0;
        while let Some(rel) = lower[search_from..].find(&needle) {
            let after_name = search_from + rel + needle.len();
            let next_byte = lower.as_bytes().get(after_name).copied();
            if matches!(next_byte, Some(b'>') | Some(b' ' | b'\t' | b'\r' | b'\n')) {
                if let Some(rel_gt) = lower[after_name..].find('>') {
                    return pos + after_name + rel_gt + 1;
                }
                return input.len();
            }
            search_from = after_name;
        }
        return input.len();
    }

    let mut depth: usize = 1;
    while pos < input.len() {
        let Some(rel_lt) = input[pos..].find('<') else {
            return input.len();
        };
        let tag_start = pos + rel_lt;
        if input[tag_start..].starts_with("<!--") {
            if let Some(end_comment) = input[tag_start + 4..].find("-->") {
                pos = tag_start + 4 + end_comment + 3;
                continue;
            }
            return input.len();
        }
        let Some(tag_end) = find_tag_close(input, tag_start + 1) else {
            return input.len();
        };
        let inner = input[tag_start + 1..tag_end].trim();
        pos = tag_end + 1;

        let is_closing = inner.starts_with('/');
        let body = if is_closing {
            inner[1..].trim_start()
        } else {
            inner
        };
        let self_closing = !is_closing && body.ends_with('/');
        let name = body
            .split(|c: char| c.is_whitespace() || c == '/')
            .next()
            .unwrap_or("");
        if !is_closing
            && !self_closing
            && (name.eq_ignore_ascii_case("script") || name.eq_ignore_ascii_case("style"))
        {
            pos = skip_until_closing_tag(input, pos, &name.to_ascii_lowercase());
            continue;
        }
        if name.eq_ignore_ascii_case(tag_name) {
            if is_closing {
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    return pos;
                }
            } else if !self_closing {
                depth += 1;
            }
        }
    }
    input.len()
}

fn extract_attr_id(tag_body: &str) -> Option<String> {
    let bytes = tag_body.as_bytes();
    let mut i = 0;
    // Skip tag name
    while i < bytes.len() && !bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    while i < bytes.len() {
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        let name_start = i;
        while i < bytes.len()
            && !bytes[i].is_ascii_whitespace()
            && bytes[i] != b'='
            && bytes[i] != b'/'
        {
            i += 1;
        }
        let attr_name = &tag_body[name_start..i];
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i < bytes.len() && bytes[i] == b'=' {
            i += 1;
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            let val = if i < bytes.len() && (bytes[i] == b'"' || bytes[i] == b'\'') {
                let q = bytes[i];
                i += 1;
                let v_start = i;
                while i < bytes.len() && bytes[i] != q {
                    i += 1;
                }
                let slice = &tag_body[v_start..i];
                if i < bytes.len() {
                    i += 1;
                }
                slice
            } else {
                let v_start = i;
                while i < bytes.len() && !bytes[i].is_ascii_whitespace() && bytes[i] != b'/' {
                    i += 1;
                }
                &tag_body[v_start..i]
            };
            if attr_name.eq_ignore_ascii_case("id") || attr_name.eq_ignore_ascii_case("xml:id") {
                let trimmed = val.trim();
                if !trimmed.is_empty() {
                    return Some(trimmed.to_string());
                }
            }
        } else if i < bytes.len() && bytes[i] == b'/' {
            i += 1;
        } else if i == name_start {
            // Advance by a full UTF-8 character to avoid infinite loops or splitting multi-byte chars.
            let step = tag_body[i..].chars().next().map_or(1, char::len_utf8);
            i += step;
        }
    }
    None
}

fn collapse_title(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn collect_element_text(node: Node<'_, '_>) -> String {
    let mut buf = String::new();
    for desc in node.descendants() {
        if desc.is_text() {
            if let Some(t) = desc.text() {
                buf.push_str(t);
            }
        }
    }
    collapse_title(&buf)
}

fn parse_nav_toc(nav_xml: &str) -> Result<Vec<RawTocEntry>> {
    with_parsed_xml(nav_xml, |doc| {
        let nav_nodes: Vec<_> = doc
            .descendants()
            .filter(|n| n.is_element() && n.tag_name().name().eq_ignore_ascii_case("nav"))
            .collect();

        let toc_nav = nav_nodes
            .iter()
            .copied()
            .find(|n| {
                n.attributes().any(|a| {
                    a.name().eq_ignore_ascii_case("type")
                        && a.value().split_whitespace().any(|v| v == "toc")
                })
            })
            .or_else(|| {
                // Only fall back to a <nav> that does NOT declare another epub:type such as landmarks/page-list.
                nav_nodes.iter().copied().find(|n| {
                    !n.attributes().any(|a| {
                        a.name().eq_ignore_ascii_case("type") && !a.value().trim().is_empty()
                    })
                })
            });

        let Some(nav) = toc_nav else {
            return Ok(Vec::new());
        };

        let Some(list_node) = nav.children().find(|c| {
            c.is_element()
                && (c.tag_name().name().eq_ignore_ascii_case("ol")
                    || c.tag_name().name().eq_ignore_ascii_case("ul"))
        }) else {
            return Ok(Vec::new());
        };

        let mut out = Vec::new();
        collect_nav_list(list_node, &mut out);
        Ok(out)
    })
}

fn collect_nav_list(list_node: Node<'_, '_>, out: &mut Vec<RawTocEntry>) {
    for li in list_node
        .children()
        .filter(|c| c.is_element() && c.tag_name().name().eq_ignore_ascii_case("li"))
    {
        let child_lists: Vec<_> = li
            .children()
            .filter(|c| {
                c.is_element()
                    && (c.tag_name().name().eq_ignore_ascii_case("ol")
                        || c.tag_name().name().eq_ignore_ascii_case("ul"))
            })
            .collect();

        let anchor = li
            .children()
            .find(|c| c.is_element() && c.tag_name().name().eq_ignore_ascii_case("a"))
            .or_else(|| {
                li.descendants().find(|d| {
                    d.is_element()
                        && d.tag_name().name().eq_ignore_ascii_case("a")
                        && !child_lists.iter().any(|cl| is_ancestor(*cl, *d))
                })
            });

        if let Some(a) = anchor {
            if let Some(href) = a.attribute("href") {
                let title = collect_element_text(a);
                out.push(RawTocEntry {
                    title,
                    href: href.to_string(),
                    is_leaf: child_lists.is_empty(),
                });
            }
        }

        for cl in child_lists {
            collect_nav_list(cl, out);
        }
    }
}

fn is_ancestor(ancestor: Node<'_, '_>, node: Node<'_, '_>) -> bool {
    let mut cur = node.parent();
    while let Some(p) = cur {
        if p == ancestor {
            return true;
        }
        cur = p.parent();
    }
    false
}

fn parse_ncx_toc(ncx_xml: &str) -> Result<Vec<RawTocEntry>> {
    with_parsed_xml(ncx_xml, |doc| {
        let Some(nav_map) = doc
            .descendants()
            .find(|n| n.is_element() && n.tag_name().name() == "navMap")
        else {
            return Ok(Vec::new());
        };
        let mut out = Vec::new();
        collect_ncx_points(nav_map, &mut out);
        Ok(out)
    })
}

fn collect_ncx_points(parent: Node<'_, '_>, out: &mut Vec<RawTocEntry>) {
    for np in parent
        .children()
        .filter(|c| c.is_element() && c.tag_name().name() == "navPoint")
    {
        let child_points: Vec<_> = np
            .children()
            .filter(|c| c.is_element() && c.tag_name().name() == "navPoint")
            .collect();

        let title = np
            .children()
            .find(|c| c.is_element() && c.tag_name().name() == "navLabel")
            .and_then(|lbl| {
                lbl.children()
                    .find(|c| c.is_element() && c.tag_name().name() == "text")
            })
            .map(collect_element_text)
            .unwrap_or_default();

        let href = np
            .children()
            .find(|c| c.is_element() && c.tag_name().name() == "content")
            .and_then(|c| c.attribute("src"))
            .map(str::to_string);

        if let Some(src) = href {
            out.push(RawTocEntry {
                title,
                href: src,
                is_leaf: child_points.is_empty(),
            });
        }

        if !child_points.is_empty() {
            collect_ncx_points(np, out);
        }
    }
}

fn build_chapters_from_toc(
    raw_toc: &[RawTocEntry],
    toc_dir: &str,
    spines: &[SpineDoc],
    spine_map: &HashMap<String, usize>,
) -> Vec<ChapterSpan> {
    let mut resolved: Vec<ResolvedTocEntry> = Vec::new();
    for (order, entry) in raw_toc.iter().enumerate() {
        let (path, frag_opt) = resolve_href(toc_dir, &entry.href);
        let Some(&spine_idx) = spine_map.get(&path) else {
            continue;
        };
        let char_offset = frag_opt
            .as_deref()
            .and_then(|frag| spines[spine_idx].anchors.get(frag).copied())
            .unwrap_or(0)
            .min(spines[spine_idx].char_count);
        let start_pos = encode_pos(spine_idx, char_offset);
        let title = if entry.title.trim().is_empty() {
            format!("第{}节", resolved.len() + 1)
        } else {
            entry.title.trim().to_string()
        };
        resolved.push(ResolvedTocEntry {
            title,
            start_pos,
            is_leaf: entry.is_leaf,
            order,
        });
    }

    if resolved.is_empty() {
        return Vec::new();
    }

    // Sort by start_pos; for identical start_pos prefer leaf over parent, then earlier order.
    resolved.sort_by(|a, b| {
        a.start_pos
            .cmp(&b.start_pos)
            .then_with(|| b.is_leaf.cmp(&a.is_leaf))
            .then_with(|| a.order.cmp(&b.order))
    });

    let mut deduped: Vec<ResolvedTocEntry> = Vec::with_capacity(resolved.len());
    for item in resolved {
        if deduped
            .last()
            .is_some_and(|prev| prev.start_pos == item.start_pos)
        {
            continue;
        }
        deduped.push(item);
    }

    let last_spine_idx = spines.len() - 1;
    let book_end_pos = encode_pos(last_spine_idx, spines[last_spine_idx].char_count);

    let mut chapters = Vec::new();
    for i in 0..deduped.len() {
        let start_pos = deduped[i].start_pos;
        let limit_pos = if i + 1 < deduped.len() {
            deduped[i + 1].start_pos
        } else {
            book_end_pos
        };
        let end_pos = compute_chapter_end_pos(spines, start_pos, limit_pos);
        let char_count = count_chars_in_range(spines, start_pos, end_pos);
        if char_count <= 0 || end_pos <= start_pos {
            continue;
        }
        let chapter_idx = (chapters.len() + 1) as i64;
        chapters.push(ChapterSpan {
            chapter_idx,
            title: deduped[i].title.clone(),
            start_pos,
            end_pos,
            char_count,
        });
    }

    chapters
}

fn compute_chapter_end_pos(spines: &[SpineDoc], start_pos: i64, limit_pos: i64) -> i64 {
    if limit_pos <= start_pos {
        return start_pos;
    }
    let (start_spine, _) = decode_pos(start_pos);
    let (limit_spine, limit_off) = decode_pos(limit_pos);
    if limit_off > 0 || limit_spine <= start_spine {
        return limit_pos;
    }
    // limit_pos sits at offset 0 of a later spine: snap end_pos to end of last non-empty spine < limit_spine.
    for s_idx in (start_spine..limit_spine).rev() {
        if spines[s_idx].char_count > 0 {
            return encode_pos(s_idx, spines[s_idx].char_count);
        }
    }
    start_pos
}

fn count_chars_in_range(spines: &[SpineDoc], start_pos: i64, end_pos: i64) -> i64 {
    if end_pos <= start_pos || spines.is_empty() {
        return 0;
    }
    let (start_spine, start_char) = decode_pos(start_pos);
    let (end_spine, end_char) = decode_pos(end_pos);
    if start_spine >= spines.len() {
        return 0;
    }
    let last_spine = end_spine.min(spines.len() - 1);
    let mut total: usize = 0;
    for (s_idx, spine) in spines
        .iter()
        .enumerate()
        .take(last_spine + 1)
        .skip(start_spine)
    {
        let from_char = if s_idx == start_spine {
            start_char.min(spine.char_count)
        } else {
            0
        };
        let to_char = if s_idx == end_spine {
            end_char.min(spine.char_count)
        } else {
            spine.char_count
        };
        if from_char < to_char {
            total += to_char - from_char;
        }
    }
    total as i64
}

fn build_chapters_from_spines(spines: &[SpineDoc]) -> Vec<ChapterSpan> {
    let mut chapters = Vec::new();
    for spine in spines {
        if spine.char_count == 0 {
            continue;
        }
        let chapter_idx = (chapters.len() + 1) as i64;
        chapters.push(ChapterSpan {
            chapter_idx,
            title: format!("第{}节", chapter_idx),
            start_pos: encode_pos(spine.spine_index, 0),
            end_pos: encode_pos(spine.spine_index, spine.char_count),
            char_count: spine.char_count as i64,
        });
    }
    chapters
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pos::encode_pos;
    use std::io::Write;
    use std::path::PathBuf;
    use zip::write::SimpleFileOptions;
    use zip::ZipWriter;

    fn write_test_epub(name: &str, files: &[(&str, &str)]) -> (PathBuf, PathBuf) {
        let dir = std::env::temp_dir().join(format!(
            "cb_epub_test_{}_{}_{}",
            std::process::id(),
            name,
            files.len()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let epub_path = dir.join("book.epub");
        let file = std::fs::File::create(&epub_path).unwrap();
        let mut zip = ZipWriter::new(file);
        let opts = SimpleFileOptions::default();
        for (entry_path, content) in files {
            zip.start_file(*entry_path, opts).unwrap();
            zip.write_all(content.as_bytes()).unwrap();
        }
        zip.finish().unwrap();
        (dir, epub_path)
    }

    #[test]
    fn test_parse_epub2_ncx_multi_spine() {
        let container = r#"<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>"#;

        let opf = r#"<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="uid">
  <metadata/>
  <manifest>
    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    <item id="cover" href="cover.xhtml" media-type="application/xhtml+xml"/>
    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="ch2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine toc="ncx">
    <itemref idref="cover" linear="no"/>
    <itemref idref="ch1"/>
    <itemref idref="ch2"/>
  </spine>
</package>"#;

        let ncx = r#"<?xml version="1.0" encoding="utf-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
  <navMap>
    <navPoint id="n1" playOrder="1">
      <navLabel><text>第一章 雨夜</text></navLabel>
      <content src="ch1.xhtml"/>
    </navPoint>
    <navPoint id="n2" playOrder="2">
      <navLabel><text>第二章 密室</text></navLabel>
      <content src="ch2.xhtml"/>
    </navPoint>
  </navMap>
</ncx>"#;

        let cover =
            r#"<html xmlns="http://www.w3.org/1999/xhtml"><body><p>非正文封面</p></body></html>"#;
        let ch1 = r#"<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
  <head>
    <title>第一章</title>
    <style>p { color: black; }</style>
    <script>console.log("secret_script_marker");</script>
  </head>
  <body>
    <h1>第一章 雨夜</h1>
    <p>林晚推开木门。</p>
    <script>var hidden = "bad_inline_script";</script>
  </body>
</html>"#;
        let ch2 = r#"<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
  <head><title>第二章</title></head>
  <body>
    <h1>第二章 密室</h1>
    <p>周管家站在走廊尽头。</p>
  </body>
</html>"#;

        let (dir, epub_path) = write_test_epub(
            "epub2_ncx",
            &[
                ("mimetype", "application/epub+zip"),
                ("META-INF/container.xml", container),
                ("OEBPS/content.opf", opf),
                ("OEBPS/toc.ncx", ncx),
                ("OEBPS/cover.xhtml", cover),
                ("OEBPS/ch1.xhtml", ch1),
                ("OEBPS/ch2.xhtml", ch2),
            ],
        );

        let book = parse_epub(&epub_path).unwrap();
        assert!(!book.epub_hash.is_empty());
        assert_eq!(book.spines.len(), 2);
        assert_eq!(book.chapters.len(), 2);

        let c1 = &book.chapters[0];
        let c2 = &book.chapters[1];
        assert_eq!(c1.chapter_idx, 1);
        assert_eq!(c1.title, "第一章 雨夜");
        assert!(c1.start_pos < c1.end_pos);
        assert!(c1.end_pos < c2.start_pos);
        assert_eq!(c2.chapter_idx, 2);
        assert_eq!(c2.title, "第二章 密室");
        assert!(c2.start_pos < c2.end_pos);

        let t1 = extract_chapter_text(&book, 1).unwrap();
        assert!(t1.contains("林晚推开木门。"));
        assert!(!t1.contains("color: black"));
        assert!(!t1.contains("secret_script_marker"));
        assert!(!t1.contains("bad_inline_script"));
        assert!(!t1.contains("非正文封面"));

        let t2 = extract_chapter_text(&book, 2).unwrap();
        assert!(t2.contains("周管家站在走廊尽头。"));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_parse_epub_fragment_chapters_and_encoded_cjk_href() {
        let container = r#"<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/package.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>"#;

        let opf = r#"<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata/>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="body" href="%E6%AD%A3%E6%96%87.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="body"/>
  </spine>
</package>"#;

        let nav = r#"<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <body>
    <nav epub:type="toc">
      <ol>
        <li>
          <a href="%E6%AD%A3%E6%96%87.xhtml#ch1">上卷</a>
          <ol>
            <li><a href="%E6%AD%A3%E6%96%87.xhtml#ch1">第一幕 晚宴</a></li>
            <li><a href="%E6%AD%A3%E6%96%87.xhtml#ch2">第二幕 停电</a></li>
          </ol>
        </li>
      </ol>
    </nav>
  </body>
</html>"#;

        let body_xhtml = r#"<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
  <body>
    <h2 id="ch1">第一幕 晚宴</h2>
    <p>客人们陆续到齐。</p>
    <h2 id="ch2">第二幕 停电</h2>
    <p>大厅突然陷入黑暗。</p>
  </body>
</html>"#;

        let (dir, epub_path) = write_test_epub(
            "epub3_frag_cjk",
            &[
                ("META-INF/container.xml", container),
                ("OEBPS/package.opf", opf),
                ("OEBPS/nav.xhtml", nav),
                ("OEBPS/正文.xhtml", body_xhtml),
            ],
        );

        let book = parse_epub(&epub_path).unwrap();
        assert_eq!(book.spines.len(), 1);
        assert_eq!(book.chapters.len(), 2);

        let c1 = &book.chapters[0];
        let c2 = &book.chapters[1];
        assert_eq!(c1.title, "第一幕 晚宴");
        assert_eq!(c2.title, "第二幕 停电");
        assert!(c1.start_pos < c1.end_pos);
        assert_eq!(c1.end_pos, c2.start_pos);
        assert!(c2.start_pos < c2.end_pos);

        let t1 = extract_chapter_text(&book, 1).unwrap();
        assert!(t1.contains("第一幕 晚宴"));
        assert!(t1.contains("客人们陆续到齐。"));
        assert!(!t1.contains("第二幕"));
        assert!(!t1.contains("黑暗"));

        let t2 = extract_chapter_text(&book, 2).unwrap();
        assert!(t2.contains("第二幕 停电"));
        assert!(t2.contains("大厅突然陷入黑暗。"));
        assert!(!t2.contains("第一幕"));
        assert!(!t2.contains("客人们"));

        // Never reads past end_pos
        let prefix = extract_text_range(&book, c1.start_pos, c1.start_pos + 3).unwrap();
        assert_eq!(prefix, "第一幕");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_parse_epub_without_toc_falls_back_to_spines() {
        let container = r#"<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>"#;

        let opf = r#"<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
  <metadata/>
  <manifest>
    <item id="s1" href="part1.xhtml" media-type="application/xhtml+xml"/>
    <item id="s2" href="part2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="s1"/>
    <itemref idref="s2"/>
  </spine>
</package>"#;

        let s1 =
            r#"<html xmlns="http://www.w3.org/1999/xhtml"><body><p>甲乙丙丁</p></body></html>"#;
        let s2 =
            r#"<html xmlns="http://www.w3.org/1999/xhtml"><body><p>戊己庚辛</p></body></html>"#;

        let (dir, epub_path) = write_test_epub(
            "no_toc",
            &[
                ("META-INF/container.xml", container),
                ("content.opf", opf),
                ("part1.xhtml", s1),
                ("part2.xhtml", s2),
            ],
        );

        let book = parse_epub(&epub_path).unwrap();
        assert_eq!(book.spines.len(), 2);
        assert_eq!(book.chapters.len(), 2);
        assert!(book.chapters[0].start_pos < book.chapters[0].end_pos);
        assert!(book.chapters[0].end_pos < book.chapters[1].start_pos);

        let t1 = extract_chapter_text(&book, 1).unwrap();
        let t2 = extract_chapter_text(&book, 2).unwrap();
        assert!(t1.contains("甲乙丙丁"));
        assert!(t2.contains("戊己庚辛"));

        // Cross-spine exact range without reading past end_pos
        let cross = extract_text_range(&book, encode_pos(0, 2), encode_pos(1, 2)).unwrap();
        assert_eq!(cross, "丙丁\n戊己");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_parse_epub_multi_spine_chapter_and_parent_with_own_span() {
        let container = r#"<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>"#;

        let opf = r#"<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata/>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="s0" href="intro.xhtml" media-type="application/xhtml+xml"/>
    <item id="s1" href="ch1_a.xhtml" media-type="application/xhtml+xml"/>
    <item id="s2" href="ch1_b.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="s0"/>
    <itemref idref="s1"/>
    <itemref idref="s2"/>
  </spine>
</package>"#;

        let nav = r#"<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <body>
    <nav epub:type="toc">
      <ol>
        <li>
          <a href="intro.xhtml">序幕</a>
          <ol>
            <li><a href="ch1_a.xhtml">第一章 长夜</a></li>
          </ol>
        </li>
      </ol>
    </nav>
  </body>
</html>"#;

        let s0 =
            r#"<html xmlns="http://www.w3.org/1999/xhtml"><body><p>序幕引子</p></body></html>"#;
        let s1 =
            r#"<html xmlns="http://www.w3.org/1999/xhtml"><body><p>长夜前半</p></body></html>"#;
        let s2 =
            r#"<html xmlns="http://www.w3.org/1999/xhtml"><body><p>长夜后半</p></body></html>"#;

        let (dir, epub_path) = write_test_epub(
            "multi_spine_ch",
            &[
                ("META-INF/container.xml", container),
                ("content.opf", opf),
                ("nav.xhtml", nav),
                ("intro.xhtml", s0),
                ("ch1_a.xhtml", s1),
                ("ch1_b.xhtml", s2),
            ],
        );

        let book = parse_epub(&epub_path).unwrap();
        assert_eq!(book.chapters.len(), 2);
        assert_eq!(book.chapters[0].title, "序幕");
        assert_eq!(book.chapters[1].title, "第一章 长夜");
        assert_eq!(extract_chapter_text(&book, 1).unwrap(), "序幕引子\n");
        let ch2_text = extract_chapter_text(&book, 2).unwrap();
        assert_eq!(ch2_text, "长夜前半\n长夜后半\n");
        assert_eq!(ch2_text.chars().count() as i64, book.chapters[1].char_count);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_cross_spine_ground_quote_and_locate_anchor_in_book() {
        let container = r#"<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>"#;

        let opf = r#"<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata/>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="s0" href="p1.xhtml" media-type="application/xhtml+xml"/>
    <item id="s1" href="p2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="s0"/>
    <itemref idref="s1"/>
  </spine>
</package>"#;

        let nav = r#"<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <body>
    <nav epub:type="toc"><ol><li><a href="p1.xhtml">合集第一章</a></li></ol></nav>
  </body>
</html>"#;

        let p1 = r#"<html xmlns="http://www.w3.org/1999/xhtml"><body><p>钟声敲响。前半段铺垫。</p></body></html>"#;
        let p2 = r#"<html xmlns="http://www.w3.org/1999/xhtml"><body><p>后半段核心证据出现。钟声敲响。</p></body></html>"#;

        let (dir, epub_path) = write_test_epub(
            "cross_spine_ground",
            &[
                ("META-INF/container.xml", container),
                ("content.opf", opf),
                ("nav.xhtml", nav),
                ("p1.xhtml", p1),
                ("p2.xhtml", p2),
            ],
        );

        let book = parse_epub(&epub_path).unwrap();
        let ch = &book.chapters[0];
        assert_eq!(decode_pos(ch.start_pos).0, 0);
        assert_eq!(decode_pos(ch.end_pos).0, 1);

        // advance_pos across spine 0 -> spine 1
        let expected_quote_end = encode_pos(1, "后半段核心证据出现。".chars().count());
        assert_eq!(
            advance_pos(
                &book,
                ch.start_pos,
                book.spines[0].char_count + "后半段核心证据出现。".chars().count()
            ),
            expected_quote_end
        );

        // ground_quote_in_book accurately maps into spine 1
        assert_eq!(
            ground_quote_in_book(&book, ch.start_pos, ch.end_pos, "后半段核心证据出现。"),
            expected_quote_end
        );

        // Ambiguous quote across the two spines falls back to ch.end_pos
        assert_eq!(
            ground_quote_in_book(&book, ch.start_pos, ch.end_pos, "钟声敲响。"),
            ch.end_pos
        );

        // locate_anchor_in_chapter disambiguates across spine 0 and spine 1
        let (early_pos, early_ok) = locate_anchor_in_chapter(&book, 1, "钟声敲响。", 0.1).unwrap();
        assert!(early_ok);
        assert_eq!(early_pos, encode_pos(0, "钟声敲响。".chars().count()));

        let (late_pos, late_ok) = locate_anchor_in_chapter(&book, 1, "钟声敲响。", 0.95).unwrap();
        assert!(late_ok);
        assert_eq!(
            late_pos,
            encode_pos(1, "后半段核心证据出现。钟声敲响。".chars().count())
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_nav_and_ncx_html_entities_and_landmarks_fallback_to_ncx() {
        let container = r#"<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>"#;

        let opf = r#"<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata/>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    <item id="s1" href="s1.xhtml" media-type="application/xhtml+xml"/>
    <item id="s2" href="s2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine toc="ncx">
    <itemref idref="s1"/>
    <itemref idref="s2"/>
  </spine>
</package>"#;

        // Case A: nav.xhtml with &mdash; and &nbsp; entities parses directly
        let nav_with_entities = r#"<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <body>
    <nav epub:type="toc">
      <ol>
        <li><a href="s1.xhtml#a1">第一回&mdash;风波&nbsp;起</a></li>
        <li><a href="s2.xhtml">第二回&mdash;尾声</a></li>
      </ol>
    </nav>
  </body>
</html>"#;

        let ncx_with_entities = r#"<?xml version="1.0" encoding="utf-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
  <navMap>
    <navPoint id="n1" playOrder="1">
      <navLabel><text>&ldquo;NCX 第一章&rdquo;</text></navLabel>
      <content src="s1.xhtml"/>
    </navPoint>
    <navPoint id="n2" playOrder="2">
      <navLabel><text>&ldquo;NCX 第二章&rdquo;</text></navLabel>
      <content src="s2.xhtml"/>
    </navPoint>
  </navMap>
</ncx>"#;

        let s1 = r#"<html xmlns="http://www.w3.org/1999/xhtml"><body><p id="a1">内容一</p></body></html>"#;
        let s2 = r#"<html xmlns="http://www.w3.org/1999/xhtml"><body><p>内容二</p></body></html>"#;

        let (dir_a, epub_a) = write_test_epub(
            "nav_entities",
            &[
                ("META-INF/container.xml", container),
                ("OEBPS/content.opf", opf),
                ("OEBPS/nav.xhtml", nav_with_entities),
                ("OEBPS/toc.ncx", ncx_with_entities),
                ("OEBPS/s1.xhtml", s1),
                ("OEBPS/s2.xhtml", s2),
            ],
        );
        let book_a = parse_epub(&epub_a).unwrap();
        assert_eq!(book_a.chapters.len(), 2);
        assert_eq!(book_a.chapters[0].title, "第一回—风波 起");
        assert_eq!(book_a.chapters[1].title, "第二回—尾声");
        let _ = std::fs::remove_dir_all(&dir_a);

        // Case B: landmarks-only nav.xhtml must NOT steal TOC from valid toc.ncx (which also has entities)
        let nav_landmarks_only = r#"<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <body>
    <nav epub:type="landmarks">
      <ol>
        <li><a href="s1.xhtml">Start Reading</a></li>
      </ol>
    </nav>
  </body>
</html>"#;

        let (dir_b, epub_b) = write_test_epub(
            "landmarks_fallback_ncx",
            &[
                ("META-INF/container.xml", container),
                ("OEBPS/content.opf", opf),
                ("OEBPS/nav.xhtml", nav_landmarks_only),
                ("OEBPS/toc.ncx", ncx_with_entities),
                ("OEBPS/s1.xhtml", s1),
                ("OEBPS/s2.xhtml", s2),
            ],
        );
        let book_b = parse_epub(&epub_b).unwrap();
        assert_eq!(book_b.chapters.len(), 2);
        assert_eq!(book_b.chapters[0].title, "“NCX 第一章”");
        assert_eq!(book_b.chapters[1].title, "“NCX 第二章”");
        let _ = std::fs::remove_dir_all(&dir_b);
    }

    #[test]
    fn test_relative_parent_path_and_malformed_html_fallback() {
        let container = r#"<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/OPF/package.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>"#;

        let opf = r#"<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata/>
  <manifest>
    <item id="nav" href="../Nav/nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="ch" href="../Text/%E7%AC%AC%E4%B8%80%E7%AB%A0.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="ch"/>
  </spine>
</package>"#;

        let nav = r#"<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <body>
    <nav epub:type="toc">
      <ol>
        <li><a href="../Text/%E7%AC%AC%E4%B8%80%E7%AB%A0.xhtml#sec1">第一节</a></li>
        <li><a href="../Text/%E7%AC%AC%E4%B8%80%E7%AB%A0.xhtml#sec2">第二节</a></li>
      </ol>
    </nav>
  </body>
</html>"#;

        // Deliberately malformed HTML: unclosed <br>, unclosed <img>, <head>, <style>, <script>, inline <span>
        let malformed_html = r#"<html>
  <head>
    <title>HIDDEN_HEAD_TITLE</title>
    <style>p { font-size: 14px; }</style>
  </head>
  <body>
    <script>if (1 < 2) { alert("HIDDEN_JS"); }</script>
    <h2 id="sec1">第一节</h2>
    <p><span>林</span><span>晚</span>推开门<br><img src="x.png">看见信封。</p>
    <h2 id="sec2">第二节</h2>
    <p>信里写着<b>重要线索</b>&mdash;钥匙在书柜。</p>
  </body>
</html>"#;

        let (dir, epub_path) = write_test_epub(
            "rel_malformed",
            &[
                ("META-INF/container.xml", container),
                ("OEBPS/OPF/package.opf", opf),
                ("OEBPS/Nav/nav.xhtml", nav),
                ("OEBPS/Text/第一章.xhtml", malformed_html),
            ],
        );

        let book = parse_epub(&epub_path).unwrap();
        assert_eq!(book.spines.len(), 1);
        assert_eq!(book.chapters.len(), 2);

        let t1 = extract_chapter_text(&book, 1).unwrap();
        assert!(t1.contains("林晚推开门"));
        assert!(t1.contains("看见信封。"));
        assert!(!t1.contains("林\n晚"));
        assert!(!t1.contains("HIDDEN_HEAD_TITLE"));
        assert!(!t1.contains("font-size"));
        assert!(!t1.contains("HIDDEN_JS"));
        assert!(!t1.contains("第二节"));

        let t2 = extract_chapter_text(&book, 2).unwrap();
        assert!(t2.contains("第二节"));
        assert!(t2.contains("信里写着重要线索—钥匙在书柜。"));
        assert!(!t2.contains("林晚"));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_fallback_attr_id_after_valueless_and_cjk_tokens_no_panic() {
        let malformed = r#"<html>
  <body>
    <h2 hidden id="sec1">第一节</h2>
    <p hidden 中文 data-flag / id="p1">第一段正文。<br></p>
    <h2 data-x 中文属性>无锚点标题</h2>
  </body>
</html>"#;
        let (text, count, anchors) = fallback_extract_html(malformed);
        assert_eq!(count, text.chars().count());
        assert_eq!(anchors.get("sec1").copied(), Some(0));
        assert!(anchors.contains_key("p1"));
        assert!(text.contains("第一段正文。"));
        assert!(text.contains("无锚点标题"));
    }

    #[test]
    fn test_fallback_head_with_comment_and_script_preserves_body() {
        let malformed = r#"<html>
  <head>
    <!-- <head> fake nested head inside comment -->
    <script>if (a < b) { // don't break on unclosed quote or <
    </script>
    <style>body { content: "don't"; }</style>
  </head>
  <body><p>正文<br>结束</p></body>
</html>"#;
        let (text, _count, _anchors) = fallback_extract_html(malformed);
        assert!(text.contains("正文\n结束"));
        assert!(!text.contains("fake nested"));
        assert!(!text.contains("don't"));
    }

    #[test]
    fn test_media_type_case_charset_and_resolve_href_trim() {
        assert!(is_document_media_type("Application/XHTML+XML; charset=UTF-8", "x"));
        assert!(is_document_media_type("TEXT/HTML; charset=utf-8", "x"));
        assert!(!is_document_media_type("IMAGE/PNG; charset=binary", "x.xhtml"));
        assert_eq!(
            resolve_href("OEBPS", "  ch1.xhtml#sec1  "),
            ("OEBPS/ch1.xhtml".to_string(), Some("sec1".to_string()))
        );
    }
}
