-- Pure black-and-white E-Ink Dossier UI for casebook.koplugin.
-- Strictly enforces scope_id and pos_info.pos anti-spoiler upper bounds across
-- entities, testimonies, timeline events, entity details, search, and lookup.
-- Compatible with both LuaJIT 2.1 (Lua 5.1) and Lua 5.4.

local ok_bb, Blitbuffer = pcall(require, "ffi/blitbuffer")
if not ok_bb then
    Blitbuffer = require("ui/blitbuffer")
end
local Button = require("ui/widget/button")
local ButtonDialog = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local LineWidget = require("ui/widget/linewidget")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local T = require("gettext")

local DossierUI = {}

local active_instance = nil

local STATUS_LABELS = {
    alive = "存活",
    dead = "死亡",
    missing = "失踪",
    unknown = "未知",
}

local IMPORTANCE_LABELS = {
    major = "重要",
    supporting = "配角",
    minor = "次要",
}

local function trim_str(s)
    if type(s) ~= "string" then
        return ""
    end
    return s:match("^%s*(.-)%s*$") or ""
end

local function status_label(st)
    return STATUS_LABELS[st] or "未知"
end

local function scope_range_text(scope)
    if not scope then
        return ""
    end
    if scope.end_chapter_idx ~= nil then
        return string.format("第%d–%d章", scope.start_chapter_idx, scope.end_chapter_idx)
    end
    return string.format("第%d章–全书末尾", scope.start_chapter_idx)
end

local DossierView = InputContainer:extend({
    covers_fullscreen = true,
    modal = true,
})

function DossierView:init()
    self.ges_events = self.ges_events or {}
    self.key_events = self.key_events or {}

    self.active_tab = self.active_tab or "entities"
    self.detail_entity_id = self.detail_entity_id
    self.page = self.page or 1
    self.detail_page = self.detail_page or 1
    self.search_query = self.search_query or ""
    self.search_results = self.search_results
    self._collapsed_chapters = self._collapsed_chapters or {}
    self._events_desc = (self._events_desc == true)
    self._expand_identities = (self._expand_identities ~= false)
    self._is_partial_running = (self._is_partial_running == true)
    self._closed = false

    local sw = (Device.screen and Device.screen.getWidth) and Device.screen:getWidth() or 1264
    local sh = (Device.screen and Device.screen.getHeight) and Device.screen:getHeight() or 1680
    self.dimen = Geom:new({ x = 0, y = 0, w = sw, h = sh })
    self._sw = sw
    self._sh = sh
    self._content_w = math.max(240, sw - 40)
    self._items_per_page = math.max(4, math.floor((sh - 340) / 170))

    if Device.isTouchDevice and Device:isTouchDevice() then
        self.ges_events.Swipe = {
            GestureRange:new({
                ges = "swipe",
                range = function() return self.dimen end,
            }),
        }
    end
    if Device.hasKeys and Device:hasKeys() then
        self.key_events.Close = { { "Back" } }
        self.key_events.NextPage = { { "RPgFwd" }, { "LPgFwd" } }
        self.key_events.PrevPage = { { "RPgBack" }, { "LPgBack" } }
    end

    self:_refreshChapterMap()
    self:_render()
end

function DossierView:_syncReaderPosition()
    local plugin = self.plugin
    if not plugin then
        return
    end
    if type(plugin.getCurrentPage) == "function"
        and type(plugin.getChapterIdxForPage) == "function"
    then
        local pageno = plugin:getCurrentPage()
        self.chapter_idx = plugin:getChapterIdxForPage(pageno)
        if type(plugin.resolveCurrentPos) == "function" then
            self.pos_info = plugin:resolveCurrentPos(pageno)
        end
    end
end

function DossierView:_getStore()
    if self.plugin and type(self.plugin.ensureStore) == "function" then
        local st = self.plugin:ensureStore()
        if st then
            self.store = st
            return st
        end
    end
    if self.store and self.store.conn ~= nil then
        return self.store
    end
    return nil
end

function DossierView:_refreshChapterMap()
    self._chapter_titles = {}
    self._chapters = {}
    local store = self:_getStore()
    if store then
        local ok, list = pcall(function() return store:getChapters() end)
        if ok and type(list) == "table" then
            self._chapters = list
            for _, ch in ipairs(list) do
                self._chapter_titles[ch.chapter_idx] = ch.title
            end
        end
    end
end

function DossierView:_chapterTitle(chapter_idx)
    local t = self._chapter_titles and self._chapter_titles[chapter_idx]
    if type(t) == "string" and t ~= "" then
        return t
    end
    return string.format("第%d章", tonumber(chapter_idx) or 0)
end

function DossierView:_effectivePos()
    if self.pos_info and tonumber(self.pos_info.pos) then
        return tonumber(self.pos_info.pos)
    end
    return 0
end

function DossierView:_getPendingBacklogInfo()
    local plugin = self.plugin
    if not self.scope then
        return 0
    end
    local task_kind = (plugin and type(plugin.getActiveTaskKind) == "function")
        and plugin:getActiveTaskKind()
        or nil
    if task_kind == "sync" then
        return 0
    end
    if plugin and plugin._pending_confirm and plugin._pending_confirm.scope_id == self.scope.id then
        return plugin._pending_confirm.count or 0
    end
    local store = self:_getStore()
    if not store or not self.chapter_idx then
        return 0
    end
    local up_to = self.chapter_idx - 1
    if up_to < self.scope.start_chapter_idx then
        return 0
    end
    if self.scope.end_chapter_idx ~= nil and self.chapter_idx > self.scope.end_chapter_idx then
        return 0
    end
    local cnt = store:getScopePendingCount(self.scope.id, up_to)
    if cnt > 0 then
        return cnt
    end
    return 0
end

function DossierView:_makeButton(text, callback, opts)
    opts = opts or {}
    local active = opts.active == true
    local display_text = active and ("● " .. tostring(text or "")) or tostring(text or "")
    local btn_opts = {
        text = display_text,
        callback = callback,
        bordersize = active and (opts.bordersize or 3) or (opts.bordersize or 1),
        radius = 0,
        padding = opts.padding or 6,
        margin = 0,
        text_font_size = opts.font_size or 16,
        text_font_bold = opts.bold or active,
        fgcolor = Blitbuffer.COLOR_BLACK,
        background = Blitbuffer.COLOR_WHITE,
        width = opts.width,
        show_parent = self,
    }
    if opts.enabled ~= nil then
        btn_opts.enabled = opts.enabled
    end
    local btn = Button:new(btn_opts)
    if btn.label_widget then
        btn.label_widget.fgcolor = (opts.enabled == false)
            and (Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_GRAY or Blitbuffer.COLOR_BLACK)
            or Blitbuffer.COLOR_BLACK
    end
    return btn
end

function DossierView:_buildWrappedButtonRows(buttons, max_w, gap)
    if not buttons or #buttons == 0 then
        return VerticalSpan:new({ width = 0 })
    end
    local limit_w = math.max(120, max_w or self._content_w)
    local h_gap = gap or 8
    local rows = {}
    local cur_row = {}
    local cur_w = 0

    for _, btn in ipairs(buttons) do
        local bsz = (btn and type(btn.getSize) == "function") and btn:getSize() or { w = 80, h = 36 }
        local bw = bsz.w or 80
        local added_w = (#cur_row > 0) and (h_gap + bw) or bw
        if #cur_row > 0 and (cur_w + added_w) > limit_w then
            rows[#rows + 1] = HorizontalGroup:new(cur_row)
            rows[#rows + 1] = VerticalSpan:new({ width = 6 })
            cur_row = { btn }
            cur_w = bw
        else
            if #cur_row > 0 then
                cur_row[#cur_row + 1] = HorizontalSpan:new({ width = h_gap })
            end
            cur_row[#cur_row + 1] = btn
            cur_w = cur_w + added_w
        end
    end
    if #cur_row > 0 then
        rows[#rows + 1] = HorizontalGroup:new(cur_row)
    end
    return VerticalGroup:new(rows)
end

function DossierView:_makeText(text, size, bold)
    return TextWidget:new({
        text = tostring(text or ""),
        face = Font:getFace(bold and "cfont" or "smallinfofont", size or 16),
        fgcolor = Blitbuffer.COLOR_BLACK,
        bold = bold == true,
    })
end

function DossierView:_makeTextBox(text, width, size, bold)
    return TextBoxWidget:new({
        text = tostring(text or ""),
        width = math.max(120, width or (self._sw - 64)),
        face = Font:getFace(bold and "cfont" or "smallinfofont", size or 16),
        fgcolor = Blitbuffer.COLOR_BLACK,
        bgcolor = Blitbuffer.COLOR_WHITE,
    })
end

function DossierView:_makeHLine(thickness)
    return LineWidget:new({
        dimen = Geom:new({
            w = self._sw - 32,
            h = thickness or 1,
        }),
        background = Blitbuffer.COLOR_BLACK,
    })
end

function DossierView:_buildHeader()
    local self_ref = self
    local title_str = self.scope
        and string.format("案卷：%s（%s）", tostring(self.scope.label), scope_range_text(self.scope))
        or "案卷手册（未开启范围）"

    local top_buttons = self:_buildWrappedButtonRows({
        self:_makeButton(T("搜索"), function() self_ref:openSearchDialog() end, {
            enabled = self.scope ~= nil,
            font_size = 15,
        }),
        self:_makeButton(T("存档管理"), function() self_ref:openScopeManager() end, {
            font_size = 15,
        }),
        self:_makeButton(T("设置"), function() self_ref:openConfigDialog() end, {
            font_size = 15,
        }),
        self:_makeButton(T("Pin"), function() self_ref:minimizeToPin() end, {
            font_size = 15,
        }),
        self:_makeButton(T("关闭"), function() self_ref:onClose() end, {
            font_size = 15,
        }),
    }, self._content_w, 8)

    local row1 = VerticalGroup:new({
        align = "left",
        self:_makeTextBox(title_str, self._content_w, 19, true),
        VerticalSpan:new({ width = 8 }),
        top_buttons,
    })

    local children = { row1 }

    if self.scope and not self.detail_entity_id then
        local tab_w = math.floor((self._sw - 64) / 3)
        local tab_row = HorizontalGroup:new({
            self:_makeButton(T("人物"), function() self_ref:switchTab("entities") end, {
                active = (self.active_tab == "entities"),
                width = tab_w,
            }),
            HorizontalSpan:new({ width = 8 }),
            self:_makeButton(T("证词"), function() self_ref:switchTab("testimonies") end, {
                active = (self.active_tab == "testimonies"),
                width = tab_w,
            }),
            HorizontalSpan:new({ width = 8 }),
            self:_makeButton(T("事件线"), function() self_ref:switchTab("events") end, {
                active = (self.active_tab == "events"),
                width = tab_w,
            }),
        })
        children[#children + 1] = VerticalSpan:new({ width = 8 })
        children[#children + 1] = tab_row
    end

    local status_strip = self:_buildStatusStrip()
    if status_strip then
        children[#children + 1] = VerticalSpan:new({ width = 8 })
        children[#children + 1] = status_strip
    end

    children[#children + 1] = VerticalSpan:new({ width = 8 })
    children[#children + 1] = self:_makeHLine(2)
    return VerticalGroup:new(children)
end

function DossierView:_buildStatusStrip()
    local self_ref = self
    local rows = {}

    local pending_k = self:_getPendingBacklogInfo()
    if pending_k > 0 then
        local up_to = (self.chapter_idx and self.chapter_idx > 1) and (self.chapter_idx - 1) or nil
        rows[#rows + 1] = FrameContainer:new({
            bordersize = 1,
            padding = 6,
            color = Blitbuffer.COLOR_BLACK,
            background = Blitbuffer.COLOR_WHITE,
            width = self._content_w,
            HorizontalGroup:new({
                self:_makeText(string.format("前文还有 %d 章未整理", pending_k), 15, true),
                HorizontalSpan:new({ width = 12 }),
                self:_makeButton(T("确认补齐"), function()
                    if self_ref.plugin and type(self_ref.plugin.confirmPendingSync) == "function" then
                        self_ref.plugin:confirmPendingSync(false, self_ref.scope, up_to)
                    end
                end, { font_size = 14 }),
            }),
        })
    end

    local task_kind = (self.plugin and type(self.plugin.getActiveTaskKind) == "function")
        and self.plugin:getActiveTaskKind()
        or nil
    local show_running = (task_kind == "sync")
        or (task_kind == "partial")
        or (self._is_partial_running and self.runner and self.runner:isRunning())
    if show_running then
        local run_text = (task_kind == "sync")
            and T("正在后台整理前文章节…")
            or T("正在整理本章至当前页…")
        rows[#rows + 1] = FrameContainer:new({
            bordersize = 1,
            padding = 6,
            color = Blitbuffer.COLOR_BLACK,
            background = Blitbuffer.COLOR_WHITE,
            width = self._content_w,
            HorizontalGroup:new({
                self:_makeText(run_text, 15, false),
                HorizontalSpan:new({ width = 12 }),
                self:_makeButton(T("放一边"), function()
                    self_ref:minimizeToPin()
                end, { font_size = 14 }),
            }),
        })
    end

    if self.search_query ~= "" and self.search_results then
        local sr = self.search_results
        local summary = string.format(
            "搜索「%s」：人物 %d / 证词 %d / 事件 %d",
            self.search_query,
            #(sr.entities or {}),
            #(sr.testimonies or {}),
            #(sr.events or {})
        )
        rows[#rows + 1] = FrameContainer:new({
            bordersize = 1,
            padding = 6,
            color = Blitbuffer.COLOR_BLACK,
            background = Blitbuffer.COLOR_WHITE,
            width = self._content_w,
            VerticalGroup:new({
                self:_makeTextBox(summary, self._content_w - 20, 14, false),
                VerticalSpan:new({ width = 4 }),
                self:_makeButton(T("清除搜索"), function()
                    self_ref:clearSearch()
                end, { font_size = 14, padding = 4 }),
            }),
        })
    end

    if #rows == 0 then
        return nil
    end
    return VerticalGroup:new(rows)
end

function DossierView:_paginateByHeight(items, build_fn, body_budget, page_key, spacing)
    local gap = spacing or 6
    local budget = math.max(120, body_budget or 600)
    local pkey = page_key or "page"
    local pages = {}
    local cur_widgets = {}
    local cur_h = 0

    for _, item in ipairs(items or {}) do
        local w = build_fn(item)
        if w then
            local wh = (type(w.getSize) == "function") and (w:getSize().h or 60) or 60
            if #cur_widgets > 0 and (cur_h + gap + wh) > budget then
                pages[#pages + 1] = cur_widgets
                cur_widgets = { w }
                cur_h = wh
            else
                if #cur_widgets > 0 then
                    cur_h = cur_h + gap
                end
                cur_widgets[#cur_widgets + 1] = w
                cur_h = cur_h + wh
            end
        end
    end
    if #cur_widgets > 0 or #pages == 0 then
        pages[#pages + 1] = cur_widgets
    end

    local total_pages = #pages
    if pkey == "detail_page" then
        self._total_detail_pages = total_pages
    else
        self._total_pages = total_pages
    end
    local cur_page = tonumber(self[pkey]) or 1
    if cur_page > total_pages then
        cur_page = total_pages
    end
    if cur_page < 1 then
        cur_page = 1
    end
    self[pkey] = cur_page

    local slice = pages[cur_page] or {}
    local spaced = {}
    for i, w in ipairs(slice) do
        spaced[#spaced + 1] = w
        if i < #slice then
            spaced[#spaced + 1] = VerticalSpan:new({ width = gap })
        end
    end
    return spaced, cur_page, total_pages
end

function DossierView:_buildPaginationFooter(cur_page, total_pages)
    if total_pages <= 1 then
        return nil
    end
    local self_ref = self
    return VerticalGroup:new({
        VerticalSpan:new({ width = 8 }),
        self:_makeHLine(1),
        VerticalSpan:new({ width = 6 }),
        CenterContainer:new({
            dimen = Geom:new({ w = self._sw - 32, h = 44 }),
            HorizontalGroup:new({
                self:_makeButton(T("上一页"), function()
                    self_ref:prevPage()
                end, { font_size = 15 }),
                HorizontalSpan:new({ width = 16 }),
                self:_makeText(string.format("第 %d / %d 页", cur_page, total_pages), 15, true),
                HorizontalSpan:new({ width = 16 }),
                self:_makeButton(T("下一页"), function()
                    self_ref:nextPage()
                end, { font_size = 15 }),
            }),
        }),
    })
end

function DossierView:_buildNoScopeBody()
    local self_ref = self
    local has_any_scopes = false
    local store = self:_getStore()
    if store then
        local ok, scopes = pcall(function() return store:listScopes() end)
        if ok and type(scopes) == "table" and #scopes > 0 then
            has_any_scopes = true
        end
    end
    local msg = has_any_scopes
        and "当前章节不在任何已创建案卷范围内。"
        or "当前章节尚未开启案卷范围。"

    return CenterContainer:new({
        dimen = Geom:new({ w = self._sw - 32, h = math.max(240, self._sh - 260) }),
        VerticalGroup:new({
            self:_makeTextBox(msg, self._sw - 120, 18, true),
            VerticalSpan:new({ width = 16 }),
            self:_makeButton(T("新建案卷范围"), function()
                self_ref:openScopeCreator()
            end, { active = true }),
            VerticalSpan:new({ width = 10 }),
            self:_makeButton(T("存档管理"), function()
                self_ref:openScopeManager()
            end),
            VerticalSpan:new({ width = 10 }),
            self:_makeButton(T("API 与同步设置"), function()
                self_ref:openConfigDialog()
            end),
        }),
    })
end

function DossierView:_buildEntitiesBody(body_budget)
    local self_ref = self
    local pos = self:_effectivePos()
    local list
    if self.search_query ~= "" and self.search_results then
        list = self.search_results.entities or {}
    else
        local store = self:_getStore()
        list = store and store:listEntities(self.scope.id, pos) or {}
    end

    if #list == 0 then
        return VerticalGroup:new({
            VerticalSpan:new({ width = 24 }),
            self:_makeTextBox(T("当前阅读位置暂无已解锁的人物档案。"), self._sw - 64, 16, false),
        })
    end

    local card_w = self._content_w
    local page_widgets, cur_p, total_p = self:_paginateByHeight(list, function(ent)
        local alias_part = (#(ent.aliases or {}) > 0)
            and ("（" .. table.concat(ent.aliases, "、") .. "）")
            or ""
        local imp_tag = (ent.importance == "major") and " [重要]" or ""
        local head_str = string.format("%s%s  [%s]%s",
            tostring(ent.canonical_name or ""),
            alias_part,
            status_label(ent.latest_status or ent.status),
            imp_tag
        )
        local id_str = (type(ent.latest_identity) == "string" and ent.latest_identity ~= "")
            and ent.latest_identity
            or "暂无身份说明"

        local ent_id = ent.id
        return FrameContainer:new({
            bordersize = 1,
            padding = 8,
            margin = 2,
            color = Blitbuffer.COLOR_BLACK,
            background = Blitbuffer.COLOR_WHITE,
            width = card_w,
            VerticalGroup:new({
                self:_makeTextBox(head_str, card_w - 24, 16, true),
                VerticalSpan:new({ width = 4 }),
                self:_makeTextBox(id_str, card_w - 24, 15, false),
                VerticalSpan:new({ width = 4 }),
                self:_makeButton(T("查看档案 →"), function()
                    self_ref:openEntityDetail(ent_id)
                end, { font_size = 14, padding = 4 }),
            }),
        })
    end, body_budget, "page", 6)

    local footer = self:_buildPaginationFooter(cur_p, total_p)
    if footer then
        page_widgets[#page_widgets + 1] = footer
    end
    return VerticalGroup:new(page_widgets)
end

function DossierView:_buildTestimoniesBody(body_budget)
    local self_ref = self
    local pos = self:_effectivePos()
    local list
    if self.search_query ~= "" and self.search_results then
        list = self.search_results.testimonies or {}
    else
        local store = self:_getStore()
        list = store and store:listTestimonies(self.scope.id, pos) or {}
    end

    if #list == 0 then
        return VerticalGroup:new({
            VerticalSpan:new({ width = 24 }),
            self:_makeTextBox(T("当前阅读位置暂无已解锁的人物证词。"), self._sw - 64, 16, false),
        })
    end

    local card_w = self._content_w
    local page_widgets, cur_p, total_p = self:_paginateByHeight(list, function(t)
        local topic_str = (t.topic ~= "" and t.topic or "证词")
        local head_str = string.format("[%s] %s → 话题：%s",
            self:_chapterTitle(t.chapter_idx),
            tostring(t.speaker_name or ""),
            topic_str
        )
        local subj_names = {}
        local tag_buttons = {
            self:_makeButton(tostring(t.speaker_name or "发言人"), function()
                self_ref:openEntityDetail(t.speaker_entity_id)
            end, { font_size = 14, padding = 4 }),
        }
        for _, s in ipairs(t.subjects or {}) do
            subj_names[#subj_names + 1] = s.canonical_name
            local sid = s.id
            tag_buttons[#tag_buttons + 1] = self:_makeButton("涉及:" .. tostring(s.canonical_name), function()
                self_ref:openEntityDetail(sid)
            end, { font_size = 14, padding = 4 })
        end
        local claim_str = tostring(t.claim or "")
        if #subj_names > 0 then
            claim_str = claim_str .. "（涉及：" .. table.concat(subj_names, "、") .. "）"
        end

        local card_children = {
            self:_makeTextBox(head_str, card_w - 24, 15, true),
            VerticalSpan:new({ width = 4 }),
            self:_makeTextBox(claim_str, card_w - 24, 15, false),
        }
        if type(t.quote) == "string" and t.quote ~= "" then
            card_children[#card_children + 1] = VerticalSpan:new({ width = 4 })
            card_children[#card_children + 1] = self:_makeTextBox("「" .. t.quote .. "」", card_w - 24, 14, false)
        end
        card_children[#card_children + 1] = VerticalSpan:new({ width = 4 })
        card_children[#card_children + 1] = self:_buildWrappedButtonRows(tag_buttons, card_w - 24, 6)

        return FrameContainer:new({
            bordersize = 1,
            padding = 8,
            color = Blitbuffer.COLOR_BLACK,
            background = Blitbuffer.COLOR_WHITE,
            width = card_w,
            VerticalGroup:new(card_children),
        })
    end, body_budget, "page", 6)

    local footer = self:_buildPaginationFooter(cur_p, total_p)
    if footer then
        page_widgets[#page_widgets + 1] = footer
    end
    return VerticalGroup:new(page_widgets)
end

function DossierView:_buildEventsBody(body_budget)
    local self_ref = self
    local pos = self:_effectivePos()
    local list
    if self.search_query ~= "" and self.search_results then
        list = self.search_results.events or {}
    else
        local store = self:_getStore()
        list = store and store:listEvents(self.scope.id, pos) or {}
    end

    if #list == 0 then
        return VerticalGroup:new({
            VerticalSpan:new({ width = 24 }),
            self:_makeTextBox(T("当前阅读位置暂无已解锁的事件记录。"), self._sw - 64, 16, false),
        })
    end

    -- Group events by chapter_idx in chronological order and build foldable display entries
    local chapter_order = {}
    local grouped = {}
    for _, ev in ipairs(list) do
        local cidx = ev.chapter_idx or 0
        if not grouped[cidx] then
            grouped[cidx] = {}
            chapter_order[#chapter_order + 1] = cidx
        end
        grouped[cidx][#grouped[cidx] + 1] = ev
    end

    local display_entries = {}
    for _, cidx in ipairs(chapter_order) do
        local evs = grouped[cidx]
        local collapsed = (self._collapsed_chapters[cidx] == true)
        display_entries[#display_entries + 1] = {
            kind = "chapter_header",
            chapter_idx = cidx,
            count = #evs,
            collapsed = collapsed,
        }
        if not collapsed then
            for _, ev in ipairs(evs) do
                display_entries[#display_entries + 1] = {
                    kind = "event",
                    event = ev,
                }
            end
        end
    end

    local card_w = self._content_w
    local page_widgets, cur_p, total_p = self:_paginateByHeight(display_entries, function(item)
        if item.kind == "chapter_header" then
            local cidx = item.chapter_idx
            local marker = item.collapsed and "▶" or "▼"
            local state_hint = item.collapsed and "，已折叠" or ""
            local label = string.format("%s %s（%d 条事件%s）",
                marker, self:_chapterTitle(cidx), item.count, state_hint)
            return self:_makeButton(label, function()
                self_ref:toggleChapterFold(cidx)
            end, { font_size = 15, bold = true, width = card_w })
        end
        local ev = item.event
        local ev_children = {
            self:_makeTextBox("• " .. tostring(ev.summary or ""), card_w - 24, 15, false),
        }
        if type(ev.quote) == "string" and ev.quote ~= "" then
            ev_children[#ev_children + 1] = VerticalSpan:new({ width = 3 })
            ev_children[#ev_children + 1] = self:_makeTextBox("「" .. ev.quote .. "」", card_w - 24, 14, false)
        end
        if #(ev.participants or {}) > 0 then
            local p_btns = {}
            for _, p in ipairs(ev.participants) do
                local pid = p.id
                p_btns[#p_btns + 1] = self:_makeButton(tostring(p.canonical_name), function()
                    self_ref:openEntityDetail(pid)
                end, { font_size = 14, padding = 4 })
            end
            ev_children[#ev_children + 1] = VerticalSpan:new({ width = 4 })
            ev_children[#ev_children + 1] = self:_buildWrappedButtonRows(p_btns, card_w - 24, 6)
        end
        return FrameContainer:new({
            bordersize = 1,
            padding = 6,
            color = Blitbuffer.COLOR_BLACK,
            background = Blitbuffer.COLOR_WHITE,
            width = card_w,
            VerticalGroup:new(ev_children),
        })
    end, body_budget, "page", 5)

    local footer = self:_buildPaginationFooter(cur_p, total_p)
    if footer then
        page_widgets[#page_widgets + 1] = footer
    end
    return VerticalGroup:new(page_widgets)
end

function DossierView:_buildEntityDetailBody(body_budget)
    local self_ref = self
    local pos = self:_effectivePos()
    local store = self:_getStore()
    local detail = store and store:getEntityDetail(self.scope.id, self.detail_entity_id, pos) or nil
    local card_w = self._content_w

    if not detail then
        return VerticalGroup:new({
            VerticalSpan:new({ width = 16 }),
            self:_makeButton(T("← 返回列表"), function()
                self_ref:closeEntityDetail()
            end),
            VerticalSpan:new({ width = 16 }),
            self:_makeTextBox(T("该人物在当前阅读位置尚未出场。"), card_w, 16, false),
        })
    end

    local alias_txt = (#(detail.aliases or {}) > 0)
        and ("别名：" .. table.concat(detail.aliases, "、"))
        or "别名：无"
    local detail_hdr = VerticalGroup:new({
        HorizontalGroup:new({
            self:_makeButton(T("← 返回列表"), function()
                self_ref:closeEntityDetail()
            end, { font_size = 15 }),
            HorizontalSpan:new({ width = 12 }),
            self:_makeText(string.format("%s [%s]",
                tostring(detail.canonical_name or ""),
                status_label(detail.latest_status or detail.status)
            ), 18, true),
        }),
        VerticalSpan:new({ width = 4 }),
        self:_makeTextBox(alias_txt, card_w, 14, false),
    })

    local hdr_h = (type(detail_hdr.getSize) == "function") and (detail_hdr:getSize().h or 70) or 70
    local blocks_budget = math.max(140, (body_budget or 600) - hdr_h - 12)

    local function wrap_block(child)
        return FrameContainer:new({
            bordersize = 1,
            padding = 6,
            color = Blitbuffer.COLOR_BLACK,
            background = Blitbuffer.COLOR_WHITE,
            width = card_w,
            child,
        })
    end

    local blocks = {}

    -- Section 1: 已知身份（含历史演变）
    blocks[#blocks + 1] = wrap_block(VerticalGroup:new({
        HorizontalGroup:new({
            self:_makeText(T("【已知身份】"), 16, true),
            HorizontalSpan:new({ width = 12 }),
            self:_makeButton(
                self._expand_identities and T("收起历史") or T("展开历史"),
                function() self_ref:toggleIdentityHistory() end,
                { font_size = 13, padding = 4 }
            ),
        }),
        VerticalSpan:new({ width = 4 }),
        self:_makeTextBox(
            (detail.latest_identity ~= "" and detail.latest_identity or "暂无身份记录"),
            card_w - 20,
            15,
            false
        ),
    }))
    if self._expand_identities then
        for _, id_rec in ipairs(detail.identities or {}) do
            local line = string.format("• [%s] %s（%s）",
                self:_chapterTitle(id_rec.chapter_idx),
                tostring(id_rec.identity_text or ""),
                status_label(id_rec.status)
            )
            if type(id_rec.quote) == "string" and id_rec.quote ~= "" then
                line = line .. " —— 「" .. id_rec.quote .. "」"
            end
            blocks[#blocks + 1] = wrap_block(self:_makeTextBox(line, card_w - 20, 14, false))
        end
        for _, m in ipairs(detail.merges or {}) do
            local m_line = string.format("• [%s 身份归并] %s：%s",
                self:_chapterTitle(m.chapter_idx),
                tostring(m.from_name or ""),
                tostring(m.reason or "")
            )
            blocks[#blocks + 1] = wrap_block(self:_makeTextBox(m_line, card_w - 20, 14, false))
        end
    end

    -- Section 2: 已做过的事件（支持正序/倒序）
    local events = {}
    for _, ev in ipairs(detail.events or {}) do
        events[#events + 1] = ev
    end
    if self._events_desc then
        table.sort(events, function(a, b)
            if a.unlock_pos ~= b.unlock_pos then
                return a.unlock_pos > b.unlock_pos
            end
            return a.id > b.id
        end)
    end
    local sort_label = self._events_desc and "排序：倒序" or "排序：正序"
    blocks[#blocks + 1] = wrap_block(HorizontalGroup:new({
        self:_makeText(T("【已做过的事件】"), 16, true),
        HorizontalSpan:new({ width = 12 }),
        self:_makeButton(sort_label, function()
            self_ref:toggleDetailEventSort()
        end, { font_size = 13, padding = 4 }),
    }))
    if #events == 0 then
        blocks[#blocks + 1] = wrap_block(self:_makeTextBox(T("暂无相关事件"), card_w - 20, 14, false))
    else
        for _, ev in ipairs(events) do
            local item_children = {
                self:_makeTextBox(
                    string.format("• [%s] %s", self:_chapterTitle(ev.chapter_idx), tostring(ev.summary or "")),
                    card_w - 20,
                    14,
                    false
                ),
            }
            if #(ev.participants or {}) > 1 then
                local co_btns = {}
                for _, p in ipairs(ev.participants) do
                    if p.id ~= detail.id then
                        local pid = p.id
                        co_btns[#co_btns + 1] = self:_makeButton(tostring(p.canonical_name), function()
                            self_ref:openEntityDetail(pid)
                        end, { font_size = 13, padding = 3 })
                    end
                end
                if #co_btns > 0 then
                    item_children[#item_children + 1] = VerticalSpan:new({ width = 4 })
                    item_children[#item_children + 1] = self:_buildWrappedButtonRows(co_btns, card_w - 20, 6)
                end
            end
            blocks[#blocks + 1] = wrap_block(VerticalGroup:new(item_children))
        end
    end

    -- Section 3: 相关证词（区分本人陈述 / 他人提及）
    blocks[#blocks + 1] = wrap_block(VerticalGroup:new({
        self:_makeText(T("【相关证词】"), 16, true),
        VerticalSpan:new({ width = 4 }),
        self:_makeText(T("本人陈述"), 15, true),
    }))
    if #(detail.own_testimonies or {}) == 0 then
        blocks[#blocks + 1] = wrap_block(self:_makeTextBox(T("• 暂无本人陈述"), card_w - 20, 14, false))
    else
        for _, t in ipairs(detail.own_testimonies) do
            local line = string.format("• [%s] %s：%s",
                self:_chapterTitle(t.chapter_idx),
                tostring(t.topic ~= "" and t.topic or "陈述"),
                tostring(t.claim or "")
            )
            blocks[#blocks + 1] = wrap_block(self:_makeTextBox(line, card_w - 20, 14, false))
        end
    end

    blocks[#blocks + 1] = wrap_block(self:_makeText(T("他人提及"), 15, true))
    if #(detail.about_testimonies or {}) == 0 then
        blocks[#blocks + 1] = wrap_block(self:_makeTextBox(T("• 暂无他人提及"), card_w - 20, 14, false))
    else
        for _, t in ipairs(detail.about_testimonies) do
            local sp_id = t.speaker_entity_id
            local line = string.format("• [%s] %s 称（%s）：%s",
                self:_chapterTitle(t.chapter_idx),
                tostring(t.speaker_name or ""),
                tostring(t.topic ~= "" and t.topic or "证词"),
                tostring(t.claim or "")
            )
            blocks[#blocks + 1] = wrap_block(VerticalGroup:new({
                self:_makeTextBox(line, card_w - 20, 14, false),
                VerticalSpan:new({ width = 3 }),
                self:_makeButton("查看发言人：" .. tostring(t.speaker_name or ""), function()
                    self_ref:openEntityDetail(sp_id)
                end, { font_size = 13, padding = 3 }),
            }))
        end
    end

    local page_widgets, cur_dp, total_dp = self:_paginateByHeight(blocks, function(b)
        return b
    end, blocks_budget, "detail_page", 5)

    local out = {
        detail_hdr,
        VerticalSpan:new({ width = 8 }),
    }
    for _, w in ipairs(page_widgets) do
        out[#out + 1] = w
    end
    local footer = self:_buildPaginationFooter(cur_dp, total_dp)
    if footer then
        out[#out + 1] = footer
    end
    return VerticalGroup:new(out)
end

function DossierView:_buildBody(body_budget)
    if not self.scope then
        return self:_buildNoScopeBody()
    end
    if self.detail_entity_id ~= nil then
        return self:_buildEntityDetailBody(body_budget)
    end
    if self.active_tab == "testimonies" then
        return self:_buildTestimoniesBody(body_budget)
    elseif self.active_tab == "events" then
        return self:_buildEventsBody(body_budget)
    end
    return self:_buildEntitiesBody(body_budget)
end

function DossierView:_render()
    self._total_pages = 1
    self._total_detail_pages = 1
    local header = self:_buildHeader()
    local header_h = (type(header.getSize) == "function") and (header:getSize().h or 160) or 160
    local body_budget = math.max(200, self._sh - header_h - 96)

    local root = FrameContainer:new({
        width = self._sw,
        height = self._sh,
        padding = 14,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new({
            align = "left",
            header,
            VerticalSpan:new({ width = 8 }),
            self:_buildBody(body_budget),
        }),
    })
    self[1] = root
    UIManager:setDirty(self, "ui")
end

function DossierView:refreshFromStore()
    local store = self:_getStore()
    self:_refreshChapterMap()
    if self.pos_info == nil and store then
        self:_syncReaderPosition()
    end
    if self.plugin and type(self.plugin.getActiveTaskKind) == "function" then
        self._is_partial_running = (self.plugin:getActiveTaskKind() == "partial")
    end
    if self.scope and store then
        local still_exists = nil
        for _, s in ipairs(store:listScopes()) do
            if s.id == self.scope.id then
                still_exists = s
                break
            end
        end
        self.scope = still_exists
    end
    if self.search_query ~= "" and self.scope and store then
        self.search_results = store:search(self.scope.id, self:_effectivePos(), self.search_query)
    elseif not self.scope then
        self.search_results = nil
    end
    self:_render()
end

function DossierView:switchTab(tab)
    if tab ~= "entities" and tab ~= "testimonies" and tab ~= "events" then
        return
    end
    self.active_tab = tab
    self.detail_entity_id = nil
    self.page = 1
    self.detail_page = 1
    self:_render()
end

function DossierView:switchScope(scope)
    self:_syncReaderPosition()
    self.scope = scope
    self._pending_auto_partial_after_sync = false
    self.detail_entity_id = nil
    self.search_query = ""
    self.search_results = nil
    self.page = 1
    self.detail_page = 1
    self:_render()
end

function DossierView:openEntityDetail(entity_id)
    if not self.scope then
        return
    end
    self.detail_entity_id = tonumber(entity_id)
    self.detail_page = 1
    self:_render()
end

function DossierView:closeEntityDetail()
    self.detail_entity_id = nil
    self.detail_page = 1
    self:_render()
end

function DossierView:toggleChapterFold(chapter_idx)
    local c = tonumber(chapter_idx)
    if not c then
        return
    end
    self._collapsed_chapters[c] = not (self._collapsed_chapters[c] == true)
    self:_render()
end

function DossierView:toggleDetailEventSort()
    self._events_desc = not self._events_desc
    self.detail_page = 1
    self:_render()
end

function DossierView:toggleIdentityHistory()
    self._expand_identities = not self._expand_identities
    self.detail_page = 1
    self:_render()
end

function DossierView:nextPage()
    if self.detail_entity_id ~= nil then
        local max_p = self._total_detail_pages or 1
        if self.detail_page < max_p then
            self.detail_page = self.detail_page + 1
            self:_render()
        end
    else
        local max_p = self._total_pages or 1
        if self.page < max_p then
            self.page = self.page + 1
            self:_render()
        end
    end
end

function DossierView:prevPage()
    if self.detail_entity_id ~= nil then
        if self.detail_page > 1 then
            self.detail_page = self.detail_page - 1
            self:_render()
        end
    elseif self.page > 1 then
        self.page = self.page - 1
        self:_render()
    end
end

function DossierView:applySearch(query)
    local store = self:_getStore()
    if not self.scope or not store then
        return
    end
    local q = trim_str(query)
    self.search_query = q
    self.detail_entity_id = nil
    self.page = 1
    if q == "" then
        self.search_results = nil
    else
        self.search_results = store:search(self.scope.id, self:_effectivePos(), q)
    end
    self:_render()
end

function DossierView:clearSearch()
    self.search_query = ""
    self.search_results = nil
    self.page = 1
    self:_render()
end

function DossierView:minimizeToPin()
    local plugin = self.plugin
    local pin = self.pin or (plugin and plugin.pin)
    self:onClose()

    if not pin then
        return
    end
    local reopen = function()
        if pin.state == "ready" then
            pin:dismiss()
        end
        if plugin and type(plugin.openDossier) == "function" then
            plugin:openDossier()
        end
    end

    local task_kind = (plugin and type(plugin.getActiveTaskKind) == "function")
        and plugin:getActiveTaskKind()
        or nil
    local is_running = (task_kind == "sync" or task_kind == "partial")
    if is_running then
        local txt = (plugin and type(plugin._task_progress_text) == "string" and plugin._task_progress_text ~= "")
            and plugin._task_progress_text
            or ((task_kind == "sync") and "案卷整理中…" or "正在整理本章…")
        pin:updateState("running", txt, reopen)
    elseif plugin and plugin._pending_confirm then
        local txt = string.format("待补齐 %d 章", plugin._pending_confirm.count or 0)
        pin:updateState("pending_confirm", txt, function()
            plugin:confirmPendingSync()
        end)
    else
        pin:updateState("ready", "案卷手册", reopen)
    end
end

function DossierView:openSearchDialog()
    local store = self:_getStore()
    if not self.scope or not store then
        UIManager:show(InfoMessage:new({ text = T("请先开启案卷范围后再搜索。") }))
        return
    end
    local self_ref = self
    local dlg
    dlg = InputDialog:new({
        title = T("搜索当前案卷（绝不剧透未读内容）"),
        input = self.search_query or "",
        input_hint = T("输入人物、别名、身份或事件关键词"),
        buttons = {
            {
                {
                    text = T("取消"),
                    id = "close",
                    callback = function()
                        UIManager:close(dlg)
                    end,
                },
                {
                    text = T("清除"),
                    callback = function()
                        UIManager:close(dlg)
                        self_ref:clearSearch()
                    end,
                },
                {
                    text = T("搜索"),
                    is_enter_default = true,
                    callback = function()
                        local text = dlg:getInputText()
                        UIManager:close(dlg)
                        self_ref:applySearch(text)
                    end,
                },
            },
        },
    })
    UIManager:show(dlg)
    if type(dlg.onShowKeyboard) == "function" then
        pcall(dlg.onShowKeyboard, dlg)
    end
end

function DossierView:openScopeManager()
    local self_ref = self
    local store = self:_getStore()

    local pos = self:_effectivePos()
    local scopes = store and store:listScopes() or {}
    local menu
    local item_table = {}

    item_table[#item_table + 1] = {
        text = T("+ 新建案卷范围"),
        callback = function()
            if menu then UIManager:close(menu) end
            self_ref:openScopeCreator()
        end,
    }
    item_table[#item_table + 1] = {
        text = T("API 与同步设置"),
        callback = function()
            if menu then UIManager:close(menu) end
            self_ref:openConfigDialog()
        end,
    }

    for _, s in ipairs(scopes) do
        local stats = store:getScopeStats(s.id, pos)
        local active_mark = (self.scope and self.scope.id == s.id) and " [当前]" or ""
        local line = string.format("%s%s（%s｜已整理 %d/%d 章｜人物 %d）",
            tostring(s.label),
            active_mark,
            scope_range_text(s),
            stats.completed_chapters or 0,
            stats.total_chapters or 0,
            stats.entity_count or 0
        )
        local scope_item = s
        item_table[#item_table + 1] = {
            text = line,
            scope = scope_item,
            callback = function()
                if menu then UIManager:close(menu) end
                self_ref:_openScopeActionsDialog(scope_item)
            end,
        }
    end

    menu = Menu:new({
        title = T("存档管理（案卷范围）"),
        item_table = item_table,
        width = self._sw - 48,
        height = self._sh - 120,
        close_callback = function()
            UIManager:close(menu)
        end,
    })
    UIManager:show(menu)
end

function DossierView:_openScopeActionsDialog(scope_item)
    local self_ref = self
    local dlg
    dlg = ButtonDialog:new({
        title = string.format("%s（%s）", tostring(scope_item.label), scope_range_text(scope_item)),
        buttons = {
            {
                {
                    text = T("切换查看此案卷"),
                    callback = function()
                        UIManager:close(dlg)
                        self_ref:switchScope(scope_item)
                    end,
                },
            },
            {
                {
                    text = T("删除此存档"),
                    callback = function()
                        UIManager:close(dlg)
                        UIManager:show(ConfirmBox:new({
                            text = string.format("确定删除案卷「%s」及其所有已整理数据？", tostring(scope_item.label)),
                            ok_text = T("确认删除"),
                            cancel_text = T("取消"),
                            ok_callback = function()
                                if self_ref.plugin and type(self_ref.plugin.deleteScope) == "function" then
                                    local ok, err = self_ref.plugin:deleteScope(scope_item.id)
                                    if ok then
                                        self_ref:refreshFromStore()
                                    else
                                        UIManager:show(InfoMessage:new({
                                            text = "删除失败：" .. tostring(err),
                                        }))
                                    end
                                end
                            end,
                        }))
                    end,
                },
            },
            {
                {
                    text = T("取消"),
                    callback = function()
                        UIManager:close(dlg)
                    end,
                },
            },
        },
    })
    UIManager:show(dlg)
end

function DossierView:openScopeCreator()
    local self_ref = self
    local plugin = self.plugin
    if not plugin then
        return
    end
    local store = plugin:ensureStore()
    local chapters = store and store:getChapters() or {}
    if #chapters == 0 then
        local ins, ins_err = plugin:inspectBook()
        if not ins then
            UIManager:show(InfoMessage:new({
                text = "解析书籍目录失败：" .. tostring(ins_err),
            }))
            return
        end
        store = plugin:ensureStore()
        chapters = store and store:getChapters() or {}
    end
    self.store = store
    self:_refreshChapterMap()

    if #chapters == 0 then
        UIManager:show(InfoMessage:new({ text = T("未检测到可用章节目录。") }))
        return
    end

    local start_items = {}
    for _, ch in ipairs(chapters) do
        local c_rec = ch
        local cur_tag = (self.chapter_idx == c_rec.chapter_idx) and " [当前章]" or ""
        start_items[#start_items + 1] = {
            text = string.format("第 %d 章：%s%s", c_rec.chapter_idx, tostring(c_rec.title or ""), cur_tag),
            chapter_idx = c_rec.chapter_idx,
            callback = function()
                if self_ref._start_menu then
                    UIManager:close(self_ref._start_menu)
                    self_ref._start_menu = nil
                end
                self_ref:_openEndChapterPicker(chapters, c_rec)
            end,
        }
    end

    local start_menu
    start_menu = Menu:new({
        title = T("步骤 1/2：选择案卷起始章节"),
        item_table = start_items,
        width = self._sw - 48,
        height = self._sh - 120,
        close_callback = function()
            UIManager:close(start_menu)
        end,
    })
    self._start_menu = start_menu
    UIManager:show(start_menu)
end

function DossierView:_openEndChapterPicker(chapters, start_ch)
    local self_ref = self
    local end_items = {}

    end_items[#end_items + 1] = {
        text = T("直到全书末尾（推荐长篇小说）"),
        is_until_end = true,
        chapter_idx = nil,
        callback = function()
            if self_ref._end_menu then
                UIManager:close(self_ref._end_menu)
                self_ref._end_menu = nil
            end
            self_ref:_finishCreateScope(start_ch, nil)
        end,
    }

    for _, ch in ipairs(chapters) do
        if ch.chapter_idx >= start_ch.chapter_idx then
            local c_rec = ch
            end_items[#end_items + 1] = {
                text = string.format("第 %d 章：%s", c_rec.chapter_idx, tostring(c_rec.title or "")),
                chapter_idx = c_rec.chapter_idx,
                is_until_end = false,
                callback = function()
                    if self_ref._end_menu then
                        UIManager:close(self_ref._end_menu)
                        self_ref._end_menu = nil
                    end
                    self_ref:_finishCreateScope(start_ch, c_rec)
                end,
            }
        end
    end

    local end_menu
    end_menu = Menu:new({
        title = string.format("步骤 2/2：选择结束章节（自第 %d 章起）", start_ch.chapter_idx),
        item_table = end_items,
        width = self._sw - 48,
        height = self._sh - 120,
        close_callback = function()
            UIManager:close(end_menu)
        end,
    })
    self._end_menu = end_menu
    UIManager:show(end_menu)
end

function DossierView:_finishCreateScope(start_ch, end_ch)
    local label = trim_str(start_ch.title)
    if label == "" then
        label = string.format("第%d章", start_ch.chapter_idx)
    end
    local end_idx = end_ch and end_ch.chapter_idx or nil
    if end_ch and end_ch.chapter_idx > start_ch.chapter_idx then
        local end_title = trim_str(end_ch.title)
        if end_title ~= "" then
            label = label .. " – " .. end_title
        end
    end

    local new_scope, err_or_meta = self.plugin:createScope(label, start_ch.chapter_idx, end_idx)
    if not new_scope then
        UIManager:show(InfoMessage:new({
            text = "创建案卷范围失败：" .. tostring(err_or_meta),
        }))
        return
    end
    self:_syncReaderPosition()
    self:refreshFromStore()
    self:switchScope(new_scope)
end

function DossierView:openConfigDialog()
    local self_ref = self
    local plugin = self.plugin
    if not plugin then
        return
    end
    local cfg = plugin:getConfig()

    local function build_draft(fields)
        local max_ch = tonumber(fields[4])
        if max_ch == nil or max_ch < 0 then
            max_ch = cfg.auto_sync_max_chapters or 2
        else
            max_ch = math.floor(max_ch)
        end
        return {
            api_key = trim_str(fields[1]),
            base_url = trim_str(fields[2]),
            model = trim_str(fields[3]),
            auto_sync_max_chapters = max_ch,
        }
    end

    local dlg
    dlg = MultiInputDialog:new({
        title = T("案卷 API 与同步设置"),
        fields = {
            {
                text = cfg.api_key or "",
                hint = T("DeepSeek / OpenAI API Key"),
                description = T("API Key"),
            },
            {
                text = cfg.base_url or "https://api.deepseek.com/chat/completions",
                hint = "https://api.deepseek.com/chat/completions",
                description = T("Base URL"),
            },
            {
                text = cfg.model or "deepseek-chat",
                hint = "deepseek-chat",
                description = T("模型名称"),
            },
            {
                text = tostring(cfg.auto_sync_max_chapters or 2),
                hint = "2",
                input_type = "number",
                description = T("静默自动整理上限章数"),
            },
        },
        buttons = {
            {
                {
                    text = T("取消"),
                    id = "close",
                    callback = function()
                        UIManager:close(dlg)
                    end,
                },
                {
                    text = T("测试连接"),
                    callback = function()
                        local draft = build_draft(dlg:getFields())
                        UIManager:show(InfoMessage:new({
                            text = T("正在异步测试 API 连接…"),
                            timeout = 2,
                        }))
                        plugin:testApiConnection(draft, {
                            on_done = function()
                                UIManager:show(InfoMessage:new({
                                    text = T("API 连接与鉴权成功！"),
                                }))
                            end,
                            on_error = function(ev)
                                local msg = (ev and ev.message) or "未知错误"
                                UIManager:show(InfoMessage:new({
                                    text = "API 连接失败：" .. tostring(msg),
                                }))
                            end,
                        })
                    end,
                },
                {
                    text = T("保存"),
                    is_enter_default = true,
                    callback = function()
                        local draft = build_draft(dlg:getFields())
                        local ok, err = plugin:saveConfig(draft)
                        UIManager:close(dlg)
                        if ok then
                            UIManager:show(InfoMessage:new({
                                text = T("配置已保存。"),
                                timeout = 2,
                            }))
                            self_ref:_render()
                        else
                            UIManager:show(InfoMessage:new({
                                text = "保存失败：" .. tostring(err),
                            }))
                        end
                    end,
                },
            },
        },
    })
    UIManager:show(dlg)
    if type(dlg.onShowKeyboard) == "function" then
        pcall(dlg.onShowKeyboard, dlg)
    end
end

function DossierView:onSwipe(_, ges)
    if ges and ges.direction == "west" then
        self:nextPage()
        return true
    elseif ges and ges.direction == "east" then
        self:prevPage()
        return true
    end
    return false
end

function DossierView:onNextPage()
    self:nextPage()
    return true
end

function DossierView:onPrevPage()
    self:prevPage()
    return true
end

function DossierView:onClose()
    if self._closed then
        return true
    end
    self._closed = true
    if active_instance == self then
        active_instance = nil
    end
    UIManager:close(self)
    return true
end

function DossierView:paintTo(bb, x, y)
    if self[1] and type(self[1].paintTo) == "function" then
        self[1]:paintTo(bb, x or 0, y or 0)
    end
end

function DossierView:getSize()
    if self[1] and type(self[1].getSize) == "function" then
        return self[1]:getSize()
    end
    return { w = self._sw or 0, h = self._sh or 0 }
end

function DossierUI.getActiveInstance()
    return active_instance
end

function DossierUI.refreshActive(plugin)
    if active_instance and not active_instance._closed
        and (not plugin or active_instance.plugin == plugin)
    then
        active_instance:refreshFromStore()
    end
end

function DossierView:_tryStartAutoPartial()
    if self._closed or not self.scope or not self.plugin or not self.chapter_idx then
        return false
    end
    if type(self.plugin.startPartialAnalysis) ~= "function" then
        return false
    end
    local store = self:_getStore()
    if store then
        local up_to = self.chapter_idx - 1
        if self.scope.end_chapter_idx ~= nil then
            up_to = math.min(up_to, self.scope.end_chapter_idx)
        end
        if up_to >= self.scope.start_chapter_idx then
            local pending_before = store:getScopePendingCount(self.scope.id, up_to)
            if pending_before > 0 then
                return false
            end
        end
    end
    if not self.pos_info then
        self:_syncReaderPosition()
    end
    if not self.pos_info then
        return false
    end
    local view = self
    local started = self.plugin:startPartialAnalysis(
        self.scope,
        self.chapter_idx,
        self.pos_info,
        {
            on_done = function()
                if not view._closed and view._is_partial_running then
                    view._is_partial_running = false
                    view:refreshFromStore()
                end
            end,
            on_error = function()
                if not view._closed and view._is_partial_running then
                    view._is_partial_running = false
                    view:_render()
                end
            end,
        }
    )
    if started then
        self._is_partial_running = true
        self:_render()
    end
    return started
end

function DossierUI.show(params)
    params = params or {}
    local opts = params.opts or {}

    if active_instance then
        active_instance:onClose()
    end

    local view = DossierView:new({
        plugin = params.plugin,
        ui = params.ui,
        store = params.store,
        runner = params.runner,
        pin = params.pin,
        scope = params.scope,
        chapter_idx = params.chapter_idx,
        pos_info = params.pos_info,
        active_tab = opts.initial_tab or "entities",
        detail_entity_id = opts.initial_entity_id,
    })
    active_instance = view
    UIManager:show(view)
    if view.pin and view.pin.is_shown and type(view.pin.dismiss) == "function" then
        view.pin:dismiss()
    end

    if opts.open_scope_creator then
        view:openScopeCreator()
        return view
    end

    if opts.auto_partial ~= false
        and view.scope
        and view.plugin
        and view.chapter_idx
    then
        local store = view:_getStore()
        local up_to = view.chapter_idx - 1
        if view.scope.end_chapter_idx ~= nil then
            up_to = math.min(up_to, view.scope.end_chapter_idx)
        end
        local total_pending = 0
        if store and up_to >= view.scope.start_chapter_idx then
            total_pending = store:getScopePendingCount(view.scope.id, up_to)
        end

        if total_pending > 0 then
            view._pending_auto_partial_after_sync = true
            local cfg = (type(view.plugin.getConfig) == "function") and view.plugin:getConfig() or {}
            local max_auto = cfg.auto_sync_max_chapters or 2
            local online = (type(view.plugin.isOnline) ~= "function") or view.plugin:isOnline()
            local is_running = view.plugin.runner and view.plugin.runner:isRunning()
            if total_pending <= max_auto
                and online
                and not is_running
                and type(view.plugin.confirmPendingSync) == "function"
            then
                view.plugin:confirmPendingSync(true, view.scope, up_to)
            end
        elseif view.pos_info and type(view.plugin.startPartialAnalysis) == "function" then
            view:_tryStartAutoPartial()
        end
    end

    return view
end

function DossierUI.showLookup(params)
    params = params or {}
    local matches = params.matches or {}
    local query = trim_str(params.query)

    if #matches == 0 then
        local msg = query ~= ""
            and string.format("当前已读范围内未找到与「%s」相关的人物。", query)
            or T("当前已读范围内未找到相关人物。")
        UIManager:show(InfoMessage:new({ text = msg }))
        return
    end

    local function open_detail_for(ent)
        DossierUI.show({
            plugin = params.plugin,
            ui = params.plugin and params.plugin.ui or nil,
            store = params.store,
            runner = params.plugin and params.plugin.runner or nil,
            pin = params.plugin and params.plugin.pin or nil,
            scope = params.scope,
            chapter_idx = params.pos_info and params.pos_info.chapter_idx or nil,
            pos_info = params.pos_info,
            opts = {
                initial_entity_id = ent.id,
                auto_partial = false,
            },
        })
    end

    if #matches == 1 then
        open_detail_for(matches[1])
        return
    end

    local buttons = {}
    local max_show = math.min(#matches, 8)
    local dlg
    for i = 1, max_show do
        local ent = matches[i]
        local id_hint = (type(ent.latest_identity) == "string" and ent.latest_identity ~= "")
            and (" · " .. ent.latest_identity)
            or ""
        local label = string.format("%s [%s]%s",
            tostring(ent.canonical_name or ""),
            status_label(ent.latest_status or ent.status),
            id_hint
        )
        buttons[#buttons + 1] = {
            {
                text = label,
                callback = function()
                    UIManager:close(dlg)
                    open_detail_for(ent)
                end,
            },
        }
    end
    buttons[#buttons + 1] = {
        {
            text = T("取消"),
            callback = function()
                UIManager:close(dlg)
            end,
        },
    }

    dlg = ButtonDialog:new({
        title = string.format("查案卷：「%s」匹配到 %d 位人物", query, #matches),
        buttons = buttons,
    })
    UIManager:show(dlg)
end

return DossierUI
