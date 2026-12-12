use std::path::Path;
use std::time::Duration;

use serde::{Deserialize, Deserializer, Serialize};
use thiserror::Error;

use crate::db::PromptEntitySummary;

pub const DEFAULT_BASE_URL: &str = "https://api.deepseek.com/chat/completions";
pub const DEFAULT_MODEL: &str = "deepseek-chat";
pub const DEFAULT_AUTO_SYNC_MAX_CHAPTERS: usize = 2;

const CONNECT_TIMEOUT_SECS: u64 = 20;
const READ_TIMEOUT_SECS: u64 = 180;
const MAX_RETRIES: usize = 2;
const DEFAULT_BASE_BACKOFF_MS: u64 = 500;

/// 完全静态的系统提示词，确保 DeepSeek 自动 Context Caching 高命中率且绝不包含任何作品外部信息。
pub const SYSTEM_PROMPT: &str = r#"你是一名中文推理与群像小说案卷记录员。你的唯一任务是基于当前提供的【已知人物名录】和【当前正文片段】，客观、准确地摘录截至当前片段结束时已经显现的人物、别名、身份变化、事件、证词与同一人揭示。

必须严格遵守以下规则：
1. 严禁剧透与推测：只能依据【当前正文片段】明确写出的内容摘录，严禁预测后续剧情，严禁补全未在当前文本中出现的身份、凶手、动机或结局。
2. 证词保持客观：对人物说过的话或陈述，忠实记录发言人声称的内容及涉及对象，严禁自行判断证词真伪。
3. 强制原文引文（quote）：所有输出条目（包括 new_entities、alias_reveals、identity_updates、events、testimonies、merges）都必须附带当前正文片段中 8~25 个字的连续原文摘录作为 quote，必须逐字复制原文，不得改写或跨句拼接。
4. 标准枚举值：
   - importance 只能是：major | supporting | minor
   - status 只能是：alive | dead | missing | unknown
5. 实体引用规则：
   - 对【已知人物名录】中已有的人物，继续使用其编号（如 "E1"、"E2"）；
   - 对本片段新出场且不在名录中的人物，分配临时编号 "T1"、"T2"……；
   - 若已知人物在片段中出现新称呼或绰号，输出到 alias_reveals；
   - 若文本明确揭示两个此前分开记录的实体实为同一人，输出到 merges。
6. 仅输出严格合法的 JSON 对象，不要输出任何多余解释或 Markdown 代码块，必须包含以下 6 个顶级数组字段（无内容时填 []）：
{
  "new_entities": [
    {
      "temp_id": "T1",
      "name": "人物规范姓名",
      "aliases": ["别名1"],
      "importance": "supporting",
      "identity": "截至当前片段已知的身份描述",
      "status": "alive",
      "quote": "8到25字连续原文摘录"
    }
  ],
  "alias_reveals": [
    {
      "entity_id": "E1",
      "alias": "新揭示的别名或称呼",
      "quote": "8到25字连续原文摘录"
    }
  ],
  "identity_updates": [
    {
      "entity_id": "E1",
      "identity": "新揭示或更新的身份描述",
      "status": "alive",
      "quote": "8到25字连续原文摘录"
    }
  ],
  "events": [
    {
      "summary": "简略客观的事件描述",
      "participants": ["T1", "E1"],
      "quote": "8到25字连续原文摘录"
    }
  ],
  "testimonies": [
    {
      "speaker": "T1",
      "topic": "证词主题",
      "subjects": ["E1"],
      "claim": "发言人声称的内容（不判真伪）",
      "quote": "8到25字连续原文摘录"
    }
  ],
  "merges": [
    {
      "from_entity_id": "E2",
      "to_entity_id": "T1",
      "reason": "合并依据说明",
      "quote": "8到25字连续原文摘录"
    }
  ]
}"#;

fn default_base_url() -> String {
    DEFAULT_BASE_URL.to_string()
}

fn default_model() -> String {
    DEFAULT_MODEL.to_string()
}

fn default_auto_sync_max_chapters() -> Option<usize> {
    Some(DEFAULT_AUTO_SYNC_MAX_CHAPTERS)
}

fn default_importance() -> String {
    "supporting".to_string()
}

fn default_status() -> String {
    "unknown".to_string()
}

fn null_to_default<'de, D, T>(deserializer: D) -> std::result::Result<T, D::Error>
where
    T: Default + Deserialize<'de>,
    D: Deserializer<'de>,
{
    let opt = Option::<T>::deserialize(deserializer)?;
    Ok(opt.unwrap_or_default())
}

fn null_to_importance<'de, D>(deserializer: D) -> std::result::Result<String, D::Error>
where
    D: Deserializer<'de>,
{
    let opt = Option::<String>::deserialize(deserializer)?;
    Ok(match opt {
        Some(s) if !s.trim().is_empty() => s,
        _ => default_importance(),
    })
}

fn null_to_status<'de, D>(deserializer: D) -> std::result::Result<String, D::Error>
where
    D: Deserializer<'de>,
{
    let opt = Option::<String>::deserialize(deserializer)?;
    Ok(match opt {
        Some(s) if !s.trim().is_empty() => s,
        _ => default_status(),
    })
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ApiConfig {
    #[serde(default)]
    pub api_key: String,
    #[serde(default = "default_base_url")]
    pub base_url: String,
    #[serde(default = "default_model")]
    pub model: String,
    #[serde(default = "default_auto_sync_max_chapters")]
    pub auto_sync_max_chapters: Option<usize>,
}

impl Default for ApiConfig {
    fn default() -> Self {
        Self {
            api_key: String::new(),
            base_url: default_base_url(),
            model: default_model(),
            auto_sync_max_chapters: default_auto_sync_max_chapters(),
        }
    }
}

impl ApiConfig {
    /// 从 `casebook.json` 读取并填充默认配置的 DeepSeek/OpenAI 兼容接口参数。
    pub fn load(path: &Path) -> Result<Self> {
        let raw = std::fs::read_to_string(path).map_err(|e| {
            LlmError::Parse(format!("failed to read config '{}': {e}", path.display()))
        })?;
        let mut cfg: ApiConfig = serde_json::from_str(&raw).map_err(|e| {
            LlmError::Parse(format!("failed to parse config '{}': {e}", path.display()))
        })?;
        cfg.api_key = cfg.api_key.trim().to_string();
        if cfg.base_url.trim().is_empty() {
            cfg.base_url = default_base_url();
        } else {
            cfg.base_url = cfg.base_url.trim().to_string();
        }
        if cfg.model.trim().is_empty() {
            cfg.model = default_model();
        } else {
            cfg.model = cfg.model.trim().to_string();
        }
        Ok(cfg)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum LlmError {
    #[error("network error: {0}")]
    Network(String),
    #[error("rate limit error: {0}")]
    RateLimit(String),
    #[error("authentication error: {0}")]
    Auth(String),
    #[error("parse error: {0}")]
    Parse(String),
}

impl LlmError {
    pub fn code(&self) -> &'static str {
        match self {
            LlmError::Network(_) => "network",
            LlmError::RateLimit(_) => "rate_limit",
            LlmError::Auth(_) => "auth",
            LlmError::Parse(_) => "parse",
        }
    }
}

pub type Result<T> = std::result::Result<T, LlmError>;

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct NewEntity {
    #[serde(default, deserialize_with = "null_to_default")]
    pub temp_id: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub name: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub aliases: Vec<String>,
    #[serde(default = "default_importance", deserialize_with = "null_to_importance")]
    pub importance: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub identity: String,
    #[serde(default = "default_status", deserialize_with = "null_to_status")]
    pub status: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub quote: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct AliasReveal {
    #[serde(default, deserialize_with = "null_to_default")]
    pub entity_id: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub alias: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub quote: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct IdentityUpdate {
    #[serde(default, deserialize_with = "null_to_default")]
    pub entity_id: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub identity: String,
    #[serde(default = "default_status", deserialize_with = "null_to_status")]
    pub status: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub quote: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ExtractedEvent {
    #[serde(default, deserialize_with = "null_to_default")]
    pub summary: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub participants: Vec<String>,
    #[serde(default, deserialize_with = "null_to_default")]
    pub quote: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ExtractedTestimony {
    #[serde(default, deserialize_with = "null_to_default")]
    pub speaker: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub topic: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub subjects: Vec<String>,
    #[serde(default, deserialize_with = "null_to_default")]
    pub claim: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub quote: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ExtractedMerge {
    #[serde(default, deserialize_with = "null_to_default")]
    pub from_entity_id: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub to_entity_id: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub reason: String,
    #[serde(default, deserialize_with = "null_to_default")]
    pub quote: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ExtractionOutput {
    #[serde(default, deserialize_with = "null_to_default")]
    pub new_entities: Vec<NewEntity>,
    #[serde(default, deserialize_with = "null_to_default")]
    pub alias_reveals: Vec<AliasReveal>,
    #[serde(default, deserialize_with = "null_to_default")]
    pub identity_updates: Vec<IdentityUpdate>,
    #[serde(default, deserialize_with = "null_to_default")]
    pub events: Vec<ExtractedEvent>,
    #[serde(default, deserialize_with = "null_to_default")]
    pub testimonies: Vec<ExtractedTestimony>,
    #[serde(default, deserialize_with = "null_to_default")]
    pub merges: Vec<ExtractedMerge>,
}

fn entity_code_sort_key(code: &str) -> (u8, u64, &str) {
    if let Some(rest) = code.strip_prefix('E') {
        if let Ok(num) = rest.parse::<u64>() {
            return (0, num, code);
        }
    }
    (1, u64::MAX, code)
}

/// 构造严格匿名化、前缀稳定的 `(system, user)` 消息对。
///
/// - `system` 完全静态，最大化复用 DeepSeek Context Caching；
/// - `user` 前半段按 `entity.code` 数值升序输出已确认人物名录，后半段为纯正文片段，
///   不包含任何书名、作者、出版信息或系列名。
pub fn build_messages(entities: &[PromptEntitySummary], chapter_text: &str) -> (String, String) {
    let mut sorted: Vec<&PromptEntitySummary> = entities.iter().collect();
    sorted.sort_by(|a, b| entity_code_sort_key(&a.code).cmp(&entity_code_sort_key(&b.code)));

    let mut user = String::from("【已知人物名录】\n");
    if sorted.is_empty() {
        user.push_str("（暂无）\n");
    } else {
        for ent in sorted {
            let identity = if ent.latest_identity.trim().is_empty() {
                "暂无"
            } else {
                ent.latest_identity.trim()
            };
            let status = if ent.latest_status.trim().is_empty() {
                "unknown"
            } else {
                ent.latest_status.trim()
            };
            if ent.aliases.is_empty() {
                user.push_str(&format!(
                    "[{}] {}｜身份：{}｜状态：{}\n",
                    ent.code, ent.canonical_name, identity, status
                ));
            } else {
                user.push_str(&format!(
                    "[{}] {}（别名：{}）｜身份：{}｜状态：{}\n",
                    ent.code,
                    ent.canonical_name,
                    ent.aliases.join("、"),
                    identity,
                    status
                ));
            }
        }
    }

    user.push_str("\n【当前正文片段】\n");
    user.push_str(chapter_text);

    (SYSTEM_PROMPT.to_string(), user)
}

#[derive(Deserialize)]
struct ChatCompletionResponse {
    #[serde(default)]
    choices: Vec<ChatChoice>,
}

#[derive(Deserialize)]
struct ChatChoice {
    message: ChatMessageContent,
}

#[derive(Deserialize)]
struct ChatMessageContent {
    content: Option<String>,
}

fn build_agent() -> ureq::Agent {
    ureq::AgentBuilder::new()
        .timeout_connect(Duration::from_secs(CONNECT_TIMEOUT_SECS))
        .timeout_read(Duration::from_secs(READ_TIMEOUT_SECS))
        .build()
}

fn is_retryable_status(status: u16) -> bool {
    status == 429 || (500..=599).contains(&status)
}

fn classify_http_error(status: u16, body: &str) -> LlmError {
    let snippet: String = body.chars().take(240).collect();
    match status {
        401 | 403 => LlmError::Auth(format!("HTTP {status}: {snippet}")),
        429 => LlmError::RateLimit(format!("HTTP 429: {snippet}")),
        _ => LlmError::Network(format!("HTTP {status}: {snippet}")),
    }
}

fn post_chat_completions(
    cfg: &ApiConfig,
    payload: &serde_json::Value,
    base_backoff: Duration,
) -> Result<String> {
    let api_key = cfg.api_key.trim();
    if api_key.is_empty() {
        return Err(LlmError::Auth("API key is empty".to_string()));
    }
    let base_url = cfg.base_url.trim();
    if base_url.is_empty() {
        return Err(LlmError::Network("base_url is empty".to_string()));
    }

    let agent = build_agent();
    let auth_header = format!("Bearer {api_key}");

    for attempt in 0..=MAX_RETRIES {
        let (retryable, err) = match agent
            .post(base_url)
            .set("Authorization", &auth_header)
            .set("Content-Type", "application/json")
            .send_json(payload.clone())
        {
            Ok(resp) => match resp.into_string() {
                Ok(body) => return Ok(body),
                Err(e) => (true, LlmError::Network(format!("failed to read response: {e}"))),
            },
            Err(ureq::Error::Status(status, resp)) => {
                let err_body = resp.into_string().unwrap_or_default();
                (is_retryable_status(status), classify_http_error(status, &err_body))
            }
            Err(ureq::Error::Transport(transport)) => {
                (true, LlmError::Network(format!("transport error: {transport}")))
            }
        };

        if retryable && attempt < MAX_RETRIES {
            let delay = base_backoff.saturating_mul(1u32 << attempt);
            std::thread::sleep(delay);
            continue;
        }
        return Err(err);
    }

    unreachable!("retry loop always returns on final attempt")
}

fn strip_markdown_fences(raw: &str) -> &str {
    let trimmed = raw.trim();
    let Some(rest) = trimmed.strip_prefix("```") else {
        return trimmed;
    };

    let after_open = if let Some(newline_idx) = rest.find('\n') {
        &rest[newline_idx + 1..]
    } else if let Some(after_lang) = rest.strip_prefix("json").or_else(|| rest.strip_prefix("JSON")) {
        after_lang
    } else {
        rest
    };

    let without_close = after_open
        .trim_end()
        .strip_suffix("```")
        .unwrap_or(after_open);
    without_close.trim()
}

fn parse_completion_content(raw_body: &str) -> Result<String> {
    let envelope: ChatCompletionResponse = serde_json::from_str(raw_body)
        .map_err(|e| LlmError::Parse(format!("invalid completion envelope JSON: {e}")))?;
    let content = envelope
        .choices
        .into_iter()
        .next()
        .and_then(|c| c.message.content)
        .ok_or_else(|| LlmError::Parse("completion response missing choices[0].message.content".to_string()))?;
    Ok(content)
}

fn extract_chunk_with_backoff(
    cfg: &ApiConfig,
    entities: &[PromptEntitySummary],
    chapter_text: &str,
    base_backoff: Duration,
) -> Result<ExtractionOutput> {
    let (system_prompt, user_prompt) = build_messages(entities, chapter_text);
    let payload = serde_json::json!({
        "model": cfg.model,
        "messages": [
            { "role": "system", "content": system_prompt },
            { "role": "user", "content": user_prompt }
        ],
        "temperature": 0.1,
        "response_format": { "type": "json_object" }
    });

    let body = post_chat_completions(cfg, &payload, base_backoff)?;
    let content = parse_completion_content(&body)?;
    let cleaned = strip_markdown_fences(&content);
    serde_json::from_str::<ExtractionOutput>(cleaned)
        .map_err(|e| LlmError::Parse(format!("invalid extraction JSON: {e}")))
}

/// 调用 DeepSeek / OpenAI 兼容接口抽取单个文本块的结构化案卷要素。
pub fn extract_chunk(
    cfg: &ApiConfig,
    entities: &[PromptEntitySummary],
    chapter_text: &str,
) -> std::result::Result<ExtractionOutput, LlmError> {
    extract_chunk_with_backoff(
        cfg,
        entities,
        chapter_text,
        Duration::from_millis(DEFAULT_BASE_BACKOFF_MS),
    )
}

/// 发送极简低 token 鉴权校验请求，复用 `ureq` + `rustls` 客户端与错误分类逻辑。
pub fn test_connection(cfg: &ApiConfig) -> std::result::Result<(), LlmError> {
    test_connection_with_backoff(cfg, Duration::from_millis(DEFAULT_BASE_BACKOFF_MS))
}

fn test_connection_with_backoff(cfg: &ApiConfig, base_backoff: Duration) -> Result<()> {
    let payload = serde_json::json!({
        "model": cfg.model,
        "messages": [
            { "role": "user", "content": "ping" }
        ],
        "max_tokens": 1,
        "temperature": 0.0
    });

    let body = post_chat_completions(cfg, &payload, base_backoff)?;
    let envelope: ChatCompletionResponse = serde_json::from_str(&body)
        .map_err(|e| LlmError::Parse(format!("invalid completion envelope JSON: {e}")))?;
    if envelope.choices.is_empty() {
        return Err(LlmError::Parse(
            "completion response missing choices".to_string(),
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;
    use std::thread;

    struct MockResponse {
        status_line: &'static str,
        body: String,
    }

    struct MockServer {
        url: String,
        count: Arc<AtomicUsize>,
        captured_bodies: Arc<std::sync::Mutex<Vec<String>>>,
        handle: thread::JoinHandle<()>,
    }

    fn spawn_mock_server(responses: Vec<MockResponse>) -> MockServer {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock server");
        let addr = listener.local_addr().unwrap();
        let url = format!("http://{addr}/v1/chat/completions");
        let count = Arc::new(AtomicUsize::new(0));
        let captured_bodies = Arc::new(std::sync::Mutex::new(Vec::new()));

        let count_clone = Arc::clone(&count);
        let bodies_clone = Arc::clone(&captured_bodies);

        let handle = thread::spawn(move || {
            for resp in responses {
                let (mut stream, _) = listener.accept().expect("accept connection");
                count_clone.fetch_add(1, Ordering::SeqCst);

                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut content_length = 0usize;
                let mut header_block = String::new();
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
                    header_block.push_str(&line);
                }
                let mut body_buf = vec![0u8; content_length];
                if content_length > 0 {
                    reader.read_exact(&mut body_buf).unwrap();
                }
                let req_body = String::from_utf8_lossy(&body_buf).to_string();
                bodies_clone
                    .lock()
                    .unwrap()
                    .push(format!("{header_block}\n{req_body}"));

                let http_resp = format!(
                    "HTTP/1.1 {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    resp.status_line,
                    resp.body.len(),
                    resp.body
                );
                stream.write_all(http_resp.as_bytes()).unwrap();
                stream.flush().unwrap();
            }
        });

        MockServer {
            url,
            count,
            captured_bodies,
            handle,
        }
    }

    #[test]
    fn test_prompt_is_strictly_anonymous_and_prefix_stable() {
        let e1 = PromptEntitySummary {
            id: 1,
            code: "E1".to_string(),
            canonical_name: "林晚".to_string(),
            aliases: vec!["林小姐".to_string()],
            latest_identity: "刑警队法医".to_string(),
            latest_status: "alive".to_string(),
        };
        let e2 = PromptEntitySummary {
            id: 2,
            code: "E2".to_string(),
            canonical_name: "周明远".to_string(),
            aliases: vec!["周管家".to_string(), "老周".to_string()],
            latest_identity: "庄园老管家".to_string(),
            latest_status: "alive".to_string(),
        };
        let e10 = PromptEntitySummary {
            id: 10,
            code: "E10".to_string(),
            canonical_name: "陈先生".to_string(),
            aliases: vec![],
            latest_identity: "秘密合伙人".to_string(),
            latest_status: "unknown".to_string(),
        };

        let chapter = "夜雨敲打着窗棂，周管家独自提着灯笼走过长廊。";
        let (sys1, user1) = build_messages(std::slice::from_ref(&e1), chapter);
        let (sys2, user2) = build_messages(&[e1.clone(), e2.clone()], chapter);

        assert_eq!(sys1, sys2, "system prompt must be static for context caching");
        for forbidden in ["{book_title}", "{author}", "《", "》", "书名", "作者"] {
            assert!(!sys1.contains(forbidden), "system leaked {forbidden}");
            assert!(!user1.contains(forbidden), "user leaked {forbidden}");
        }

        assert!(user1.contains("[E1] 林晚（别名：林小姐）｜身份：刑警队法医｜状态：alive"));
        assert!(user1.contains(chapter));

        let e2_pos = user2.find("[E2]").expect("user2 should contain [E2]");
        let e1_line_end = user1.find("alive").unwrap() + "alive".len();
        assert_eq!(
            &user1[..e1_line_end],
            &user2[..e1_line_end],
            "prefix up to [E1] must remain byte-for-byte identical after appending [E2]"
        );
        assert!(e1_line_end < e2_pos);

        let (_, user_unsorted) = build_messages(&[e10, e2, e1], chapter);
        let pos_e1 = user_unsorted.find("[E1]").unwrap();
        let pos_e2 = user_unsorted.find("[E2]").unwrap();
        let pos_e10 = user_unsorted.find("[E10]").unwrap();
        assert!(pos_e1 < pos_e2 && pos_e2 < pos_e10);
    }

    #[test]
    fn test_llm_extract_parses_structured_json() {
        let model_json = r#"```json
{
  "new_entities": [
    {
      "temp_id": "T1",
      "name": "周明远",
      "aliases": ["周管家", "老周"],
      "importance": "supporting",
      "identity": "庄园老管家，在此服务二十年",
      "status": "alive",
      "quote": "开门的是头发花白的周管家周明远"
    }
  ],
  "alias_reveals": [
    { "entity_id": "E3", "alias": "黑桃J", "quote": "他就是传闻中的黑桃J" }
  ],
  "identity_updates": [
    {
      "entity_id": "E2",
      "identity": "死者生前的秘密合伙人，曾因账目起冲突",
      "status": "alive",
      "quote": "其实三年前我就和死者签了暗股协议"
    }
  ],
  "events": [
    {
      "summary": "周明远在书房门口发现死者尸体并报警",
      "participants": ["T1", "E1"],
      "quote": "老周推开书房门，见老爷伏在桌上一动不动"
    }
  ],
  "testimonies": [
    {
      "speaker": "T1",
      "topic": "案发当晚十点行踪",
      "subjects": ["E2"],
      "claim": "声称自己十点一直在厨房整理银器，曾看见E2经过走廊",
      "quote": "我十点钟就在厨房擦银器，亲眼见陈先生从走廊过去"
    }
  ],
  "merges": [
    {
      "from_entity_id": "E4",
      "to_entity_id": "T1",
      "reason": "证实前文提到的神秘黑影即为周明远",
      "quote": "摘下帽檐，那道黑影竟然正是周管家"
    }
  ]
}
```"#;
        let envelope = serde_json::json!({
            "choices": [{
                "message": {
                    "content": model_json
                }
            }]
        })
        .to_string();

        let srv = spawn_mock_server(vec![MockResponse {
            status_line: "200 OK",
            body: envelope,
        }]);

        let cfg = ApiConfig {
            api_key: "sk-test-secret".to_string(),
            base_url: srv.url,
            model: "deepseek-chat".to_string(),
            auto_sync_max_chapters: Some(2),
        };

        let out = extract_chunk(&cfg, &[], "开门的是头发花白的周管家周明远").expect("extract ok");
        srv.handle.join().unwrap();

        assert_eq!(srv.count.load(Ordering::SeqCst), 1);
        let req = &srv.captured_bodies.lock().unwrap()[0];
        let req_lower = req.to_ascii_lowercase();
        assert!(req_lower.contains("authorization: bearer sk-test-secret"));
        let (_, json_str) = req.split_once("\n\n").or_else(|| req.split_once('\n')).unwrap();
        let req_json: serde_json::Value = serde_json::from_str(json_str.trim()).unwrap();
        assert_eq!(req_json["model"], "deepseek-chat");
        assert!((req_json["temperature"].as_f64().unwrap() - 0.1).abs() < 1e-6);
        assert_eq!(req_json["response_format"]["type"], "json_object");

        assert_eq!(out.new_entities.len(), 1);
        assert_eq!(out.new_entities[0].temp_id, "T1");
        assert_eq!(out.new_entities[0].aliases, vec!["周管家", "老周"]);
        assert_eq!(out.alias_reveals.len(), 1);
        assert_eq!(out.alias_reveals[0].entity_id, "E3");
        assert_eq!(out.identity_updates.len(), 1);
        assert_eq!(out.identity_updates[0].entity_id, "E2");
        assert_eq!(out.events.len(), 1);
        assert_eq!(out.events[0].participants, vec!["T1", "E1"]);
        assert_eq!(out.testimonies.len(), 1);
        assert_eq!(out.testimonies[0].subjects, vec!["E2"]);
        assert_eq!(out.merges.len(), 1);
        assert_eq!(out.merges[0].from_entity_id, "E4");
        assert_eq!(out.merges[0].to_entity_id, "T1");
    }

    #[test]
    fn test_llm_retry_and_error_classification() {
        let fast = Duration::from_millis(10);

        // 1) 401 -> immediate LlmError::Auth without retry
        let srv_401 = spawn_mock_server(vec![MockResponse {
            status_line: "401 Unauthorized",
            body: r#"{"error":"invalid api key"}"#.to_string(),
        }]);
        let cfg_401 = ApiConfig {
            api_key: "sk-bad".to_string(),
            base_url: srv_401.url,
            model: "deepseek-chat".to_string(),
            auto_sync_max_chapters: Some(2),
        };
        let err_401 = extract_chunk_with_backoff(&cfg_401, &[], "正文", fast).unwrap_err();
        srv_401.handle.join().unwrap();
        assert_eq!(srv_401.count.load(Ordering::SeqCst), 1, "401 must not retry");
        assert!(matches!(err_401, LlmError::Auth(_)));
        assert_eq!(err_401.code(), "auth");

        // 2) 429 twice -> retry -> 200 OK
        let empty_ok = serde_json::json!({
            "choices": [{ "message": { "content": "{}" } }]
        })
        .to_string();
        let srv_429 = spawn_mock_server(vec![
            MockResponse {
                status_line: "429 Too Many Requests",
                body: r#"{"error":"rate limit"}"#.to_string(),
            },
            MockResponse {
                status_line: "429 Too Many Requests",
                body: r#"{"error":"rate limit"}"#.to_string(),
            },
            MockResponse {
                status_line: "200 OK",
                body: empty_ok.clone(),
            },
        ]);
        let cfg_429 = ApiConfig {
            api_key: "sk-ok".to_string(),
            base_url: srv_429.url,
            model: "deepseek-chat".to_string(),
            auto_sync_max_chapters: Some(2),
        };
        let res_429 = extract_chunk_with_backoff(&cfg_429, &[], "正文", fast);
        srv_429.handle.join().unwrap();
        assert!(res_429.is_ok(), "429 should succeed after retries: {res_429:?}");
        assert_eq!(srv_429.count.load(Ordering::SeqCst), 3);

        // 3) 429 exhausted -> LlmError::RateLimit
        let srv_rl = spawn_mock_server(vec![
            MockResponse {
                status_line: "429 Too Many Requests",
                body: "limit".to_string(),
            },
            MockResponse {
                status_line: "429 Too Many Requests",
                body: "limit".to_string(),
            },
            MockResponse {
                status_line: "429 Too Many Requests",
                body: "limit".to_string(),
            },
        ]);
        let cfg_rl = ApiConfig {
            api_key: "sk-ok".to_string(),
            base_url: srv_rl.url,
            model: "deepseek-chat".to_string(),
            auto_sync_max_chapters: Some(2),
        };
        let err_rl = extract_chunk_with_backoff(&cfg_rl, &[], "正文", fast).unwrap_err();
        srv_rl.handle.join().unwrap();
        assert_eq!(srv_rl.count.load(Ordering::SeqCst), 3);
        assert!(matches!(err_rl, LlmError::RateLimit(_)));
        assert_eq!(err_rl.code(), "rate_limit");

        // 4) 500 -> retry -> 200 OK
        let srv_500 = spawn_mock_server(vec![
            MockResponse {
                status_line: "500 Internal Server Error",
                body: "oops".to_string(),
            },
            MockResponse {
                status_line: "200 OK",
                body: empty_ok,
            },
        ]);
        let cfg_500 = ApiConfig {
            api_key: "sk-ok".to_string(),
            base_url: srv_500.url,
            model: "deepseek-chat".to_string(),
            auto_sync_max_chapters: Some(2),
        };
        let res_500 = extract_chunk_with_backoff(&cfg_500, &[], "正文", fast);
        srv_500.handle.join().unwrap();
        assert!(res_500.is_ok(), "500 should succeed after retry: {res_500:?}");
        assert_eq!(srv_500.count.load(Ordering::SeqCst), 2);

        // 5) Persistent invalid JSON -> LlmError::Parse
        let bad_json_env = serde_json::json!({
            "choices": [{ "message": { "content": "{not valid json" } }]
        })
        .to_string();
        let srv_parse = spawn_mock_server(vec![MockResponse {
            status_line: "200 OK",
            body: bad_json_env,
        }]);
        let cfg_parse = ApiConfig {
            api_key: "sk-ok".to_string(),
            base_url: srv_parse.url,
            model: "deepseek-chat".to_string(),
            auto_sync_max_chapters: Some(2),
        };
        let err_parse = extract_chunk_with_backoff(&cfg_parse, &[], "正文", fast).unwrap_err();
        srv_parse.handle.join().unwrap();
        assert_eq!(srv_parse.count.load(Ordering::SeqCst), 1);
        assert!(matches!(err_parse, LlmError::Parse(_)));
        assert_eq!(err_parse.code(), "parse");

        // 6) Connection refused / unreachable -> LlmError::Network after retries
        let closed_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let closed_addr = closed_listener.local_addr().unwrap();
        drop(closed_listener);
        let cfg_net = ApiConfig {
            api_key: "sk-ok".to_string(),
            base_url: format!("http://{closed_addr}/v1/chat/completions"),
            model: "deepseek-chat".to_string(),
            auto_sync_max_chapters: Some(2),
        };
        let err_net = extract_chunk_with_backoff(&cfg_net, &[], "正文", fast).unwrap_err();
        assert!(matches!(err_net, LlmError::Network(_)));
        assert_eq!(err_net.code(), "network");
    }

    #[test]
    fn test_api_config_load_defaults_and_test_connection() {
        let dir = std::env::temp_dir().join(format!("casebook_cfg_test_{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let cfg_path = dir.join("casebook.json");
        std::fs::write(&cfg_path, r#"{"api_key":"sk-file-key"}"#).unwrap();

        let loaded = ApiConfig::load(&cfg_path).expect("load config");
        assert_eq!(loaded.api_key, "sk-file-key");
        assert_eq!(loaded.base_url, "https://api.deepseek.com/chat/completions");
        assert_eq!(loaded.model, "deepseek-chat");
        assert_eq!(loaded.auto_sync_max_chapters, Some(2));

        let _ = std::fs::remove_dir_all(&dir);

        let srv_ok = spawn_mock_server(vec![MockResponse {
            status_line: "200 OK",
            body: r#"{"choices":[{"message":{"content":"ok"}}]}"#.to_string(),
        }]);
        let cfg_ok = ApiConfig {
            api_key: "sk-ok".to_string(),
            base_url: srv_ok.url,
            model: "deepseek-chat".to_string(),
            auto_sync_max_chapters: Some(2),
        };
        test_connection(&cfg_ok).expect("test_connection should succeed");
        srv_ok.handle.join().unwrap();
        assert_eq!(srv_ok.count.load(Ordering::SeqCst), 1);

        let req = &srv_ok.captured_bodies.lock().unwrap()[0];
        let (_, json_str) = req.split_once("\n\n").or_else(|| req.split_once('\n')).unwrap();
        let req_json: serde_json::Value = serde_json::from_str(json_str.trim()).unwrap();
        assert_eq!(req_json["max_tokens"], 1);
        assert_eq!(req_json["model"], "deepseek-chat");

        let srv_auth = spawn_mock_server(vec![MockResponse {
            status_line: "403 Forbidden",
            body: r#"{"error":"forbidden"}"#.to_string(),
        }]);
        let cfg_auth = ApiConfig {
            api_key: "sk-bad".to_string(),
            base_url: srv_auth.url,
            model: "deepseek-chat".to_string(),
            auto_sync_max_chapters: Some(2),
        };
        let err_auth = test_connection_with_backoff(&cfg_auth, Duration::from_millis(10)).unwrap_err();
        srv_auth.handle.join().unwrap();
        assert!(matches!(err_auth, LlmError::Auth(_)));
    }

    #[test]
    fn test_extraction_json_tolerates_null_string_fields_and_prompt_rule6() {
        assert!(SYSTEM_PROMPT.contains("仅输出严格合法的 JSON 对象，不要输出任何多余解释或 Markdown 代码块"));
        let raw = r#"{
          "new_entities": [
            { "temp_id": null, "name": null, "aliases": null, "importance": null, "identity": null, "status": null, "quote": null }
          ],
          "alias_reveals": [
            { "entity_id": null, "alias": null, "quote": null }
          ],
          "identity_updates": [
            { "entity_id": null, "identity": null, "status": null, "quote": null }
          ],
          "events": [
            { "summary": null, "participants": null, "quote": null }
          ],
          "testimonies": [
            { "speaker": null, "topic": null, "subjects": null, "claim": null, "quote": null }
          ],
          "merges": [
            { "from_entity_id": null, "to_entity_id": null, "reason": null, "quote": null }
          ]
        }"#;
        let out: ExtractionOutput = serde_json::from_str(raw).expect("null fields should deserialize to defaults");
        assert_eq!(out.new_entities.len(), 1);
        assert_eq!(out.new_entities[0].temp_id, "");
        assert_eq!(out.new_entities[0].name, "");
        assert_eq!(out.new_entities[0].importance, "supporting");
        assert_eq!(out.new_entities[0].status, "unknown");
        assert_eq!(out.alias_reveals[0].entity_id, "");
        assert_eq!(out.alias_reveals[0].alias, "");
        assert_eq!(out.identity_updates[0].entity_id, "");
        assert_eq!(out.events[0].summary, "");
        assert_eq!(out.testimonies[0].speaker, "");
        assert_eq!(out.testimonies[0].topic, "");
        assert_eq!(out.testimonies[0].claim, "");
        assert_eq!(out.merges[0].from_entity_id, "");
        assert_eq!(out.merges[0].to_entity_id, "");
    }
}
