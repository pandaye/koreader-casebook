-- Read-only prefix-filtered SQLite store for casebook.koplugin.
-- Strictly enforces scope_id isolation, unlock_pos <= pos anti-spoiler bounds,
-- and delayed identity merging (entity_merges WHERE reveal_pos <= pos).
-- Compatible with both LuaJIT 2.1 (Lua 5.1) and Lua 5.4.

local Store = {}
Store.__index = Store

local unpack = table.unpack or unpack

local IMPORTANCE_WEIGHT = {
    major = 300,
    supporting = 200,
    minor = 100,
}

local IMPORTANCE_RANK = {
    major = 3,
    supporting = 2,
    minor = 1,
}

-- Leading/trailing whitespace and punctuation tokens (UTF-8 safe exact prefix/suffix list)
local TRIM_TOKENS = {
    " ", "\t", "\r", "\n",
    ",", ".", "!", "?", ":", ";", "\"", "'", "(", ")", "[", "]", "-", "_", "/", "\\",
    "　", "，", "。", "、", "；", "：", "？", "！",
    "“", "”", "‘", "’", "（", "）", "【", "】",
    "《", "》", "〈", "〉", "「", "」", "『", "』",
    "—", "…", "·", "～",
}

local function load_sq3()
    local candidates = { "lua-ljsqlite3", "ljsqlite3", "mock_sq3" }
    for _, name in ipairs(candidates) do
        local ok, mod = pcall(require, name)
        if ok and mod and type(mod.open) == "function" then
            return mod
        end
    end
    return nil
end

local function trim_basic(s)
    if type(s) ~= "string" then
        return ""
    end
    return s:match("^%s*(.-)%s*$") or ""
end

local function trim_lookup_text(s)
    if type(s) ~= "string" then
        return ""
    end
    local res = s
    local changed = true
    while changed and #res > 0 do
        changed = false
        for _, tok in ipairs(TRIM_TOKENS) do
            local tlen = #tok
            if #res >= tlen and res:sub(1, tlen) == tok then
                res = res:sub(tlen + 1)
                changed = true
                break
            end
        end
    end
    changed = true
    while changed and #res > 0 do
        changed = false
        for _, tok in ipairs(TRIM_TOKENS) do
            local tlen = #tok
            if #res >= tlen and res:sub(-tlen) == tok then
                res = res:sub(1, #res - tlen)
                changed = true
                break
            end
        end
    end
    return res
end

local function plain_contains(haystack, needle_lower)
    if type(haystack) ~= "string" or haystack == "" or needle_lower == "" then
        return false
    end
    return string.lower(haystack):find(needle_lower, 1, true) ~= nil
end

local function append_unique_str(list, seen, val)
    if type(val) == "string" and val ~= "" and not seen[val] then
        seen[val] = true
        list[#list + 1] = val
    end
end

function Store.open(db_path)
    if type(db_path) ~= "string" or db_path == "" then
        return nil, "invalid db_path"
    end
    local sq3 = load_sq3()
    if not sq3 then
        return nil, "lua-ljsqlite3 module not available"
    end
    local ok, conn_or_err = pcall(sq3.open, db_path, "ro")
    if not ok or not conn_or_err then
        return nil, tostring(conn_or_err or "failed to open sqlite db")
    end
    local conn = conn_or_err
    local pragma_ok, pragma_err = pcall(function()
        conn:exec("PRAGMA busy_timeout = 3000;")
    end)
    if not pragma_ok then
        pcall(function() conn:close() end)
        return nil, "failed to set busy_timeout: " .. tostring(pragma_err)
    end
    return setmetatable({
        conn = conn,
        db_path = db_path,
    }, Store)
end

function Store:close()
    if self.conn then
        pcall(function() self.conn:close() end)
        self.conn = nil
    end
end

function Store:_query(sql, ...)
    if not self.conn then
        error("store is closed")
    end
    local stmt = self.conn:prepare(sql)
    local argc = select("#", ...)
    local args = argc > 0 and { ... } or nil
    local rows = {}
    local ok, err = pcall(function()
        if argc > 0 then
            stmt:bind(unpack(args, 1, argc))
        end
        local row = stmt:step()
        while row ~= nil do
            rows[#rows + 1] = row
            row = stmt:step()
        end
    end)
    pcall(function() stmt:close() end)
    if not ok then
        error(err, 0)
    end
    return rows
end

function Store:listScopes()
    local rows = self:_query(
        "SELECT id, label, start_chapter_idx, end_chapter_idx, created_at "
            .. "FROM scopes ORDER BY created_at DESC, id DESC"
    )
    local scopes = {}
    for _, r in ipairs(rows) do
        scopes[#scopes + 1] = {
            id = tonumber(r[1]),
            label = r[2],
            start_chapter_idx = tonumber(r[3]),
            end_chapter_idx = r[4] ~= nil and tonumber(r[4]) or nil,
            created_at = tonumber(r[5]) or 0,
        }
    end
    return scopes
end

function Store:matchScope(chapter_idx)
    local c = tonumber(chapter_idx)
    if not c then
        return nil
    end
    local scopes = self:listScopes()
    local best = nil
    for _, s in ipairs(scopes) do
        local in_range = (s.start_chapter_idx <= c)
            and (s.end_chapter_idx == nil or c <= s.end_chapter_idx)
        if in_range then
            if best == nil then
                best = s
            else
                local s_bounded = (s.end_chapter_idx ~= nil)
                local b_bounded = (best.end_chapter_idx ~= nil)
                local s_wins = false
                if s_bounded ~= b_bounded then
                    s_wins = s_bounded
                elseif s_bounded and b_bounded then
                    local s_span = s.end_chapter_idx - s.start_chapter_idx
                    local b_span = best.end_chapter_idx - best.start_chapter_idx
                    if s_span ~= b_span then
                        s_wins = s_span < b_span
                    elseif s.created_at ~= best.created_at then
                        s_wins = s.created_at > best.created_at
                    else
                        s_wins = s.id > best.id
                    end
                else
                    if s.start_chapter_idx ~= best.start_chapter_idx then
                        s_wins = s.start_chapter_idx > best.start_chapter_idx
                    elseif s.created_at ~= best.created_at then
                        s_wins = s.created_at > best.created_at
                    else
                        s_wins = s.id > best.id
                    end
                end
                if s_wins then
                    best = s
                end
            end
        end
    end
    return best
end

function Store:getMeta(key)
    if type(key) ~= "string" or key == "" then
        return nil
    end
    local rows = self:_query("SELECT value FROM meta WHERE key = ? LIMIT 1", key)
    if #rows == 0 then
        return nil
    end
    return rows[1][1]
end

function Store:getChapters()
    local rows = self:_query(
        "SELECT chapter_idx, title, start_pos, end_pos, char_count "
            .. "FROM chapters ORDER BY chapter_idx ASC"
    )
    local chapters = {}
    for _, r in ipairs(rows) do
        chapters[#chapters + 1] = {
            chapter_idx = tonumber(r[1]),
            title = r[2],
            start_pos = tonumber(r[3]),
            end_pos = tonumber(r[4]),
            char_count = tonumber(r[5]) or 0,
        }
    end
    return chapters
end

function Store:getScopeChapterState(scope_id, chapter_idx)
    local rows = self:_query(
        "SELECT status, indexed_up_to_pos, partial_text_len "
            .. "FROM scope_chapters WHERE scope_id = ? AND chapter_idx = ? LIMIT 1",
        scope_id,
        chapter_idx
    )
    if #rows == 0 then
        return {
            status = "pending",
            indexed_up_to_pos = 0,
            partial_text_len = 0,
        }
    end
    local r = rows[1]
    return {
        status = r[1] or "pending",
        indexed_up_to_pos = tonumber(r[2]) or 0,
        partial_text_len = tonumber(r[3]) or 0,
    }
end

function Store:getScopePendingCount(scope_id, up_to_chapter_idx)
    local rows = self:_query(
        "SELECT c.chapter_idx "
            .. "FROM chapters c "
            .. "JOIN scopes s ON s.id = ? "
            .. "LEFT JOIN scope_chapters sc ON sc.scope_id = s.id AND sc.chapter_idx = c.chapter_idx "
            .. "WHERE c.chapter_idx >= s.start_chapter_idx "
            .. "  AND (s.end_chapter_idx IS NULL OR c.chapter_idx <= s.end_chapter_idx) "
            .. "  AND c.chapter_idx <= ? "
            .. "  AND COALESCE(sc.status, 'pending') != 'complete' "
            .. "ORDER BY c.chapter_idx ASC",
        scope_id,
        up_to_chapter_idx
    )
    local count = #rows
    if count == 0 then
        return 0, nil, nil
    end
    return count, tonumber(rows[1][1]), tonumber(rows[count][1])
end

function Store:getScopeStats(scope_id, pos)
    local rows = self:_query(
        "SELECT c.chapter_idx, COALESCE(sc.status, 'pending') "
            .. "FROM chapters c "
            .. "JOIN scopes s ON s.id = ? "
            .. "LEFT JOIN scope_chapters sc ON sc.scope_id = s.id AND sc.chapter_idx = c.chapter_idx "
            .. "WHERE c.chapter_idx >= s.start_chapter_idx "
            .. "  AND (s.end_chapter_idx IS NULL OR c.chapter_idx <= s.end_chapter_idx) "
            .. "ORDER BY c.chapter_idx ASC",
        scope_id
    )
    local total_chapters = #rows
    local completed_chapters = 0
    local partial_chapters = 0
    for _, r in ipairs(rows) do
        local st = r[2]
        if st == "complete" then
            completed_chapters = completed_chapters + 1
        elseif st == "partial" then
            partial_chapters = partial_chapters + 1
        end
    end

    local entity_count = 0
    if pos ~= nil then
        local ents = self:listEntities(scope_id, pos)
        entity_count = #ents
    end

    return {
        total_chapters = total_chapters,
        completed_chapters = completed_chapters,
        partial_chapters = partial_chapters,
        entity_count = entity_count,
    }
end

function Store:_loadVisibleRawEntities(scope_id, pos)
    local rows = self:_query(
        "SELECT id, code, canonical_name, importance, first_seen_pos, chapter_idx "
            .. "FROM entities "
            .. "WHERE scope_id = ? AND first_seen_pos <= ? "
            .. "ORDER BY id ASC",
        scope_id,
        pos
    )
    local list = {}
    local by_id = {}
    for _, r in ipairs(rows) do
        local ent = {
            id = tonumber(r[1]),
            code = r[2],
            canonical_name = r[3],
            importance = r[4] or "supporting",
            first_seen_pos = tonumber(r[5]) or 0,
            chapter_idx = tonumber(r[6]) or 0,
        }
        list[#list + 1] = ent
        by_id[ent.id] = ent
    end
    return list, by_id
end

function Store:resolveMergeMap(scope_id, pos, visible_by_id)
    if not visible_by_id then
        local _, by_id = self:_loadVisibleRawEntities(scope_id, pos)
        visible_by_id = by_id
    end

    local merge_rows = self:_query(
        "SELECT from_entity_id, to_entity_id, reveal_pos, chapter_idx, reason "
            .. "FROM entity_merges "
            .. "WHERE scope_id = ? AND reveal_pos <= ? "
            .. "ORDER BY reveal_pos ASC, id ASC",
        scope_id,
        pos
    )

    local parent = {}
    local merges = {}

    local function find_root(eid)
        local cur = eid
        local visited = {}
        while parent[cur] ~= nil do
            if visited[cur] then
                break
            end
            visited[cur] = true
            cur = parent[cur]
        end
        return cur
    end

    for _, r in ipairs(merge_rows) do
        local from_id = tonumber(r[1])
        local to_id = tonumber(r[2])
        local reveal_pos = tonumber(r[3]) or 0
        local chapter_idx = tonumber(r[4]) or 0
        local reason = r[5] or ""
        if from_id and to_id and from_id ~= to_id
            and visible_by_id[from_id] ~= nil and visible_by_id[to_id] ~= nil
        then
            local root_from = find_root(from_id)
            local root_to = find_root(to_id)
            if root_from ~= root_to then
                parent[root_from] = root_to
                merges[#merges + 1] = {
                    from_entity_id = from_id,
                    to_entity_id = to_id,
                    reveal_pos = reveal_pos,
                    chapter_idx = chapter_idx,
                    reason = reason,
                }
            end
        end
    end

    local root_of = {}
    local members_of = {}
    for eid, _ in pairs(visible_by_id) do
        local root_id = find_root(eid)
        root_of[eid] = root_id
        if not members_of[root_id] then
            members_of[root_id] = {}
        end
        members_of[root_id][#members_of[root_id] + 1] = eid
    end

    for _, members in pairs(members_of) do
        table.sort(members)
    end

    return {
        root_of = root_of,
        members_of = members_of,
        merges = merges,
        resolve = function(eid)
            return root_of[eid] or eid
        end,
    }
end

function Store:_buildEntityViews(scope_id, pos)
    local raw_list, visible_by_id = self:_loadVisibleRawEntities(scope_id, pos)
    local merge_map = self:resolveMergeMap(scope_id, pos, visible_by_id)

    -- Collect per-root groups
    local groups = {}
    local group_list = {}
    for _, raw in ipairs(raw_list) do
        local root_id = merge_map.root_of[raw.id]
        local g = groups[root_id]
        if not g then
            local root_ent = visible_by_id[root_id] or raw
            g = {
                id = root_id,
                code = root_ent.code,
                canonical_name = root_ent.canonical_name,
                importance = root_ent.importance,
                first_seen_pos = root_ent.first_seen_pos,
                chapter_idx = root_ent.chapter_idx,
                aliases = {},
                alias_seen = {},
                identities = {},
                latest_identity = "",
                latest_status = "unknown",
                status = "unknown",
                max_pos = root_ent.first_seen_pos,
                merged_ids = merge_map.members_of[root_id] or { root_id },
            }
            g.alias_seen[root_ent.canonical_name] = true
            groups[root_id] = g
            group_list[#group_list + 1] = g
        end
        if raw.id ~= root_id then
            if (IMPORTANCE_RANK[raw.importance] or 0) > (IMPORTANCE_RANK[g.importance] or 0) then
                g.importance = raw.importance
            end
            if raw.first_seen_pos < g.first_seen_pos then
                g.first_seen_pos = raw.first_seen_pos
            end
            if raw.first_seen_pos > g.max_pos then
                g.max_pos = raw.first_seen_pos
            end
            append_unique_str(g.aliases, g.alias_seen, raw.canonical_name)
        end
    end

    -- Attach unlocked aliases
    local alias_rows = self:_query(
        "SELECT entity_id, alias, unlock_pos "
            .. "FROM entity_aliases "
            .. "WHERE scope_id = ? AND unlock_pos <= ? "
            .. "ORDER BY unlock_pos ASC, id ASC",
        scope_id,
        pos
    )
    for _, r in ipairs(alias_rows) do
        local eid = tonumber(r[1])
        local root_id = merge_map.root_of[eid]
        local g = root_id and groups[root_id] or nil
        if g then
            append_unique_str(g.aliases, g.alias_seen, r[2])
            local upos = tonumber(r[3]) or 0
            if upos > g.max_pos then
                g.max_pos = upos
            end
        end
    end

    -- Attach unlocked identities
    local id_rows = self:_query(
        "SELECT id, entity_id, unlock_pos, chapter_idx, identity_text, status, quote "
            .. "FROM entity_identities "
            .. "WHERE scope_id = ? AND unlock_pos <= ? "
            .. "ORDER BY unlock_pos ASC, id ASC",
        scope_id,
        pos
    )
    for _, r in ipairs(id_rows) do
        local eid = tonumber(r[2])
        local root_id = merge_map.root_of[eid]
        local g = root_id and groups[root_id] or nil
        if g then
            local upos = tonumber(r[3]) or 0
            local rec = {
                id = tonumber(r[1]),
                entity_id = eid,
                unlock_pos = upos,
                chapter_idx = tonumber(r[4]) or 0,
                identity_text = r[5] or "",
                status = r[6] or "unknown",
                quote = r[7] or "",
            }
            g.identities[#g.identities + 1] = rec
            if rec.identity_text ~= "" then
                g.latest_identity = rec.identity_text
            end
            if rec.status ~= "" then
                g.latest_status = rec.status
                g.status = rec.status
            end
            if upos > g.max_pos then
                g.max_pos = upos
            end
        end
    end

    -- Update max_pos from unlocked event participation
    local ep_rows = self:_query(
        "SELECT ep.entity_id, e.unlock_pos "
            .. "FROM event_participants ep "
            .. "JOIN events e ON e.id = ep.event_id "
            .. "WHERE e.scope_id = ? AND e.unlock_pos <= ?",
        scope_id,
        pos
    )
    for _, r in ipairs(ep_rows) do
        local eid = tonumber(r[1])
        local upos = tonumber(r[2]) or 0
        local root_id = merge_map.root_of[eid]
        local g = root_id and groups[root_id] or nil
        if g and upos > g.max_pos then
            g.max_pos = upos
        end
    end

    -- Update max_pos from unlocked testimonies (speaker and subjects)
    local ts_speaker_rows = self:_query(
        "SELECT speaker_entity_id, unlock_pos "
            .. "FROM testimonies "
            .. "WHERE scope_id = ? AND unlock_pos <= ?",
        scope_id,
        pos
    )
    for _, r in ipairs(ts_speaker_rows) do
        local eid = tonumber(r[1])
        local upos = tonumber(r[2]) or 0
        local root_id = merge_map.root_of[eid]
        local g = root_id and groups[root_id] or nil
        if g and upos > g.max_pos then
            g.max_pos = upos
        end
    end

    local ts_subj_rows = self:_query(
        "SELECT ts.entity_id, t.unlock_pos "
            .. "FROM testimony_subjects ts "
            .. "JOIN testimonies t ON t.id = ts.testimony_id "
            .. "WHERE t.scope_id = ? AND t.unlock_pos <= ?",
        scope_id,
        pos
    )
    for _, r in ipairs(ts_subj_rows) do
        local eid = tonumber(r[1])
        local upos = tonumber(r[2]) or 0
        local root_id = merge_map.root_of[eid]
        local g = root_id and groups[root_id] or nil
        if g and upos > g.max_pos then
            g.max_pos = upos
        end
    end

    -- Compute importance + normalized recency score (language-agnostic)
    local global_max_pos = 0
    for _, g in ipairs(group_list) do
        if g.max_pos > global_max_pos then
            global_max_pos = g.max_pos
        end
    end

    for _, g in ipairs(group_list) do
        local base = IMPORTANCE_WEIGHT[g.importance] or IMPORTANCE_WEIGHT.minor
        local recency_bonus = 0
        if global_max_pos > 0 then
            recency_bonus = (g.max_pos / global_max_pos) * 50
        end
        g.score = base + recency_bonus
        g.alias_seen = nil
    end

    table.sort(group_list, function(a, b)
        if a.score ~= b.score then
            return a.score > b.score
        end
        if a.max_pos ~= b.max_pos then
            return a.max_pos > b.max_pos
        end
        if a.first_seen_pos ~= b.first_seen_pos then
            return a.first_seen_pos < b.first_seen_pos
        end
        return a.id < b.id
    end)

    return group_list, groups, visible_by_id, merge_map
end

function Store:listEntities(scope_id, pos)
    local group_list = self:_buildEntityViews(scope_id, pos)
    return group_list
end

function Store:_listEventsInternal(scope_id, pos, groups, merge_map)
    local ev_rows = self:_query(
        "SELECT id, scope_id, unlock_pos, chapter_idx, summary, quote "
            .. "FROM events "
            .. "WHERE scope_id = ? AND unlock_pos <= ? "
            .. "ORDER BY unlock_pos ASC, id ASC",
        scope_id,
        pos
    )
    local ep_rows = self:_query(
        "SELECT ep.event_id, ep.entity_id "
            .. "FROM event_participants ep "
            .. "JOIN events e ON e.id = ep.event_id "
            .. "WHERE e.scope_id = ? AND e.unlock_pos <= ? "
            .. "ORDER BY ep.event_id ASC, ep.entity_id ASC",
        scope_id,
        pos
    )

    local participants_by_event = {}
    local seen_by_event = {}
    for _, r in ipairs(ep_rows) do
        local ev_id = tonumber(r[1])
        local raw_eid = tonumber(r[2])
        local root_id = merge_map.root_of[raw_eid]
        local g = root_id and groups[root_id] or nil
        if g then
            if not participants_by_event[ev_id] then
                participants_by_event[ev_id] = {}
                seen_by_event[ev_id] = {}
            end
            if not seen_by_event[ev_id][root_id] then
                seen_by_event[ev_id][root_id] = true
                participants_by_event[ev_id][#participants_by_event[ev_id] + 1] = {
                    id = root_id,
                    canonical_name = g.canonical_name,
                }
            end
        end
    end

    local events = {}
    for _, r in ipairs(ev_rows) do
        local ev_id = tonumber(r[1])
        events[#events + 1] = {
            id = ev_id,
            scope_id = tonumber(r[2]),
            unlock_pos = tonumber(r[3]) or 0,
            chapter_idx = tonumber(r[4]) or 0,
            summary = r[5] or "",
            quote = r[6] or "",
            participants = participants_by_event[ev_id] or {},
        }
    end
    return events
end

function Store:listEvents(scope_id, pos)
    local _, groups, _, merge_map = self:_buildEntityViews(scope_id, pos)
    return self:_listEventsInternal(scope_id, pos, groups, merge_map)
end

function Store:_listTestimoniesInternal(scope_id, pos, groups, merge_map)
    local t_rows = self:_query(
        "SELECT id, scope_id, unlock_pos, chapter_idx, speaker_entity_id, topic, claim, quote "
            .. "FROM testimonies "
            .. "WHERE scope_id = ? AND unlock_pos <= ? "
            .. "ORDER BY unlock_pos ASC, id ASC",
        scope_id,
        pos
    )
    local ts_rows = self:_query(
        "SELECT ts.testimony_id, ts.entity_id "
            .. "FROM testimony_subjects ts "
            .. "JOIN testimonies t ON t.id = ts.testimony_id "
            .. "WHERE t.scope_id = ? AND t.unlock_pos <= ? "
            .. "ORDER BY ts.testimony_id ASC, ts.entity_id ASC",
        scope_id,
        pos
    )

    local subjects_by_t = {}
    local seen_by_t = {}
    for _, r in ipairs(ts_rows) do
        local tid = tonumber(r[1])
        local raw_eid = tonumber(r[2])
        local root_id = merge_map.root_of[raw_eid]
        local g = root_id and groups[root_id] or nil
        if g then
            if not subjects_by_t[tid] then
                subjects_by_t[tid] = {}
                seen_by_t[tid] = {}
            end
            if not seen_by_t[tid][root_id] then
                seen_by_t[tid][root_id] = true
                subjects_by_t[tid][#subjects_by_t[tid] + 1] = {
                    id = root_id,
                    canonical_name = g.canonical_name,
                }
            end
        end
    end

    local testimonies = {}
    for _, r in ipairs(t_rows) do
        local tid = tonumber(r[1])
        local raw_speaker = tonumber(r[5])
        local speaker_root = merge_map.root_of[raw_speaker]
        local speaker_group = speaker_root and groups[speaker_root] or nil
        if speaker_group then
            testimonies[#testimonies + 1] = {
                id = tid,
                scope_id = tonumber(r[2]),
                unlock_pos = tonumber(r[3]) or 0,
                chapter_idx = tonumber(r[4]) or 0,
                speaker_entity_id = speaker_root,
                speaker_name = speaker_group.canonical_name,
                topic = r[6] or "",
                claim = r[7] or "",
                quote = r[8] or "",
                subjects = subjects_by_t[tid] or {},
            }
        end
    end
    return testimonies
end

function Store:listTestimonies(scope_id, pos)
    local _, groups, _, merge_map = self:_buildEntityViews(scope_id, pos)
    return self:_listTestimoniesInternal(scope_id, pos, groups, merge_map)
end

function Store:getEntityDetail(scope_id, entity_id, pos)
    local eid = tonumber(entity_id)
    if not eid then
        return nil
    end
    local _, groups, visible_by_id, merge_map = self:_buildEntityViews(scope_id, pos)
    local root_id = merge_map.root_of[eid]
    local g = root_id and groups[root_id] or nil
    if not g then
        return nil
    end

    local all_events = self:_listEventsInternal(scope_id, pos, groups, merge_map)
    local entity_events = {}
    for _, ev in ipairs(all_events) do
        for _, p in ipairs(ev.participants) do
            if p.id == root_id then
                entity_events[#entity_events + 1] = ev
                break
            end
        end
    end

    local all_testimonies = self:_listTestimoniesInternal(scope_id, pos, groups, merge_map)
    local own_testimonies = {}
    local about_testimonies = {}
    for _, t in ipairs(all_testimonies) do
        if t.speaker_entity_id == root_id then
            own_testimonies[#own_testimonies + 1] = t
        else
            for _, subj in ipairs(t.subjects) do
                if subj.id == root_id then
                    about_testimonies[#about_testimonies + 1] = t
                    break
                end
            end
        end
    end

    local entity_merges = {}
    for _, m in ipairs(merge_map.merges) do
        if merge_map.root_of[m.to_entity_id] == root_id then
            local from_raw = visible_by_id[m.from_entity_id]
            entity_merges[#entity_merges + 1] = {
                from_entity_id = m.from_entity_id,
                from_name = from_raw and from_raw.canonical_name or "",
                to_entity_id = m.to_entity_id,
                reveal_pos = m.reveal_pos,
                chapter_idx = m.chapter_idx,
                reason = m.reason,
            }
        end
    end

    return {
        id = g.id,
        code = g.code,
        canonical_name = g.canonical_name,
        importance = g.importance,
        first_seen_pos = g.first_seen_pos,
        chapter_idx = g.chapter_idx,
        aliases = g.aliases,
        latest_identity = g.latest_identity,
        latest_status = g.latest_status,
        status = g.status,
        max_pos = g.max_pos,
        score = g.score,
        merged_ids = g.merged_ids,
        identities = g.identities,
        events = entity_events,
        own_testimonies = own_testimonies,
        about_testimonies = about_testimonies,
        merges = entity_merges,
    }
end

function Store:search(scope_id, pos, query)
    local q = trim_basic(query)
    if q == "" then
        return {
            entities = {},
            events = {},
            testimonies = {},
        }
    end
    local q_lower = string.lower(q)

    local group_list, groups, _, merge_map = self:_buildEntityViews(scope_id, pos)
    local matched_entities = {}
    for _, g in ipairs(group_list) do
        local matched = plain_contains(g.canonical_name, q_lower)
        if not matched then
            for _, a in ipairs(g.aliases) do
                if plain_contains(a, q_lower) then
                    matched = true
                    break
                end
            end
        end
        if not matched then
            for _, id_rec in ipairs(g.identities) do
                if plain_contains(id_rec.identity_text, q_lower) then
                    matched = true
                    break
                end
            end
        end
        if matched then
            matched_entities[#matched_entities + 1] = g
        end
    end

    local all_events = self:_listEventsInternal(scope_id, pos, groups, merge_map)
    local matched_events = {}
    for _, ev in ipairs(all_events) do
        local matched = plain_contains(ev.summary, q_lower) or plain_contains(ev.quote, q_lower)
        if not matched then
            for _, p in ipairs(ev.participants) do
                if plain_contains(p.canonical_name, q_lower) then
                    matched = true
                    break
                end
            end
        end
        if matched then
            matched_events[#matched_events + 1] = ev
        end
    end

    local all_testimonies = self:_listTestimoniesInternal(scope_id, pos, groups, merge_map)
    local matched_testimonies = {}
    for _, t in ipairs(all_testimonies) do
        local matched = plain_contains(t.topic, q_lower)
            or plain_contains(t.claim, q_lower)
            or plain_contains(t.quote, q_lower)
            or plain_contains(t.speaker_name, q_lower)
        if not matched then
            for _, s in ipairs(t.subjects) do
                if plain_contains(s.canonical_name, q_lower) then
                    matched = true
                    break
                end
            end
        end
        if matched then
            matched_testimonies[#matched_testimonies + 1] = t
        end
    end

    return {
        entities = matched_entities,
        events = matched_events,
        testimonies = matched_testimonies,
    }
end

function Store:lookupByName(scope_id, pos, selected_text)
    local cleaned = trim_lookup_text(selected_text)
    if cleaned == "" then
        return {}
    end
    local q_lower = string.lower(cleaned)
    local entities = self:listEntities(scope_id, pos)

    local scored = {}
    for _, ent in ipairs(entities) do
        local match_rank = nil
        local cname_lower = string.lower(ent.canonical_name or "")
        if cname_lower ~= "" and cname_lower == q_lower then
            match_rank = 1
        end
        if not match_rank then
            for _, alias in ipairs(ent.aliases) do
                local a_lower = string.lower(alias)
                if a_lower ~= "" and a_lower == q_lower then
                    match_rank = 2
                    break
                end
            end
        end
        if not match_rank and cname_lower ~= "" then
            if cname_lower:find(q_lower, 1, true) or q_lower:find(cname_lower, 1, true) then
                match_rank = 3
            end
        end
        if not match_rank then
            for _, alias in ipairs(ent.aliases) do
                local a_lower = string.lower(alias)
                if a_lower ~= "" and (a_lower:find(q_lower, 1, true) or q_lower:find(a_lower, 1, true)) then
                    match_rank = 4
                    break
                end
            end
        end
        if match_rank then
            scored[#scored + 1] = {
                rank = match_rank,
                ent = ent,
            }
        end
    end

    table.sort(scored, function(a, b)
        if a.rank ~= b.rank then
            return a.rank < b.rank
        end
        if a.ent.score ~= b.ent.score then
            return a.ent.score > b.ent.score
        end
        return a.ent.id < b.ent.id
    end)

    local results = {}
    for _, item in ipairs(scored) do
        results[#results + 1] = item.ent
    end
    return results
end

return Store
