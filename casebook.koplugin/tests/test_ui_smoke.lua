-- Smoke tests for dossier_ui.lua and main.lua UI coordination methods.
-- Compatible with both LuaJIT 2.1 (Lua 5.1) and Lua 5.4.

local mock_sq3 = require("mock_sq3")
local mock_kr = require("mock_koreader")

package.preload["lua-ljsqlite3"] = function()
    return mock_sq3
end

local SCHEMA_SQL = [[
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
]]

local temp_seq = 0
local function with_temp_env(fn)
    temp_seq = temp_seq + 1
    local dir = string.format("/tmp/cb_t7_%d_%d", os.time(), temp_seq)
    os.execute('mkdir -p "' .. dir .. '/plugin/bin" "' .. dir .. '/settings" "' .. dir .. '/book.sdr"')

    mock_kr.install({ settings_dir = dir .. "/settings" })
    package.loaded["runner"] = nil
    package.loaded["pin_widget"] = nil
    package.loaded["main"] = nil
    package.loaded["dossier_ui"] = nil
    package.loaded["store"] = nil
    package.loaded["config"] = nil

    local ok, err = pcall(fn, dir)
    os.execute('rm -rf "' .. dir .. '"')
    if not ok then
        error(err, 0)
    end
end

local function write_file(path, content)
    local f, err = io.open(path, "w")
    assert_not_nil(f, "open write failed: " .. tostring(err))
    f:write(content)
    f:close()
end

local function make_toc(num_chapters, pages_per_chapter)
    local toc = {}
    local pages = {}
    local ppc = pages_per_chapter or 10
    for c = 1, num_chapters do
        local start_page = (c - 1) * ppc + 1
        toc[#toc + 1] = {
            page = start_page,
            title = "第" .. tostring(c) .. "章",
            depth = 1,
            chapter_idx = c,
            xpointer = string.format("xp_page_%d", start_page),
        }
        for p = start_page, start_page + ppc - 1 do
            pages[p] = c
        end
    end
    return toc, pages
end

local function collect_rendered_texts(widget, out)
    out = out or {}
    if type(widget) ~= "table" then
        return out
    end
    if type(widget.text) == "string" and widget.text ~= "" then
        out[#out + 1] = widget.text
    end
    for i = 1, #widget do
        collect_rendered_texts(widget[i], out)
    end
    return out
end

local function has_text_matching(widget, needle)
    local list = collect_rendered_texts(widget)
    for _, t in ipairs(list) do
        if t:find(needle, 1, true) then
            return true
        end
    end
    return false
end

-- ============================================================================
-- Test 1: Dossier tabs render, entity detail 3-sections, search anti-spoiler, Pin minimize
-- ============================================================================
test("test_dossier_tabs_render_and_pin_minimizes", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local DossierUI = require("dossier_ui")

        local plugin_dir = dir .. "/plugin"
        local bin_path = plugin_dir .. "/bin/casebook-core"
        write_file(bin_path, [[#!/bin/sh
if [ "$1" = "--version" ]; then
    echo "casebook-core 0.1.0"
    exit 0
fi
if [ "$1" = "locate" ]; then
    echo '{"event":"locate","pos":10000500,"matched":true}'
    exit 0
fi
exit 1
]])
        os.execute('chmod 755 "' .. bin_path .. '"')

        local epub = dir .. "/mystery.epub"
        local sdr = dir .. "/book.sdr"
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"

        local conn = mock_sq3.open(db_path, "rwc")
        conn:exec(SCHEMA_SQL)
        conn:exec([[
            INSERT INTO chapters (chapter_idx, title, start_pos, end_pos, char_count) VALUES
                (1, '第1章 雨夜来客', 0, 2000, 2000),
                (2, '第2章 书房迷局', 10000000, 10002000, 2000),
                (3, '第3章 真相大白', 20000000, 20002000, 2000);
            INSERT INTO scopes (id, label, start_chapter_idx, end_chapter_idx, created_at) VALUES
                (1, '庄园疑案', 1, 3, 1000);
            INSERT INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) VALUES
                (1, 1, 'complete', 2000, 0),
                (1, 2, 'partial', 10000500, 0);
            INSERT INTO entities (id, scope_id, code, canonical_name, importance, first_seen_pos, chapter_idx, is_partial) VALUES
                (1, 1, 'E1', '林晚', 'major', 100, 1, 0),
                (2, 1, 'E2', '周管家', 'supporting', 200, 1, 0),
                (3, 1, 'E3', '黑影', 'supporting', 300, 1, 0),
                (4, 1, 'E4', '幕后真凶', 'major', 10001800, 2, 0);
            INSERT INTO entity_aliases (id, scope_id, entity_id, alias, unlock_pos, chapter_idx, is_partial) VALUES
                (1, 1, 1, '林法医', 150, 1, 0),
                (2, 1, 2, '老周', 250, 1, 0),
                (3, 1, 2, '终极白手套', 10001800, 2, 0);
            INSERT INTO entity_identities (id, scope_id, entity_id, unlock_pos, chapter_idx, identity_text, status, quote, is_partial) VALUES
                (1, 1, 1, 120, 1, '刑警队法医', 'alive', '林晚亮出法医证件', 0),
                (2, 1, 1, 10000300, 2, '受邀勘查庄园的顾问', 'alive', '受委托勘查庄园', 1),
                (3, 1, 1, 10001900, 2, '未来反转卧底', 'alive', '未来章节剧透', 0),
                (4, 1, 2, 220, 1, '老宅管家', 'alive', '周管家端茶过来', 0),
                (5, 1, 3, 320, 1, '夜行神秘人', 'unknown', '黑影翻过围墙', 0);
            INSERT INTO events (id, scope_id, unlock_pos, chapter_idx, summary, quote, is_partial) VALUES
                (1, 1, 400, 1, '林晚抵达庄园勘查书房', '林晚走进书房', 0),
                (2, 1, 10000400, 2, '林晚质询周管家书房钥匙去向', '林晚问周管家钥匙', 1),
                (3, 1, 10001900, 2, '未来凶手伏击事件', '剧透伏击', 0);
            INSERT INTO event_participants (event_id, entity_id) VALUES
                (1, 1),
                (2, 1),
                (2, 2),
                (3, 4);
            INSERT INTO testimonies (id, scope_id, unlock_pos, chapter_idx, speaker_entity_id, topic, claim, quote, is_partial) VALUES
                (1, 1, 500, 1, 1, '现场勘查', '门锁是从内部反锁的', '门从里面锁住', 0),
                (2, 1, 10000450, 2, 2, '钥匙去向', '钥匙昨晚交给林晚查验了', '我已交给林法医', 1),
                (3, 1, 10001950, 2, 4, '未来供词', '剧透供词内容', '剧透原句', 0);
            INSERT INTO testimony_subjects (testimony_id, entity_id) VALUES
                (1, 2),
                (2, 1),
                (3, 1);
            INSERT INTO entity_merges (id, scope_id, from_entity_id, to_entity_id, reveal_pos, chapter_idx, reason, is_partial) VALUES
                (1, 1, 3, 2, 10000480, 2, '黑影衣袖勾破处与周管家一致', 1),
                (2, 1, 4, 2, 20000500, 3, '未来马甲合并', 0);
        ]])
        conn:close()

        local toc, pages = make_toc(3, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 30,
            initial_page = 13, -- chapter 2, pos = 10000500
            page_texts = {
                ["xp_page_13..xp_page_14"] = "林晚追问周管家衣袖上的裂口。",
            },
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()
        plugin:openDossier({ auto_partial = false })

        local view = DossierUI.getActiveInstance()
        assert_not_nil(view, "DossierUI active instance should exist")
        assert_true(mock_kr.UIManager:isShown(view), "DossierUI must be shown via UIManager")
        local sz = view:getSize()
        assert_true(sz.w > 0 and sz.h > 0, "DossierUI getSize must be positive")
        view:paintTo(nil, 0, 0)

        -- 1. Entities tab: shows 林晚 & 周管家 (merged with 黑影 <= 10000500), never shows 幕后真凶 or future alias
        assert_eq(view.active_tab, "entities")
        assert_true(has_text_matching(view, "林晚"))
        assert_true(has_text_matching(view, "周管家"))
        assert_false(has_text_matching(view, "幕后真凶"), "must not leak future entity")
        assert_false(has_text_matching(view, "终极白手套"), "must not leak future alias")

        -- 2. Testimonies tab
        view:switchTab("testimonies")
        assert_eq(view.active_tab, "testimonies")
        view:paintTo(nil, 0, 0)
        assert_true(has_text_matching(view, "现场勘查"))
        assert_true(has_text_matching(view, "钥匙去向"))
        assert_false(has_text_matching(view, "未来供词"), "must not leak future testimony")

        -- 3. Events tab + chapter folding + clicking participant tag opens entity detail
        view:switchTab("events")
        assert_eq(view.active_tab, "events")
        assert_true(has_text_matching(view, "林晚抵达庄园勘查书房"))
        assert_true(has_text_matching(view, "林晚质询周管家书房钥匙去向"))
        assert_false(has_text_matching(view, "未来凶手伏击事件"), "must not leak future event")

        -- Collapse chapter 1 and verify chapter 1 event is hidden, chapter 2 event stays visible
        view:toggleChapterFold(1)
        assert_false(has_text_matching(view, "林晚抵达庄园勘查书房"), "collapsed chapter events must fold")
        assert_true(has_text_matching(view, "林晚质询周管家书房钥匙去向"))
        view:toggleChapterFold(1)
        assert_true(has_text_matching(view, "林晚抵达庄园勘查书房"))

        -- Open entity detail for 林晚 (id = 1): 3 sections + asc/desc sort + anti-spoiler
        view:openEntityDetail(1)
        assert_eq(view.detail_entity_id, 1)
        view:paintTo(nil, 0, 0)
        assert_true(has_text_matching(view, "已知身份"))
        assert_true(has_text_matching(view, "刑警队法医"))
        assert_true(has_text_matching(view, "受邀勘查庄园的顾问"))
        assert_false(has_text_matching(view, "未来反转卧底"), "detail must not leak future identity")
        assert_true(has_text_matching(view, "已做过的事件"))
        assert_true(has_text_matching(view, "相关证词"))
        assert_true(has_text_matching(view, "本人陈述"))
        assert_true(has_text_matching(view, "他人提及"))
        assert_false(has_text_matching(view, "剧透供词内容"), "detail must not leak future testimony")

        -- Toggle event chronological sort order
        assert_false(view._events_desc)
        view:toggleDetailEventSort()
        assert_true(view._events_desc)
        assert_true(has_text_matching(view, "倒序"))

        -- Return to list & run search (including future keyword -> 0 matches)
        view:closeEntityDetail()
        assert_nil(view.detail_entity_id)
        view:applySearch("剧透")
        assert_eq(#view.search_results.entities, 0)
        assert_eq(#view.search_results.events, 0)
        assert_eq(#view.search_results.testimonies, 0)
        view:applySearch("钥匙")
        assert_eq(#view.search_results.events, 1)
        assert_eq(#view.search_results.testimonies, 1)
        view:clearSearch()

        -- Click Pin 放一边 -> closes DossierUI, keeps active PinWidget
        view:minimizeToPin()
        assert_false(mock_kr.UIManager:isShown(view), "minimizeToPin must close DossierUI")
        assert_true(mock_kr.UIManager:isShown(plugin.pin), "minimizeToPin must keep active Pin")
        assert_nil(DossierUI.getActiveInstance())

        -- Tapping Pin reopens DossierUI
        plugin.pin:onTapPin()
        local reopened = DossierUI.getActiveInstance()
        assert_not_nil(reopened)
        assert_true(mock_kr.UIManager:isShown(reopened))
    end)
end)

-- ============================================================================
-- Test 2: Scope picker (bounded + until book end), createScope K backlog, deleteScope
-- ============================================================================
test("test_scope_picker_and_management_flow", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local DossierUI = require("dossier_ui")

        local epub = dir .. "/anthology.epub"
        local sdr = dir .. "/book.sdr"
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"

        local plugin_dir = dir .. "/plugin"
        local bin_path = plugin_dir .. "/bin/casebook-core"
        -- Mock binary that actually writes chapters & scopes into SQLite via python3 sqlite3
        write_file(bin_path, string.format([[#!/usr/bin/env python3
import json, sqlite3, sys

args = sys.argv[1:]
if not args or args[0] == "--version":
    print("casebook-core 0.1.0")
    sys.exit(0)

cmd = args[0]
def get_arg(flag):
    if flag in args:
        i = args.index(flag)
        if i + 1 < len(args):
            return args[i + 1]
    return None

if cmd == "inspect":
    db = get_arg("--db")
    conn = sqlite3.connect(db)
    conn.executescript("""%s""")
    chapters = []
    for c in range(1, 7):
        sp = (c - 1) * 10000000
        ep = sp + 2000
        title = f"第{c}章"
        conn.execute(
            "INSERT OR REPLACE INTO chapters (chapter_idx, title, start_pos, end_pos, char_count) VALUES (?, ?, ?, ?, ?)",
            (c, title, sp, ep, 2000),
        )
        chapters.append({"chapter_idx": c, "title": title, "start_pos": sp, "end_pos": ep, "char_count": 2000})
    conn.commit()
    conn.close()
    print(json.dumps({"event": "inspect", "epub_hash": "hash123", "chapters": chapters}))
    sys.exit(0)

if cmd == "create-scope":
    db = get_arg("--db")
    label = get_arg("--label")
    start = int(get_arg("--start"))
    end_raw = get_arg("--end")
    end = int(end_raw) if end_raw is not None else None
    conn = sqlite3.connect(db)
    cur = conn.execute(
        "INSERT INTO scopes (label, start_chapter_idx, end_chapter_idx, created_at) VALUES (?, ?, ?, 1000)",
        (label, start, end),
    )
    sid = cur.lastrowid
    conn.commit()
    conn.close()
    print(json.dumps({"event": "scope_created", "scope_id": sid}))
    sys.exit(0)

if cmd == "delete-scope":
    db = get_arg("--db")
    sid = int(get_arg("--scope"))
    conn = sqlite3.connect(db)
    conn.execute("PRAGMA foreign_keys = ON;")
    conn.execute("DELETE FROM scopes WHERE id = ?", (sid,))
    conn.commit()
    conn.close()
    print(json.dumps({"event": "scope_deleted", "scope_id": sid}))
    sys.exit(0)

if cmd == "locate":
    print(json.dumps({"event": "locate", "pos": 100, "matched": False}))
    sys.exit(0)

print(json.dumps({"event": "error", "code": "unknown", "message": "unknown"}))
sys.exit(1)
]], SCHEMA_SQL))
        os.execute('chmod 755 "' .. bin_path .. '"')

        local toc, pages = make_toc(6, 10)
        -- Start reader at chapter 3 (page 21)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 60,
            initial_page = 21,
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        -- Open dossier with no DB yet and launch scope creator
        plugin:openDossier({ open_scope_creator = true, auto_partial = false })
        assert_true(#mock_kr.Menu._history >= 1, "scope creator should open start-chapter Menu")

        -- Step 1: pick start chapter 2 -> opens end-chapter Menu with "直到全书末尾" option
        local start_menu = mock_kr.Menu._history[#mock_kr.Menu._history]
        local start_ch2_item = nil
        for _, item in ipairs(start_menu.item_table) do
            if item.chapter_idx == 2 then
                start_ch2_item = item
                break
            end
        end
        assert_not_nil(start_ch2_item, "start menu must contain chapter 2")
        start_menu:onMenuSelect(start_ch2_item)

        assert_true(#mock_kr.Menu._history >= 2, "selecting start chapter must open end-chapter Menu")
        local end_menu = mock_kr.Menu._history[#mock_kr.Menu._history]
        local until_end_item = nil
        local end_ch3_item = nil
        for _, item in ipairs(end_menu.item_table) do
            if item.is_until_end then
                until_end_item = item
            elseif item.chapter_idx == 3 then
                end_ch3_item = item
            end
        end
        assert_not_nil(until_end_item, "end menu must offer '直到全书末尾'")
        assert_not_nil(end_ch3_item, "end menu must offer chapter 3")

        -- Select chapter 3 as end -> creates bounded scope [2, 3]; current ch=3 -> K=1 <= 2 -> auto-syncs ch2!
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                '{"event":"progress","scope_id":1,"chapter_idx":2,"title":"第2章","done":1,"total":1}\n'
                    .. '{"event":"done","scope_id":1,"processed":1}\n',
            },
        })
        end_menu:onMenuSelect(end_ch3_item)
        assert_eq(#mock_kr.ffiutil._spawned, 1, "K=1 on new scope must auto-start sync-chapters")
        local joined1 = table.concat(mock_kr.ffiutil._spawned[1].args, " ")
        assert_true(joined1:find("--from 2 --to 2", 1, true) ~= nil, "expected --from 2 --to 2, got: " .. joined1)
        mock_kr.UIManager:advanceTime(1.0) -- finish sync

        -- Also create an open-ended scope [1, nil] while reader is on chapter 5 (K=4 > 2 -> pending_confirm!)
        ui:setPage(41) -- chapter 5
        local scopes_before = plugin:ensureStore():listScopes()
        assert_eq(#scopes_before, 1)

        local open_scope = plugin:createScope("整书档案", 1, nil)
        assert_not_nil(open_scope)
        assert_nil(open_scope.end_chapter_idx, "until-end scope must have nil end_chapter_idx")
        assert_not_nil(plugin._pending_confirm, "K=4 > max_auto must set _pending_confirm")
        assert_eq(plugin._pending_confirm.count, 4)
        assert_false(mock_kr.UIManager:isShown(plugin.pin), "PinWidget must not show while fullscreen DossierUI is open")
        assert_true(#mock_kr.ConfirmBox._history >= 1, "K > max_auto must prompt user confirmation")

        -- Verify DossierUI top status bar shows backlog banner
        local view = DossierUI.getActiveInstance()
        assert_not_nil(view)
        view:switchScope(open_scope)
        assert_true(has_text_matching(view, "前文还有 4 章未整理"))

        -- Open Scope Manager dialog and verify stats + delete confirmation flow
        view:openScopeManager()
        local mgr_menu = mock_kr.Menu._history[#mock_kr.Menu._history]
        assert_not_nil(mgr_menu)
        local found_open_scope_entry = nil
        for _, item in ipairs(mgr_menu.item_table) do
            if item.scope and item.scope.id == open_scope.id then
                found_open_scope_entry = item
                break
            end
        end
        assert_not_nil(found_open_scope_entry, "Scope Manager must list open_scope with stats")
        assert_true(found_open_scope_entry.text:find("已整理", 1, true) ~= nil)
        mgr_menu:onMenuSelect(found_open_scope_entry)

        local actions_dlg = mock_kr.ButtonDialog._history[#mock_kr.ButtonDialog._history]
        assert_not_nil(actions_dlg)
        local del_btn = nil
        for _, row in ipairs(actions_dlg.buttons or {}) do
            for _, b in ipairs(row) do
                if b.text and b.text:find("删除", 1, true) then
                    del_btn = b
                    break
                end
            end
            if del_btn then break end
        end
        assert_not_nil(del_btn)
        local prev_confirm_count = #mock_kr.ConfirmBox._history
        del_btn.callback()
        assert_eq(#mock_kr.ConfirmBox._history, prev_confirm_count + 1, "delete scope must prompt confirmation")
        mock_kr.ConfirmBox._history[#mock_kr.ConfirmBox._history].ok_callback()

        assert_nil(plugin._pending_confirm, "deleting pending_confirm scope must clear _pending_confirm")
        local scopes_after = plugin:ensureStore():listScopes()
        assert_eq(#scopes_after, 1)
        assert_eq(scopes_after[1].id, scopes_before[1].id)
    end)
end)

-- ============================================================================
-- Test 3: Highlight lookup (0/1/multi), partial analysis (--cutoff-pos/--text-file), config test-api
-- ============================================================================
test("test_lookup_partial_analysis_and_config_test_api", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local DossierUI = require("dossier_ui")

        local epub = dir .. "/lookup_cfg.epub"
        local sdr = dir .. "/book.sdr"
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"

        local plugin_dir = dir .. "/plugin"
        local bin_path = plugin_dir .. "/bin/casebook-core"
        write_file(bin_path, [[#!/bin/sh
if [ "$1" = "--version" ]; then
    echo "casebook-core 0.1.0"
    exit 0
fi
if [ "$1" = "locate" ]; then
    echo '{"event":"locate","pos":1200,"matched":true}'
    exit 0
fi
exit 1
]])
        os.execute('chmod 755 "' .. bin_path .. '"')

        local conn = mock_sq3.open(db_path, "rwc")
        conn:exec(SCHEMA_SQL)
        conn:exec([[
            INSERT INTO chapters (chapter_idx, title, start_pos, end_pos, char_count) VALUES
                (1, '第1章', 0, 2000, 2000);
            INSERT INTO scopes (id, label, start_chapter_idx, end_chapter_idx, created_at) VALUES
                (1, '全书', 1, 1, 1000);
            INSERT INTO entities (id, scope_id, code, canonical_name, importance, first_seen_pos, chapter_idx, is_partial) VALUES
                (1, 1, 'E1', '陈明', 'major', 100, 1, 0),
                (2, 1, 'E2', '陈默', 'supporting', 200, 1, 0),
                (3, 1, 'E3', '陈未来', 'major', 1800, 1, 0);
        ]])
        conn:close()

        local toc, pages = make_toc(1, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 10,
            initial_page = 5,
            page_texts = {
                ["xp_page_5..xp_page_6"] = "陈明与陈默在走廊相遇。",
            },
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        -- 0 matches -> InfoMessage
        local m0 = plugin:handleHighlightLookup("不存在的人")
        assert_eq(#m0, 0)
        assert_true(#mock_kr.InfoMessage._history >= 1)

        -- 1 match -> opens entity detail directly
        local m1 = plugin:handleHighlightLookup("陈明")
        assert_eq(#m1, 1)
        local v1 = DossierUI.getActiveInstance()
        assert_not_nil(v1)
        assert_eq(v1.detail_entity_id, 1)
        v1:onClose()

        -- >1 matches (only unlocked <= 1200, never 陈未来 @ 1800) -> selector dialog -> pick 陈默
        local m2 = plugin:handleHighlightLookup("陈")
        assert_eq(#m2, 2, "must match 陈明 and 陈默 only, never future 陈未来")
        assert_true(#mock_kr.ButtonDialog._history >= 1 or #mock_kr.Menu._history >= 1)
        if #mock_kr.ButtonDialog._history >= 1 then
            local dlg = mock_kr.ButtonDialog._history[#mock_kr.ButtonDialog._history]
            local picked = false
            for _, row in ipairs(dlg.buttons or {}) do
                for _, btn in ipairs(row) do
                    if btn.text and btn.text:find("陈默", 1, true) then
                        btn.callback()
                        picked = true
                        break
                    end
                end
                if picked then break end
            end
            assert_true(picked, "candidate dialog must include 陈默")
            local v2 = DossierUI.getActiveInstance()
            assert_not_nil(v2)
            assert_eq(v2.detail_entity_id, 2)
            v2:onClose()
        end

        -- startPartialAnalysis with matched=true -> --cutoff-pos
        local scope = plugin:ensureStore():matchScope(1)
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = { '{"event":"done","scope_id":1,"chapter_idx":1,"processed":1}\n' },
        })
        local started1 = plugin:startPartialAnalysis(scope, 1, { pos = 1200, matched = true }, {})
        assert_true(started1)
        local p_args1 = table.concat(mock_kr.ffiutil._spawned[#mock_kr.ffiutil._spawned].args, " ")
        assert_true(p_args1:find("analyze-partial", 1, true) ~= nil)
        assert_true(p_args1:find("--cutoff-pos 1200", 1, true) ~= nil, "got: " .. p_args1)
        mock_kr.UIManager:advanceTime(0.6)

        -- startPartialAnalysis with matched=false -> --text-file, no --epub, cleans temp file on_done
        local long_text = string.rep("测试中文推理小说正文段落内容。", 15)
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = { '{"event":"done","scope_id":1,"chapter_idx":1,"processed":1}\n' },
        })
        local captured_text_file = nil
        local started2 = plugin:startPartialAnalysis(scope, 1, {
            pos = 1200,
            matched = false,
            fallback_text = long_text,
        }, {})
        assert_true(started2)
        local spawn2_args = mock_kr.ffiutil._spawned[#mock_kr.ffiutil._spawned].args
        local p_args2 = table.concat(spawn2_args, " ")
        assert_nil(p_args2:find("--epub", 1, true), "fallback --text-file must NEVER pass --epub")
        for i, a in ipairs(spawn2_args) do
            if a == "--text-file" then
                captured_text_file = spawn2_args[i + 1]
                break
            end
        end
        assert_not_nil(captured_text_file)
        mock_kr.UIManager:advanceTime(0.6)
        local f_check = io.open(captured_text_file, "rb")
        assert_nil(f_check, "temp partial text file must be deleted after completion")

        -- saveConfig + testApiConnection (handles {"event":"ok"} and deletes temp config)
        local saved_ok = plugin:saveConfig({
            api_key = "sk-smoke-123",
            base_url = "https://example.invalid/v1/chat/completions",
            model = "deepseek-chat",
            auto_sync_max_chapters = 3,
        })
        assert_true(saved_ok)
        assert_eq(plugin._config.auto_sync_max_chapters, 3)

        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = { '{"event":"ok"}\n' },
        })
        local api_ok_called = false
        local api_err_called = false
        local test_started = plugin:testApiConnection({
            api_key = "sk-draft-456",
            base_url = "https://example.invalid/v1/chat/completions",
            model = "deepseek-chat",
            auto_sync_max_chapters = 2,
        }, {
            on_done = function() api_ok_called = true end,
            on_error = function() api_err_called = true end,
        })
        assert_true(test_started)
        local spawn3_args = mock_kr.ffiutil._spawned[#mock_kr.ffiutil._spawned].args
        local tmp_cfg_used = nil
        for i, a in ipairs(spawn3_args) do
            if a == "--config" then
                tmp_cfg_used = spawn3_args[i + 1]
                break
            end
        end
        assert_not_nil(tmp_cfg_used)
        mock_kr.UIManager:advanceTime(0.6)
        assert_true(api_ok_called, "test-api {'event':'ok'} must trigger on_done")
        assert_false(api_err_called)
        local f_cfg = io.open(tmp_cfg_used, "rb")
        assert_nil(f_cfg, "temp test-api config file must be cleaned up")

        -- Open DossierUI -> auto-starts analyze-partial -> shows running status banner -> minimize via Pin
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = { "" },
            stay_open = true,
        })
        plugin:openDossier()
        local live_view = DossierUI.getActiveInstance()
        assert_not_nil(live_view)
        assert_true(plugin.runner:isRunning(), "openDossier with >=100 new chars should auto-start analyze-partial")
        assert_true(has_text_matching(live_view, "正在整理本章至当前页…"))
        live_view:minimizeToPin()
        assert_false(mock_kr.UIManager:isShown(live_view))
        assert_true(mock_kr.UIManager:isShown(plugin.pin))
        assert_eq(plugin.pin.state, "running")
        plugin.runner:cancel()

        -- Open Config Dialog UI and save via MultiInputDialog button
        plugin:openDossier({ auto_partial = false })
        local cfg_view = DossierUI.getActiveInstance()
        cfg_view:openConfigDialog()
        local cfg_dlg = mock_kr.MultiInputDialog._history[#mock_kr.MultiInputDialog._history]
        assert_not_nil(cfg_dlg)
        cfg_dlg.fields[1].text = "sk-ui-saved"
        cfg_dlg.fields[4].text = "4"
        local save_btn = cfg_dlg.buttons[1][3]
        assert_eq(save_btn.text, "保存")
        save_btn.callback()
        assert_eq(plugin:getConfig().api_key, "sk-ui-saved")
        assert_eq(plugin:getConfig().auto_sync_max_chapters, 4)
        cfg_view:onClose()
    end)
end)

-- ============================================================================
-- Test 4: Review fixes - ffi/blitbuffer, button contrast/enabled, dynamic pending confirm,
-- wrapped buttons, entity detail pagination, post-createScope pos_info, and Pin reopen refresh
-- ============================================================================
test("test_review_fixes_blitbuffer_buttons_wrap_detail_paging_and_live_refresh", function()
    local function collect_widgets(widget, predicate, out)
        out = out or {}
        if type(widget) ~= "table" then
            return out
        end
        if predicate(widget) then
            out[#out + 1] = widget
        end
        for i = 1, #widget do
            collect_widgets(widget[i], predicate, out)
        end
        return out
    end

    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local DossierUI = require("dossier_ui")

        -- 1. Verify ffi/blitbuffer is loaded (not ui/blitbuffer)
        assert_not_nil(package.loaded["ffi/blitbuffer"], "must load ffi/blitbuffer")
        assert_nil(package.loaded["ui/blitbuffer"], "must not load ui/blitbuffer when ffi/blitbuffer exists")

        local epub = dir .. "/fixes.epub"
        local sdr = dir .. "/book.sdr"
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"

        local plugin_dir = dir .. "/plugin"
        local bin_path = plugin_dir .. "/bin/casebook-core"
        write_file(bin_path, string.format([[#!/usr/bin/env python3
import json, sqlite3, sys

args = sys.argv[1:]
if not args or args[0] == "--version":
    print("casebook-core 0.1.0")
    sys.exit(0)

cmd = args[0]
def get_arg(flag):
    if flag in args:
        i = args.index(flag)
        if i + 1 < len(args):
            return args[i + 1]
    return None

if cmd == "inspect":
    db = get_arg("--db")
    conn = sqlite3.connect(db)
    conn.executescript("""%s""")
    for c in range(1, 6):
        sp = (c - 1) * 10000000
        ep = sp + 2000
        conn.execute(
            "INSERT OR REPLACE INTO chapters (chapter_idx, title, start_pos, end_pos, char_count) VALUES (?, ?, ?, ?, ?)",
            (c, f"第{c}章", sp, ep, 2000),
        )
    conn.commit()
    conn.close()
    print(json.dumps({"event": "inspect", "epub_hash": "h", "chapters": []}))
    sys.exit(0)

if cmd == "create-scope":
    db = get_arg("--db")
    label = get_arg("--label")
    start = int(get_arg("--start"))
    end_raw = get_arg("--end")
    end = int(end_raw) if end_raw is not None else None
    conn = sqlite3.connect(db)
    cur = conn.execute(
        "INSERT INTO scopes (label, start_chapter_idx, end_chapter_idx, created_at) VALUES (?, ?, ?, 1000)",
        (label, start, end),
    )
    sid = cur.lastrowid
    # Seed one entity unlocked before chapter 5 pos (10000200) to verify immediate visibility
    conn.execute(
        "INSERT INTO entities (scope_id, code, canonical_name, importance, first_seen_pos, chapter_idx, is_partial) VALUES (?, 'E1', '初见侦探', 'major', 100, 1, 0)",
        (sid,),
    )
    conn.commit()
    conn.close()
    print(json.dumps({"event": "scope_created", "scope_id": sid}))
    sys.exit(0)

if cmd == "locate":
    ch = int(get_arg("--chapter") or 1)
    print(json.dumps({"event": "locate", "pos": (ch - 1) * 10000000 + 500, "matched": True}))
    sys.exit(0)

sys.exit(1)
]], SCHEMA_SQL))
        os.execute('chmod 755 "' .. bin_path .. '"')

        local toc, pages = make_toc(5, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 50,
            initial_page = 41, -- chapter 5
            page_texts = {
                ["xp_page_41..xp_page_42"] = "第五章第一页的正文内容足够触发定位。",
            },
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        -- 2. Open dossier with no DB yet: verify disabled Search button has enabled == false
        plugin:openDossier({ auto_partial = false })
        local empty_view = DossierUI.getActiveInstance()
        assert_not_nil(empty_view)
        local search_btns = collect_widgets(empty_view, function(w)
            return type(w.text) == "string" and w.text == "搜索" and type(w.callback) == "function"
        end)
        assert_eq(#search_btns, 1)
        assert_false(search_btns[1].enabled, "Search button must pass enabled=false when scope is nil")
        assert_eq(search_btns[1].label_widget.fgcolor, mock_kr.Blitbuffer.COLOR_DARK_GRAY,
            "disabled button label must use COLOR_DARK_GRAY")

        -- 3. Create scope starting from chapter 1 while on chapter 5 (no DB existed before):
        --    skip confirm dialog first so _pending_confirm stays or test dynamic _pending_confirm == nil
        empty_view:openScopeCreator()
        local s_menu = mock_kr.Menu._history[#mock_kr.Menu._history]
        s_menu:onMenuSelect(s_menu.item_table[1]) -- start chapter 1
        local e_menu = mock_kr.Menu._history[#mock_kr.Menu._history]
        e_menu:onMenuSelect(e_menu.item_table[1]) -- until book end -> K=4 > 2

        local view = DossierUI.getActiveInstance()
        assert_not_nil(view.pos_info, "pos_info must be populated immediately after creating first Scope")
        assert_eq(view.pos_info.pos, 40000500)
        assert_true(has_text_matching(view, "初见侦探"), "newly unlocked entity must render immediately")

        -- Verify active tab button contrast (never black-on-black!)
        local active_tab_btns = collect_widgets(view, function(w)
            return type(w.text) == "string" and w.text:find("● 人物", 1, true) ~= nil and w.label_widget ~= nil
        end)
        assert_eq(#active_tab_btns, 1)
        assert_true(active_tab_btns[1].background ~= active_tab_btns[1].label_widget.fgcolor,
            "active tab button must never be black-on-black")
        assert_eq(active_tab_btns[1].bordersize, 3)

        -- 4. Clear plugin._pending_confirm to simulate book reopen / pre-debounce state,
        --    then tap status strip [确认补齐] -> must dynamically compute [1..4] and start sync-chapters!
        plugin._pending_confirm = nil
        view:_render()
        assert_true(has_text_matching(view, "前文还有 4 章未整理"))
        local confirm_btns = collect_widgets(view, function(w)
            return type(w.text) == "string" and w.text == "确认补齐" and type(w.callback) == "function"
        end)
        assert_eq(#confirm_btns, 1)

        local prev_confirms = #mock_kr.ConfirmBox._history
        confirm_btns[1].callback()
        assert_eq(#mock_kr.ConfirmBox._history, prev_confirms + 1, "clicking [确认补齐] with nil _pending_confirm must open ConfirmBox")

        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                "",
                '{"event":"progress","scope_id":1,"chapter_idx":1,"title":"第1章","done":1,"total":4}\n',
                '{"event":"done","scope_id":1,"processed":4}\n',
            },
            on_spawn = function()
                local c = mock_sq3.open(db_path)
                for ch = 1, 4 do
                    c:exec(string.format(
                        "INSERT OR REPLACE INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) VALUES (1, %d, 'complete', %d, 0);",
                        ch, (ch - 1) * 10000000 + 2000
                    ))
                end
                c:close()
            end,
        })
        mock_kr.ConfirmBox._history[#mock_kr.ConfirmBox._history].ok_callback()
        assert_eq(plugin:getActiveTaskKind(), "sync")
        view:_render()
        assert_true(has_text_matching(view, "正在后台整理前文章节…"), "sync-chapters must show sync banner, not partial banner")
        assert_false(has_text_matching(view, "正在整理本章至当前页…"))
        mock_kr.UIManager:advanceTime(1.5)
        assert_nil(plugin:getActiveTaskKind())
        assert_false(has_text_matching(view, "正在后台整理前文章节…"), "banner must clear after sync on_done")

        -- 5. Seed rich data for wrapped tag rows + long entity detail pagination on compact screen
        local wconn = mock_sq3.open(db_path)
        for i = 2, 10 do
            wconn:exec(string.format(
                "INSERT INTO entities (id, scope_id, code, canonical_name, importance, first_seen_pos, chapter_idx, is_partial) VALUES (%d, 1, 'E%d', '嫌疑人长名字%d号', 'supporting', %d, 1, 0);",
                i, i, i, 100 + i
            ))
        end
        for k = 1, 10 do
            wconn:exec(string.format(
                "INSERT INTO entity_identities (scope_id, entity_id, unlock_pos, chapter_idx, identity_text, status, quote, is_partial) VALUES (1, 1, %d, 1, '第%d段身份演变记录，包含较长的推理背景描述以触发折行与分页。', 'alive', '原句引文%d', 0);",
                200 + k, k, k
            ))
            wconn:exec(string.format(
                "INSERT INTO events (id, scope_id, unlock_pos, chapter_idx, summary, quote, is_partial) VALUES (%d, 1, %d, 1, '第%d条调查事件记录，与多位嫌疑人共同在场。', '', 0);",
                k, 400 + k, k
            ))
            for pid = 1, 8 do
                wconn:exec(string.format(
                    "INSERT INTO event_participants (event_id, entity_id) VALUES (%d, %d);",
                    k, pid
                ))
            end
        end
        wconn:close()

        -- Compact screen to force wrapping + multi-page entity detail
        local orig_w, orig_h = mock_kr.Screen._w, mock_kr.Screen._h
        mock_kr.Screen._w, mock_kr.Screen._h = 540, 720
        local ok_compact, err_compact = pcall(function()
            view:onClose()
            plugin:openDossier({ auto_partial = false, initial_entity_id = 1 })
            local dv = DossierUI.getActiveInstance()
            assert_not_nil(dv)
            assert_eq(dv.detail_entity_id, 1)
            assert_eq(dv.detail_page, 1)
            assert_true(has_text_matching(dv, "第 1 / "), "long entity detail must render pagination footer")
            dv:nextPage()
            assert_eq(dv.detail_page, 2, "nextPage must advance detail_page")
            dv:prevPage()
            assert_eq(dv.detail_page, 1, "prevPage must retreat detail_page")

            -- Switch to events tab and verify wrapped participant button rows fit within content width
            dv:switchTab("events")
            local hgroups = collect_widgets(dv, function(w)
                return getmetatable(w) == mock_kr.HorizontalGroup
            end)
            assert_true(#hgroups >= 2, "8 participants on 540px screen must wrap across multiple HorizontalGroup rows")
            for _, hg in ipairs(hgroups) do
                local hsz = hg:getSize()
                assert_true(hsz.w <= dv._content_w + 16, "wrapped row width must not overflow screen: " .. tostring(hsz.w))
            end
            dv:onClose()
        end)
        mock_kr.Screen._w, mock_kr.Screen._h = orig_w, orig_h
        if not ok_compact then
            error(err_compact, 0)
        end

        -- 6. Pin minimize -> reopen NEW view2 while analyze-partial running -> on_done refreshes view2!
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                "",
                '{"event":"done","scope_id":1,"chapter_idx":5,"processed":1}\n',
            },
            on_spawn = function()
                local c = mock_sq3.open(db_path)
                c:exec("INSERT INTO entities (scope_id, code, canonical_name, importance, first_seen_pos, chapter_idx, is_partial) VALUES (1, 'E99', '增量新角色', 'major', 40000400, 5, 1);")
                c:close()
            end,
        })
        plugin:openDossier({ auto_partial = false })
        local v1 = DossierUI.getActiveInstance()
        local started_p = plugin:startPartialAnalysis(v1.scope, 5, v1.pos_info, {})
        assert_true(started_p)
        assert_eq(plugin:getActiveTaskKind(), "partial")
        v1:minimizeToPin()
        assert_true(v1._closed)

        -- Reopen view2 while partial task is still running
        plugin.pin:onTapPin()
        local v2 = DossierUI.getActiveInstance()
        assert_not_nil(v2)
        assert_true(v2 ~= v1)
        assert_true(has_text_matching(v2, "正在整理本章至当前页…"), "reopened view2 must reflect active partial task")

        -- Advance time so analyze-partial finishes -> view2 must auto-refresh with new entity and clear banner!
        mock_kr.UIManager:advanceTime(1.1)
        assert_nil(plugin:getActiveTaskKind())
        assert_false(has_text_matching(v2, "正在整理本章至当前页…"), "view2 banner must clear after on_done")
        assert_true(has_text_matching(v2, "增量新角色"), "view2 must render entity committed by background task")
        v2:onClose()
    end)
end)

-- ============================================================================
-- Test 5: Final review UI fixes - prior chapter sync priority over partial,
-- PinWidget suppression under fullscreen DossierUI, minimizeToPin test_api guard,
-- keyboard show on dialogs, and no-op nextPage at end
-- ============================================================================
test("test_final_review_ui_regression_fixes", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local DossierUI = require("dossier_ui")

        local plugin_dir = dir .. "/plugin"
        local bin_path = plugin_dir .. "/bin/casebook-core"
        write_file(bin_path, [[#!/bin/sh
if [ "$1" = "--version" ]; then
    echo "casebook-core 0.1.0"
    exit 0
fi
if [ "$1" = "locate" ]; then
    echo '{"event":"locate","pos":10000800,"matched":true}'
    exit 0
fi
if [ "$1" = "delete-scope" ]; then
    echo '{"event":"scope_deleted","scope_id":1}'
    exit 0
fi
exit 1
]])
        os.execute('chmod 755 "' .. bin_path .. '"')

        local epub = dir .. "/priority.epub"
        local sdr = dir .. "/book.sdr"
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"

        local conn = mock_sq3.open(db_path, "rwc")
        conn:exec(SCHEMA_SQL)
        conn:exec([[
            INSERT INTO chapters (chapter_idx, title, start_pos, end_pos, char_count) VALUES
                (1, '第1章', 0, 2000, 2000),
                (2, '第2章', 10000000, 10002000, 2000);
            INSERT INTO scopes (id, label, start_chapter_idx, end_chapter_idx, created_at) VALUES
                (1, '全书', 1, 2, 1000);
            INSERT INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) VALUES
                (1, 1, 'pending', 0, 0);
        ]])
        conn:close()

        local toc, pages = make_toc(2, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 20,
            initial_page = 15, -- ch 2 (ch 1 pending -> K = 1 <= max_auto = 2)
            page_texts = {
                ["xp_page_15..xp_page_16"] = "第二章当前页有足够的正文内容触发定位。",
            },
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        -- A) Offline with K=1 <= max_auto: must NOT start analyze-partial, status strip must show backlog
        mock_kr.NetworkMgr:setConnected(false)
        plugin:openDossier()
        local off_view = DossierUI.getActiveInstance()
        assert_not_nil(off_view)
        assert_eq(#mock_kr.ffiutil._spawned, 0, "offline with K=1 must NOT run analyze-partial or sync")
        assert_true(has_text_matching(off_view, "前文还有 1 章未整理"), "offline K=1 must render backlog banner")
        assert_true(has_text_matching(off_view, "确认补齐"))
        off_view:onClose()
        assert_false(mock_kr.UIManager:isShown(plugin.pin), "closing DossierView must not force ready Pin")

        -- B) Online with K=1 <= max_auto: must prioritize sync-chapters ch 1, suppress PinWidget,
        --    and only start analyze-partial ch 2 after sync on_done while user remains in DossierView!
        mock_kr.NetworkMgr:setConnected(true)
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                "",
                '{"event":"progress","scope_id":1,"chapter_idx":1,"title":"第1章","done":1,"total":1}\n'
                    .. '{"event":"done","scope_id":1,"processed":1}\n',
            },
            on_spawn = function()
                local c = mock_sq3.open(db_path)
                c:exec([[
                    INSERT OR REPLACE INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len)
                        VALUES (1, 1, 'complete', 2000, 0);
                    INSERT INTO entities (scope_id, code, canonical_name, importance, first_seen_pos, chapter_idx, is_partial)
                        VALUES (1, 'E1', '前章人物', 'major', 100, 1, 0);
                ]])
                c:close()
            end,
        })
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                "",
                '{"event":"done","scope_id":1,"chapter_idx":2,"processed":1}\n',
            },
            on_spawn = function()
                local c = mock_sq3.open(db_path)
                c:exec([[
                    INSERT OR REPLACE INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len)
                        VALUES (1, 2, 'partial', 10000800, 0);
                    INSERT INTO entities (scope_id, code, canonical_name, importance, first_seen_pos, chapter_idx, is_partial)
                        VALUES (1, 'E2', '本章人物', 'major', 10000300, 2, 1);
                ]])
                c:close()
            end,
        })

        plugin:openDossier()
        local live_view = DossierUI.getActiveInstance()
        assert_not_nil(live_view)
        assert_eq(#mock_kr.ffiutil._spawned, 1, "must start prior chapter sync first")
        local first_args = table.concat(mock_kr.ffiutil._spawned[1].args, " ")
        assert_true(first_args:find("sync-chapters", 1, true) ~= nil, "first task must be sync-chapters, got: " .. first_args)
        assert_true(first_args:find("--from 1 --to 1", 1, true) ~= nil, "got: " .. first_args)
        assert_eq(plugin:getActiveTaskKind(), "sync")
        assert_true(has_text_matching(live_view, "正在后台整理前文章节…"), "status strip must update immediately after sync starts")
        assert_false(mock_kr.UIManager:isShown(plugin.pin), "PinWidget must NEVER overlay active fullscreen DossierView")

        -- Sync finishes -> Pin still hidden, DossierView shows 前章人物, AND automatically starts ch 2 partial!
        mock_kr.UIManager:advanceTime(1.1)
        assert_false(mock_kr.UIManager:isShown(plugin.pin), "sync on_done must not show PinWidget over DossierView")
        assert_eq(#mock_kr.ffiutil._spawned, 2, "after prior sync completes, ch 2 analyze-partial must start")
        local second_args = table.concat(mock_kr.ffiutil._spawned[2].args, " ")
        assert_true(second_args:find("analyze-partial", 1, true) ~= nil, "got: " .. second_args)
        assert_eq(plugin:getActiveTaskKind(), "partial")
        assert_true(has_text_matching(live_view, "前章人物"))
        assert_true(has_text_matching(live_view, "正在整理本章至当前页…"))

        -- Partial finishes -> DossierView renders 本章人物, Pin still hidden
        mock_kr.UIManager:advanceTime(1.1)
        assert_nil(plugin:getActiveTaskKind())
        assert_false(mock_kr.UIManager:isShown(plugin.pin))
        assert_true(has_text_matching(live_view, "本章人物"))

        -- C) Dialog keyboard auto-show & nextPage no-op on last page
        live_view:openSearchDialog()
        local search_dlg = mock_kr.InputDialog._history[#mock_kr.InputDialog._history]
        assert_true(search_dlg._keyboard_shown, "openSearchDialog must invoke onShowKeyboard")
        mock_kr.UIManager:close(search_dlg)

        live_view:openConfigDialog()
        local cfg_dlg = mock_kr.MultiInputDialog._history[#mock_kr.MultiInputDialog._history]
        assert_true(cfg_dlg._keyboard_shown, "openConfigDialog must invoke onShowKeyboard")
        mock_kr.UIManager:close(cfg_dlg)

        local dirty_before = #mock_kr.UIManager._dirty
        live_view:nextPage()
        assert_eq(#mock_kr.UIManager._dirty, dirty_before, "nextPage on last page must not trigger redundant redraw")

        -- D) minimizeToPin during test_api must NOT set PinWidget to running
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = { "" },
            stay_open = true,
        })
        plugin:testApiConnection({
            api_key = "sk-test",
            base_url = "https://example.invalid",
            model = "deepseek-chat",
        }, {})
        assert_eq(plugin:getActiveTaskKind(), "test_api")
        live_view:minimizeToPin()
        assert_true(mock_kr.UIManager:isShown(plugin.pin))
        assert_eq(plugin.pin.state, "ready", "minimizeToPin during test_api must not show running state")
        assert_eq(plugin.pin.text, "案卷手册")
        plugin.runner:cancel()
        plugin.pin:dismiss()

        -- E) minimizeToPin during sync shows saved progress text even though PinWidget was suppressed while open
        local w_reset = mock_sq3.open(db_path, "rw")
        w_reset:exec("INSERT OR REPLACE INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) VALUES (1, 1, 'pending', 0, 0);")
        w_reset:close()
        plugin:refreshStore()
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                '{"event":"progress","scope_id":1,"chapter_idx":1,"title":"第1章","done":1,"total":2}\n',
            },
            stay_open = true,
        })
        plugin:openDossier({ auto_partial = false })
        local sync_view = DossierUI.getActiveInstance()
        plugin:confirmPendingSync(true, sync_view.scope, 1)
        mock_kr.UIManager:advanceTime(0.5)
        assert_false(mock_kr.UIManager:isShown(plugin.pin), "progress update must not overlay PinWidget on open DossierView")
        sync_view:minimizeToPin()
        assert_true(mock_kr.UIManager:isShown(plugin.pin))
        assert_eq(plugin.pin.state, "running")
        assert_eq(plugin.pin.text, "案卷 1/2…")

        -- deleteScope while sync is running cancels running task cleanly
        local del_ok = plugin:deleteScope(1)
        assert_true(del_ok)
        assert_false(plugin.runner:isRunning())
        assert_false(mock_kr.UIManager:isShown(plugin.pin), "deleteScope cancelling running task must dismiss running pin")
    end)
end)

