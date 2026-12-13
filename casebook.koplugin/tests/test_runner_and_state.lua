-- Tests for runner.lua, pin_widget.lua, and main.lua (LuaJIT 2.1 / Lua 5.1 and Lua 5.4 compatible).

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
    local dir = string.format("/tmp/cb_t6_%d_%d", os.time(), temp_seq)
    os.execute('mkdir -p "' .. dir .. '/plugin/bin" "' .. dir .. '/settings" "' .. dir .. '/book.sdr"')

    mock_kr.install({ settings_dir = dir .. "/settings" })
    -- Ensure fresh module reload for plugin modules when testing
    package.loaded["runner"] = nil
    package.loaded["pin_widget"] = nil
    package.loaded["main"] = nil
    package.loaded["dossier_ui"] = nil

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

local function create_mock_binary(path, version_str, mode)
    write_file(path, "#!/bin/sh\necho '" .. (version_str or "casebook-core 0.1.0") .. "'\n")
    os.execute('chmod ' .. (mode or "755") .. ' "' .. path .. '"')
end

local function setup_db(db_path, num_chapters, scopes, chapter_statuses)
    local conn = mock_sq3.open(db_path)
    conn:exec(SCHEMA_SQL)
    for i = 1, num_chapters do
        local start_pos = (i - 1) * 10000000
        local end_pos = start_pos + 2000
        local stmt = conn:prepare(
            "INSERT INTO chapters (chapter_idx, title, start_pos, end_pos, char_count) VALUES (?, ?, ?, ?, ?)"
        )
        stmt:bind(i, "第" .. tostring(i) .. "章", start_pos, end_pos, 2000)
        stmt:step()
        stmt:close()
    end
    for _, sc in ipairs(scopes or {}) do
        local stmt = conn:prepare(
            "INSERT INTO scopes (id, label, start_chapter_idx, end_chapter_idx, created_at) VALUES (?, ?, ?, ?, ?)"
        )
        stmt:bind(sc.id, sc.label, sc.start_idx, sc.end_idx, sc.created_at or 1000)
        stmt:step()
        stmt:close()
    end
    for _, cs in ipairs(chapter_statuses or {}) do
        local stmt = conn:prepare(
            "INSERT OR REPLACE INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) VALUES (?, ?, ?, ?, ?)"
        )
        stmt:bind(cs.scope_id, cs.chapter_idx, cs.status, cs.indexed_up_to_pos or 0, cs.partial_text_len or 0)
        stmt:step()
        stmt:close()
    end
    conn:close()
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

-- ============================================================================
-- Test 1: noexec compatibility (copy to /tmp/casebook-core and avoid re-copy)
-- ============================================================================
test("test_runner_copies_binary_to_tmp_on_noexec", function()
    with_temp_env(function(dir)
        local Runner = require("runner")
        local plugin_dir = dir .. "/plugin"
        local src_bin = plugin_dir .. "/bin/casebook-core"
        local tmp_bin = dir .. "/tmp_casebook_core"

        -- Mode 0644 simulates non-executable /mnt/us (noexec)
        create_mock_binary(src_bin, "casebook-core 0.1.0", "644")

        local copy_events = 0
        local runner = Runner.new(plugin_dir, {
            tmp_bin_path = tmp_bin,
            on_copy = function() copy_events = copy_events + 1 end,
        })

        local resolved, err = runner:resolveExecutable()
        assert_nil(err, "resolveExecutable should succeed")
        assert_eq(resolved, tmp_bin, "should resolve to tmp copy when source is not executable")
        assert_eq(copy_events, 1, "should copy once")

        -- Verify tmp_bin is actually executable
        local p = io.popen('"' .. tmp_bin .. '" --version 2>/dev/null')
        local ver = p:read("*a")
        p:close()
        assert_true(ver:find("casebook-core 0.1.0", 1, true) ~= nil, "tmp binary should execute cleanly")

        -- Second call with identical file size must reuse existing tmp_bin without re-copying
        local resolved2, err2 = runner:resolveExecutable()
        assert_nil(err2)
        assert_eq(resolved2, tmp_bin)
        assert_eq(copy_events, 1, "same size tmp binary must not be copied again")

        -- Updating source binary with different size must trigger re-copy
        create_mock_binary(src_bin, "casebook-core 0.2.0-updated", "644")
        local resolved3, err3 = runner:resolveExecutable()
        assert_nil(err3)
        assert_eq(resolved3, tmp_bin)
        assert_eq(copy_events, 2, "different size source binary must trigger re-copy")
    end)
end)

-- ============================================================================
-- Test 2: chunked JSONL parsing (half-line + multi-line) & SIGTERM cancel()
-- ============================================================================
test("test_runner_parses_chunked_jsonl_progress_and_done", function()
    with_temp_env(function(dir)
        local Runner = require("runner")
        local plugin_dir = dir .. "/plugin"
        create_mock_binary(plugin_dir .. "/bin/casebook-core", "casebook-core 0.1.0", "755")

        local runner = Runner.new(plugin_dir, {
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })

        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                '{"event":"prog',
                "",
                'ress","scope_id":1,"chapter_idx":1,"title":"第一章","done":1,"total":2}\n'
                    .. '{"event":"progress","scope_id":1,"chapter_idx":2,"title":"第二章","done":2,"total":2}\n'
                    .. '{"event":"do',
                "",
                'ne","scope_id":1,"processed":2}\n',
            },
        })

        local progress_events = {}
        local done_events = {}
        local error_events = {}

        local started = runner:startAsync({ "sync-chapters", "--scope", "1" }, {
            on_progress = function(ev) progress_events[#progress_events + 1] = ev end,
            on_done = function(ev) done_events[#done_events + 1] = ev end,
            on_error = function(ev) error_events[#error_events + 1] = ev end,
        })
        assert_true(started, "startAsync should return true")
        assert_true(runner:isRunning(), "runner should be running after startAsync")

        -- First 0.5s tick: only partial line arrived
        mock_kr.UIManager:advanceTime(0.5)
        assert_eq(#progress_events, 0, "partial JSON line should not emit yet")
        assert_true(runner:isRunning())

        -- Second 0.5s tick: completes line 1 + full line 2 + partial line 3
        mock_kr.UIManager:advanceTime(0.5)
        assert_eq(#progress_events, 2, "both progress lines should emit")
        assert_eq(progress_events[1].chapter_idx, 1)
        assert_eq(progress_events[2].chapter_idx, 2)
        assert_eq(#done_events, 0)

        -- Third 0.5s tick: completes done line and reaps child
        mock_kr.UIManager:advanceTime(0.5)
        assert_eq(#done_events, 1, "done event should emit")
        assert_eq(done_events[1].processed, 2)
        assert_eq(#error_events, 0)
        assert_false(runner:isRunning(), "runner should stop after done")
        assert_true(mock_kr.ffiutil.allReaped(), "completed child must be reaped (no zombie)")

        -- Now test cancel() sends SIGTERM (not SIGKILL) and prevents further callbacks
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = { '{"event":"progress","scope_id":1,"chapter_idx":3,"done":1,"total":3}\n' },
            stay_open = true,
        })
        local post_cancel_errors = 0
        local post_cancel_done = 0
        runner:startAsync({ "sync-chapters", "--scope", "1" }, {
            on_done = function() post_cancel_done = post_cancel_done + 1 end,
            on_error = function() post_cancel_errors = post_cancel_errors + 1 end,
        })
        assert_true(runner:isRunning())
        mock_kr.UIManager:advanceTime(0.5)
        runner:cancel()
        assert_false(runner:isRunning(), "cancel() must clear running state")
        assert_eq(#mock_kr.ffiutil._terminated, 1, "cancel() must send SIGTERM")
        assert_eq(mock_kr.ffiutil._terminated[1].signal, "SIGTERM")
        assert_eq(#mock_kr.ffiutil._killed, 0, "cancel() must not jump straight to SIGKILL")

        mock_kr.UIManager:advanceTime(5.0)
        assert_eq(post_cancel_errors, 0, "cancel() must not emit error")
        assert_eq(post_cancel_done, 0, "cancel() must not emit done")
        assert_true(mock_kr.ffiutil.allReaped(), "cancelled child must be reaped")
    end)
end)

-- ============================================================================
-- Test 3: silent when non-EPUB, no scope, or backward page turn
-- ============================================================================
test("test_state_machine_silent_when_no_scope_or_backward_page", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local plugin_dir = dir .. "/plugin"
        create_mock_binary(plugin_dir .. "/bin/casebook-core", "casebook-core 0.1.0", "755")

        -- Subcase A: non-EPUB document is completely disabled
        local txt_ui = mock_kr.buildMockUI({ file = dir .. "/notes.txt", total_pages = 20 })
        local txt_plugin = CasebookPlugin:new({
            ui = txt_ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        txt_plugin:onReaderReady()
        txt_plugin:onPageUpdate(5)
        mock_kr.UIManager:advanceTime(10)
        assert_false(txt_plugin.enabled, "non-EPUB must disable plugin")
        assert_eq(#mock_kr.ffiutil._spawned, 0)
        assert_nil(txt_ui._highlight_handlers["casebook_lookup"], "non-EPUB must not register highlight button")

        -- Subcase B: EPUB with NO scopes -> completely silent
        local epub1 = dir .. "/book_no_scope.EPUB"
        local db1 = dir .. "/book_no_scope.sdr/casebook.sqlite"
        os.execute('mkdir -p "' .. dir .. '/book_no_scope.sdr"')
        mock_kr.DocSettings:setSidecarDir(epub1, dir .. "/book_no_scope.sdr")
        local toc1, pages1 = make_toc(5, 10)
        local ui1 = mock_kr.buildMockUI({
            file = epub1,
            toc = toc1,
            pages = pages1,
            total_pages = 50,
            initial_page = 1,
        })
        local p1 = CasebookPlugin:new({
            ui = ui1,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        p1:onReaderReady()
        assert_true(p1.enabled, "case-insensitive .EPUB must enable plugin")
        p1:onPageUpdate(15) -- chapter 2
        mock_kr.UIManager:advanceTime(6)
        assert_eq(#mock_kr.ffiutil._spawned, 0, "no scope must spawn 0 processes")
        assert_false(mock_kr.UIManager:isShown(p1.pin), "no scope must not show pin")
        local hl_entry = ui1._highlight_handlers["casebook_lookup"]({ selected_text = { text = "林晚" } })
        assert_false(hl_entry.show_in_highlight_dialog_func(), "highlight button hidden when no matching scope")

        -- Subcase C: EPUB with Scope [1, 5], ch1..3 complete, backward page turn ch3 -> ch1
        local epub2 = dir .. "/book_with_scope.epub"
        local sdr2 = dir .. "/book_with_scope.sdr"
        os.execute('mkdir -p "' .. sdr2 .. '"')
        mock_kr.DocSettings:setSidecarDir(epub2, sdr2)
        local db2 = sdr2 .. "/casebook.sqlite"
        setup_db(db2, 5, {
            { id = 1, label = "全书", start_idx = 1, end_idx = 5 },
        }, {
            { scope_id = 1, chapter_idx = 1, status = "complete", indexed_up_to_pos = 2000 },
            { scope_id = 1, chapter_idx = 2, status = "complete", indexed_up_to_pos = 10002000 },
            { scope_id = 1, chapter_idx = 3, status = "complete", indexed_up_to_pos = 20002000 },
        })
        local toc2, pages2 = make_toc(5, 10)
        local ui2 = mock_kr.buildMockUI({
            file = epub2,
            toc = toc2,
            pages = pages2,
            total_pages = 50,
            initial_page = 25, -- chapter 3
        })
        local p2 = CasebookPlugin:new({
            ui = ui2,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        p2:onReaderReady()
        -- Backward turn from ch3 (page 25) to ch1 (page 3)
        ui2:setPage(3)
        p2:onPageUpdate(3)
        mock_kr.UIManager:advanceTime(6)
        assert_eq(#mock_kr.ffiutil._spawned, 0, "backward page turn must spawn 0 API tasks")
        assert_false(mock_kr.UIManager:isShown(p2.pin))
    end)
end)

-- ============================================================================
-- Test 4: 1..2 chapters auto-sync after 4s debounce & passive offline skip
-- ============================================================================
test("test_state_machine_auto_sync_1_to_2_chapters_after_4s_debounce", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local plugin_dir = dir .. "/plugin"
        create_mock_binary(plugin_dir .. "/bin/casebook-core", "casebook-core 0.1.0", "755")

        local epub = dir .. "/novel.epub"
        local sdr = dir .. "/novel.sdr"
        os.execute('mkdir -p "' .. sdr .. '"')
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"
        setup_db(db_path, 5, {
            { id = 1, label = "全书", start_idx = 1, end_idx = 5 },
        }, {
            { scope_id = 1, chapter_idx = 1, status = "pending" },
            { scope_id = 1, chapter_idx = 2, status = "pending" },
        })

        local toc, pages = make_toc(5, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 50,
            initial_page = 1,
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        -- Offline test first: enter ch2 (K = 1 <= 2), wait 4s -> silent skip, NO Wi-Fi dialog
        mock_kr.NetworkMgr:setConnected(false)
        ui:setPage(11) -- ch2
        plugin:onPageUpdate(11)
        mock_kr.UIManager:advanceTime(4.5)
        assert_eq(#mock_kr.ffiutil._spawned, 0, "offline must silently skip")
        assert_eq(mock_kr.NetworkMgr.wifi_prompt_count, 0, "must never prompt Wi-Fi dialog")
        assert_eq(#mock_kr.InfoMessage._history, 0, "offline skip must not pop InfoMessage")

        -- Online test: move to ch3 (K = 2 <= 2: chapters 1 and 2 pending)
        mock_kr.NetworkMgr:setConnected(true)
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                '{"event":"progress","scope_id":1,"chapter_idx":1,"title":"第1章","done":1,"total":2}\n',
                "",
                '{"event":"progress","scope_id":1,"chapter_idx":2,"title":"第2章","done":2,"total":2}\n'
                    .. '{"event":"done","scope_id":1,"processed":2}\n',
            },
        })

        ui:setPage(21) -- ch3
        plugin:onPageUpdate(21)

        -- After 2s debounce: must NOT trigger yet
        mock_kr.UIManager:advanceTime(2.0)
        assert_eq(#mock_kr.ffiutil._spawned, 0, "must wait full 4s debounce before spawning")

        -- Advance remaining 2s (total 4s): triggers sync-chapters --from 1 --to 2
        mock_kr.UIManager:advanceTime(2.0)
        assert_eq(#mock_kr.ffiutil._spawned, 1, "should spawn sync-chapters at 4s")
        local args = mock_kr.ffiutil._spawned[1].args
        local joined = table.concat(args, " ")
        assert_true(joined:find("sync-chapters", 1, true) ~= nil)
        assert_true(joined:find("--from 1 --to 2", 1, true) ~= nil, "expected --from 1 --to 2, got: " .. joined)
        assert_true(mock_kr.UIManager:isShown(plugin.pin), "pin must show while running")
        assert_eq(plugin.pin.state, "running")
        assert_false(plugin.pin.modal, "pin must be non-modal")

        -- Poll 1 (0.5s): progress 1/2
        mock_kr.UIManager:advanceTime(0.5)
        assert_eq(plugin.pin.state, "running")
        assert_true(plugin.pin.text:find("1/2", 1, true) ~= nil)

        -- Poll 2 (0.5s): progress 2/2 + done -> ready
        mock_kr.UIManager:advanceTime(0.5)
        assert_eq(plugin.pin.state, "ready")
        assert_true(mock_kr.UIManager:isShown(plugin.pin))

        -- Silent auto-sync ready badge auto-dismisses after 2s
        mock_kr.UIManager:advanceTime(2.1)
        assert_false(mock_kr.UIManager:isShown(plugin.pin), "silent ready pin must auto-dismiss after 2s")
    end)
end)

-- ============================================================================
-- Test 5 (Review Focus #5): Jump >2 chapters -> pending_confirm -> flip back cancels,
-- and short-story Scope end boundary stops cleanly without spilling into next story
-- ============================================================================
test("test_state_machine_jump_cancel_and_scope_end_boundary", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local plugin_dir = dir .. "/plugin"
        create_mock_binary(plugin_dir .. "/bin/casebook-core", "casebook-core 0.1.0", "755")

        -- Part 1: Jump from chapter 2 to chapter 20 (18 chapters backlog) -> pending_confirm -> flip back cancels
        local epub1 = dir .. "/long.epub"
        local sdr1 = dir .. "/long.sdr"
        os.execute('mkdir -p "' .. sdr1 .. '"')
        mock_kr.DocSettings:setSidecarDir(epub1, sdr1)
        local db1 = sdr1 .. "/casebook.sqlite"
        setup_db(db1, 22, {
            { id = 1, label = "长篇", start_idx = 1, end_idx = nil },
        }, {
            { scope_id = 1, chapter_idx = 1, status = "complete", indexed_up_to_pos = 2000 },
        })

        local toc1, pages1 = make_toc(22, 10)
        local ui1 = mock_kr.buildMockUI({
            file = epub1,
            toc = toc1,
            pages = pages1,
            total_pages = 220,
            initial_page = 11, -- chapter 2
        })
        local p1 = CasebookPlugin:new({
            ui = ui1,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        p1:onReaderReady()

        -- Jump to chapter 20 (page 191) and stay 4s
        ui1:setPage(191)
        p1:onPageUpdate(191)
        mock_kr.UIManager:advanceTime(4.1)

        assert_eq(#mock_kr.ffiutil._spawned, 0, "jump > 2 chapters must NOT auto-start sync-chapters")
        assert_true(mock_kr.UIManager:isShown(p1.pin), "pin must be shown in pending_confirm")
        assert_eq(p1.pin.state, "pending_confirm")
        assert_eq(p1.pin.text, "待补齐 18 章")

        -- Reader flips back to chapter 2 (page 11): K <= 0 -> pending_confirm & pin auto-cancel, 0 cost
        ui1:setPage(11)
        p1:onPageUpdate(11)
        mock_kr.UIManager:advanceTime(4.1)
        assert_false(mock_kr.UIManager:isShown(p1.pin), "flipping back must auto-dismiss pending_confirm pin")
        assert_nil(p1._pending_confirm, "pending_confirm state must be cleared")
        assert_eq(#mock_kr.ffiutil._spawned, 0, "flipping back must result in 0 API calls")

        -- Part 2: Short-story Scope [1, 3], ch1 & ch2 complete, reader finishes ch3 and enters ch4
        mock_kr.ffiutil.reset()
        local epub2 = dir .. "/anthology.epub"
        local sdr2 = dir .. "/anthology.sdr"
        os.execute('mkdir -p "' .. sdr2 .. '"')
        mock_kr.DocSettings:setSidecarDir(epub2, sdr2)
        local db2 = sdr2 .. "/casebook.sqlite"
        setup_db(db2, 6, {
            { id = 1, label = "第一篇", start_idx = 1, end_idx = 3 },
        }, {
            { scope_id = 1, chapter_idx = 1, status = "complete", indexed_up_to_pos = 2000 },
            { scope_id = 1, chapter_idx = 2, status = "complete", indexed_up_to_pos = 10002000 },
        })

        local toc2, pages2 = make_toc(6, 10)
        local ui2 = mock_kr.buildMockUI({
            file = epub2,
            toc = toc2,
            pages = pages2,
            total_pages = 60,
            initial_page = 25, -- chapter 3
        })
        local p2 = CasebookPlugin:new({
            ui = ui2,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        p2:onReaderReady()

        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                '{"event":"progress","scope_id":1,"chapter_idx":3,"title":"第3章","done":1,"total":1}\n'
                    .. '{"event":"done","scope_id":1,"processed":1}\n',
            },
            on_spawn = function()
                -- Simulate Rust updating chapter 3 to complete in SQLite
                local c = mock_sq3.open(db2)
                c:exec("INSERT OR REPLACE INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) VALUES (1, 3, 'complete', 20002000, 0);")
                c:close()
            end,
        })

        -- Reader enters chapter 4 (page 31) and stays 4s
        ui2:setPage(31)
        p2:onPageUpdate(31)
        mock_kr.UIManager:advanceTime(4.1)

        assert_eq(#mock_kr.ffiutil._spawned, 1, "leaving scope end_chapter_idx should finalize ch3 only")
        local joined2 = table.concat(mock_kr.ffiutil._spawned[1].args, " ")
        assert_true(joined2:find("--from 3 --to 3", 1, true) ~= nil, "must only sync --from 3 --to 3, got: " .. joined2)

        -- Finish polling & auto-dismiss
        mock_kr.UIManager:advanceTime(3.0)
        assert_false(mock_kr.UIManager:isShown(p2.pin))

        -- Continue reading chapter 4 and chapter 5: complete silence, never touch chapter 4
        ui2:setPage(35) -- ch4
        p2:onPageUpdate(35)
        mock_kr.UIManager:advanceTime(5.0)
        ui2:setPage(41) -- ch5
        p2:onPageUpdate(41)
        mock_kr.UIManager:advanceTime(5.0)

        assert_eq(#mock_kr.ffiutil._spawned, 1, "reading outside scope in ch4/ch5 must remain completely silent")
        assert_false(mock_kr.UIManager:isShown(p2.pin))
    end)
end)

-- ============================================================================
-- Test 6: onSuspend and onCloseDocument cancel running child & timers
-- ============================================================================
test("test_suspend_and_close_cancels_running_child", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local plugin_dir = dir .. "/plugin"
        create_mock_binary(plugin_dir .. "/bin/casebook-core", "casebook-core 0.1.0", "755")

        local epub = dir .. "/suspend.epub"
        local sdr = dir .. "/suspend.sdr"
        os.execute('mkdir -p "' .. sdr .. '"')
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"
        setup_db(db_path, 4, {
            { id = 1, label = "全书", start_idx = 1, end_idx = 4 },
        }, {
            { scope_id = 1, chapter_idx = 1, status = "pending" },
        })

        local toc, pages = make_toc(4, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 40,
            initial_page = 1,
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        -- Trigger running child via transition to ch2
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = { "" },
            stay_open = true,
        })
        ui:setPage(11)
        plugin:onPageUpdate(11)
        mock_kr.UIManager:advanceTime(4.1)
        assert_true(plugin.runner:isRunning(), "child should be running")

        -- onSuspend must cancel running child with SIGTERM
        plugin:onSuspend()
        assert_false(plugin.runner:isRunning(), "onSuspend must cancel running child")
        assert_eq(#mock_kr.ffiutil._terminated, 1, "onSuspend must send SIGTERM")

        -- Start another child and test onCloseDocument
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = { "" },
            stay_open = true,
        })
        ui:setPage(21)
        plugin:onPageUpdate(21)
        mock_kr.UIManager:advanceTime(4.1)
        assert_true(plugin.runner:isRunning())

        plugin:onCloseDocument()
        assert_false(plugin.runner:isRunning(), "onCloseDocument must cancel running child")
        assert_eq(#mock_kr.ffiutil._terminated, 2, "onCloseDocument must send SIGTERM")
        assert_false(mock_kr.UIManager:isShown(plugin.pin), "onCloseDocument must dismiss pin")
    end)
end)

-- ============================================================================
-- Test 7: resolveCurrentPos caching/fallback, highlight lookup, openDossier fallback
-- ============================================================================
test("test_resolve_current_pos_cache_fallback_and_highlight_lookup", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local plugin_dir = dir .. "/plugin"
        local bin_path = plugin_dir .. "/bin/casebook-core"
        local locate_calls = 0

        -- Mock binary that handles locate based on anchor text
        write_file(bin_path, [[#!/bin/sh
if [ "$1" = "--version" ]; then
    echo "casebook-core 0.1.0"
    exit 0
fi
if [ "$1" = "locate" ]; then
    anchor_file=""
    prev=""
    for arg in "$@"; do
        if [ "$prev" = "--anchor-file" ]; then
            anchor_file="$arg"
        fi
        prev="$arg"
    done
    if grep -q "林晚推开木门" "$anchor_file" 2>/dev/null; then
        echo '{"event":"locate","pos":1234,"matched":true}'
    else
        echo '{"event":"locate","pos":500,"matched":false}'
    fi
    exit 0
fi
echo '{"event":"error","code":"unknown","message":"unknown command"}'
exit 1
]])
        os.execute('chmod 755 "' .. bin_path .. '"')

        local epub = dir .. "/lookup.epub"
        local sdr = dir .. "/lookup.sdr"
        os.execute('mkdir -p "' .. sdr .. '"')
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"
        setup_db(db_path, 3, {
            { id = 1, label = "第一篇", start_idx = 1, end_idx = 2 },
        })

        -- Insert entity visible at pos 1000
        local conn = mock_sq3.open(db_path)
        conn:exec([[
            INSERT INTO entities (id, scope_id, code, canonical_name, importance, first_seen_pos, chapter_idx, is_partial)
            VALUES (1, 1, 'E1', '林晚', 'major', 100, 1, 0);
            INSERT INTO entity_identities (scope_id, entity_id, unlock_pos, chapter_idx, identity_text, status, quote, is_partial)
            VALUES (1, 1, 100, 1, '刑警队法医', 'alive', '法医林晚', 0);
        ]])
        conn:close()

        local toc, pages = make_toc(3, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 30,
            initial_page = 3,
            page_texts = {
                ["xp_page_3..xp_page_4"] = "夜雨滂沱，林晚推开木门走进大厅。",
                ["xp_page_4..xp_page_5"] = "这段文本在EPUB中失配了。",
            },
            chapter_texts = {
                ["xp_page_1..xp_page_5"] = "第一章从头到第4页的完整兜底文本。",
            },
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        -- Wrap runner:runSync to count calls
        local orig_run_sync = plugin.runner.runSync
        plugin.runner.runSync = function(r, args)
            locate_calls = locate_calls + 1
            return orig_run_sync(r, args)
        end

        -- Primary anchor path succeeds and caches for page 3
        local pos1 = plugin:resolveCurrentPos(3)
        assert_true(pos1.matched)
        assert_eq(pos1.pos, 1234)
        assert_eq(locate_calls, 1)

        local pos1_cached = plugin:resolveCurrentPos(3)
        assert_eq(pos1_cached.pos, 1234)
        assert_eq(locate_calls, 1, "same page must use memory cache")

        -- Flipping to page 4 invalidates cache and triggers fallback text when unmatched
        ui:setPage(4)
        plugin:onPageUpdate(4)
        local pos2 = plugin:resolveCurrentPos(4)
        assert_false(pos2.matched)
        assert_eq(locate_calls, 2)
        assert_eq(pos2.fallback_text, "第一章从头到第4页的完整兜底文本。")

        -- Highlight button visible in scope chapter 1, hidden outside scope in chapter 3
        local hl_fn = ui._highlight_handlers["casebook_lookup"]
        assert_not_nil(hl_fn)
        local hl_item = hl_fn({ selected_text = { text = "“林晚”" } })
        assert_true(hl_item.show_in_highlight_dialog_func(), "highlight button visible inside scope")
        assert_eq(#plugin:handleHighlightLookup("“林晚”"), 0, "failed locate must not reveal entries at the guessed position")
        ui:setPage(3)
        local matches = plugin:handleHighlightLookup("“林晚”")
        assert_eq(#matches, 1)
        assert_eq(matches[1].canonical_name, "林晚")

        -- Graceful fallback when dossier_ui is not present
        local orig_preload = package.preload["dossier_ui"]
        local orig_loaded = package.loaded["dossier_ui"]
        package.loaded["dossier_ui"] = nil
        package.preload["dossier_ui"] = function()
            error("simulated missing dossier_ui")
        end
        plugin:openDossier()
        assert_true(#mock_kr.InfoMessage._history >= 1, "openDossier should fall back cleanly without dossier_ui")
        package.preload["dossier_ui"] = orig_preload
        package.loaded["dossier_ui"] = orig_loaded

        -- Outside scope (chapter 3, page 21): highlight button hidden
        ui:setPage(21)
        assert_false(hl_item.show_in_highlight_dialog_func(), "highlight button hidden outside scope")
    end)
end)

-- ============================================================================
-- Test 8: confirmPendingSync (persistent ready) & on_error/offline -> paused -> retry
-- ============================================================================
test("test_confirm_pending_sync_persistent_ready_and_error_offline_retry", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local plugin_dir = dir .. "/plugin"
        create_mock_binary(plugin_dir .. "/bin/casebook-core", "casebook-core 0.1.0", "755")

        local epub = dir .. "/confirm.epub"
        local sdr = dir .. "/confirm.sdr"
        os.execute('mkdir -p "' .. sdr .. '"')
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"
        setup_db(db_path, 6, {
            { id = 1, label = "全书", start_idx = 1, end_idx = 6 },
        }, {
            { scope_id = 1, chapter_idx = 1, status = "complete", indexed_up_to_pos = 2000 },
        })

        local toc, pages = make_toc(6, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 60,
            initial_page = 1,
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        -- Jump to chapter 5 (chapters 2..4 pending = 3 > 2) -> pending_confirm
        ui:setPage(41)
        plugin:onPageUpdate(41)
        mock_kr.UIManager:advanceTime(4.1)
        assert_eq(plugin.pin.state, "pending_confirm")
        assert_eq(plugin.pin.text, "待补齐 3 章")

        -- Tap Pin -> ConfirmBox shown -> confirm while offline -> paused with ConfirmBox retry
        mock_kr.NetworkMgr:setConnected(false)
        plugin.pin:onTapPin()
        assert_eq(#mock_kr.ConfirmBox._history, 1, "tapping pending_confirm must show ConfirmBox")
        mock_kr.ConfirmBox._history[1].ok_callback()

        assert_eq(#mock_kr.ffiutil._spawned, 0, "offline confirm must not spawn")
        assert_eq(plugin.pin.state, "paused", "user-triggered offline must enter paused")

        -- Tap paused Pin -> ConfirmBox retry -> bring network online -> error event -> retry again -> ready persistent
        mock_kr.NetworkMgr:setConnected(true)
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                '{"event":"error","scope_id":1,"chapter_idx":2,"code":"network","message":"timeout"}\n',
            },
        })
        plugin.pin:onTapPin()
        assert_eq(#mock_kr.ConfirmBox._history, 2, "tapping offline paused pin must open retry ConfirmBox")
        mock_kr.ConfirmBox._history[2].ok_callback()
        assert_eq(#mock_kr.ffiutil._spawned, 1)

        mock_kr.UIManager:advanceTime(0.5)
        assert_eq(plugin.pin.state, "paused", "error event must transition pin to paused")

        -- Retry after error succeeds
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                '{"event":"progress","scope_id":1,"chapter_idx":2,"title":"第2章","done":1,"total":3}\n',
                '{"event":"done","scope_id":1,"processed":3}\n',
            },
        })
        plugin.pin:onTapPin()
        assert_eq(#mock_kr.ConfirmBox._history, 3)
        mock_kr.ConfirmBox._history[3].ok_callback()
        assert_eq(#mock_kr.ffiutil._spawned, 2)

        mock_kr.UIManager:advanceTime(0.5)
        assert_eq(plugin.pin.state, "ready")
        assert_true(mock_kr.UIManager:isShown(plugin.pin))

        -- User-initiated sync ready badge stays persistent even after 5s!
        mock_kr.UIManager:advanceTime(5.0)
        assert_true(mock_kr.UIManager:isShown(plugin.pin), "user-triggered ready pin must stay persistent")
    end)
end)

-- ============================================================================
-- Test 9: Last page next_xp == nil fallback & _pos_cache cleared after scope creation
-- ============================================================================
test("test_last_page_resolve_pos_and_cache_refresh_on_new_scope", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local plugin_dir = dir .. "/plugin"
        local bin_path = plugin_dir .. "/bin/casebook-core"

        write_file(bin_path, [[#!/bin/sh
if [ "$1" = "--version" ]; then
    echo "casebook-core 0.1.0"
    exit 0
fi
if [ "$1" = "locate" ]; then
    echo '{"event":"locate","pos":10001950,"matched":true}'
    exit 0
fi
exit 1
]])
        os.execute('chmod 755 "' .. bin_path .. '"')

        local epub = dir .. "/lastpage.epub"
        local sdr = dir .. "/lastpage.sdr"
        os.execute('mkdir -p "' .. sdr .. '"')
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"

        local toc, pages = make_toc(2, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 20,
            initial_page = 20, -- exact last page of book; getPageXPointer(21) returns nil
            nil_next_xp_on_last_page = true,
            end_xpointer = "xp_end",
            page_texts = {
                ["xp_page_20..xp_end"] = "全书最后一页的末尾正文内容。",
            },
        })

        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        -- Before DB/Scope exists, resolveCurrentPos on page 20 returns pos=0, matched=false and does not poison cache
        local pre_pos = plugin:resolveCurrentPos(20)
        assert_eq(pre_pos.pos, 0)
        assert_false(pre_pos.matched)

        -- User creates DB + Scope on the same page 20 and calls refreshStore()
        setup_db(db_path, 2, {
            { id = 1, label = "全书", start_idx = 1, end_idx = 2 },
        })
        plugin:refreshStore()

        local post_pos = plugin:resolveCurrentPos(20)
        assert_true(post_pos.matched, "last page with nil next_xp must still locate via getEndXPointer")
        assert_eq(post_pos.pos, 10001950)
    end)
end)

-- ============================================================================
-- Test 10: Background sync running while reader crosses chapters rechecks on_done
-- ============================================================================
test("test_running_sync_defers_chapter_advance_and_rechecks_on_done", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local plugin_dir = dir .. "/plugin"
        create_mock_binary(plugin_dir .. "/bin/casebook-core", "casebook-core 0.1.0", "755")

        local epub = dir .. "/recheck.epub"
        local sdr = dir .. "/recheck.sdr"
        os.execute('mkdir -p "' .. sdr .. '"')
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"
        setup_db(db_path, 5, {
            { id = 1, label = "全书", start_idx = 1, end_idx = 5 },
        }, {
            { scope_id = 1, chapter_idx = 1, status = "pending" },
            { scope_id = 1, chapter_idx = 2, status = "pending" },
        })

        local toc, pages = make_toc(5, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 50,
            initial_page = 11, -- chapter 2
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        -- First sync starts for ch1 and stays running until t = 9.0s (9 empty 0.5s polls -> done on 10th)
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                "", "", "", "", "", "", "", "", "",
                '{"event":"progress","scope_id":1,"chapter_idx":1,"title":"第1章","done":1,"total":1}\n'
                    .. '{"event":"done","scope_id":1,"processed":1}\n',
            },
            on_spawn = function()
                local c = mock_sq3.open(db_path)
                c:exec("INSERT OR REPLACE INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) VALUES (1, 1, 'complete', 2000, 0);")
                c:close()
            end,
        })
        -- Second sync queued for ch2 once first finishes
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                '{"event":"progress","scope_id":1,"chapter_idx":2,"title":"第2章","done":1,"total":1}\n'
                    .. '{"event":"done","scope_id":1,"processed":1}\n',
            },
            on_spawn = function()
                local c = mock_sq3.open(db_path)
                c:exec("INSERT OR REPLACE INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) VALUES (1, 2, 'complete', 10002000, 0);")
                c:close()
            end,
        })

        plugin:onPageUpdate(11) -- enter ch2 at t = 0
        mock_kr.UIManager:advanceTime(4.0) -- t = 4.0: ch1 sync starts
        assert_eq(#mock_kr.ffiutil._spawned, 1, "first sync-chapters for ch1 started")
        assert_true(plugin.runner:isRunning())

        -- While ch1 sync is still running, reader advances to ch3 at t = 4.0 and waits 4.1s (t = 8.1s)
        ui:setPage(21)
        plugin:onPageUpdate(21)
        mock_kr.UIManager:advanceTime(4.1)

        -- At t = 8.1s: ch3 debounce has fired at t = 8.0s while ch1 is STILL running!
        assert_true(plugin.runner:isRunning(), "ch1 sync must still be running at t = 8.1s")
        assert_true(plugin._recheck_after_sync, "_recheck_after_sync must be armed when ch3 debounce fires mid-sync")
        assert_eq(plugin._pending_recheck_chapter, 3)
        assert_eq(#mock_kr.ffiutil._spawned, 1, "ch2 must not start concurrently before ch1 finishes")

        -- Advance to t = 9.2s: ch1 finishes at t = 9.0s -> on_done triggers deferred ch3 -> spawns ch2 sync!
        mock_kr.UIManager:advanceTime(1.1)
        assert_eq(#mock_kr.ffiutil._spawned, 2, "deferred ch3 transition must trigger ch2 sync after ch1 done")
        local joined2 = table.concat(mock_kr.ffiutil._spawned[2].args, " ")
        assert_true(joined2:find("--from 2 --to 2", 1, true) ~= nil, "expected --from 2 --to 2, got: " .. joined2)

        -- Test flipping back during a running sync uses updated _current_reader_chapter on_done
        mock_kr.UIManager:advanceTime(1.0) -- let ch2 finish
        assert_false(plugin.runner:isRunning())
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                "", "", "", "", "", "", "", "", "",
                '{"event":"progress","scope_id":1,"chapter_idx":3,"title":"第3章","done":1,"total":1}\n'
                    .. '{"event":"done","scope_id":1,"processed":1}\n',
            },
            on_spawn = function()
                local c = mock_sq3.open(db_path)
                c:exec("INSERT OR REPLACE INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) VALUES (1, 3, 'complete', 20002000, 0);")
                c:close()
            end,
        })
        ui:setPage(31) -- ch4 -> starts sync for ch3
        plugin:onPageUpdate(31)
        mock_kr.UIManager:advanceTime(4.0)
        assert_eq(#mock_kr.ffiutil._spawned, 3)
        -- Jump forward to ch5 (would be pending ch4), then immediately flip back to ch2 BEFORE ch3 sync ends
        ui:setPage(41)
        plugin:onPageUpdate(41)
        mock_kr.UIManager:advanceTime(4.1) -- ch5 debounce fires mid-sync
        assert_true(plugin._recheck_after_sync)
        ui:setPage(11) -- flip back to ch2 while ch3 sync is still running
        plugin:onPageUpdate(11)
        mock_kr.UIManager:advanceTime(1.5) -- ch3 sync finishes -> rechecks ch2 (K=0), does NOT sync ch4!
        assert_eq(#mock_kr.ffiutil._spawned, 3, "flipping back mid-sync must cancel abandoned ch4 sync")
    end)
end)

-- ============================================================================
-- Test 11: Nested TOC lazy fillToc, chapter mapping, and reaper SIGKILL fallback
-- ============================================================================
test("test_nested_toc_lazy_fill_and_reaper_sigkill_fallback", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local plugin_dir = dir .. "/plugin"
        create_mock_binary(plugin_dir .. "/bin/casebook-core", "casebook-core 0.1.0", "755")

        local epub = dir .. "/nested.epub"
        local sdr = dir .. "/nested.sdr"
        os.execute('mkdir -p "' .. sdr .. '"')
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"
        -- SQLite chapters table has 3 flattened leaf chapters (no Volume headers)
        setup_db(db_path, 3, {
            { id = 1, label = "全书", start_idx = 1, end_idx = 3 },
        }, {
            { scope_id = 1, chapter_idx = 1, status = "complete", indexed_up_to_pos = 2000 },
            { scope_id = 1, chapter_idx = 2, status = "pending" },
        })

        -- Nested KOReader TOC has 5 entries (with Volume 1 & Volume 2 parent headers) and starts lazy-empty
        local nested_toc = {
            { page = 1, title = "第一卷", depth = 1 },
            { page = 1, title = "第1章", depth = 2 },
            { page = 11, title = "第2章", depth = 2 },
            { page = 21, title = "第二卷", depth = 1 },
            { page = 21, title = "第3章", depth = 2 },
        }
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = nested_toc,
            lazy_toc = true,
            total_pages = 30,
            initial_page = 25, -- 第3章 (TOC index 5, real chapter_idx 3)
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        local mapped_ch = plugin:getChapterIdxForPage(25)
        assert_eq(ui.toc.fill_called, 1, "lazy empty toc must trigger fillToc()")
        assert_eq(mapped_ch, 3, "nested TOC must map page 25 to chapter_idx 3, not raw TOC index 5")

        -- Verify reaper handles delayed exit & SIGKILL fallback when child ignores SIGTERM
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = { "" },
            stay_open = true,
            ignore_sigterm = true,
        })
        local ok = plugin.runner:startAsync({ "sync-chapters", "--scope", "1" }, {})
        assert_true(ok)
        plugin.runner:cancel()
        assert_eq(#mock_kr.ffiutil._terminated, 1)
        assert_eq(mock_kr.ffiutil._terminated[1].signal, "SIGTERM")
        assert_eq(#mock_kr.ffiutil._killed, 0, "must not SIGKILL immediately")

        -- Advance past sigkill_timeout (2.0s): reaper sends SIGKILL fallback and reaps child
        mock_kr.UIManager:advanceTime(2.5)
        assert_eq(#mock_kr.ffiutil._killed, 1, "reaper must escalate to SIGKILL after timeout")
        assert_eq(mock_kr.ffiutil._killed[1].signal, "SIGKILL")
        assert_true(mock_kr.ffiutil.allReaped(), "reaped after SIGKILL fallback")
    end)
end)

-- ============================================================================
-- Test 12: Real ReaderRolling (no ui.getCurrentPage) & CreDocument last-page getTextFromPositions
-- ============================================================================
test("test_reader_rolling_without_get_current_page_and_cre_last_page_positions", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local plugin_dir = dir .. "/plugin"
        local bin_path = plugin_dir .. "/bin/casebook-core"

        write_file(bin_path, [[#!/bin/sh
if [ "$1" = "--version" ]; then
    echo "casebook-core 0.1.0"
    exit 0
fi
if [ "$1" = "locate" ]; then
    anchor_file=""
    prev=""
    for arg in "$@"; do
        if [ "$prev" = "--anchor-file" ]; then
            anchor_file="$arg"
        fi
        prev="$arg"
    done
    if grep -q "末页视口正文末尾" "$anchor_file" 2>/dev/null; then
        echo '{"event":"locate","pos":10001999,"matched":true}'
    else
        echo '{"event":"locate","pos":10001000,"matched":false}'
    fi
    exit 0
fi
exit 1
]])
        os.execute('chmod 755 "' .. bin_path .. '"')

        local epub = dir .. "/cre.epub"
        local sdr = dir .. "/cre.sdr"
        os.execute('mkdir -p "' .. sdr .. '"')
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"
        setup_db(db_path, 2, {
            { id = 1, label = "全书", start_idx = 1, end_idx = 2 },
        })

        local nil_xp_calls = 0
        local toc, pages = make_toc(2, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 20,
            initial_page = 20,
            no_ui_get_current_page = true, -- real ReaderRolling has rolling.current_page, no ui.getCurrentPage
            end_xpointer = false, -- real CreDocument has no getEndXPointer
            nil_next_xp_on_last_page = true,
            text_from_positions = function(p0, p1, do_not_draw_selection)
                assert_eq(p0.x, 0)
                assert_eq(p0.y, 0)
                assert_true(p1.x > 0 and p1.y > 0)
                assert_true(do_not_draw_selection == true, "getTextFromPositions must receive do_not_draw_selection = true")
                return { text = "末页视口正文末尾文字。", pos0 = p0, pos1 = p1 }
            end,
            chapter_texts = {
                ["xp_page_11..xp_page_20"] = "第2章前面几页内容。",
            },
        })

        local orig_get_txt = ui.document.getTextFromXPointers
        ui.document.getTextFromXPointers = function(doc, xp1, xp2)
            if xp2 == nil then
                nil_xp_calls = nil_xp_calls + 1
            end
            return orig_get_txt(doc, xp1, xp2)
        end

        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        assert_nil(ui.getCurrentPage)
        assert_eq(plugin:getCurrentPage(), 20, "must read ui.rolling.current_page when ui.getCurrentPage is absent")

        -- Primary locate via getTextFromPositions on last page
        local pos_res = plugin:resolveCurrentPos(20)
        assert_true(pos_res.matched, "CreDocument last page must locate via getTextFromPositions")
        assert_eq(pos_res.pos, 10001999)
        assert_true(ui.document._last_get_text_from_positions_args.do_not_draw_selection == true)
        assert_eq(nil_xp_calls, 0, "must never pass nil end xpointer when getTextFromPositions succeeds")

        -- Verify fallback_text combines prefix + last-page text when locate returns matched=false
        ui.document.getTextFromPositions = function(_, _, _, do_not_draw_selection)
            assert_true(do_not_draw_selection == true, "fallback getTextFromPositions must also pass do_not_draw_selection = true")
            return { text = "未命中尾页文字。" }
        end
        plugin:invalidatePosCache()
        local fb_res = plugin:resolveCurrentPos(20)
        assert_false(fb_res.matched)
        assert_eq(fb_res.fallback_text, "第2章前面几页内容。未命中尾页文字。")
        assert_eq(nil_xp_calls, 0)
    end)
end)

-- ============================================================================
-- Test 13: Blank/illustration page with bounded next_xp NEVER calls getTextFromXPointers(..., nil)
-- ============================================================================
test("test_blank_illustration_page_never_calls_nil_xpointer", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local plugin_dir = dir .. "/plugin"
        create_mock_binary(plugin_dir .. "/bin/casebook-core", "casebook-core 0.1.0", "755")

        local epub = dir .. "/illus.epub"
        local sdr = dir .. "/illus.sdr"
        os.execute('mkdir -p "' .. sdr .. '"')
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"
        setup_db(db_path, 3, {
            { id = 1, label = "全书", start_idx = 1, end_idx = 3 },
        })

        local nil_xp_calls = 0
        local toc, pages = make_toc(3, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 30,
            initial_page = 5,
            end_xpointer = false,
            page_texts = {
                ["xp_page_5..xp_page_6"] = "", -- pure illustration / blank page
            },
            chapter_texts = {
                ["xp_page_1..xp_page_6"] = "",
            },
        })

        local orig_get_txt = ui.document.getTextFromXPointers
        ui.document.getTextFromXPointers = function(doc, xp1, xp2)
            if xp2 == nil then
                nil_xp_calls = nil_xp_calls + 1
            end
            return orig_get_txt(doc, xp1, xp2)
        end

        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        local res = plugin:resolveCurrentPos(5)
        assert_false(res.matched)
        assert_nil(res.fallback_text)
        assert_eq(nil_xp_calls, 0, "blank/illustration page with next_xp MUST NEVER call getTextFromXPointers(..., nil)")
    end)
end)

-- ============================================================================
-- Test 14: _drainPendingRecheck() works on analyze-partial and test-api on_done
-- ============================================================================
test("test_drain_pending_recheck_on_partial_and_test_api_done", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local plugin_dir = dir .. "/plugin"
        create_mock_binary(plugin_dir .. "/bin/casebook-core", "casebook-core 0.1.0", "755")

        local epub = dir .. "/recheck_all.epub"
        local sdr = dir .. "/recheck_all.sdr"
        os.execute('mkdir -p "' .. sdr .. '"')
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"
        setup_db(db_path, 5, {
            { id = 1, label = "全书", start_idx = 1, end_idx = 5 },
        }, {
            { scope_id = 1, chapter_idx = 1, status = "complete", indexed_up_to_pos = 2000 },
            { scope_id = 1, chapter_idx = 2, status = "pending" },
            { scope_id = 1, chapter_idx = 3, status = "pending" },
        })

        local toc, pages = make_toc(5, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 50,
            initial_page = 11, -- ch 2
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        -- A) During analyze-partial, reader moves to ch 3 -> debounce arms _recheck_after_sync -> on_done triggers sync for ch 2
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                "", "", "", "", "", "", "", "", "",
                '{"event":"done","scope_id":1,"chapter_idx":2,"processed":1}\n',
            },
        })
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                '{"event":"progress","scope_id":1,"chapter_idx":2,"title":"第2章","done":1,"total":1}\n'
                    .. '{"event":"done","scope_id":1,"processed":1}\n',
            },
            on_spawn = function()
                local c = mock_sq3.open(db_path)
                c:exec("INSERT OR REPLACE INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) VALUES (1, 2, 'complete', 10002000, 0);")
                c:close()
            end,
        })

        local scope = plugin:ensureStore():matchScope(2)
        local started_p = plugin:startPartialAnalysis(scope, 2, { pos = 10000500, matched = true }, {})
        assert_true(started_p)
        assert_eq(plugin:getActiveTaskKind(), "partial")

        ui:setPage(21) -- ch 3
        plugin:onPageUpdate(21)
        mock_kr.UIManager:advanceTime(4.1)
        assert_true(plugin._recheck_after_sync, "ch 3 debounce during partial must arm _recheck_after_sync")
        assert_eq(#mock_kr.ffiutil._spawned, 1)

        mock_kr.UIManager:advanceTime(1.5)
        assert_eq(#mock_kr.ffiutil._spawned, 2, "partial on_done must drain _recheck_after_sync and trigger sync-chapters")
        local args2 = table.concat(mock_kr.ffiutil._spawned[2].args, " ")
        assert_true(args2:find("sync-chapters", 1, true) ~= nil)
        assert_true(args2:find("--from 2 --to 2", 1, true) ~= nil, "got: " .. args2)
        mock_kr.UIManager:advanceTime(1.0)
        assert_false(plugin.runner:isRunning())

        -- B) During test-api, reader moves to ch 4 -> debounce arms _recheck_after_sync -> on_done triggers sync for ch 3
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                "", "", "", "", "", "", "", "", "",
                '{"event":"ok"}\n',
            },
        })
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                '{"event":"progress","scope_id":1,"chapter_idx":3,"title":"第3章","done":1,"total":1}\n'
                    .. '{"event":"done","scope_id":1,"processed":1}\n',
            },
        })

        local test_ok_done = false
        local started_t = plugin:testApiConnection({
            api_key = "sk-test",
            base_url = "https://example.invalid",
            model = "deepseek-chat",
        }, {
            on_done = function() test_ok_done = true end,
        })
        assert_true(started_t)
        assert_eq(plugin:getActiveTaskKind(), "test_api")

        ui:setPage(31) -- ch 4
        plugin:onPageUpdate(31)
        mock_kr.UIManager:advanceTime(4.1)
        assert_true(plugin._recheck_after_sync, "ch 4 debounce during test-api must arm _recheck_after_sync")
        assert_eq(#mock_kr.ffiutil._spawned, 3)

        mock_kr.UIManager:advanceTime(1.5)
        assert_true(test_ok_done)
        assert_eq(#mock_kr.ffiutil._spawned, 4, "test-api on_done must drain _recheck_after_sync and trigger sync-chapters")
        local args4 = table.concat(mock_kr.ffiutil._spawned[4].args, " ")
        assert_true(args4:find("sync-chapters", 1, true) ~= nil)
        assert_true(args4:find("--from 3 --to 3", 1, true) ~= nil, "got: " .. args4)
        mock_kr.UIManager:advanceTime(1.0)
    end)
end)

-- ============================================================================
-- Test 15: Unmatched pages use the confirmed chapter boundary
-- ============================================================================
test("test_unmatched_cross_spine_pages_use_chapter_start", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local plugin_dir = dir .. "/plugin"
        create_mock_binary(plugin_dir .. "/bin/casebook-core", "casebook-core 0.1.0", "755")

        local epub = dir .. "/multi_spine.epub"
        local sdr = dir .. "/multi_spine.sdr"
        os.execute('mkdir -p "' .. sdr .. '"')
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"

        local conn = mock_sq3.open(db_path, "rwc")
        conn:exec(SCHEMA_SQL)
        conn:exec([[
            INSERT INTO chapters (chapter_idx, title, start_pos, end_pos, char_count) VALUES
                (1, '跨脊柱第1章', 100, 10000600, 1000);
            INSERT INTO scopes (id, label, start_chapter_idx, end_chapter_idx, created_at) VALUES
                (1, '跨脊柱测试', 1, 1, 1000);
            INSERT INTO meta (key, value) VALUES
                ('spine_char_counts', '[500, 800]');
        ]])
        conn:close()

        -- Chapter 1 spans pages 1..11 (span = 10 pages -> p=3 is 20%, p=7 is 60%)
        local toc = {
            { page = 1, title = "跨脊柱第1章", depth = 1, chapter_idx = 1, xpointer = "xp_page_1" },
        }
        local pages = {}
        for p = 1, 10 do
            pages[p] = 1
        end
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 10,
            initial_page = 3,
            page_texts = {}, -- empty -> forces fallback branch without locate
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        local pos_early = plugin:resolveCurrentPos(3)
        assert_false(pos_early.matched)
        assert_eq(pos_early.pos, 100, "the page ratio cannot confirm a reading position")

        ui:setPage(7)
        plugin:invalidatePosCache()
        local pos_late = plugin:resolveCurrentPos(7)
        assert_false(pos_late.matched)
        assert_eq(pos_late.pos, 100, "an unmatched later page still uses the confirmed chapter boundary")
        assert_eq(#mock_kr.ffiutil._spawned, 0)
    end)
end)

test("test_boundary_sync_skips_completed_scopes", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local epub = dir .. "/book.epub"
        local sidecar = dir .. "/book.sdr"
        mock_kr.DocSettings:setSidecarDir(epub, sidecar)
        setup_db(sidecar .. "/casebook.sqlite", 5, {
            { id = 1, label = "短篇一", start_idx = 1, end_idx = 2 },
            { id = 2, label = "短篇二", start_idx = 3, end_idx = 4 },
        }, {
            { scope_id = 1, chapter_idx = 1, status = "complete" },
            { scope_id = 2, chapter_idx = 3, status = "complete" },
            { scope_id = 2, chapter_idx = 4, status = "complete" },
        })
        local toc, pages = make_toc(5, 10)
        local plugin = CasebookPlugin:new({
            ui = mock_kr.buildMockUI({ file = epub, toc = toc, pages = pages, total_pages = 50, initial_page = 41 }),
            path = dir .. "/plugin",
            settings_dir = dir .. "/settings",
        })
        plugin:onReaderReady()
        assert_true(plugin:saveConfig({ auto_sync_max_chapters = 0 }))
        plugin:evaluateChapterTransition(5)
        assert_not_nil(plugin._pending_confirm, "crossing finished scopes must surface older pending work")
        assert_eq(plugin._pending_confirm.scope_id, 1)
        assert_eq(plugin._pending_confirm.from, 2)
        assert_eq(plugin._pending_confirm.to, 2)
    end)
end)

-- ============================================================================
-- Test 16: Adjacent short-story Scopes [1,3] & [4,6] finalize ch 3 on crossing to ch 4
-- ============================================================================
test("test_adjacent_short_story_scopes_finalize_previous_end", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local plugin_dir = dir .. "/plugin"
        create_mock_binary(plugin_dir .. "/bin/casebook-core", "casebook-core 0.1.0", "755")

        local epub = dir .. "/adjacent.epub"
        local sdr = dir .. "/adjacent.sdr"
        os.execute('mkdir -p "' .. sdr .. '"')
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"
        setup_db(db_path, 6, {
            { id = 1, label = "短篇一", start_idx = 1, end_idx = 3, created_at = 1000 },
            { id = 2, label = "短篇二", start_idx = 4, end_idx = 6, created_at = 1100 },
        }, {
            { scope_id = 1, chapter_idx = 1, status = "complete", indexed_up_to_pos = 2000 },
            { scope_id = 1, chapter_idx = 2, status = "complete", indexed_up_to_pos = 10002000 },
            { scope_id = 1, chapter_idx = 3, status = "pending" },
        })

        local toc, pages = make_toc(6, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 60,
            initial_page = 25, -- ch 3 (end of Scope 1)
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                '{"event":"progress","scope_id":1,"chapter_idx":3,"title":"第3章","done":1,"total":1}\n'
                    .. '{"event":"done","scope_id":1,"processed":1}\n',
            },
            on_spawn = function()
                local c = mock_sq3.open(db_path)
                c:exec("INSERT OR REPLACE INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) VALUES (1, 3, 'complete', 20002000, 0);")
                c:close()
            end,
        })

        -- Flip directly from ch 3 (Scope 1) into ch 4 (start of adjacent Scope 2)
        ui:setPage(31)
        plugin:onPageUpdate(31)
        mock_kr.UIManager:advanceTime(4.1)

        assert_eq(#mock_kr.ffiutil._spawned, 1, "entering adjacent Scope 2 ch 4 must still finalize Scope 1 ch 3")
        local args_str = table.concat(mock_kr.ffiutil._spawned[1].args, " ")
        assert_true(args_str:find("--scope 1", 1, true) ~= nil, "expected --scope 1, got: " .. args_str)
        assert_true(args_str:find("--from 3 --to 3", 1, true) ~= nil, "expected --from 3 --to 3, got: " .. args_str)
        mock_kr.UIManager:advanceTime(3.0)

        -- Also verify boundary backlog > max_auto enters pending_confirm and survives page turns in ch 4
        local w = mock_sq3.open(db_path, "rw")
        w:exec([[
            INSERT OR REPLACE INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) VALUES
                (1, 1, 'pending', 0, 0),
                (1, 2, 'pending', 0, 0),
                (1, 3, 'pending', 0, 0);
        ]])
        w:close()
        plugin:refreshStore()
        plugin:evaluateChapterTransition(4)
        assert_not_nil(plugin._pending_confirm, "boundary backlog > max_auto must set _pending_confirm")
        assert_eq(plugin._pending_confirm.scope_id, 1)
        assert_eq(plugin._pending_confirm.count, 3)

        -- Turning page inside ch 4 must NOT erroneously dismiss Scope 1's boundary _pending_confirm
        ui:setPage(32)
        plugin:onPageUpdate(32)
        assert_not_nil(plugin._pending_confirm, "turning page in ch 4 must preserve boundary _pending_confirm")
    end)
end)

-- ============================================================================
-- Test 17: deleteScope/createScope cancel running task, runner stderr tolerance, whitespace page_text, highlight close
-- ============================================================================
test("test_cancel_on_scope_ops_runner_stderr_whitespace_and_highlight_close", function()
    with_temp_env(function(dir)
        local CasebookPlugin = require("main")
        local Runner = require("runner")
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
if cmd == "locate":
    sys.stderr.write("[casebook-core] diagnostic warning on stderr\n")
    sys.stdout.write("non-json stdout noise\n")
    sys.stdout.write(json.dumps({"event": "locate", "pos": 555, "matched": True}) + "\n")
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
if cmd == "create-scope":
    db = get_arg("--db")
    label = get_arg("--label")
    start = int(get_arg("--start"))
    conn = sqlite3.connect(db)
    cur = conn.execute("INSERT INTO scopes (label, start_chapter_idx, end_chapter_idx, created_at) VALUES (?, ?, NULL, 1000)", (label, start))
    sid = cur.lastrowid
    conn.commit()
    conn.close()
    print(json.dumps({"event": "scope_created", "scope_id": sid}))
    sys.exit(0)
sys.exit(1)
]]))
        os.execute('chmod 755 "' .. bin_path .. '"')

        local epub = dir .. "/misc.epub"
        local sdr = dir .. "/misc.sdr"
        os.execute('mkdir -p "' .. sdr .. '"')
        mock_kr.DocSettings:setSidecarDir(epub, sdr)
        local db_path = sdr .. "/casebook.sqlite"
        setup_db(db_path, 4, {
            { id = 1, label = "旧案卷", start_idx = 1, end_idx = 4 },
        }, {
            { scope_id = 1, chapter_idx = 1, status = "pending" },
        })
        local w = mock_sq3.open(db_path, "rw")
        w:exec("INSERT INTO entities (id, scope_id, code, canonical_name, importance, first_seen_pos, chapter_idx, is_partial) VALUES (1, 1, 'E1', '林晚', 'major', 100, 1, 0);")
        w:close()

        local toc, pages = make_toc(4, 10)
        local ui = mock_kr.buildMockUI({
            file = epub,
            toc = toc,
            pages = pages,
            total_pages = 40,
            initial_page = 11,
            page_texts = {
                ["xp_page_11..xp_page_12"] = "   \n\t  ", -- whitespace-only page must skip locate
                ["xp_page_12..xp_page_13"] = "林晚点亮油灯。",
            },
        })
        local plugin = CasebookPlugin:new({
            ui = ui,
            path = plugin_dir,
            settings_dir = dir .. "/settings",
            tmp_bin_path = dir .. "/tmp_casebook_core",
        })
        plugin:onReaderReady()

        -- 1) Whitespace-only page_text must NOT call locate
        local run_sync_calls = 0
        local orig_run_sync = plugin.runner.runSync
        plugin.runner.runSync = function(r, args)
            run_sync_calls = run_sync_calls + 1
            return orig_run_sync(r, args)
        end
        local ws_pos = plugin:resolveCurrentPos(11)
        assert_eq(run_sync_calls, 0, "whitespace-only page_text must not invoke locate")
        assert_false(ws_pos.matched)

        -- 2) Non-whitespace page_text invokes locate; stderr + extra stdout line do NOT break JSON parsing
        ui:setPage(12)
        plugin:invalidatePosCache()
        local ok_pos = plugin:resolveCurrentPos(12)
        assert_eq(run_sync_calls, 1)
        assert_true(ok_pos.matched)
        assert_eq(ok_pos.pos, 555)

        -- 3) Highlight lookup closes this_highlight_dialog cleanly
        local closed_by_on_close = false
        local hl_dlg = {
            selected_text = { text = "林晚" },
            onClose = function() closed_by_on_close = true end,
        }
        mock_kr.UIManager:show(hl_dlg)
        local hl_item = ui._highlight_handlers["casebook_lookup"](hl_dlg)
        hl_item.callback()
        assert_true(closed_by_on_close, "highlight callback must call this_highlight_dialog:onClose")
        assert_false(mock_kr.UIManager:isShown(hl_dlg), "highlight callback must close dialog via UIManager")
        local loaded_ui = package.loaded["dossier_ui"]
        if loaded_ui and loaded_ui.getActiveInstance() then
            loaded_ui.getActiveInstance():onClose()
        end

        -- 4) Running sync is cancelled before deleteScope and createScope
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = { "" },
            stay_open = true,
        })
        ui:setPage(11)
        plugin:onPageUpdate(11)
        mock_kr.UIManager:advanceTime(4.1)
        assert_true(plugin.runner:isRunning())
        plugin._recheck_after_sync = true
        plugin._pending_recheck_chapter = 3

        local del_ok, del_err = plugin:deleteScope(1)
        assert_true(del_ok, "deleteScope should succeed: " .. tostring(del_err))
        assert_false(plugin.runner:isRunning(), "deleteScope must cancel running task")
        assert_nil(plugin._active_task_kind)
        assert_false(plugin._recheck_after_sync)
        assert_eq(#mock_kr.ffiutil._terminated, 1, "deleteScope must send SIGTERM to running task")

        -- Same for createScope while a task is running
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = { "" },
            stay_open = true,
        })
        plugin:testApiConnection({ api_key = "sk", base_url = "https://x", model = "m" }, {})
        assert_true(plugin.runner:isRunning())
        mock_kr.ffiutil.enqueueSubProcessScript({
            chunks = {
                '{"event":"progress","scope_id":2,"chapter_idx":1,"title":"第1章","done":1,"total":1}\n'
                    .. '{"event":"done","scope_id":2,"processed":1}\n',
            },
        })
        local new_sc, meta_sc = plugin:createScope("新案卷", 1, nil)
        assert_not_nil(new_sc, "createScope should succeed after cancelling running task: " .. tostring(meta_sc))
        assert_eq(#mock_kr.ffiutil._terminated, 2, "createScope must send SIGTERM to running task")
        mock_kr.UIManager:advanceTime(3.0)
        assert_false(plugin.runner:isRunning())
    end)
end)
