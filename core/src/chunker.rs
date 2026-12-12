/// 默认单章不切块上限（Unicode 字符数）。
pub const DEFAULT_MAX_SINGLE: usize = 8000;
/// 默认切块后每块字符上限（Unicode 字符数）。
pub const DEFAULT_CHUNK_LIMIT: usize = 6000;
/// 默认相邻块之间的重叠字符数（Unicode 字符数）。
pub const DEFAULT_OVERLAP: usize = 200;

/// 切块后的文本片段及其在原章正文中的 Unicode 字符偏移区间 `[start_char, end_char)`。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TextChunk {
    pub text: String,
    pub start_char: usize,
    pub end_char: usize,
}

fn is_sentence_terminator(ch: char) -> bool {
    matches!(ch, '。' | '！' | '？' | '.' | '!' | '?')
}

fn is_closing_punctuation(ch: char) -> bool {
    matches!(ch, '”' | '’' | '」' | '』' | '）' | '】' | '"' | '\'' | ')')
}

/// 按中文自然段优先切分章节正文，全部按 Unicode `char` 偏移计数，绝不从 UTF-8 多字节中间切断。
///
/// - 当正文字符数 `<= max_single` 时保持单块返回（空文本返回空列表）。
/// - 当正文字符数 `> max_single` 时按 `<= chunk_limit` 切分，优先在段落换行 `\n` 处断开，
///   单段超长时退化到句末标点 `。！？` 处断开，仍无标点时按安全字符边界切分，
///   相邻块之间保留 `overlap` 个字符重叠。
pub fn split_chinese_chunks(
    text: &str,
    max_single: usize,
    chunk_limit: usize,
    overlap: usize,
) -> Vec<TextChunk> {
    if text.is_empty() {
        return Vec::new();
    }

    let mut chars = Vec::new();
    let mut byte_offsets = Vec::new();
    for (byte_idx, ch) in text.char_indices() {
        chars.push(ch);
        byte_offsets.push(byte_idx);
    }
    byte_offsets.push(text.len());

    let total_chars = chars.len();
    if total_chars <= max_single {
        return vec![TextChunk {
            text: text.to_string(),
            start_char: 0,
            end_char: total_chars,
        }];
    }

    let limit = chunk_limit.max(1);
    let effective_overlap = overlap.min(limit.saturating_sub(1));

    let mut chunks = Vec::new();
    let mut start = 0usize;

    while start < total_chars {
        let remaining = total_chars - start;
        if remaining <= limit {
            let end = total_chars;
            chunks.push(TextChunk {
                text: text[byte_offsets[start]..byte_offsets[end]].to_string(),
                start_char: start,
                end_char: end,
            });
            break;
        }

        let limit_end = start + limit;
        // 确保 next_start = end - effective_overlap 严格大于 start，保证循环单调推进。
        let min_end = start + effective_overlap + 1;

        let end = find_last_paragraph_cut(&chars, min_end, limit_end)
            .or_else(|| find_last_sentence_cut(&chars, min_end, limit_end))
            .unwrap_or(limit_end);

        chunks.push(TextChunk {
            text: text[byte_offsets[start]..byte_offsets[end]].to_string(),
            start_char: start,
            end_char: end,
        });

        start = end - effective_overlap;
    }

    chunks
}

fn find_last_paragraph_cut(chars: &[char], min_end: usize, limit_end: usize) -> Option<usize> {
    (min_end..=limit_end)
        .rev()
        .find(|&end_idx| chars[end_idx - 1] == '\n')
}

fn find_last_sentence_cut(chars: &[char], min_end: usize, limit_end: usize) -> Option<usize> {
    for i in ((min_end - 1)..limit_end).rev() {
        if is_sentence_terminator(chars[i]) {
            let cut = if i + 1 < limit_end && is_closing_punctuation(chars[i + 1]) {
                i + 2
            } else {
                i + 1
            };
            if cut >= min_end {
                return Some(cut);
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_short_chapter_stays_single_chunk() {
        let text = "汉".repeat(5000);
        let chunks = split_chinese_chunks(&text, 8000, 6000, 200);
        assert_eq!(chunks.len(), 1);
        assert_eq!(chunks[0].start_char, 0);
        assert_eq!(chunks[0].end_char, 5000);
        assert_eq!(chunks[0].text, text);

        let borderline = "案".repeat(7500);
        let borderline_chunks = split_chinese_chunks(&borderline, 8000, 6000, 200);
        assert_eq!(borderline_chunks.len(), 1);
        assert_eq!(borderline_chunks[0].end_char, 7500);

        assert!(split_chinese_chunks("", 8000, 6000, 200).is_empty());
    }

    #[test]
    fn test_long_chapter_splits_on_paragraphs_with_overlap() {
        let para = format!("{}。\n", "林晚在书房仔细检查了门锁与窗台".repeat(16));
        let para_chars = para.chars().count();
        let repeat_count = 13_000_usize.div_ceil(para_chars);
        let text = para.repeat(repeat_count);
        let total_chars = text.chars().count();
        assert!(total_chars >= 13_000);

        let chunks = split_chinese_chunks(&text, 8000, 6000, 200);
        assert!(chunks.len() >= 3, "expected >= 3 chunks, got {}", chunks.len());
        assert_eq!(chunks.first().unwrap().start_char, 0);
        assert_eq!(chunks.last().unwrap().end_char, total_chars);

        let all_chars: Vec<char> = text.chars().collect();
        for (i, chunk) in chunks.iter().enumerate() {
            let len = chunk.end_char - chunk.start_char;
            assert!(len > 0 && len <= 6000, "chunk {i} len {len} out of bounds");
            let expected: String = all_chars[chunk.start_char..chunk.end_char].iter().collect();
            assert_eq!(chunk.text, expected, "chunk {i} text mismatch");
            if i + 1 < chunks.len() {
                assert!(
                    chunk.text.ends_with('\n'),
                    "non-final chunk {i} should end on paragraph boundary"
                );
                let next = &chunks[i + 1];
                assert_eq!(
                    chunk.end_char - next.start_char,
                    200,
                    "overlap between chunk {i} and {} should be 200 chars",
                    i + 1
                );
            }
        }
    }

    #[test]
    fn test_single_huge_paragraph_splits_safely() {
        let sentence = "黑影悄无声息地穿过长廊，停在了紧闭的书房门前。";
        let s_chars = sentence.chars().count();
        let text_with_punct = sentence.repeat(9000_usize.div_ceil(s_chars));
        let total_punct = text_with_punct.chars().count();
        assert!(total_punct >= 9000);

        let chunks = split_chinese_chunks(&text_with_punct, 8000, 6000, 200);
        assert!(chunks.len() >= 2);
        assert_eq!(chunks.first().unwrap().start_char, 0);
        assert_eq!(chunks.last().unwrap().end_char, total_punct);
        for (i, chunk) in chunks.iter().enumerate() {
            let len = chunk.end_char - chunk.start_char;
            assert!(len > 0 && len <= 6000);
            if i + 1 < chunks.len() {
                assert!(chunk.text.ends_with('。'));
                assert_eq!(chunk.end_char - chunks[i + 1].start_char, 200);
            }
        }

        let bare = "谜".repeat(9000);
        let bare_chunks = split_chinese_chunks(&bare, 8000, 6000, 200);
        assert_eq!(bare_chunks.len(), 2);
        assert_eq!(bare_chunks[0].start_char, 0);
        assert_eq!(bare_chunks[0].end_char, 6000);
        assert_eq!(bare_chunks[1].start_char, 5800);
        assert_eq!(bare_chunks[1].end_char, 9000);
    }
}
