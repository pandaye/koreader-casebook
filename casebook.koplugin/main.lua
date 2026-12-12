-- KOReader entry plugin for casebook.koplugin.
-- Manages document lifecycle, 4s page-turn debounce state machine,
-- passive network check, scope boundary enforcement, Pin badge, and lookup entry.
-- Compatible with both LuaJIT 2.1 (Lua 5.1) and Lua 5.4.

local config = require("config")
local PinWidget = require("pin_widget")
local Runner = require("runner")
local Store = require("store")

local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local DocSettings = require("docsettings")
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox = require("ui/widget/confirmbox")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

local function detect_plugin_dir()
    local info = debug.getinfo(1, "S")
    local src = info and info.source or ""
    if src:sub(1, 1) == "@" then
        src = src:sub(2)
    end
    local dir = src:match("^(.*)[/\\][^/\\]+$")
    if dir and dir ~= "" then
        return dir
    end
    return "."
end

local function is_epub_path(path)
    if type(path) ~= "string" then
        return false
    end
    return path:lower():match("%.epub$") ~= nil
end

local function file_exists(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

local function trim_str(s)
    if type(s) ~= "string" then
        return ""
    end
    return s:match("^%s*(.-)%s*$") or ""
end

-- Extract at most max_chars UTF-8 characters from the tail of s without splitting codepoints.
local function utf8_tail(s, max_chars)
    if type(s) ~= "string" or s == "" or max_chars <= 0 then
        return ""
    end
    local count = 0
    local i = #s
    while i >= 1 do
        local b = s:byte(i)
        if b < 0x80 or b >= 0xC0 then
            count = count + 1
            if count >= max_chars then
                return s:sub(i)
            end
        end
        i = i - 1
    end
    return s
end

local function utf8_char_count(s)
    if type(s) ~= "string" or s == "" then
        return 0
    end
    local count = 0
    for i = 1, #s do
        local b = s:byte(i)
        if b < 0x80 or b >= 0xC0 then
            count = count + 1
        end
    end
    return count
end

local SPINE_STRIDE = 10000000
local global_temp_seq = 0

local function advance_pos_with_counts(counts, start_pos, char_offset, max_pos)
    if type(counts) ~= "table" or start_pos < 0 then
        return start_pos
    end
    local spine_idx = math.floor(start_pos / SPINE_STRIDE)
    local cur_off = start_pos - spine_idx * SPINE_STRIDE
    local end_spine = math.floor(max_pos / SPINE_STRIDE)
    if spine_idx < 0 or end_spine < spine_idx or #counts < (end_spine + 1) then
        return start_pos
    end
    for s = spine_idx, end_spine do
        local c = tonumber(counts[s + 1])
        if not c or c < 0 then
            return start_pos
        end
    end

    cur_off = math.min(cur_off, tonumber(counts[spine_idx + 1]) or 0)
    local remaining = math.max(0, math.floor(tonumber(char_offset) or 0))
    while true do
        local spine_len = tonumber(counts[spine_idx + 1]) or 0
        local avail = math.max(0, spine_len - cur_off)
        if remaining <= avail then
            local pos = spine_idx * SPINE_STRIDE + cur_off + remaining
            return math.min(pos, max_pos)
        end
        remaining = remaining - avail
        if spine_idx >= end_spine then
            return max_pos
        end
        spine_idx = spine_idx + 1
        cur_off = 0
    end
end

local CasebookPlugin = WidgetContainer:extend({
    name = "casebook",
    is_doc_only = true,
})

function CasebookPlugin:init()
    self.plugin_path = (type(self.path) == "string" and self.path ~= "")
        and self.path:gsub("[/\\]+$", "")
        or detect_plugin_dir()
    self.settings_dir = self.settings_dir or DataStorage:getSettingsDir()
    self.config_path = config.getConfigPath(self.settings_dir)

    local file = self.ui and self.ui.document and self.ui.document.file
    self.doc_file = file
    self.enabled = is_epub_path(file)

    self._debounce_timer = nil
    self._evaluated_chapter = nil
    self._current_reader_chapter = nil
    self._recheck_after_sync = false
    self._pending_recheck_chapter = nil
    self._pending_confirm = nil
    self._pos_cache = nil
    self._temp_seq = 0
    self._partial_temp_file = nil
    self._test_api_temp_file = nil
    self._active_task_kind = nil
    self._task_progress_text = nil
    self._config = config.load(self.settings_dir)
    self.store = nil

    if not self.enabled then
        return
    end

    local sidecar_dir = DocSettings:getSidecarDir(file)
    self.sidecar_dir = sidecar_dir
    self.db_path = sidecar_dir .. "/casebook.sqlite"

    self.runner = Runner.new(self.plugin_path, {
        tmp_bin_path = self.tmp_bin_path,
    })
    self.pin = PinWidget.new()

    if self.ui and self.ui.menu and type(self.ui.menu.registerToMainMenu) == "function" then
        self.ui.menu:registerToMainMenu(self)
    end

    self:_registerDispatcherActions()
    self:_registerHighlightAction()
end

function CasebookPlugin:_registerDispatcherActions()
    if not Dispatcher or type(Dispatcher.registerAction) ~= "function" then
        return
    end
    local self_ref = self
    Dispatcher:registerAction("casebook_open", {
        category = "none",
        event = "CasebookOpen",
        title = _("打开案卷手册"),
        general = true,
    })
    Dispatcher:registerAction("casebook_new_scope", {
        category = "none",
        event = "CasebookNewScope",
        title = _("新建案卷范围"),
        general = true,
    })
    self.onCasebookOpen = function()
        self_ref:openDossier()
        return true
    end
    self.onCasebookNewScope = function()
        self_ref:openDossier({ open_scope_creator = true })
        return true
    end
end

function CasebookPlugin:_registerHighlightAction()
    if not self.ui or not self.ui.highlight
        or type(self.ui.highlight.addToHighlightDialog) ~= "function"
    then
        return
    end
    local self_ref = self
    self.ui.highlight:addToHighlightDialog("casebook_lookup", function(this_highlight_dialog)
        return {
            text = _("查案卷"),
            show_in_highlight_dialog_func = function()
                return self_ref:hasActiveScopeAtCurrentChapter()
            end,
            callback = function()
                local sel = this_highlight_dialog
                    and this_highlight_dialog.selected_text
                    and this_highlight_dialog.selected_text.text
                    or ""
                if this_highlight_dialog then
                    if type(this_highlight_dialog.onClose) == "function" then
                        pcall(this_highlight_dialog.onClose, this_highlight_dialog)
                    end
                    pcall(UIManager.close, UIManager, this_highlight_dialog)
                end
                self_ref:handleHighlightLookup(sel)
            end,
        }
    end)
end

function CasebookPlugin:addToMainMenu(menu_items)
    if not self.enabled then
        return
    end
    local self_ref = self
    menu_items.casebook = {
        text = _("案卷手册"),
        sorting_hint = "tools",
        callback = function()
            self_ref:openDossier()
        end,
    }
end

function CasebookPlugin:getConfig()
    self._config = config.load(self.settings_dir)
    return self._config
end

function CasebookPlugin:saveConfig(new_cfg)
    local current = self:getConfig()
    local merged = {}
    for k, v in pairs(current) do
        merged[k] = v
    end
    if type(new_cfg) == "table" then
        for k, v in pairs(new_cfg) do
            if v ~= nil then
                merged[k] = v
            end
        end
    end
    local ok, err = config.save(self.settings_dir, merged)
    if not ok then
        return false, err
    end
    self._config = config.load(self.settings_dir)
    return true, self._config
end

function CasebookPlugin:isOnline()
    if NetworkMgr and type(NetworkMgr.isConnected) == "function" then
        return NetworkMgr:isConnected() == true
    end
    return true
end

function CasebookPlugin:invalidatePosCache()
    self._pos_cache = nil
end

function CasebookPlugin:ensureStore()
    if not self.enabled or not self.db_path then
        return nil
    end
    if self.store then
        return self.store
    end
    if not file_exists(self.db_path) then
        return nil
    end
    local st, _ = Store.open(self.db_path)
    if st then
        self.store = st
        self._pos_cache = nil
    end
    return self.store
end

function CasebookPlugin:refreshStore()
    self._pos_cache = nil
    if self.store then
        self.store:close()
        self.store = nil
    end
    return self:ensureStore()
end

function CasebookPlugin:getCurrentPage()
    if not self.ui then
        return 1
    end
    if type(self.ui.getCurrentPage) == "function" then
        local p = tonumber(self.ui:getCurrentPage())
        if p then
            return p
        end
    end
    if self.ui.document and type(self.ui.document.getCurrentPage) == "function" then
        local p = tonumber(self.ui.document:getCurrentPage())
        if p then
            return p
        end
    end
    if self.ui.paging then
        if type(self.ui.paging.getCurrentPage) == "function" then
            local p = tonumber(self.ui.paging:getCurrentPage())
            if p then
                return p
            end
        end
        if self.ui.paging.current_page then
            return tonumber(self.ui.paging.current_page) or 1
        end
    end
    if self.ui.rolling then
        if type(self.ui.rolling.getCurrentPage) == "function" then
            local p = tonumber(self.ui.rolling:getCurrentPage())
            if p then
                return p
            end
        end
        if self.ui.rolling.current_page then
            return tonumber(self.ui.rolling.current_page) or 1
        end
    end
    if self.ui.view and self.ui.view.state and self.ui.view.state.page then
        return tonumber(self.ui.view.state.page) or 1
    end
    return 1
end

function CasebookPlugin:_getTocEntries()
    local toc = self.ui and self.ui.toc
    if not toc then
        return {}
    end
    if (type(toc.toc) ~= "table" or #toc.toc == 0) and type(toc.fillToc) == "function" then
        pcall(toc.fillToc, toc)
    end
    if type(toc.toc) == "table" then
        return toc.toc
    end
    return {}
end

local function is_parent_header_entry(entries, idx)
    local cur = entries[idx]
    local nxt = entries[idx + 1]
    if not cur or not nxt then
        return false
    end
    local cur_depth = tonumber(cur.depth)
    local nxt_depth = tonumber(nxt.depth)
    local cur_page = tonumber(cur.page)
    local nxt_page = tonumber(nxt.page)
    if cur_depth and nxt_depth and nxt_depth > cur_depth and cur_page and nxt_page and cur_page == nxt_page then
        return true
    end
    return false
end

function CasebookPlugin:_mapTocEntryToChapterIdx(entries, entry_idx, pageno, chapters)
    if not chapters or #chapters == 0 then
        return nil
    end
    local entry = entry_idx and entries[entry_idx] or nil
    if entry and entry.chapter_idx then
        local cidx = tonumber(entry.chapter_idx)
        for _, ch in ipairs(chapters) do
            if ch.chapter_idx == cidx then
                return cidx
            end
        end
    end

    if entry_idx and #entries == #chapters then
        return chapters[entry_idx].chapter_idx
    end

    -- Match active entry title (or toc title) against SQLite chapters to avoid nested parent-node drift
    local title = entry and trim_str(entry.title) or ""
    if title == "" and self.ui and self.ui.toc and type(self.ui.toc.getTocTitleByPage) == "function" then
        title = trim_str(self.ui.toc:getTocTitleByPage(pageno))
    end
    if title ~= "" then
        local best_idx = nil
        local best_dist = math.huge
        local rel_entry = (entry_idx and #entries > 0) and (entry_idx / #entries) or 0
        for k, ch in ipairs(chapters) do
            if trim_str(ch.title) == title then
                local rel_ch = k / #chapters
                local dist = math.abs(rel_ch - rel_entry)
                if dist < best_dist then
                    best_dist = dist
                    best_idx = ch.chapter_idx
                end
            end
        end
        if best_idx then
            return best_idx
        end
    end

    -- Fallback: count non-parent TOC entries up to pageno
    if #entries > 0 then
        local leaf_count = 0
        for i, e in ipairs(entries) do
            if tonumber(e.page) and tonumber(e.page) <= pageno and not is_parent_header_entry(entries, i) then
                leaf_count = leaf_count + 1
            end
        end
        if leaf_count >= 1 then
            local clamped = math.min(leaf_count, #chapters)
            return chapters[clamped].chapter_idx
        end
    end

    -- Final fallback: estimate by total page ratio
    local doc = self.ui and self.ui.document
    local total_pages = (doc and type(doc.getPageCount) == "function")
        and (tonumber(doc:getPageCount()) or 1)
        or 1
    local ratio = math.max(0, math.min(1, (pageno - 1) / math.max(1, total_pages)))
    local approx = math.max(1, math.min(#chapters, math.floor(ratio * #chapters) + 1))
    return chapters[approx].chapter_idx
end

function CasebookPlugin:getChapterIdxForPage(pageno)
    local p = tonumber(pageno) or self:getCurrentPage()
    local toc = self.ui and self.ui.toc
    local entries = self:_getTocEntries()

    if toc and type(toc.getCasebookChapterIdx) == "function" then
        local idx = toc:getCasebookChapterIdx(p)
        if idx then
            return tonumber(idx)
        end
    end

    local entry_idx = nil
    for i, entry in ipairs(entries) do
        if tonumber(entry.page) and tonumber(entry.page) <= p then
            if not is_parent_header_entry(entries, i) or not entry_idx then
                entry_idx = i
            end
        end
    end

    local store = self:ensureStore()
    local chapters = store and store:getChapters() or nil
    if chapters and #chapters > 0 then
        local mapped = self:_mapTocEntryToChapterIdx(entries, entry_idx, p, chapters)
        if mapped then
            return mapped
        end
    end

    if entry_idx and entries[entry_idx] then
        return tonumber(entries[entry_idx].chapter_idx) or entry_idx
    end
    if toc and type(toc.getTocIndexByPage) == "function" then
        local idx = toc:getTocIndexByPage(p)
        if idx then
            return tonumber(idx)
        end
    end
    return 1
end

function CasebookPlugin:_findTocEntryForChapter(entries, chapter_idx, chapters)
    for i, entry in ipairs(entries) do
        if entry.chapter_idx and tonumber(entry.chapter_idx) == chapter_idx then
            return i, entry
        end
    end
    if chapters and #chapters > 0 then
        if #entries == #chapters then
            for i, ch in ipairs(chapters) do
                if ch.chapter_idx == chapter_idx then
                    return i, entries[i]
                end
            end
        end
        local ch_title = nil
        for _, ch in ipairs(chapters) do
            if ch.chapter_idx == chapter_idx then
                ch_title = trim_str(ch.title)
                break
            end
        end
        if ch_title and ch_title ~= "" then
            for i, entry in ipairs(entries) do
                if trim_str(entry.title) == ch_title and not is_parent_header_entry(entries, i) then
                    return i, entry
                end
            end
            for i, entry in ipairs(entries) do
                if trim_str(entry.title) == ch_title then
                    return i, entry
                end
            end
        end
    end
    if entries[chapter_idx] then
        return chapter_idx, entries[chapter_idx]
    end
    return nil, nil
end

function CasebookPlugin:_getChapterPageSpan(chapter_idx, pageno, chapters)
    local entries = self:_getTocEntries()
    local start_page = nil
    local next_page = nil
    local start_xp = nil

    local match_i, match_entry = self:_findTocEntryForChapter(entries, chapter_idx, chapters)
    if match_i and match_entry then
        start_page = tonumber(match_entry.page) or 1
        start_xp = match_entry.xpointer
        for j = match_i + 1, #entries do
            local nxt = entries[j]
            local nxt_p = tonumber(nxt.page)
            if nxt_p and not is_parent_header_entry(entries, j) and nxt_p > start_page then
                next_page = nxt_p
                break
            end
        end
    end

    local doc = self.ui and self.ui.document
    local total_pages = (doc and type(doc.getPageCount) == "function")
        and (tonumber(doc:getPageCount()) or 1)
        or 1
    start_page = start_page or 1
    next_page = next_page or (total_pages + 1)
    local span = math.max(1, next_page - start_page)
    local pct = (pageno - start_page) / span
    if pct < 0 then pct = 0 end
    if pct > 1 then pct = 1 end
    return start_page, start_xp, pct
end

function CasebookPlugin:hasActiveScopeAtCurrentChapter()
    if not self.enabled then
        return false
    end
    local store = self:ensureStore()
    if not store then
        return false
    end
    local chapter_idx = self:getChapterIdxForPage(self:getCurrentPage())
    if not chapter_idx then
        return false
    end
    return store:matchScope(chapter_idx) ~= nil
end

function CasebookPlugin:_makeTempAnchorPath()
    return self:_makeTempPath("/tmp", "anchor", "txt")
end

function CasebookPlugin:_extractPageAndFallbackText(doc, pageno, start_page, start_xp)
    if not doc then
        return nil, nil
    end

    local total_pages = (type(doc.getPageCount) == "function")
        and (tonumber(doc:getPageCount()) or 1)
        or 1
    local is_last_page = (pageno >= total_pages)

    local page_xp = nil
    if type(doc.getPageXPointer) == "function" then
        local ok_p, xp = pcall(doc.getPageXPointer, doc, pageno)
        if ok_p then
            page_xp = xp
        end
    end

    local next_xp = nil
    if type(doc.getPageXPointer) == "function" then
        local ok_n, xp = pcall(doc.getPageXPointer, doc, pageno + 1)
        if ok_n then
            next_xp = xp
        end
    end

    -- At the last page of the book, getPageXPointer(p + 1) may be nil or equal to page_xp
    local end_xp = nil
    if is_last_page and (next_xp == nil or next_xp == page_xp) and type(doc.getEndXPointer) == "function" then
        local ok_e, xp = pcall(doc.getEndXPointer, doc)
        if ok_e and xp ~= nil and xp ~= page_xp then
            end_xp = xp
        end
    end
    local effective_next_xp = (next_xp ~= nil and next_xp ~= page_xp) and next_xp or end_xp

    local page_text = nil
    if effective_next_xp ~= nil then
        -- Bounded page range: NEVER fall back to nil end xpointer on blank/illustration pages
        if type(doc.getTextFromXPointers) == "function" and page_xp then
            local ok_t, txt = pcall(doc.getTextFromXPointers, doc, page_xp, effective_next_xp)
            if ok_t and type(txt) == "string" and txt ~= "" then
                page_text = txt
            end
        end
    elseif is_last_page then
        -- Last page fallback for real KOReader CreDocument (which has no getEndXPointer/getPageText)
        if type(doc.getTextFromPositions) == "function" then
            local screen = Device and Device.screen
            local sw = (screen and screen.getWidth) and screen:getWidth() or 1264
            local sh = (screen and screen.getHeight) and screen:getHeight() or 1680
            local ok_pos, pos_res = pcall(doc.getTextFromPositions, doc, { x = 0, y = 0 }, { x = sw, y = sh }, true)
            if ok_pos then
                if type(pos_res) == "table" and type(pos_res.text) == "string" and pos_res.text ~= "" then
                    page_text = pos_res.text
                elseif type(pos_res) == "string" and pos_res ~= "" then
                    page_text = pos_res
                end
            end
        end
        if (not page_text or page_text == "") and type(doc.getPageText) == "function" then
            local ok_pt, txt = pcall(doc.getPageText, doc, pageno)
            if ok_pt and type(txt) == "string" and txt ~= "" then
                page_text = txt
            end
        end
        if (not page_text or page_text == "") and type(doc.getTextFromXPointers) == "function" and page_xp then
            local ok_t, txt = pcall(doc.getTextFromXPointers, doc, page_xp, nil)
            if ok_t and type(txt) == "string" and txt ~= "" then
                page_text = txt
            end
        end
    end

    local fallback_text = nil
    if type(doc.getTextFromXPointers) == "function" then
        local ch_xp = start_xp
        if not ch_xp and type(doc.getPageXPointer) == "function" then
            local ok_c, xp = pcall(doc.getPageXPointer, doc, start_page)
            if ok_c then
                ch_xp = xp
            end
        end
        if ch_xp then
            if effective_next_xp ~= nil then
                local ok_fb, txt = pcall(doc.getTextFromXPointers, doc, ch_xp, effective_next_xp)
                if ok_fb and type(txt) == "string" and txt ~= "" then
                    fallback_text = txt
                end
            elseif is_last_page then
                local prefix = ""
                if page_xp and page_xp ~= ch_xp then
                    local ok_pre, pre_txt = pcall(doc.getTextFromXPointers, doc, ch_xp, page_xp)
                    if ok_pre and type(pre_txt) == "string" then
                        prefix = pre_txt
                    end
                end
                local combined = prefix .. (page_text or "")
                if combined ~= "" then
                    fallback_text = combined
                else
                    local ok_fb, txt = pcall(doc.getTextFromXPointers, doc, ch_xp, nil)
                    if ok_fb and type(txt) == "string" and txt ~= "" then
                        fallback_text = txt
                    end
                end
            end
        end
    end

    return page_text, fallback_text
end

function CasebookPlugin:resolveCurrentPos(pageno)
    local p = tonumber(pageno) or self:getCurrentPage()
    local store = self:ensureStore()

    if self._pos_cache and self._pos_cache.pageno == p and store then
        return self._pos_cache
    end

    local chapters = store and store:getChapters() or nil
    local chapter_idx = self:getChapterIdxForPage(p)
    local start_page, start_xp, chapter_pct = self:_getChapterPageSpan(chapter_idx, p, chapters)

    local ch_rec = nil
    if chapters then
        for _, ch in ipairs(chapters) do
            if ch.chapter_idx == chapter_idx then
                ch_rec = ch
                break
            end
        end
    end

    local doc = self.ui and self.ui.document
    local page_text, fallback_text = self:_extractPageAndFallbackText(doc, p, start_page, start_xp)

    local locate_res = nil
    if type(page_text) == "string" and page_text:match("%S") and file_exists(self.db_path) then
        local anchor = utf8_tail(trim_str(page_text), 60)
        if anchor ~= "" and anchor:match("%S") then
            local anchor_path = self:_writeTempFile("anchor", "txt", anchor)
            if anchor_path then
                local ok_run, res = pcall(function()
                    return self.runner:runSync({
                        "locate",
                        "--epub", self.doc_file,
                        "--db", self.db_path,
                        "--chapter", tostring(chapter_idx),
                        "--anchor-file", anchor_path,
                        "--chapter-pct", string.format("%.6f", chapter_pct),
                    })
                end)
                os.remove(anchor_path)
                if ok_run then
                    locate_res = res
                end
            end
        end
    end

    if locate_res and locate_res.matched and locate_res.pos then
        local res = {
            pageno = p,
            chapter_idx = chapter_idx,
            pos = tonumber(locate_res.pos),
            matched = true,
        }
        if store then
            self._pos_cache = res
        end
        return res
    end

    local est_pos = 0
    if locate_res and locate_res.pos then
        est_pos = tonumber(locate_res.pos) or 0
    elseif ch_rec then
        local start_spine = math.floor(ch_rec.start_pos / SPINE_STRIDE)
        local end_spine = math.floor(ch_rec.end_pos / SPINE_STRIDE)
        local pct = math.max(0, math.min(1, tonumber(chapter_pct) or 0))
        if start_spine == end_spine then
            est_pos = ch_rec.start_pos + math.floor((ch_rec.end_pos - ch_rec.start_pos) * pct)
        else
            local raw_counts = (store and type(store.getMeta) == "function")
                and store:getMeta("spine_char_counts")
                or nil
            local counts = nil
            if type(raw_counts) == "string" and raw_counts ~= "" then
                local ok_dec, decoded = pcall(config.decodeJson, raw_counts)
                if ok_dec and type(decoded) == "table" then
                    counts = decoded
                end
            end
            if counts then
                local target_chars = math.floor((ch_rec.char_count or 0) * pct)
                est_pos = advance_pos_with_counts(counts, ch_rec.start_pos, target_chars, ch_rec.end_pos)
            else
                est_pos = ch_rec.start_pos
            end
        end
    end

    local res = {
        pageno = p,
        chapter_idx = chapter_idx,
        pos = est_pos,
        matched = false,
        fallback_text = fallback_text,
    }
    -- Only cache when a real store/chapter exists so pre-DB lookups do not stick after scope creation
    if store and (ch_rec ~= nil or locate_res ~= nil) then
        self._pos_cache = res
    end
    return res
end

function CasebookPlugin:_cancelDebounce()
    if self._debounce_timer then
        UIManager:unschedule(self._debounce_timer)
        self._debounce_timer = nil
    end
end

function CasebookPlugin:_findBoundaryPendingScope(chapter_idx)
    local store = self.store
    if not store then
        return nil
    end
    local scopes = store:listScopes()
    local best = nil
    for _, s in ipairs(scopes) do
        if s.end_chapter_idx ~= nil and s.end_chapter_idx < chapter_idx then
            if best == nil then
                best = s
            elseif s.end_chapter_idx > best.end_chapter_idx then
                best = s
            elseif s.end_chapter_idx == best.end_chapter_idx then
                if s.created_at ~= best.created_at then
                    if s.created_at > best.created_at then
                        best = s
                    end
                elseif s.id > best.id then
                    best = s
                end
            end
        end
    end
    if not best then
        return nil
    end
    local end_state = store:getScopeChapterState(best.id, best.end_chapter_idx)
    if end_state.status == "complete" then
        return nil
    end
    local count, first_pending, last_pending = store:getScopePendingCount(best.id, best.end_chapter_idx)
    if count >= 1 and last_pending and last_pending <= best.end_chapter_idx then
        return best, first_pending, last_pending, count
    end
    return nil
end

function CasebookPlugin:_handleBoundaryPendingScope(chapter_idx, max_auto)
    local b_scope, b_from, b_to, b_count = self:_findBoundaryPendingScope(chapter_idx)
    if not b_scope then
        return false
    end
    if b_count <= max_auto then
        self._pending_confirm = nil
        self:_startSyncChapters(b_scope, b_from, b_to, { silent = true })
    else
        self:_setPendingConfirm(b_scope, b_count, b_from, b_to)
    end
    return true
end

function CasebookPlugin:_showErrorAndRetry(ev, scope, from_idx, to_idx, sync_opts)
    local msg = (ev and ev.message) or "同步失败"
    local self_ref = self
    UIManager:show(ConfirmBox:new({
        text = string.format("案卷整理暂停：%s\n是否重试？", tostring(msg)),
        ok_text = _("重试"),
        cancel_text = _("关闭"),
        ok_callback = function()
            self_ref:_startSyncChapters(scope, from_idx, to_idx, sync_opts)
        end,
    }))
end

function CasebookPlugin:getActiveTaskKind()
    if not self.runner or not self.runner:isRunning() then
        return nil
    end
    return self._active_task_kind
end

function CasebookPlugin:_isDossierOpen()
    local loaded_ui = package.loaded["dossier_ui"]
    if type(loaded_ui) == "table" and type(loaded_ui.getActiveInstance) == "function" then
        local inst = loaded_ui.getActiveInstance()
        return inst ~= nil and inst.plugin == self and not inst._closed
    end
    return false
end

function CasebookPlugin:_notifyDossierUIRefresh()
    local loaded_ui = package.loaded["dossier_ui"]
    if type(loaded_ui) == "table" and type(loaded_ui.refreshActive) == "function" then
        loaded_ui.refreshActive(self)
    end
end

function CasebookPlugin:_setPendingConfirm(scope, count, from_idx, to_idx)
    self._pending_confirm = {
        scope = scope,
        scope_id = scope.id,
        count = count,
        from = from_idx,
        to = to_idx,
    }
    if not self:_isDossierOpen() then
        local self_ref = self
        self.pin:updateState("pending_confirm", string.format("待补齐 %d 章", count), function()
            self_ref:confirmPendingSync()
        end)
    else
        self:_notifyDossierUIRefresh()
    end
end

function CasebookPlugin:_cancelActiveTask()
    self:_cancelDebounce()
    self._recheck_after_sync = false
    self._pending_recheck_chapter = nil
    self._active_task_kind = nil
    self._task_progress_text = nil
    if self.runner then
        self.runner:cancel()
    end
    self:_cleanupTempFiles()
end

function CasebookPlugin:_drainPendingRecheck()
    local should_recheck = self._recheck_after_sync
    local recheck_ch = self._current_reader_chapter or self._pending_recheck_chapter
    self._recheck_after_sync = false
    self._pending_recheck_chapter = nil
    if should_recheck and recheck_ch and not (self.runner and self.runner:isRunning()) then
        self:evaluateChapterTransition(recheck_ch)
        return true
    end
    return false
end

function CasebookPlugin:_startSyncChapters(scope, from_idx, to_idx, sync_opts)
    sync_opts = sync_opts or {}
    local is_silent = (sync_opts.silent == true)
    local self_ref = self

    if not self:isOnline() then
        if not is_silent then
            if not self:_isDossierOpen() then
                self.pin:updateState("paused", "案卷暂停", function()
                    self_ref:_showErrorAndRetry(
                        { message = "当前处于离线状态，联网后可重试" },
                        scope,
                        from_idx,
                        to_idx,
                        sync_opts
                    )
                end)
            else
                self:_showErrorAndRetry(
                    { message = "当前处于离线状态，联网后可重试" },
                    scope,
                    from_idx,
                    to_idx,
                    sync_opts
                )
            end
        end
        return false
    end

    if self.runner:isRunning() then
        self._recheck_after_sync = true
        return false
    end

    local total = math.max(1, to_idx - from_idx + 1)
    local init_txt = string.format("案卷 0/%d…", total)
    self._task_progress_text = init_txt

    if not self:_isDossierOpen() then
        self.pin:updateState("running", init_txt, function()
            self_ref:openDossier()
        end)
    end

    local args = {
        "sync-chapters",
        "--epub", self.doc_file,
        "--db", self.db_path,
        "--config", self.config_path,
        "--scope", tostring(scope.id),
        "--from", tostring(from_idx),
        "--to", tostring(to_idx),
    }

    self._active_task_kind = "sync"
    local started, start_err = self.runner:startAsync(args, {
        on_progress = function(ev)
            local done_n = tonumber(ev.done) or 0
            local tot_n = tonumber(ev.total) or total
            local txt = string.format("案卷 %d/%d…", done_n, tot_n)
            self_ref._task_progress_text = txt
            if not self_ref:_isDossierOpen() then
                self_ref.pin:updateState("running", txt, function()
                    self_ref:openDossier()
                end)
            end
            self_ref:_notifyDossierUIRefresh()
        end,
        on_done = function()
            self_ref._active_task_kind = nil
            self_ref._task_progress_text = nil
            self_ref:refreshStore()
            self_ref:_drainPendingRecheck()
            if self_ref.runner:isRunning() or self_ref._pending_confirm then
                self_ref:_notifyDossierUIRefresh()
                return
            end
            local ui_open = self_ref:_isDossierOpen()
            if not ui_open then
                self_ref.pin:updateState("ready", "案卷就绪", function()
                    self_ref.pin:dismiss()
                    self_ref:openDossier()
                end, {
                    auto_dismiss = is_silent,
                    auto_dismiss_delay = 2,
                })
            end
            self_ref:_notifyDossierUIRefresh()
            if ui_open then
                local loaded_ui = package.loaded["dossier_ui"]
                local active_ui = (type(loaded_ui) == "table" and type(loaded_ui.getActiveInstance) == "function")
                    and loaded_ui.getActiveInstance()
                    or nil
                if active_ui and not active_ui._closed and active_ui._pending_auto_partial_after_sync then
                    active_ui._pending_auto_partial_after_sync = false
                    if type(active_ui._tryStartAutoPartial) == "function" then
                        active_ui:_tryStartAutoPartial()
                    end
                end
            end
        end,
        on_error = function(ev)
            self_ref._active_task_kind = nil
            self_ref._task_progress_text = nil
            self_ref._recheck_after_sync = false
            self_ref._pending_recheck_chapter = nil
            if not self_ref:_isDossierOpen() then
                self_ref.pin:updateState("paused", "案卷暂停", function()
                    self_ref:_showErrorAndRetry(ev, scope, from_idx, to_idx, sync_opts)
                end)
            end
            self_ref:_notifyDossierUIRefresh()
        end,
    })
    if not started then
        self._active_task_kind = nil
        self._task_progress_text = nil
        if self.pin and self.pin.state == "running" then
            self.pin:dismiss()
        end
    else
        self:_notifyDossierUIRefresh()
    end
    return started, start_err
end

function CasebookPlugin:confirmPendingSync(skip_dialog, scope_override, up_to_chapter_override)
    local pc = self._pending_confirm
    if not pc or up_to_chapter_override ~= nil or (scope_override and pc.scope_id ~= scope_override.id) then
        local store = self:ensureStore()
        if not store then
            return false
        end
        local cur_ch = self:getChapterIdxForPage(self:getCurrentPage())
        local target_scope = scope_override or (cur_ch and store:matchScope(cur_ch) or nil)
        if not target_scope then
            return false
        end
        local up_to = tonumber(up_to_chapter_override) or ((cur_ch or 1) - 1)
        if target_scope.end_chapter_idx ~= nil then
            up_to = math.min(up_to, target_scope.end_chapter_idx)
        end
        if up_to < target_scope.start_chapter_idx then
            return false
        end
        local count, first_pending, last_pending = store:getScopePendingCount(target_scope.id, up_to)
        if count <= 0 or not first_pending or not last_pending then
            return false
        end
        pc = {
            scope = target_scope,
            scope_id = target_scope.id,
            count = count,
            from = first_pending,
            to = last_pending,
        }
    end
    local self_ref = self
    local function do_sync()
        if self_ref._pending_confirm and self_ref._pending_confirm.scope_id == pc.scope_id then
            self_ref._pending_confirm = nil
        end
        return self_ref:_startSyncChapters(pc.scope, pc.from, pc.to, { silent = (skip_dialog == true) })
    end
    if skip_dialog then
        local started = do_sync()
        return started == true
    end
    UIManager:show(ConfirmBox:new({
        text = string.format("前文有 %d 章尚未整理（第 %d–%d 章），是否立即整理？", pc.count, pc.from, pc.to),
        ok_text = _("开始补齐"),
        cancel_text = _("暂不"),
        ok_callback = do_sync,
    }))
    return true
end

function CasebookPlugin:evaluateChapterTransition(chapter_idx)
    if not self.enabled then
        return
    end
    local store = self:ensureStore()
    if not store then
        return
    end
    local scopes = store:listScopes()
    if #scopes == 0 then
        return
    end

    self._current_reader_chapter = chapter_idx
    if self.runner:isRunning() then
        -- Do not drop chapter advancement while background sync is running; recheck on_done
        self._recheck_after_sync = true
        self._pending_recheck_chapter = chapter_idx
        self._evaluated_chapter = chapter_idx
        return
    end

    self._evaluated_chapter = chapter_idx
    local cfg = self:getConfig()
    local max_auto = cfg.auto_sync_max_chapters or 2

    local scope = store:matchScope(chapter_idx)
    if scope then
        local up_to = chapter_idx - 1
        if up_to < scope.start_chapter_idx then
            if self:_handleBoundaryPendingScope(chapter_idx, max_auto) then
                return
            end
            self._pending_confirm = nil
            self.pin:dismiss()
            return
        end

        local count, first_pending, last_pending = store:getScopePendingCount(scope.id, up_to)
        if count <= 0 then
            self._pending_confirm = nil
            self.pin:dismiss()
            return
        end

        if count <= max_auto then
            self._pending_confirm = nil
            self:_startSyncChapters(scope, first_pending, last_pending, { silent = true })
            return
        end

        self:_setPendingConfirm(scope, count, first_pending, last_pending)
        return
    end

    -- Outside any active scope: check short-story end_chapter_idx finalization boundary
    if self:_handleBoundaryPendingScope(chapter_idx, max_auto) then
        return
    end

    if self._pending_confirm then
        self._pending_confirm = nil
        self.pin:dismiss()
    end
end

function CasebookPlugin:onReaderReady()
    if not self.enabled then
        return
    end
    self:ensureStore()
end

function CasebookPlugin:onPageUpdate(pageno)
    if not self.enabled then
        return
    end
    local p = tonumber(pageno) or self:getCurrentPage()
    if self._pos_cache and self._pos_cache.pageno ~= p then
        self._pos_cache = nil
    end

    local store = self:ensureStore()
    if not store then
        return
    end
    local scopes = store:listScopes()
    if #scopes == 0 then
        return
    end

    local chapter_idx = self:getChapterIdxForPage(p)
    if not chapter_idx then
        return
    end
    self._current_reader_chapter = chapter_idx
    if self._recheck_after_sync then
        self._pending_recheck_chapter = chapter_idx
    end

    -- Immediately dismiss pending_confirm if the reader flipped back to a non-backlog chapter
    if self._pending_confirm then
        local pc_scope = self._pending_confirm.scope
        local still_pending = false
        if pc_scope then
            local up_to = chapter_idx - 1
            if pc_scope.end_chapter_idx ~= nil and chapter_idx > pc_scope.end_chapter_idx then
                up_to = pc_scope.end_chapter_idx
            end
            if up_to >= pc_scope.start_chapter_idx then
                local cnt = store:getScopePendingCount(pc_scope.id, up_to)
                still_pending = cnt > 0
            end
        end
        if not still_pending then
            self._pending_confirm = nil
            self.pin:dismiss()
        end
    end

    if chapter_idx ~= self._evaluated_chapter or self._debounce_timer ~= nil then
        self:_cancelDebounce()
        if chapter_idx ~= self._evaluated_chapter then
            local self_ref = self
            local target_ch = chapter_idx
            self._debounce_timer = function()
                self_ref._debounce_timer = nil
                self_ref:evaluateChapterTransition(target_ch)
            end
            UIManager:scheduleIn(4, self._debounce_timer)
        end
    end
end

function CasebookPlugin:_makeTempPath(base_dir, prefix, ext)
    global_temp_seq = global_temp_seq + 1
    self._temp_seq = (self._temp_seq or 0) + 1
    local base = base_dir or "/tmp"
    return string.format("%s/casebook_%s_%d_%d.%s", base, prefix, os.time(), global_temp_seq, ext)
end

function CasebookPlugin:_writeTempFile(prefix, ext, content)
    local dirs = { "/tmp" }
    if self.sidecar_dir and self.sidecar_dir ~= "" and self.sidecar_dir ~= "/tmp" then
        dirs[#dirs + 1] = self.sidecar_dir
    end
    local last_err = "no writable temp directory"
    for _, dir in ipairs(dirs) do
        local path = self:_makeTempPath(dir, prefix, ext)
        local f, err = io.open(path, "wb")
        if f then
            local ok_w, w_err = f:write(content)
            f:close()
            if ok_w then
                return path
            end
            os.remove(path)
            last_err = tostring(w_err)
        else
            last_err = tostring(err)
        end
    end
    return nil, last_err
end

function CasebookPlugin:_cleanupTempFiles()
    if self._partial_temp_file then
        os.remove(self._partial_temp_file)
        self._partial_temp_file = nil
    end
    if self._test_api_temp_file then
        os.remove(self._test_api_temp_file)
        self._test_api_temp_file = nil
    end
end

function CasebookPlugin:inspectBook()
    if not self.enabled or not self.doc_file or not self.db_path or not self.runner then
        return nil, "plugin not enabled"
    end
    if self.store then
        self.store:close()
        self.store = nil
    end
    local res, err = self.runner:runSync({
        "inspect",
        "--epub", self.doc_file,
        "--db", self.db_path,
    })
    self:refreshStore()
    if not res then
        return nil, err
    end
    return res
end

function CasebookPlugin:createScope(label, start_idx, end_idx, opts)
    opts = opts or {}
    if not self.enabled or not self.db_path or not self.runner then
        return nil, "plugin not enabled"
    end
    if (self.runner and self.runner:isRunning()) or self._debounce_timer then
        self:_cancelActiveTask()
        if self.pin and self.pin.state == "running" then
            self.pin:dismiss()
        end
    end
    local clean_label = trim_str(label)
    if clean_label == "" then
        clean_label = string.format("第%d章", tonumber(start_idx) or 1)
    end
    if not file_exists(self.db_path) then
        local ins, ins_err = self:inspectBook()
        if not ins then
            return nil, ins_err
        end
    end

    if self.store then
        self.store:close()
        self.store = nil
    end

    local args = {
        "create-scope",
        "--db", self.db_path,
        "--label", clean_label,
        "--start", tostring(start_idx),
    }
    if end_idx ~= nil then
        args[#args + 1] = "--end"
        args[#args + 1] = tostring(end_idx)
    end

    local res, err = self.runner:runSync(args)
    local store = self:refreshStore()
    if not res then
        return nil, err
    end

    local created_id = tonumber(res.scope_id)
    local scope = nil
    if store then
        for _, s in ipairs(store:listScopes()) do
            if created_id and s.id == created_id then
                scope = s
                break
            elseif not created_id and s.label == clean_label and s.start_chapter_idx == tonumber(start_idx) then
                scope = s
                break
            end
        end
    end
    if not scope then
        return nil, "created scope not found in database"
    end

    local cur_ch = self:getChapterIdxForPage(self:getCurrentPage())
    local in_scope = cur_ch
        and cur_ch >= scope.start_chapter_idx
        and (scope.end_chapter_idx == nil or cur_ch <= scope.end_chapter_idx)
    local meta = { pending_count = 0, auto_started = false, pending_confirm = false }

    if in_scope and cur_ch > scope.start_chapter_idx and store then
        local up_to = cur_ch - 1
        local count, first_pending, last_pending = store:getScopePendingCount(scope.id, up_to)
        meta.pending_count = count
        if count >= 1 then
            local cfg = self:getConfig()
            local max_auto = cfg.auto_sync_max_chapters or 2
            if count <= max_auto then
                self._pending_confirm = nil
                meta.auto_started = self:_startSyncChapters(scope, first_pending, last_pending, { silent = true })
            else
                self:_setPendingConfirm(scope, count, first_pending, last_pending)
                meta.pending_confirm = true
                if not opts.skip_confirm_dialog then
                    self:confirmPendingSync()
                end
            end
        end
    end

    return scope, meta
end

function CasebookPlugin:deleteScope(scope_id)
    local sid = tonumber(scope_id)
    if not self.enabled or not self.db_path or not self.runner or not sid then
        return false, "invalid deleteScope arguments"
    end
    if (self.runner and self.runner:isRunning()) or self._debounce_timer then
        self:_cancelActiveTask()
        if self.pin and self.pin.state == "running" then
            self.pin:dismiss()
        end
    end
    if self.store then
        self.store:close()
        self.store = nil
    end

    local res, err = self.runner:runSync({
        "delete-scope",
        "--db", self.db_path,
        "--scope", tostring(sid),
    })
    self:refreshStore()
    if not res then
        return false, err
    end

    if self._pending_confirm and self._pending_confirm.scope_id == sid then
        self._pending_confirm = nil
        if self.pin and self.pin.state == "pending_confirm" then
            self.pin:dismiss()
        end
    end
    self:_notifyDossierUIRefresh()
    return true, res
end

function CasebookPlugin:hasSubstantialNewPartial(scope, chapter_idx, pos_info)
    if not scope or not chapter_idx or not pos_info then
        return false, "missing arguments"
    end
    local store = self:ensureStore()
    if not store then
        return false, "store unavailable"
    end
    local state = store:getScopeChapterState(scope.id, chapter_idx)
    if state.status == "complete" then
        return false, "already_complete"
    end

    local ch_rec = nil
    for _, ch in ipairs(store:getChapters()) do
        if ch.chapter_idx == chapter_idx then
            ch_rec = ch
            break
        end
    end

    if pos_info.matched then
        local cutoff = tonumber(pos_info.pos) or 0
        if ch_rec then
            cutoff = math.min(cutoff, ch_rec.end_pos)
            if cutoff <= ch_rec.start_pos then
                return false, "empty_range"
            end
        end
        local baseline = (state.status == "partial" and state.indexed_up_to_pos > 0)
            and state.indexed_up_to_pos
            or (ch_rec and ch_rec.start_pos or 0)
        if cutoff <= baseline then
            return false, "no_new_text"
        end
        local same_spine = math.floor(cutoff / 10000000) == math.floor(baseline / 10000000)
        if same_spine and (cutoff - baseline) < 100 then
            return false, "delta_too_small"
        end
        return true
    end

    local fb = pos_info.fallback_text
    if type(fb) ~= "string" or trim_str(fb) == "" then
        return false, "no_text"
    end
    local cur_len = utf8_char_count(fb)
    local prev_len = (state.status == "partial") and (state.partial_text_len or 0) or 0
    if prev_len > 0 and cur_len >= prev_len then
        if (cur_len - prev_len) < 100 then
            return false, "delta_too_small"
        end
    elseif cur_len < 100 then
        return false, "delta_too_small"
    end
    return true
end

function CasebookPlugin:startPartialAnalysis(scope, chapter_idx, pos_info, callbacks)
    callbacks = callbacks or {}
    if not self.enabled or not self.runner then
        return false, "plugin not enabled"
    end
    local has_new, reason = self:hasSubstantialNewPartial(scope, chapter_idx, pos_info)
    if not has_new and not callbacks.force then
        return false, reason
    end
    if not self:isOnline() then
        return false, "offline"
    end
    if self.runner:isRunning() then
        return false, "busy"
    end

    local args
    local tmp_text_path = nil
    if pos_info.matched then
        args = {
            "analyze-partial",
            "--epub", self.doc_file,
            "--db", self.db_path,
            "--config", self.config_path,
            "--scope", tostring(scope.id),
            "--chapter", tostring(chapter_idx),
            "--cutoff-pos", tostring(pos_info.pos),
        }
    else
        local fb = pos_info.fallback_text
        if type(fb) ~= "string" or trim_str(fb) == "" then
            return false, "no_text"
        end
        local open_err
        tmp_text_path, open_err = self:_writeTempFile("partial", "txt", fb)
        if not tmp_text_path then
            return false, "failed to write temp partial text: " .. tostring(open_err)
        end
        self._partial_temp_file = tmp_text_path
        args = {
            "analyze-partial",
            "--db", self.db_path,
            "--config", self.config_path,
            "--scope", tostring(scope.id),
            "--chapter", tostring(chapter_idx),
            "--text-file", tmp_text_path,
        }
    end

    local self_ref = self
    self._task_progress_text = "正在整理本章…"
    if not self:_isDossierOpen() then
        self.pin:updateState("running", self._task_progress_text, function()
            self_ref:openDossier()
        end)
    end

    local function cleanup_partial_tmp()
        if tmp_text_path then
            os.remove(tmp_text_path)
            if self_ref._partial_temp_file == tmp_text_path then
                self_ref._partial_temp_file = nil
            end
        end
    end

    self._active_task_kind = "partial"
    local started, start_err = self.runner:startAsync(args, {
        on_progress = function(ev)
            if type(callbacks.on_progress) == "function" then
                callbacks.on_progress(ev)
            end
        end,
        on_done = function(ev)
            self_ref._active_task_kind = nil
            self_ref._task_progress_text = nil
            cleanup_partial_tmp()
            self_ref:refreshStore()
            self_ref:_drainPendingRecheck()
            if self_ref.runner:isRunning() or self_ref._pending_confirm then
                if type(callbacks.on_done) == "function" then
                    callbacks.on_done(ev)
                end
                self_ref:_notifyDossierUIRefresh()
                return
            end
            if not self_ref:_isDossierOpen() then
                self_ref.pin:updateState("ready", "案卷就绪", function()
                    self_ref.pin:dismiss()
                    self_ref:openDossier()
                end, {
                    auto_dismiss = false,
                    auto_dismiss_delay = 2,
                })
            end
            self_ref:_notifyDossierUIRefresh()
            if type(callbacks.on_done) == "function" then
                callbacks.on_done(ev)
            end
        end,
        on_error = function(ev)
            self_ref._active_task_kind = nil
            self_ref._task_progress_text = nil
            self_ref._recheck_after_sync = false
            self_ref._pending_recheck_chapter = nil
            cleanup_partial_tmp()
            if not self_ref:_isDossierOpen() then
                self_ref.pin:updateState("paused", "案卷暂停", function()
                    self_ref:openDossier()
                end)
            end
            self_ref:_notifyDossierUIRefresh()
            if type(callbacks.on_error) == "function" then
                callbacks.on_error(ev)
            end
        end,
    })

    if not started then
        self._active_task_kind = nil
        self._task_progress_text = nil
        cleanup_partial_tmp()
        self.pin:dismiss()
    end
    return started, start_err
end

function CasebookPlugin:testApiConnection(cfg, callbacks)
    callbacks = callbacks or {}
    if not self.runner then
        if type(callbacks.on_error) == "function" then
            callbacks.on_error({ event = "error", code = "exec", message = "runner not initialized" })
        end
        return false, "runner not initialized"
    end
    if self.runner:isRunning() then
        local msg = "当前已有后台任务正在运行"
        if type(callbacks.on_error) == "function" then
            callbacks.on_error({ event = "error", code = "busy", message = msg })
        end
        return false, "busy"
    end
    if not self:isOnline() then
        local msg = "当前处于离线状态"
        if type(callbacks.on_error) == "function" then
            callbacks.on_error({ event = "error", code = "offline", message = msg })
        end
        return false, "offline"
    end

    local target_cfg_path = self.config_path
    local tmp_cfg_path = nil
    if type(cfg) == "table" then
        local base_cfg = self:getConfig()
        local merged = {}
        for k, v in pairs(base_cfg) do
            merged[k] = v
        end
        for k, v in pairs(cfg) do
            if v ~= nil then
                merged[k] = v
            end
        end
        local ok_enc, encoded = pcall(config.encodeJson, merged)
        if not ok_enc then
            if type(callbacks.on_error) == "function" then
                callbacks.on_error({ event = "error", code = "config", message = tostring(encoded) })
            end
            return false, tostring(encoded)
        end
        tmp_cfg_path = self:_makeTempPath(self.settings_dir or "/tmp", "test_api", "json")
        local f, open_err = io.open(tmp_cfg_path, "wb")
        if not f then
            if type(callbacks.on_error) == "function" then
                callbacks.on_error({ event = "error", code = "io", message = tostring(open_err) })
            end
            return false, tostring(open_err)
        end
        f:write(encoded .. "\n")
        f:close()
        self._test_api_temp_file = tmp_cfg_path
        target_cfg_path = tmp_cfg_path
    end

    local self_ref = self
    local function cleanup_cfg_tmp()
        if tmp_cfg_path then
            os.remove(tmp_cfg_path)
            if self_ref._test_api_temp_file == tmp_cfg_path then
                self_ref._test_api_temp_file = nil
            end
        end
    end

    self._active_task_kind = "test_api"
    local started, start_err = self.runner:startAsync({
        "test-api",
        "--config", target_cfg_path,
    }, {
        on_progress = callbacks.on_progress,
        on_done = function(ev)
            self_ref._active_task_kind = nil
            cleanup_cfg_tmp()
            self_ref:_drainPendingRecheck()
            if type(callbacks.on_done) == "function" then
                callbacks.on_done(ev)
            end
            self_ref:_notifyDossierUIRefresh()
        end,
        on_error = function(ev)
            self_ref._active_task_kind = nil
            self_ref._recheck_after_sync = false
            self_ref._pending_recheck_chapter = nil
            cleanup_cfg_tmp()
            if type(callbacks.on_error) == "function" then
                callbacks.on_error(ev)
            end
        end,
    })

    if not started then
        self._active_task_kind = nil
        cleanup_cfg_tmp()
    end
    return started, start_err
end

function CasebookPlugin:openDossier(opts)
    if not self.enabled then
        UIManager:show(InfoMessage:new({
            text = _("案卷手册仅支持 EPUB 文档。"),
        }))
        return
    end

    local store = self:ensureStore()
    local pageno = self:getCurrentPage()
    local chapter_idx = self:getChapterIdxForPage(pageno)
    local scope = store and store:matchScope(chapter_idx) or nil
    local pos_info = store and self:resolveCurrentPos(pageno) or nil

    local ok, DossierUI = pcall(require, "dossier_ui")
    if ok and DossierUI and type(DossierUI.show) == "function" then
        DossierUI.show({
            plugin = self,
            ui = self.ui,
            store = store,
            runner = self.runner,
            pin = self.pin,
            scope = scope,
            chapter_idx = chapter_idx,
            pos_info = pos_info,
            opts = opts or {},
        })
        return
    end

    local msg = scope
        and string.format("案卷手册（%s）：UI 模块尚未安装", tostring(scope.label))
        or "当前章节尚未开启案卷范围"
    UIManager:show(InfoMessage:new({
        text = msg,
    }))
end

function CasebookPlugin:handleHighlightLookup(text)
    if not self.enabled then
        return nil
    end
    local store = self:ensureStore()
    if not store then
        return nil
    end
    local pageno = self:getCurrentPage()
    local chapter_idx = self:getChapterIdxForPage(pageno)
    local scope = store:matchScope(chapter_idx)
    if not scope then
        return nil
    end

    local pos_info = self:resolveCurrentPos(pageno)
    local matches = store:lookupByName(scope.id, pos_info.pos, text or "")

    local ok, DossierUI = pcall(require, "dossier_ui")
    if ok and DossierUI and type(DossierUI.showLookup) == "function" then
        DossierUI.showLookup({
            plugin = self,
            store = store,
            scope = scope,
            pos_info = pos_info,
            query = text,
            matches = matches,
        })
        return matches
    end

    if #matches > 0 then
        local top = matches[1]
        UIManager:show(InfoMessage:new({
            text = string.format("%s（%s）\n%s",
                tostring(top.canonical_name or ""),
                tostring(top.latest_status or "unknown"),
                tostring(top.latest_identity or "")),
        }))
    else
        UIManager:show(InfoMessage:new({
            text = _("当前已读范围内未找到相关人物。"),
        }))
    end
    return matches
end

function CasebookPlugin:onSuspend()
    self:_cancelActiveTask()
end

function CasebookPlugin:onCloseDocument()
    self:_cancelActiveTask()
    self._current_reader_chapter = nil
    self._evaluated_chapter = nil
    local loaded_ui = package.loaded["dossier_ui"]
    if type(loaded_ui) == "table" and type(loaded_ui.getActiveInstance) == "function" then
        local inst = loaded_ui.getActiveInstance()
        if inst and type(inst.onClose) == "function" then
            inst:onClose()
        end
    end
    if self.pin then
        self.pin:dismiss()
    end
    if self.store then
        self.store:close()
        self.store = nil
    end
    self._pos_cache = nil
    self._pending_confirm = nil
end

return CasebookPlugin