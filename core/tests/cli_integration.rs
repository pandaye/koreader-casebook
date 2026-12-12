use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

use casebook_core::db::Database;
use casebook_core::epub::parse_epub;
use casebook_core::llm::ApiConfig;
use casebook_core::pipeline::{sync_chapters, PipelineError};
use zip::write::SimpleFileOptions;
use zip::ZipWriter;

fn temp_dir(name: &str) -> PathBuf {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "casebook_cli_int_{name}_{}_{nanos}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn write_epub(path: &Path, chapters: &[(&str, &str)]) {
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

    let mut manifest_items = String::from(
        r#"<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>"#,
    );
    let mut spine_items = String::new();
    let mut nav_items = String::new();

    for (idx, (title, _body)) in chapters.iter().enumerate() {
        let num = idx + 1;
        manifest_items.push_str(&format!(
            r#"<item id="ch{num}" href="ch{num}.xhtml" media-type="application/xhtml+xml"/>"#
        ));
        spine_items.push_str(&format!(r#"<itemref idref="ch{num}"/>"#));
        nav_items.push_str(&format!(r#"<li><a href="ch{num}.xhtml">{title}</a></li>"#));
    }

    let opf = format!(
        r#"<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata/>
  <manifest>{manifest_items}</manifest>
  <spine>{spine_items}</spine>
</package>"#
    );
    zip.start_file("OEBPS/content.opf", opts).unwrap();
    zip.write_all(opf.as_bytes()).unwrap();

    let nav = format!(
        r#"<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <body>
    <nav epub:type="toc"><ol>{nav_items}</ol></nav>
  </body>
</html>"#
    );
    zip.start_file("OEBPS/nav.xhtml", opts).unwrap();
    zip.write_all(nav.as_bytes()).unwrap();

    for (idx, (_title, body)) in chapters.iter().enumerate() {
        let num = idx + 1;
        let xhtml = format!(
            r#"<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
  <body><p>{body}</p></body>
</html>"#
        );
        zip.start_file(format!("OEBPS/ch{num}.xhtml"), opts)
            .unwrap();
        zip.write_all(xhtml.as_bytes()).unwrap();
    }

    zip.finish().unwrap();
}

struct MockServer {
    url: String,
    count: Arc<AtomicUsize>,
    requests: Arc<Mutex<Vec<serde_json::Value>>>,
    stop: Arc<AtomicBool>,
    handle: Option<thread::JoinHandle<()>>,
}

impl MockServer {
    fn start(responses: Vec<String>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let addr = listener.local_addr().unwrap();
        let url = format!("http://{addr}/v1/chat/completions");
        let count = Arc::new(AtomicUsize::new(0));
        let requests = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));

        let count_c = Arc::clone(&count);
        let reqs_c = Arc::clone(&requests);
        let stop_c = Arc::clone(&stop);

        let handle = thread::spawn(move || {
            let mut idx = 0usize;
            while !stop_c.load(Ordering::SeqCst) && idx < responses.len() {
                match listener.accept() {
                    Ok((mut stream, _)) => {
                        stream.set_nonblocking(false).unwrap();
                        count_c.fetch_add(1, Ordering::SeqCst);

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
                        let mut body_buf = vec![0u8; content_length];
                        if content_length > 0 {
                            reader.read_exact(&mut body_buf).unwrap();
                        }
                        let req_json: serde_json::Value =
                            serde_json::from_slice(&body_buf).unwrap_or(serde_json::Value::Null);
                        reqs_c.lock().unwrap().push(req_json);

                        let body = serde_json::json!({
                            "choices": [{
                                "message": {
                                    "content": responses[idx]
                                }
                            }]
                        })
                        .to_string();
                        idx += 1;

                        let http_resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                            body.len(),
                            body
                        );
                        stream.write_all(http_resp.as_bytes()).unwrap();
                        stream.flush().unwrap();
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(std::time::Duration::from_millis(10));
                    }
                    Err(_) => break,
                }
            }
        });

        Self {
            url,
            count,
            requests,
            stop,
            handle: Some(handle),
        }
    }

    fn shutdown(mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

impl Drop for MockServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

fn bin_path() -> &'static str {
    env!("CARGO_BIN_EXE_casebook-core")
}

fn run_cli(args: &[&str]) -> (bool, Vec<serde_json::Value>, String) {
    let out = Command::new(bin_path()).args(args).output().unwrap();
    let stdout = String::from_utf8_lossy(&out.stdout).to_string();
    let stderr = String::from_utf8_lossy(&out.stderr).to_string();
    let events: Vec<serde_json::Value> = stdout
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|l| {
            serde_json::from_str(l)
                .unwrap_or_else(|e| panic!("invalid JSONL line '{l}': {e}\nstderr: {stderr}"))
        })
        .collect();
    (out.status.success(), events, stderr)
}

#[test]
fn test_cli_inspect_create_scope_and_locate() {
    let dir = temp_dir("inspect_scope_locate");
    let epub_path = dir.join("book.epub");
    let db_path = dir.join("casebook.sqlite");
    let anchor_path = dir.join("anchor.txt");

    let ch1_body = "夜雨连绵，林晚推开书房木门。桌上放着一封没有署名的信封，信封边缘沾着暗红蜡痕。";
    let ch2_body = "次日清晨，周管家敲响二楼走廊尽头的门。";
    write_epub(&epub_path, &[("第一章", ch1_body), ("第二章", ch2_body)]);

    let (ok, events, stderr) = run_cli(&[
        "inspect",
        "--epub",
        epub_path.to_str().unwrap(),
        "--db",
        db_path.to_str().unwrap(),
    ]);
    assert!(ok, "inspect failed: {stderr}");
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["event"], "inspect");
    assert!(!events[0]["epub_hash"].as_str().unwrap().is_empty());
    let chapters = events[0]["chapters"].as_array().unwrap();
    assert_eq!(chapters.len(), 2);
    assert_eq!(chapters[0]["chapter_idx"], 1);
    assert_eq!(chapters[0]["title"], "第一章");
    assert_eq!(chapters[1]["chapter_idx"], 2);

    let (ok, events, stderr) = run_cli(&[
        "create-scope",
        "--db",
        db_path.to_str().unwrap(),
        "--label",
        "第一卷",
        "--start",
        "1",
        "--end",
        "2",
    ]);
    assert!(ok, "create-scope failed: {stderr}");
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["event"], "scope_created");
    let scope_id = events[0]["scope_id"].as_i64().unwrap();
    assert_eq!(scope_id, 1);

    let db = Database::open(&db_path).unwrap();
    let scope = db.get_scope(scope_id).unwrap().unwrap();
    assert_eq!(scope.label, "第一卷");
    assert_eq!(scope.start_chapter_idx, 1);
    assert_eq!(scope.end_chapter_idx, Some(2));
    assert_eq!(
        db.get_scope_chapter_state(scope_id, 1).unwrap().status,
        "pending"
    );
    assert_eq!(
        db.get_scope_chapter_state(scope_id, 2).unwrap().status,
        "pending"
    );

    let anchor = "桌上放着一封没有署名的信封";
    std::fs::write(&anchor_path, anchor).unwrap();
    let (ok, events, stderr) = run_cli(&[
        "locate",
        "--epub",
        epub_path.to_str().unwrap(),
        "--db",
        db_path.to_str().unwrap(),
        "--chapter",
        "1",
        "--anchor-file",
        anchor_path.to_str().unwrap(),
        "--chapter-pct",
        "0.6",
    ]);
    assert!(ok, "locate failed: {stderr}");
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["event"], "locate");
    assert_eq!(events[0]["matched"], true);
    let pos = events[0]["pos"].as_i64().unwrap();
    let ch1 = db.get_chapter(1).unwrap().unwrap();
    let expected_end = ch1_body.find(anchor).unwrap() + anchor.len();
    let expected_chars = ch1_body[..expected_end].chars().count() as i64;
    assert_eq!(pos, ch1.start_pos + expected_chars);

    let (ok, events, stderr) = run_cli(&[
        "delete-scope",
        "--db",
        db_path.to_str().unwrap(),
        "--scope",
        &scope_id.to_string(),
    ]);
    assert!(ok, "delete-scope failed: {stderr}");
    assert_eq!(events[0]["event"], "scope_deleted");
    assert_eq!(events[0]["scope_id"], scope_id);
    assert!(db.get_scope(scope_id).unwrap().is_none());

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_partial_incremental_append_then_full_chapter_replaces_partial() {
    let dir = temp_dir("partial_then_full");
    let epub_path = dir.join("book.epub");
    let db_path = dir.join("casebook.sqlite");
    let cfg_path = dir.join("casebook.json");

    let part_a_head = "【第一段开头】暴雨夜，林晚独自提着风灯走进老宅门厅。";
    let part_a = format!(
        "{part_a_head}{}",
        "风声吹动木窗，墙上挂钟发出沉闷的滴答声。".repeat(15)
    );
    let part_b = format!(
        "【第二段中段】周管家匆匆端着铜烛台走下旋转楼梯。{}",
        "走廊尽头的油画阴影里似乎藏着一把旧钥匙。".repeat(15)
    );
    let part_c = format!(
        "【第三段结尾】林晚捡起地上的银质袖扣。{}",
        "时钟敲响午夜十二下，众人齐聚客厅等待天明。".repeat(15)
    );
    let ch1_body = format!("{part_a}{part_b}{part_c}");
    write_epub(&epub_path, &[("第一章", &ch1_body)]);

    let mid_chars = part_a.chars().count();
    let later_chars = mid_chars + part_b.chars().count();

    let resp1 = serde_json::json!({
        "new_entities": [{
            "temp_id": "T1",
            "name": "林晚",
            "aliases": [],
            "importance": "major",
            "identity": "提灯进宅的侦探",
            "status": "alive",
            "quote": "林晚独自提着风灯走进老宅门厅"
        }],
        "alias_reveals": [],
        "identity_updates": [],
        "events": [{
            "summary": "林晚进入老宅门厅",
            "participants": ["T1"],
            "quote": "林晚独自提着风灯走进老宅门厅"
        }],
        "testimonies": [],
        "merges": []
    })
    .to_string();

    let resp2 = serde_json::json!({
        "new_entities": [{
            "temp_id": "T1",
            "name": "周管家",
            "aliases": [],
            "importance": "supporting",
            "identity": "老宅管家",
            "status": "alive",
            "quote": "周管家匆匆端着铜烛台走下旋转楼梯"
        }],
        "alias_reveals": [],
        "identity_updates": [],
        "events": [{
            "summary": "周管家端着烛台下楼",
            "participants": ["T1"],
            "quote": "周管家匆匆端着铜烛台走下旋转楼梯"
        }],
        "testimonies": [],
        "merges": []
    })
    .to_string();

    let resp3 = serde_json::json!({
        "new_entities": [
            {
                "temp_id": "T1",
                "name": "林晚",
                "aliases": [],
                "importance": "major",
                "identity": "查案侦探",
                "status": "alive",
                "quote": "林晚捡起地上的银质袖扣"
            },
            {
                "temp_id": "T2",
                "name": "周管家",
                "aliases": [],
                "importance": "supporting",
                "identity": "老宅管家",
                "status": "alive",
                "quote": "周管家匆匆端着铜烛台走下旋转楼梯"
            }
        ],
        "alias_reveals": [],
        "identity_updates": [],
        "events": [{
            "summary": "林晚在客厅捡起银质袖扣",
            "participants": ["T1", "T2"],
            "quote": "林晚捡起地上的银质袖扣"
        }],
        "testimonies": [],
        "merges": []
    })
    .to_string();

    let srv = MockServer::start(vec![resp1, resp2, resp3]);
    std::fs::write(
        &cfg_path,
        serde_json::json!({
            "api_key": "sk-test",
            "base_url": srv.url,
            "model": "deepseek-chat"
        })
        .to_string(),
    )
    .unwrap();

    let (ok, _, stderr) = run_cli(&[
        "inspect",
        "--epub",
        epub_path.to_str().unwrap(),
        "--db",
        db_path.to_str().unwrap(),
    ]);
    assert!(ok, "inspect failed: {stderr}");
    let (ok, _, stderr) = run_cli(&[
        "create-scope",
        "--db",
        db_path.to_str().unwrap(),
        "--label",
        "全书",
        "--start",
        "1",
    ]);
    assert!(ok, "create-scope failed: {stderr}");

    let db = Database::open(&db_path).unwrap();
    let ch1 = db.get_chapter(1).unwrap().unwrap();
    let mid_pos = ch1.start_pos + mid_chars as i64;
    let later_pos = ch1.start_pos + later_chars as i64;

    // 1) First partial at mid
    let (ok, events, stderr) = run_cli(&[
        "analyze-partial",
        "--epub",
        epub_path.to_str().unwrap(),
        "--db",
        db_path.to_str().unwrap(),
        "--config",
        cfg_path.to_str().unwrap(),
        "--scope",
        "1",
        "--chapter",
        "1",
        "--cutoff-pos",
        &mid_pos.to_string(),
    ]);
    assert!(ok, "analyze-partial 1 failed: {stderr}");
    assert!(events.iter().any(|e| e["event"] == "done"));
    assert_eq!(srv.count.load(Ordering::SeqCst), 1);

    {
        let reqs = srv.requests.lock().unwrap();
        let prompt1 = reqs[0]["messages"][1]["content"].as_str().unwrap();
        assert!(prompt1.contains(part_a_head));
        assert!(!prompt1.contains("【第二段中段】"));
        assert!(!prompt1.contains("【第三段结尾】"));
    }

    let st1 = db.get_scope_chapter_state(1, 1).unwrap();
    assert_eq!(st1.status, "partial");
    assert_eq!(st1.indexed_up_to_pos, mid_pos);

    // 2) Second partial at later
    let (ok, events, stderr) = run_cli(&[
        "analyze-partial",
        "--epub",
        epub_path.to_str().unwrap(),
        "--db",
        db_path.to_str().unwrap(),
        "--config",
        cfg_path.to_str().unwrap(),
        "--scope",
        "1",
        "--chapter",
        "1",
        "--cutoff-pos",
        &later_pos.to_string(),
    ]);
    assert!(ok, "analyze-partial 2 failed: {stderr}");
    assert!(events.iter().any(|e| e["event"] == "done"));
    assert_eq!(srv.count.load(Ordering::SeqCst), 2);

    {
        let reqs = srv.requests.lock().unwrap();
        let prompt2 = reqs[1]["messages"][1]["content"].as_str().unwrap();
        assert!(prompt2.contains("[E1] 林晚"));
        assert!(
            !prompt2.contains(part_a_head),
            "incremental slice should start at mid-200 and omit head"
        );
        assert!(prompt2.contains("【第二段中段】"));
        assert!(!prompt2.contains("【第三段结尾】"));
    }

    let st2 = db.get_scope_chapter_state(1, 1).unwrap();
    assert_eq!(st2.status, "partial");
    assert_eq!(st2.indexed_up_to_pos, later_pos);

    // 3) Full chapter sync replaces all is_partial = 1 with is_partial = 0
    let (ok, events, stderr) = run_cli(&[
        "sync-chapters",
        "--epub",
        epub_path.to_str().unwrap(),
        "--db",
        db_path.to_str().unwrap(),
        "--config",
        cfg_path.to_str().unwrap(),
        "--scope",
        "1",
        "--from",
        "1",
        "--to",
        "1",
    ]);
    assert!(ok, "sync-chapters failed: {stderr}");
    assert!(events
        .iter()
        .any(|e| e["event"] == "progress" && e["chapter_idx"] == 1));
    assert!(events
        .iter()
        .any(|e| e["event"] == "done" && e["processed"] == 1));

    let st3 = db.get_scope_chapter_state(1, 1).unwrap();
    assert_eq!(st3.status, "complete");
    assert_eq!(st3.indexed_up_to_pos, ch1.end_pos);

    let conn = rusqlite::Connection::open(&db_path).unwrap();
    let partial_ent: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM entities WHERE scope_id = 1 AND is_partial = 1",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let complete_ent: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM entities WHERE scope_id = 1 AND is_partial = 0",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let partial_ev: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM events WHERE scope_id = 1 AND is_partial = 1",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let complete_ev: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM events WHERE scope_id = 1 AND is_partial = 0",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(partial_ent, 0);
    assert_eq!(complete_ent, 2);
    assert_eq!(partial_ev, 0);
    assert_eq!(complete_ev, 1);

    srv.shutdown();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_partial_text_file_fallback_never_reads_epub_remainder() {
    let dir = temp_dir("text_file_fallback");
    let epub_path = dir.join("book.epub");
    let db_path = dir.join("casebook.sqlite");
    let cfg_path = dir.join("casebook.json");
    let txt_path = dir.join("partial.txt");

    let head_marker = "【最早百字前段】夜色沉沉，书房壁炉余烬微红。";
    let first_300_pad = "案桌上摆着旧怀表与墨水瓶。".repeat(30);
    let prefix_300: String = format!("{head_marker}{first_300_pad}")
        .chars()
        .take(300)
        .collect();
    assert_eq!(prefix_300.chars().count(), 300);

    let tail_new = format!(
        "【增量新尾巴】门外传来急促的脚步声。{}",
        "雨点打湿了窗台。".repeat(40)
    );
    let prefix_600: String = format!("{prefix_300}{tail_new}").chars().take(600).collect();
    assert_eq!(prefix_600.chars().count(), 600);

    let spoiler_rest = format!(
        "{}真凶是张三，他早就换掉了钥匙。{}",
        "后文长段叙事。".repeat(160),
        "大结局真相大白。".repeat(60)
    );
    let full_ch1 = format!("{prefix_600}{spoiler_rest}");
    assert!(full_ch1.chars().count() >= 2000);
    write_epub(&epub_path, &[("第一章", &full_ch1)]);

    let ok_empty = r#"{"new_entities":[],"alias_reveals":[],"identity_updates":[],"events":[],"testimonies":[],"merges":[]}"#.to_string();
    let srv = MockServer::start(vec![ok_empty.clone(), ok_empty]);
    std::fs::write(
        &cfg_path,
        serde_json::json!({
            "api_key": "sk-test",
            "base_url": srv.url,
            "model": "deepseek-chat"
        })
        .to_string(),
    )
    .unwrap();

    let (ok, _, stderr) = run_cli(&[
        "inspect",
        "--epub",
        epub_path.to_str().unwrap(),
        "--db",
        db_path.to_str().unwrap(),
    ]);
    assert!(ok, "inspect failed: {stderr}");
    let (ok, _, stderr) = run_cli(&[
        "create-scope",
        "--db",
        db_path.to_str().unwrap(),
        "--label",
        "测试",
        "--start",
        "1",
    ]);
    assert!(ok, "create-scope failed: {stderr}");

    // Run 1: 300 chars text-file
    std::fs::write(&txt_path, &prefix_300).unwrap();
    let (ok, events, stderr) = run_cli(&[
        "analyze-partial",
        "--epub",
        epub_path.to_str().unwrap(),
        "--db",
        db_path.to_str().unwrap(),
        "--config",
        cfg_path.to_str().unwrap(),
        "--scope",
        "1",
        "--chapter",
        "1",
        "--text-file",
        txt_path.to_str().unwrap(),
    ]);
    assert!(ok, "text-file run 1 failed: {stderr}");
    assert!(events.iter().any(|e| e["event"] == "done"));
    assert_eq!(srv.count.load(Ordering::SeqCst), 1);

    {
        let reqs = srv.requests.lock().unwrap();
        let prompt1 = reqs[0]["messages"][1]["content"].as_str().unwrap();
        assert!(prompt1.contains(head_marker));
        assert!(
            !prompt1.contains("真凶是张三"),
            "must NEVER read or send EPUB chapter remainder!"
        );
    }

    let db = Database::open(&db_path).unwrap();
    assert_eq!(
        db.get_scope_chapter_state(1, 1).unwrap().partial_text_len,
        300
    );

    // Run 2: 600 chars with identical 300-char prefix -> sends incremental tail, never EPUB remainder
    std::fs::write(&txt_path, &prefix_600).unwrap();
    let (ok, events, stderr) = run_cli(&[
        "analyze-partial",
        "--epub",
        epub_path.to_str().unwrap(),
        "--db",
        db_path.to_str().unwrap(),
        "--config",
        cfg_path.to_str().unwrap(),
        "--scope",
        "1",
        "--chapter",
        "1",
        "--text-file",
        txt_path.to_str().unwrap(),
    ]);
    assert!(ok, "text-file run 2 failed: {stderr}");
    assert!(events.iter().any(|e| e["event"] == "done"));
    assert_eq!(srv.count.load(Ordering::SeqCst), 2);

    {
        let reqs = srv.requests.lock().unwrap();
        let prompt2 = reqs[1]["messages"][1]["content"].as_str().unwrap();
        assert!(
            !prompt2.contains(head_marker),
            "incremental text-file slice should omit early prefix [0..100]"
        );
        assert!(prompt2.contains("【增量新尾巴】"));
        assert!(!prompt2.contains("真凶是张三"));
    }

    assert_eq!(
        db.get_scope_chapter_state(1, 1).unwrap().partial_text_len,
        600
    );

    srv.shutdown();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_sync_chapters_skips_invalid_refs_and_stops_cleanly_on_cancel() {
    let dir = temp_dir("invalid_refs_and_cancel");
    let epub_path = dir.join("book.epub");
    let db_path = dir.join("casebook.sqlite");
    let cfg_path = dir.join("casebook.json");

    let ch1_body = "林晚翻开旧账本，陈医生站在门口说道：当晚十点我确实在诊所。";
    let ch2_body = "第二章正文内容，等待处理。";
    let ch3_body = "第三章正文内容，等待处理。";
    write_epub(
        &epub_path,
        &[("第一章", ch1_body), ("第二章", ch2_body), ("第三章", ch3_body)],
    );

    let ch1_resp = serde_json::json!({
        "new_entities": [{
            "temp_id": "T1",
            "name": "林晚",
            "aliases": [],
            "importance": "major",
            "identity": "侦探",
            "status": "alive",
            "quote": "林晚翻开旧账本"
        }],
        "alias_reveals": [
            { "entity_id": "E999", "alias": "幽灵", "quote": "林晚翻开旧账本" }
        ],
        "identity_updates": [
            { "entity_id": "E999", "identity": "幽灵身份", "status": "unknown", "quote": "林晚翻开旧账本" }
        ],
        "events": [{
            "summary": "林晚翻开旧账本",
            "participants": ["T1", "E999"],
            "quote": "林晚翻开旧账本"
        }],
        "testimonies": [
            {
                "speaker": "T1",
                "topic": "账本线索",
                "subjects": ["E999"],
                "claim": "账本记录有涂改",
                "quote": "林晚翻开旧账本"
            },
            {
                "speaker": "E999",
                "topic": "无效发言人",
                "subjects": ["T1"],
                "claim": "这条应当被跳过",
                "quote": "当晚十点我确实在诊所"
            }
        ],
        "merges": [
            { "from_entity_id": "E999", "to_entity_id": "T1", "reason": "无效归并", "quote": "林晚翻开旧账本" }
        ]
    })
    .to_string();

    let ch2_resp = r#"{"new_entities":[],"alias_reveals":[],"identity_updates":[],"events":[],"testimonies":[],"merges":[]}"#.to_string();
    let srv = MockServer::start(vec![ch1_resp, ch2_resp]);

    let cfg = ApiConfig {
        api_key: "sk-test".to_string(),
        base_url: srv.url.clone(),
        model: "deepseek-chat".to_string(),
        auto_sync_max_chapters: Some(2),
    };
    std::fs::write(&cfg_path, serde_json::to_string(&cfg).unwrap()).unwrap();

    let book = parse_epub(&epub_path).unwrap();
    let mut db = Database::open(&db_path).unwrap();
    let records: Vec<_> = book
        .chapters
        .iter()
        .map(|c| casebook_core::db::ChapterRecord {
            chapter_idx: c.chapter_idx,
            title: c.title.clone(),
            start_pos: c.start_pos,
            end_pos: c.end_pos,
            char_count: c.char_count,
        })
        .collect();
    db.upsert_chapters(&records).unwrap();
    let scope_id = db.create_scope("全书", 1, Some(3)).unwrap();

    let cancel = AtomicBool::new(false);
    let mut emitted = Vec::new();
    let res = sync_chapters(
        &book,
        &mut db,
        &cfg,
        scope_id,
        1,
        3,
        &cancel,
        |ev| {
            emitted.push(ev.clone());
            if ev["event"] == "progress" && ev["chapter_idx"] == 1 {
                cancel.store(true, Ordering::SeqCst);
            }
        },
    );

    assert!(
        matches!(res, Err(PipelineError::Cancelled { .. })),
        "expected Cancelled after chapter 1, got {res:?}"
    );
    assert_eq!(
        srv.count.load(Ordering::SeqCst),
        1,
        "should stop cleanly before requesting chapter 2"
    );

    assert_eq!(
        db.get_scope_chapter_state(scope_id, 1).unwrap().status,
        "complete"
    );
    assert_eq!(
        db.get_scope_chapter_state(scope_id, 2).unwrap().status,
        "pending"
    );
    assert_eq!(
        db.get_scope_chapter_state(scope_id, 3).unwrap().status,
        "pending"
    );

    let conn = rusqlite::Connection::open(&db_path).unwrap();
    let ent_count: i64 = conn
        .query_row("SELECT COUNT(*) FROM entities", [], |r| r.get(0))
        .unwrap();
    let ev_count: i64 = conn
        .query_row("SELECT COUNT(*) FROM events", [], |r| r.get(0))
        .unwrap();
    let ep_count: i64 = conn
        .query_row("SELECT COUNT(*) FROM event_participants", [], |r| r.get(0))
        .unwrap();
    let test_count: i64 = conn
        .query_row("SELECT COUNT(*) FROM testimonies", [], |r| r.get(0))
        .unwrap();
    let ts_count: i64 = conn
        .query_row("SELECT COUNT(*) FROM testimony_subjects", [], |r| r.get(0))
        .unwrap();
    let merge_count: i64 = conn
        .query_row("SELECT COUNT(*) FROM entity_merges", [], |r| r.get(0))
        .unwrap();

    assert_eq!(ent_count, 1);
    assert_eq!(ev_count, 1);
    assert_eq!(ep_count, 1);
    assert_eq!(test_count, 1);
    assert_eq!(ts_count, 0);
    assert_eq!(merge_count, 0);

    srv.shutdown();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_cli_test_api_ok_and_error() {
    let dir = temp_dir("test_api");
    let cfg_ok = dir.join("ok.json");
    let cfg_bad = dir.join("bad.json");

    let srv = MockServer::start(vec!["ok".to_string()]);
    std::fs::write(
        &cfg_ok,
        serde_json::json!({
            "api_key": "sk-ok",
            "base_url": srv.url,
            "model": "deepseek-chat"
        })
        .to_string(),
    )
    .unwrap();

    let (ok, events, stderr) = run_cli(&["test-api", "--config", cfg_ok.to_str().unwrap()]);
    assert!(ok, "test-api ok failed: {stderr}");
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["event"], "ok");

    std::fs::write(
        &cfg_bad,
        serde_json::json!({
            "api_key": "",
            "base_url": srv.url,
            "model": "deepseek-chat"
        })
        .to_string(),
    )
    .unwrap();

    let (ok_bad, events_bad, _) = run_cli(&["test-api", "--config", cfg_bad.to_str().unwrap()]);
    assert!(!ok_bad, "empty api_key should return non-zero exit code");
    assert_eq!(events_bad.len(), 1);
    assert_eq!(events_bad[0]["event"], "error");
    assert_eq!(events_bad[0]["code"], "auth");

    srv.shutdown();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_cli_locate_does_not_open_or_create_db() {
    let dir = temp_dir("locate_no_db_open");
    let epub_path = dir.join("book.epub");
    let missing_db = dir.join("never_created_subdir").join("casebook.sqlite");
    let anchor_path = dir.join("anchor.txt");

    let ch1_body = "夜雨连绵，林晚推开书房木门。桌上放着一封没有署名的信封。";
    write_epub(&epub_path, &[("第一章", ch1_body)]);
    std::fs::write(&anchor_path, "桌上放着一封没有署名的信封").unwrap();

    let (ok, events, stderr) = run_cli(&[
        "locate",
        "--epub",
        epub_path.to_str().unwrap(),
        "--db",
        missing_db.to_str().unwrap(),
        "--chapter",
        "1",
        "--anchor-file",
        anchor_path.to_str().unwrap(),
        "--chapter-pct",
        "0.5",
    ]);
    assert!(ok, "locate failed: {stderr}");
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["event"], "locate");
    assert_eq!(events[0]["matched"], true);
    assert!(
        !missing_db.exists() && !missing_db.parent().unwrap().exists(),
        "locate must NOT open or create SQLite db or parent dir"
    );

    let _ = std::fs::remove_dir_all(&dir);
}
