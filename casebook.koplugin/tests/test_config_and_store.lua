-- Tests for _meta.lua, config.lua, and store.lua (compatible with Lua 5.1/LuaJIT and Lua 5.4)

local mock_sq3 = require("mock_sq3")

-- Preload mock_sq3 as KOReader's lua-ljsqlite3 so store.lua exercises its real require path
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
local function make_temp_dir(prefix)
    temp_seq = temp_seq + 1
    local dir = string.format("/tmp/%s_%d_%d", prefix, os.time(), temp_seq)
    os.execute('mkdir -p "' .. dir .. '"')
    return dir
end

local function remove_dir(dir)
    if dir and dir:match("^/tmp/") then
        os.execute('rm -rf "' .. dir .. '"')
    end
end

local function with_temp_db(fn)
    local dir = make_temp_dir("cb_test_db")
    local db_path = dir .. "/casebook.sqlite"
    local ok, err = pcall(function()
        local conn = mock_sq3.open(db_path, "rwc")
        conn:exec(SCHEMA_SQL)
        conn:close()
        fn(db_path, dir)
    end)
    remove_dir(dir)
    if not ok then
        error(err, 0)
    end
end

local function contains_str(list, target)
    if not list then
        return false
    end
    for _, v in ipairs(list) do
        if v == target then
            return true
        end
    end
    return false
end

test("test_meta_fields", function()
    local meta = require("_meta")
    assert_eq(meta.name, "casebook")
    assert_eq(meta.fullname, "案卷手册")
    assert_eq(meta.version, "0.1.0")
end)

test("test_config_defaults_and_roundtrip", function()
    local config = require("config")
    local dir = make_temp_dir("cb_test_cfg")
    local ok, err = pcall(function()
        assert_eq(config.getConfigPath(dir .. "/"), dir .. "/casebook.json")
        assert_eq(config.getConfigPath(dir), dir .. "/casebook.json")

        local defaults = config.load(dir)
        assert_eq(defaults.base_url, "https://api.deepseek.com/chat/completions")
        assert_eq(defaults.model, "deepseek-chat")
        assert_eq(defaults.auto_sync_max_chapters, 2)
        assert_eq(defaults.api_key, "")

        local to_save = {
            api_key = "sk-test-\"123\"\\abc",
            base_url = "https://custom.example.com/v1/chat/completions",
            model = "deepseek-reasoner",
            auto_sync_max_chapters = 3,
            custom_note = "测试中文\"引号\"\n换行",
        }
        local saved, save_err = config.save(dir, to_save)
        assert_true(saved, "save should succeed: " .. tostring(save_err))
        assert_nil(save_err)

        local loaded = config.load(dir)
        assert_eq(loaded.api_key, to_save.api_key)
        assert_eq(loaded.base_url, to_save.base_url)
        assert_eq(loaded.model, to_save.model)
        assert_eq(loaded.auto_sync_max_chapters, 3)
        assert_eq(loaded.custom_note, to_save.custom_note)

        -- Malformed JSON falls back cleanly to defaults
        local f = assert(io.open(config.getConfigPath(dir), "w"))
        f:write("{bad json")
        f:close()
        local fallback = config.load(dir)
        assert_eq(fallback.base_url, "https://api.deepseek.com/chat/completions")
        assert_eq(fallback.model, "deepseek-chat")
        assert_eq(fallback.auto_sync_max_chapters, 2)

        -- Saving to missing directory fails cleanly
        local bad_ok, bad_err = config.save(dir .. "/no_such_subdir", to_save)
        assert_false(bad_ok)
        assert_not_nil(bad_err)
    end)
    remove_dir(dir)
    if not ok then
        error(err, 0)
    end
end)

test("test_store_scope_matching_prefers_narrowest_and_respects_end", function()
    local Store = require("store")
    with_temp_db(function(db_path)
        local w = mock_sq3.open(db_path, "rw")
        w:exec([[
            INSERT INTO chapters (chapter_idx, title, start_pos, end_pos, char_count) VALUES
                (1, '第一章', 0, 1000, 1000),
                (2, '第二章', 10000000, 10001000, 1000),
                (3, '第三章', 20000000, 20001000, 1000),
                (4, '第四章', 30000000, 30001000, 1000);
            INSERT INTO scopes (id, label, start_chapter_idx, end_chapter_idx, created_at) VALUES
                (1, '整书案卷', 1, NULL, 100),
                (2, '短篇二至三', 2, 3, 200);
            INSERT INTO scope_chapters (scope_id, chapter_idx, status, indexed_up_to_pos, partial_text_len) VALUES
                (2, 2, 'complete', 10001000, 0),
                (2, 3, 'pending', 0, 0);
        ]])
        w:close()

        local store, open_err = Store.open(db_path)
        assert_not_nil(store, open_err)

        -- Verify PRAGMA busy_timeout = 3000 and non-WAL
        local ps = store.conn:prepare("PRAGMA busy_timeout;")
        local bt_row = ps:step()
        ps:close()
        assert_eq(tonumber(bt_row[1]), 3000)

        local pj = store.conn:prepare("PRAGMA journal_mode;")
        local jm_row = pj:step()
        pj:close()
        assert_true(string.lower(tostring(jm_row[1])) ~= "wal", "must never use WAL mode")

        local scopes = store:listScopes()
        assert_eq(#scopes, 2)

        local chapters = store:getChapters()
        assert_eq(#chapters, 4)
        assert_eq(chapters[2].title, "第二章")

        local m2 = store:matchScope(2)
        assert_not_nil(m2)
        assert_eq(m2.id, 2)
        assert_eq(m2.label, "短篇二至三")

        local m4 = store:matchScope(4)
        assert_not_nil(m4)
        assert_eq(m4.id, 1)
        assert_eq(m4.label, "整书案卷")

        local st2 = store:getScopeChapterState(2, 2)
        assert_eq(st2.status, "complete")
        assert_eq(st2.indexed_up_to_pos, 10001000)

        local cnt, first_ch, last_ch = store:getScopePendingCount(2, 4)
        assert_eq(cnt, 1)
        assert_eq(first_ch, 3)
        assert_eq(last_ch, 3)

        local cnt0, f0, l0 = store:getScopePendingCount(2, 2)
        assert_eq(cnt0, 0)
        assert_nil(f0)
        assert_nil(l0)

        store:close()

        -- Now delete scope 1 so only [2, 3] remains; chapter 4 must return nil
        local w2 = mock_sq3.open(db_path, "rw")
        w2:exec("DELETE FROM scopes WHERE id = 1;")
        w2:close()

        local store2 = Store.open(db_path)
        assert_not_nil(store2)
        assert_nil(store2:matchScope(4))
        assert_nil(store2:matchScope(1))
        assert_eq(store2:matchScope(3).id, 2)
        store2:close()
    end)
end)

test("test_store_merge_hidden_before_reveal_and_merged_after", function()
    local Store = require("store")
    with_temp_db(function(db_path)
        local w = mock_sq3.open(db_path, "rw")
        w:exec([[
            INSERT INTO chapters (chapter_idx, title, start_pos, end_pos, char_count) VALUES
                (1, '第一章', 0, 1000, 1000),
                (2, '第二章', 1000, 2000, 1000),
                (3, '第三章', 2000, 3000, 1000);
            INSERT INTO scopes (id, label, start_chapter_idx, end_chapter_idx, created_at) VALUES
                (1, '主线', 1, 3, 100);
            INSERT INTO entities (id, scope_id, code, canonical_name, importance, first_seen_pos, chapter_idx, is_partial) VALUES
                (1, 1, 'E1', '黑影', 'supporting', 100, 1, 0),
                (2, 1, 'E2', '周管家', 'major', 200, 1, 0);
            INSERT INTO entity_identities (id, scope_id, entity_id, unlock_pos, chapter_idx, identity_text, status, quote, is_partial) VALUES
                (1, 1, 1, 150, 1, '潜入书房的神秘人', 'unknown', '一道黑影闪进书房', 0),
                (2, 1, 2, 250, 1, '庄园老管家', 'alive', '周管家端着茶盘', 0),
                (3, 1, 2, 2800, 3, '幕后主谋', 'alive', '未来章节真相', 0);
            INSERT INTO events (id, scope_id, unlock_pos, chapter_idx, summary, quote, is_partial) VALUES
                (1, 1, 300, 1, '黑影打碎青花瓷瓶', '黑影碰倒了瓷瓶', 0),
                (2, 1, 500, 1, '周管家呈上红茶', '周管家端上红茶', 0),
                (3, 1, 2800, 3, '未来抓捕行动', '警笛响彻庄园', 0);
            INSERT INTO event_participants (event_id, entity_id) VALUES
                (1, 1),
                (2, 2),
                (3, 2);
            INSERT INTO testimonies (id, scope_id, unlock_pos, chapter_idx, speaker_entity_id, topic, claim, quote, is_partial) VALUES
                (1, 1, 400, 1, 1, '不在场证明', '当时我在后院', '我一直待在后院', 0),
                (2, 1, 600, 1, 2, '失窃经过', '黑影从窗口逃走了', '黑影跳窗逃走', 0),
                (3, 1, 2800, 3, 2, '认罪供词', '一切都是我干的', '我承认全部罪行', 0);
            INSERT INTO testimony_subjects (testimony_id, entity_id) VALUES
                (1, 2),
                (2, 1),
                (3, 1);
            INSERT INTO entity_merges (id, scope_id, from_entity_id, to_entity_id, reveal_pos, chapter_idx, reason, is_partial) VALUES
                (1, 1, 1, 2, 2500, 3, '黑影摘下面具露出周管家的脸', 0);
            INSERT INTO entity_aliases (id, scope_id, entity_id, alias, unlock_pos, chapter_idx, is_partial) VALUES
                (1, 1, 2, '黑桃J', 2600, 3, 0);
        ]])
        w:close()

        local store = Store.open(db_path)
        assert_not_nil(store)

        -- 1. Before reveal (pos = 1500): two independent entities, zero leakage
        local ents_before = store:listEntities(1, 1500)
        assert_eq(#ents_before, 2)
        assert_eq(ents_before[1].canonical_name, "周管家")
        assert_eq(ents_before[2].canonical_name, "黑影")
        assert_eq(#ents_before[1].aliases, 0)
        assert_eq(#ents_before[2].aliases, 0)

        local search_shadow = store:search(1, 1500, "黑影")
        assert_eq(#search_shadow.entities, 1)
        assert_eq(search_shadow.entities[1].id, 1)
        assert_eq(search_shadow.entities[1].canonical_name, "黑影")
        assert_eq(search_shadow.entities[1].latest_identity, "潜入书房的神秘人")
        assert_false(contains_str(search_shadow.entities[1].aliases, "周管家"))
        assert_false(contains_str(search_shadow.entities[1].aliases, "黑桃J"))
        assert_eq(#search_shadow.events, 1)
        assert_eq(search_shadow.events[1].summary, "黑影打碎青花瓷瓶")

        local lookup_shadow = store:lookupByName(1, 1500, "“黑影”！")
        assert_eq(#lookup_shadow, 1)
        assert_eq(lookup_shadow[1].id, 1)
        assert_eq(lookup_shadow[1].canonical_name, "黑影")

        local search_spade = store:search(1, 1500, "黑桃J")
        assert_eq(#search_spade.entities, 0)
        assert_eq(#search_spade.events, 0)
        assert_eq(#search_spade.testimonies, 0)
        assert_eq(#store:lookupByName(1, 1500, "黑桃J"), 0)

        local detail_e1_before = store:getEntityDetail(1, 1, 1500)
        assert_not_nil(detail_e1_before)
        assert_eq(#detail_e1_before.identities, 1)
        assert_eq(#detail_e1_before.events, 1)
        assert_eq(#detail_e1_before.own_testimonies, 1)
        assert_eq(#detail_e1_before.about_testimonies, 1)

        -- 2. After reveal (pos = 2700): merged into 周管家, still blocks pos = 2800
        local ents_after = store:listEntities(1, 2700)
        assert_eq(#ents_after, 1)
        assert_eq(ents_after[1].id, 2)
        assert_eq(ents_after[1].canonical_name, "周管家")
        assert_true(contains_str(ents_after[1].aliases, "黑影"), "merged entity must include 黑影 alias")
        assert_true(contains_str(ents_after[1].aliases, "黑桃J"), "merged entity must include 黑桃J alias")

        local detail_after = store:getEntityDetail(1, 2, 2700)
        assert_not_nil(detail_after)
        assert_eq(detail_after.canonical_name, "周管家")
        assert_true(contains_str(detail_after.aliases, "黑影"))
        assert_true(contains_str(detail_after.aliases, "黑桃J"))
        assert_eq(#detail_after.identities, 2, "must include E1 and E2 identities <= 2700 only")
        assert_eq(#detail_after.events, 2, "must include E1 and E2 events <= 2700 only")
        assert_eq(#detail_after.own_testimonies, 2, "must include E1 and E2 own testimonies <= 2700 only")

        -- Looking up via old merged entity id 1 or alias 黑桃J should resolve to 周管家
        local detail_via_e1 = store:getEntityDetail(1, 1, 2700)
        assert_not_nil(detail_via_e1)
        assert_eq(detail_via_e1.id, 2)
        assert_eq(detail_via_e1.canonical_name, "周管家")

        local lookup_spade = store:lookupByName(1, 2700, "「黑桃J」")
        assert_eq(#lookup_spade, 1)
        assert_eq(lookup_spade[1].id, 2)

        local lookup_old_name = store:lookupByName(1, 2700, "黑影")
        assert_eq(#lookup_old_name, 1)
        assert_eq(lookup_old_name[1].id, 2)
        assert_eq(lookup_old_name[1].canonical_name, "周管家")

        local missing_store, missing_err = Store.open("/tmp/cb_definitely_missing_123456.sqlite")
        assert_nil(missing_store)
        assert_not_nil(missing_err)

        local search_future = store:search(1, 2700, "幕后主谋")
        assert_eq(#search_future.entities, 0)

        local evs_after = store:listEvents(1, 2700)
        assert_eq(#evs_after, 2)
        assert_eq(evs_after[1].participants[1].canonical_name, "周管家")

        local tests_after = store:listTestimonies(1, 2700)
        assert_eq(#tests_after, 2)
        assert_eq(tests_after[1].speaker_name, "周管家")

        store:close()
    end)
end)

test("test_store_chained_merge_importance_ranking_and_scope_isolation", function()
    local Store = require("store")
    with_temp_db(function(db_path)
        local w = mock_sq3.open(db_path, "rw")
        w:exec([[
            INSERT INTO chapters (chapter_idx, title, start_pos, end_pos, char_count) VALUES
                (1, '第一章', 0, 1000, 1000),
                (2, '第二章', 1000, 2000, 1000);
            INSERT INTO scopes (id, label, start_chapter_idx, end_chapter_idx, created_at) VALUES
                (1, '篇一', 1, 1, 100),
                (2, '篇二', 2, 2, 200);
            INSERT INTO entities (id, scope_id, code, canonical_name, importance, first_seen_pos, chapter_idx, is_partial) VALUES
                (1, 1, 'E1', '无名路人A', 'minor', 100, 1, 0),
                (2, 1, 'E2', '代号X', 'supporting', 150, 1, 0),
                (3, 1, 'E3', '林探长', 'supporting', 200, 1, 0),
                (4, 1, 'E4', '幕后人B', 'supporting', 250, 1, 0),
                (5, 1, 'E5', '主角沈某', 'major', 300, 1, 0),
                (6, 2, 'E1', '另一篇人物', 'major', 1050, 2, 0);
            INSERT INTO events (id, scope_id, unlock_pos, chapter_idx, summary, quote, is_partial) VALUES
                (1, 1, 900, 1, '幕后人B再次现身', '幕后人B出现', 0);
            INSERT INTO event_participants (event_id, entity_id) VALUES (1, 4);
            INSERT INTO entity_merges (id, scope_id, from_entity_id, to_entity_id, reveal_pos, chapter_idx, reason, is_partial) VALUES
                (1, 1, 1, 2, 500, 1, 'A是X', 0),
                (2, 1, 2, 3, 700, 1, 'X是林探长', 0);
        ]])
        w:close()

        local store = Store.open(db_path)
        assert_not_nil(store)

        -- At pos = 800: chained merge E1 -> E2 -> E3 (林探长); scope 2 entity must NOT appear in scope 1
        local ents = store:listEntities(1, 950)
        assert_eq(#ents, 3)
        -- Ranking: major (主角沈某) first, then supporting with higher max_pos (幕后人B @ 900), then 林探长 (@ 200)
        assert_eq(ents[1].canonical_name, "主角沈某")
        assert_eq(ents[2].canonical_name, "幕后人B")
        assert_eq(ents[3].canonical_name, "林探长")
        assert_true(contains_str(ents[3].aliases, "无名路人A"))
        assert_true(contains_str(ents[3].aliases, "代号X"))

        local ents_s2 = store:listEntities(2, 1100)
        assert_eq(#ents_s2, 1)
        assert_eq(ents_s2[1].canonical_name, "另一篇人物")

        store:close()
    end)
end)

test("test_store_duplicate_from_merge_and_cycle_guard", function()
    local Store = require("store")
    with_temp_db(function(db_path)
        local w = mock_sq3.open(db_path, "rw")
        w:exec([[
            INSERT INTO chapters (chapter_idx, title, start_pos, end_pos, char_count) VALUES
                (1, '第一章', 0, 1000, 1000),
                (2, '第二章', 1000, 2000, 1000);
            INSERT INTO scopes (id, label, start_chapter_idx, end_chapter_idx, created_at) VALUES
                (1, '多源合并测试', 1, 2, 100);
            INSERT INTO entities (id, scope_id, code, canonical_name, importance, first_seen_pos, chapter_idx, is_partial) VALUES
                (1, 1, 'E1', '蒙面刺客', 'supporting', 100, 1, 0),
                (2, 1, 'E2', '李车夫', 'supporting', 200, 1, 0),
                (3, 1, 'E3', '陈巡官', 'major', 300, 1, 0);
            INSERT INTO entity_identities (id, scope_id, entity_id, unlock_pos, chapter_idx, identity_text, status, quote, is_partial) VALUES
                (1, 1, 1, 120, 1, '夜行刺客', 'unknown', '刺客跃上屋顶', 0),
                (2, 1, 2, 220, 1, '府邸车夫', 'alive', '李车夫驾车', 0),
                (3, 1, 3, 320, 1, '北城巡官', 'alive', '陈巡官查案', 0);
            -- Same from_entity_id (E1) merged twice: first E1 -> E2, later E1 -> E3, plus cycle E3 -> E1
            INSERT INTO entity_merges (id, scope_id, from_entity_id, to_entity_id, reveal_pos, chapter_idx, reason, is_partial) VALUES
                (1, 1, 1, 2, 500, 1, '刺客扮成车夫', 0),
                (2, 1, 1, 3, 1200, 2, '真身实为陈巡官', 0),
                (3, 1, 3, 1, 1300, 2, '反向环路噪声', 0);
        ]])
        w:close()

        local store = Store.open(db_path)
        assert_not_nil(store)

        -- After first merge (pos = 600): E1 + E2 merged into E2, E3 separate
        local ents_mid = store:listEntities(1, 600)
        assert_eq(#ents_mid, 2)

        -- After second same-source merge + cycle edge (pos = 1500): E1, E2, E3 all unite under E3
        local ents_final = store:listEntities(1, 1500)
        assert_eq(#ents_final, 1)
        assert_eq(ents_final[1].id, 3)
        assert_eq(ents_final[1].canonical_name, "陈巡官")
        assert_true(contains_str(ents_final[1].aliases, "蒙面刺客"))
        assert_true(contains_str(ents_final[1].aliases, "李车夫"))

        local detail = store:getEntityDetail(1, 1, 1500)
        assert_not_nil(detail)
        assert_eq(detail.id, 3)
        assert_eq(#detail.identities, 3)
        assert_eq(#detail.merges, 2)

        local detail_e2 = store:getEntityDetail(1, 2, 1500)
        assert_not_nil(detail_e2)
        assert_eq(detail_e2.id, 3)
        assert_eq(#detail_e2.merges, 2)

        store:close()
    end)
end)

test("test_store_query_closes_stmt_on_step_or_bind_error", function()
    local Store = require("store")
    local close_count = 0
    local fake_conn = {
        prepare = function(_, _)
            return {
                bind = function() end,
                step = function()
                    error("simulated step failure")
                end,
                close = function()
                    close_count = close_count + 1
                end,
            }
        end,
    }
    local fake_store = setmetatable({ conn = fake_conn }, Store)
    local ok, err = pcall(function()
        fake_store:_query("SELECT 1 WHERE 1 = ?", 1)
    end)
    assert_false(ok)
    assert_true(tostring(err):find("simulated step failure", 1, true) ~= nil)
    assert_eq(close_count, 1, "stmt:close() must be called when step() errors")

    local bind_close_count = 0
    local fake_conn_bind = {
        prepare = function(_, _)
            return {
                bind = function()
                    error("simulated bind failure")
                end,
                step = function()
                    return nil
                end,
                close = function()
                    bind_close_count = bind_close_count + 1
                end,
            }
        end,
    }
    local fake_store_bind = setmetatable({ conn = fake_conn_bind }, Store)
    local ok2, err2 = pcall(function()
        fake_store_bind:_query("SELECT 1 WHERE 1 = ?", 1)
    end)
    assert_false(ok2)
    assert_true(tostring(err2):find("simulated bind failure", 1, true) ~= nil)
    assert_eq(bind_close_count, 1, "stmt:close() must be called when bind() errors")
end)
