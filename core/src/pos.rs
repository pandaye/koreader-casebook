pub const SPINE_STRIDE: i64 = 10_000_000;

/// Encodes `(spine_index, char_offset)` into a globally monotonic 64-bit coordinate.
///
/// `char_offset` MUST be a Unicode scalar (`char`) offset, never a UTF-8 byte offset.
pub fn encode_pos(spine_index: usize, char_offset: usize) -> i64 {
    (spine_index as i64) * SPINE_STRIDE + (char_offset as i64)
}

/// Decodes a global coordinate back into `(spine_index, char_offset)`.
pub fn decode_pos(pos: i64) -> (usize, usize) {
    if pos <= 0 {
        return (0, 0);
    }
    ((pos / SPINE_STRIDE) as usize, (pos % SPINE_STRIDE) as usize)
}

struct NormalizedText {
    chars: Vec<char>,
    orig_ends: Vec<usize>,
}

fn normalize_whitespace(input: &str) -> NormalizedText {
    let mut chars = Vec::new();
    let mut orig_ends = Vec::new();
    let mut in_space = true; // true at start so leading whitespace is trimmed

    for (char_idx, ch) in input.chars().enumerate() {
        if ch.is_whitespace() {
            if !in_space {
                chars.push(' ');
                orig_ends.push(char_idx + 1);
                in_space = true;
            }
        } else {
            chars.push(ch);
            orig_ends.push(char_idx + 1);
            in_space = false;
        }
    }

    if matches!(chars.last(), Some(' ')) {
        chars.pop();
        orig_ends.pop();
    }

    NormalizedText { chars, orig_ends }
}

fn strip_whitespace_only(input: &str) -> NormalizedText {
    let mut chars = Vec::new();
    let mut orig_ends = Vec::new();
    for (char_idx, ch) in input.chars().enumerate() {
        if !ch.is_whitespace() {
            chars.push(ch);
            orig_ends.push(char_idx + 1);
        }
    }
    NormalizedText { chars, orig_ends }
}

fn is_punctuation_or_space(ch: char) -> bool {
    if ch.is_whitespace() || ch.is_ascii_punctuation() {
        return true;
    }
    matches!(
        ch,
        '\u{00A1}'
            | '\u{00AB}'
            | '\u{00B7}'
            | '\u{00BB}'
            | '\u{00BF}'
            | '\u{2000}'..='\u{206F}'
            | '\u{3001}'..='\u{3003}'
            | '\u{3008}'..='\u{3011}'
            | '\u{3014}'..='\u{301F}'
            | '\u{30FB}'
            | '\u{FE10}'..='\u{FE1F}'
            | '\u{FE30}'..='\u{FE6F}'
            | '\u{FF01}'..='\u{FF0F}'
            | '\u{FF1A}'..='\u{FF20}'
            | '\u{FF3B}'..='\u{FF40}'
            | '\u{FF5B}'..='\u{FF65}'
    )
}

fn strip_punctuation_and_whitespace(input: &str) -> NormalizedText {
    let mut chars = Vec::new();
    let mut orig_ends = Vec::new();
    for (char_idx, ch) in input.chars().enumerate() {
        if !is_punctuation_or_space(ch) {
            chars.push(ch);
            orig_ends.push(char_idx + 1);
        }
    }
    NormalizedText { chars, orig_ends }
}

fn find_all_subslice_ends(haystack: &NormalizedText, needle: &[char]) -> Vec<usize> {
    if needle.is_empty() || needle.len() > haystack.chars.len() {
        return Vec::new();
    }
    let mut ends = Vec::new();
    for start in 0..=haystack.chars.len() - needle.len() {
        if &haystack.chars[start..start + needle.len()] == needle {
            ends.push(haystack.orig_ends[start + needle.len() - 1]);
        }
    }
    ends
}

pub(crate) fn locate_anchor_char_offset(
    chapter_text: &str,
    anchor: &str,
    chapter_pct: f64,
) -> (usize, bool) {
    let total_chars = chapter_text.chars().count();
    let pct = if chapter_pct.is_nan() {
        0.0
    } else {
        chapter_pct.clamp(0.0, 1.0)
    };
    let est_offset = ((pct * total_chars as f64).round() as usize).min(total_chars);

    let norm_anchor = normalize_whitespace(anchor);
    if norm_anchor.chars.is_empty() {
        return (est_offset, false);
    }

    let norm_chapter = normalize_whitespace(chapter_text);
    let mut ends = find_all_subslice_ends(&norm_chapter, &norm_anchor.chars);

    if ends.is_empty() {
        let compact_anchor = strip_whitespace_only(anchor);
        if compact_anchor.chars.len() >= 4 {
            let compact_chapter = strip_whitespace_only(chapter_text);
            ends = find_all_subslice_ends(&compact_chapter, &compact_anchor.chars);
        }
    }

    if ends.is_empty() {
        return (est_offset, false);
    }

    let target = pct * total_chars as f64;
    let best_end = ends
        .into_iter()
        .min_by(|&a, &b| {
            let da = (a as f64 - target).abs();
            let db = (b as f64 - target).abs();
            da.total_cmp(&db).then_with(|| a.cmp(&b))
        })
        .unwrap_or(est_offset);

    (best_end, true)
}

pub(crate) fn ground_quote_char_offset(chunk_text: &str, quote: &str) -> Option<usize> {
    let norm_quote = normalize_whitespace(quote);
    if norm_quote.chars.is_empty() {
        return None;
    }

    let norm_chunk = normalize_whitespace(chunk_text);
    let exact_ends = find_all_subslice_ends(&norm_chunk, &norm_quote.chars);
    if exact_ends.len() == 1 {
        return Some(exact_ends[0]);
    }
    if exact_ends.len() >= 2 {
        return None;
    }

    let fuzzy_quote = strip_punctuation_and_whitespace(quote);
    if fuzzy_quote.chars.len() < 6 {
        return None;
    }

    let fuzzy_chunk = strip_punctuation_and_whitespace(chunk_text);
    let fuzzy_ends = find_all_subslice_ends(&fuzzy_chunk, &fuzzy_quote.chars);
    if fuzzy_ends.len() == 1 {
        return Some(fuzzy_ends[0]);
    }

    None
}

/// Locates an anchor snippet inside `chapter_text`, returning `(end_pos, matched)`.
///
/// Precondition: `chapter_text` must lie within a single spine starting at `chapter_start_pos`.
/// For multi-spine chapters, use `crate::epub::locate_anchor_in_chapter`.
///
/// When multiple occurrences exist, picks the one whose end offset is closest to
/// `chapter_pct * chapter_len`. On miss, returns `(estimated_pos, false)`.
pub fn locate_anchor(
    chapter_text: &str,
    chapter_start_pos: i64,
    anchor: &str,
    chapter_pct: f64,
) -> (i64, bool) {
    let (char_offset, matched) = locate_anchor_char_offset(chapter_text, anchor, chapter_pct);
    (chapter_start_pos + char_offset as i64, matched)
}

/// Grounds a `quote` inside `[chunk_start_pos, chunk_end_pos]` to its exact end coordinate.
///
/// Precondition: `chunk_start_pos` and `chunk_end_pos` must lie in the same spine.
/// If a cross-spine range is passed, or if `quote` is ambiguous (appears >= 2 times)
/// or cannot be uniquely matched, this conservatively falls back to `chunk_end_pos`
/// to preserve the zero-spoiler invariant. For multi-spine chunks, use
/// `crate::epub::ground_quote_in_book`.
pub fn ground_quote(
    chunk_text: &str,
    chunk_start_pos: i64,
    chunk_end_pos: i64,
    quote: &str,
) -> i64 {
    if chunk_start_pos < 0
        || chunk_end_pos <= chunk_start_pos
        || decode_pos(chunk_start_pos).0 != decode_pos(chunk_end_pos).0
    {
        return chunk_end_pos;
    }

    match ground_quote_char_offset(chunk_text, quote) {
        Some(end_offset) => (chunk_start_pos + end_offset as i64).min(chunk_end_pos),
        None => chunk_end_pos,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_encode_decode_monotonic() {
        assert_eq!(encode_pos(0, 0), 0);
        assert_eq!(encode_pos(2, 150), 20_000_150);
        assert_eq!(decode_pos(0), (0, 0));
        assert_eq!(decode_pos(20_000_150), (2, 150));
        assert!(encode_pos(0, 999) < encode_pos(1, 0));
        assert!(encode_pos(1, 0) < encode_pos(1, 1));
    }

    #[test]
    fn test_locate_anchor_disambiguates_by_chapter_pct() {
        let filler_a = "窗外雨声淅沥。".repeat(20); // 140 chars
        let anchor = "她推开房门，看见桌上放着一封信。"; // 16 chars
        let filler_b = "夜风吹动窗帘。".repeat(80); // 560 chars
        let filler_c = "钟声敲响了十二下。".repeat(15); // 135 chars

        let chapter_text = format!("{filler_a}{anchor}{filler_b}{anchor}{filler_c}");
        let start_pos = encode_pos(1, 50);

        let first_end_chars = filler_a.chars().count() + anchor.chars().count();
        let second_end_chars = first_end_chars + filler_b.chars().count() + anchor.chars().count();

        let (pos_early, matched_early) = locate_anchor(&chapter_text, start_pos, anchor, 0.16);
        assert!(matched_early);
        assert_eq!(pos_early, start_pos + first_end_chars as i64);

        let (pos_late, matched_late) = locate_anchor(&chapter_text, start_pos, anchor, 0.85);
        assert!(matched_late);
        assert_eq!(pos_late, start_pos + second_end_chars as i64);

        // Whitespace normalization in anchor
        let (pos_ws, matched_ws) = locate_anchor(
            &chapter_text,
            start_pos,
            "她推开房门，\n  看见桌上放着一封信。",
            0.85,
        );
        assert!(matched_ws);
        assert_eq!(pos_ws, start_pos + second_end_chars as i64);

        // Missing anchor returns estimated_pos and matched = false
        let total_chars = chapter_text.chars().count();
        let (pos_missing, matched_missing) =
            locate_anchor(&chapter_text, start_pos, "完全不存在的句子", 0.5);
        assert!(!matched_missing);
        assert_eq!(
            pos_missing,
            start_pos + (0.5 * total_chars as f64).round() as i64
        );
    }

    #[test]
    fn test_locate_anchor_pct_clamping_and_nan() {
        let chapter_text = "前情提要。关键句子。中间很多字填充内容。关键句子。尾声。";
        let start_pos = encode_pos(0, 10);
        let total_chars = chapter_text.chars().count();

        // NaN and negative pct clamp to 0.0 -> picks first occurrence
        let (pos_nan, matched_nan) = locate_anchor(chapter_text, start_pos, "关键句子。", f64::NAN);
        let (pos_neg, matched_neg) = locate_anchor(chapter_text, start_pos, "关键句子。", -0.5);
        assert!(matched_nan && matched_neg);
        assert_eq!(pos_nan, pos_neg);
        assert_eq!(pos_nan, start_pos + 10);

        // pct > 1.0 clamps to 1.0 -> picks second occurrence
        let (pos_over, matched_over) = locate_anchor(chapter_text, start_pos, "关键句子。", 1.5);
        assert!(matched_over);
        assert_eq!(pos_over, start_pos + (total_chars - 3) as i64);

        // Missing with NaN / > 1.0 clamps cleanly to [start_pos, start_pos + total_chars]
        let (miss_nan, m1) = locate_anchor(chapter_text, start_pos, "不存在", f64::NAN);
        let (miss_over, m2) = locate_anchor(chapter_text, start_pos, "不存在", 2.0);
        assert!(!m1 && !m2);
        assert_eq!(miss_nan, start_pos);
        assert_eq!(miss_over, start_pos + total_chars as i64);
    }

    #[test]
    fn test_ground_quote_exact_and_punctuation_fuzzy() {
        let prefix = "夜色渐深。"; // 5 chars
        let exact_part = "林晚走进书房，打开台灯。"; // 12 chars
        let middle = "随后她听到一声轻响。"; // 10 chars
        let fuzzy_part = "“他推开了那扇沉重的铁门。”"; // 14 chars
        let suffix = "一切归于寂静。"; // 7 chars

        let chunk_text = format!("{prefix}{exact_part}{middle}{fuzzy_part}{suffix}");
        let chunk_start = encode_pos(0, 100);
        let chunk_end = chunk_start + chunk_text.chars().count() as i64;

        let exact_end = chunk_start + (prefix.chars().count() + exact_part.chars().count()) as i64;
        assert_eq!(
            ground_quote(&chunk_text, chunk_start, chunk_end, exact_part),
            exact_end
        );

        // Punctuation differs (`「...」` without period vs `“...。”`)
        let pos_fuzzy = ground_quote(
            &chunk_text,
            chunk_start,
            chunk_end,
            "「他推开了那扇沉重的铁门」",
        );
        assert!(pos_fuzzy < chunk_end);
        assert!(
            pos_fuzzy
                >= chunk_start
                    + (prefix.chars().count()
                        + exact_part.chars().count()
                        + middle.chars().count()
                        + 12) as i64
        );

        // Short fuzzy quote (< 6 effective chars) falls back conservatively to chunk_end
        let pos_short_fuzzy = ground_quote(&chunk_text, chunk_start, chunk_end, "「夜色渐深」");
        assert_eq!(pos_short_fuzzy, chunk_end);

        // Katakana middle dot (U+30FB) treated as punctuation in fuzzy quote grounding
        let jp_chunk = "夜色渐深。夏洛克・福尔摩斯推门而入。随后一切平静。";
        let jp_start = encode_pos(0, 10);
        let jp_end = jp_start + jp_chunk.chars().count() as i64;
        let jp_pos = ground_quote(jp_chunk, jp_start, jp_end, "夏洛克·福尔摩斯推门而入");
        assert!(jp_pos < jp_end, "U+30FB and U+00B7 should match via punctuation-stripped fuzzy match");
    }

    #[test]
    fn test_ground_quote_ambiguous_or_missing_falls_back_to_chunk_end() {
        let chunk_text = "钟表停在三点。林晚检查了门锁。接着钟表停在三点。众人陷入沉默。";
        let chunk_start = encode_pos(2, 0);
        let chunk_end = chunk_start + chunk_text.chars().count() as i64;

        // Appears twice -> ambiguous -> must fall back to chunk_end
        assert_eq!(
            ground_quote(chunk_text, chunk_start, chunk_end, "钟表停在三点。"),
            chunk_end
        );

        // Appears twice via punctuation-stripped match -> must fall back to chunk_end
        assert_eq!(
            ground_quote(chunk_text, chunk_start, chunk_end, "「钟表停在三点」"),
            chunk_end
        );

        // Missing -> must fall back to chunk_end
        assert_eq!(
            ground_quote(chunk_text, chunk_start, chunk_end, "凶手已经逃出别墅。"),
            chunk_end
        );

        // Empty -> must fall back to chunk_end
        assert_eq!(
            ground_quote(chunk_text, chunk_start, chunk_end, "   "),
            chunk_end
        );
    }

    #[test]
    fn test_ground_quote_cross_spine_falls_back_to_chunk_end() {
        let chunk_text = "第一页结尾内容。第二页重要反转真相。";
        let chunk_start = encode_pos(0, 50);
        let chunk_end = encode_pos(1, 10);

        // Even though the quote uniquely matches inside chunk_text, pos::ground_quote
        // cannot map across spine boundaries on its own and MUST fall back to chunk_end.
        assert_eq!(
            ground_quote(chunk_text, chunk_start, chunk_end, "第二页重要反转真相。"),
            chunk_end
        );
    }
}
