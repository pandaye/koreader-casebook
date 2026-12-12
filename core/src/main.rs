use std::io::{self, Write};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use clap::{Parser, Subcommand};

use casebook_core::db::Database;
use casebook_core::epub::parse_epub;
use casebook_core::llm::{test_connection, ApiConfig};
use casebook_core::pipeline::{
    analyze_partial, create_scope, delete_scope, inspect, locate, sync_chapters, PartialSource,
    PipelineError, Result,
};

#[derive(Parser)]
#[command(name = "casebook-core", version)]
struct Cli {
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// 解析 EPUB 目录与全局坐标并写入 SQLite chapters 表
    Inspect {
        #[arg(long)]
        epub: PathBuf,
        #[arg(long)]
        db: PathBuf,
    },
    /// 创建阅读范围 Scope
    CreateScope {
        #[arg(long)]
        db: PathBuf,
        #[arg(long)]
        label: String,
        #[arg(long)]
        start: i64,
        #[arg(long)]
        end: Option<i64>,
    },
    /// 删除指定 Scope 及其所有关联数据
    DeleteScope {
        #[arg(long)]
        db: PathBuf,
        #[arg(long)]
        scope: i64,
    },
    /// 定位当前页锚点在章节中的精确坐标
    Locate {
        #[arg(long)]
        epub: PathBuf,
        #[arg(long)]
        db: PathBuf,
        #[arg(long)]
        chapter: i64,
        #[arg(long)]
        anchor_file: PathBuf,
        #[arg(long)]
        chapter_pct: f64,
    },
    /// 顺序同步指定范围内的完整章节
    SyncChapters {
        #[arg(long)]
        epub: PathBuf,
        #[arg(long)]
        db: PathBuf,
        #[arg(long)]
        config: PathBuf,
        #[arg(long)]
        scope: i64,
        #[arg(long)]
        from: i64,
        #[arg(long)]
        to: i64,
    },
    /// 增量分析当前章节已读部分
    AnalyzePartial {
        #[arg(long)]
        epub: Option<PathBuf>,
        #[arg(long)]
        db: PathBuf,
        #[arg(long)]
        config: PathBuf,
        #[arg(long)]
        scope: i64,
        #[arg(long)]
        chapter: i64,
        #[arg(long, conflicts_with = "text_file")]
        cutoff_pos: Option<i64>,
        #[arg(long, conflicts_with = "cutoff_pos")]
        text_file: Option<PathBuf>,
    },
    /// 测试 LLM API 鉴权与连通性
    TestApi {
        #[arg(long)]
        config: PathBuf,
    },
}

fn emit_jsonl(val: &serde_json::Value) {
    let stdout = io::stdout();
    let mut out = stdout.lock();
    if let Ok(line) = serde_json::to_string(val) {
        let _ = writeln!(out, "{line}");
        let _ = out.flush();
    }
}

fn run(cli: Cli, cancel: &AtomicBool) -> Result<()> {
    match cli.command {
        Commands::Inspect { epub, db } => {
            let db = Database::open(&db)?;
            let res = inspect(&epub, &db)?;
            emit_jsonl(&serde_json::json!({
                "event": "inspect",
                "epub_hash": res.epub_hash,
                "chapters": res.chapters,
            }));
        }
        Commands::CreateScope {
            db,
            label,
            start,
            end,
        } => {
            let db = Database::open(&db)?;
            let scope_id = create_scope(&db, &label, start, end)?;
            emit_jsonl(&serde_json::json!({
                "event": "scope_created",
                "scope_id": scope_id,
            }));
        }
        Commands::DeleteScope { db, scope } => {
            let db = Database::open(&db)?;
            delete_scope(&db, scope)?;
            emit_jsonl(&serde_json::json!({
                "event": "scope_deleted",
                "scope_id": scope,
            }));
        }
        Commands::Locate {
            epub,
            db: _db,
            chapter,
            anchor_file,
            chapter_pct,
        } => {
            let book = parse_epub(&epub)?;
            let (pos, matched) = locate(&book, chapter, &anchor_file, chapter_pct)?;
            emit_jsonl(&serde_json::json!({
                "event": "locate",
                "pos": pos,
                "matched": matched,
            }));
        }
        Commands::SyncChapters {
            epub,
            db,
            config,
            scope,
            from,
            to,
        } => {
            let cfg = ApiConfig::load(&config)?;
            let mut db = Database::open(&db)?;
            let book = parse_epub(&epub)?;
            sync_chapters(&book, &mut db, &cfg, scope, from, to, cancel, emit_jsonl)?;
        }
        Commands::AnalyzePartial {
            epub,
            db,
            config,
            scope,
            chapter,
            cutoff_pos,
            text_file,
        } => {
            let cfg = ApiConfig::load(&config)?;
            let mut db = Database::open(&db)?;
            match (cutoff_pos, text_file) {
                (Some(cutoff), None) => {
                    let epub_path = epub.ok_or_else(|| {
                        PipelineError::InvalidArgs(
                            "--epub is required when using --cutoff-pos".to_string(),
                        )
                    })?;
                    let book = parse_epub(&epub_path)?;
                    analyze_partial(
                        &mut db,
                        &cfg,
                        scope,
                        chapter,
                        PartialSource::CutoffPos {
                            book: &book,
                            cutoff_pos: cutoff,
                        },
                        cancel,
                        emit_jsonl,
                    )?;
                }
                (None, Some(txt)) => {
                    // 兜底路径绝不打开或读取 EPUB，杜绝越界剧透
                    analyze_partial(
                        &mut db,
                        &cfg,
                        scope,
                        chapter,
                        PartialSource::TextFile { text_path: &txt },
                        cancel,
                        emit_jsonl,
                    )?;
                }
                _ => {
                    return Err(PipelineError::InvalidArgs(
                        "exactly one of --cutoff-pos or --text-file is required".to_string(),
                    ));
                }
            }
        }
        Commands::TestApi { config } => {
            let cfg = ApiConfig::load(&config)?;
            test_connection(&cfg)?;
            emit_jsonl(&serde_json::json!({ "event": "ok" }));
        }
    }
    Ok(())
}

fn main() {
    let cli = Cli::parse();

    let cancel = Arc::new(AtomicBool::new(false));
    let cancel_flag = Arc::clone(&cancel);
    if let Err(err) = ctrlc::set_handler(move || {
        cancel_flag.store(true, Ordering::SeqCst);
    }) {
        eprintln!("[casebook-core] warning: failed to install signal handler: {err}");
    }

    if let Err(err) = run(cli, &cancel) {
        emit_jsonl(&err.to_error_json());
        std::process::exit(1);
    }
}
