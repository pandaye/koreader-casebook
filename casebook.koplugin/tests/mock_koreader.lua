-- Lightweight KOReader environment mock for unit testing (LuaJIT 2.1 / Lua 5.1 and Lua 5.4 compatible).

local M = {}

local unpack = table.unpack or unpack

-- ============================================================================
-- Class / inheritance helper mimicking KOReader's WidgetContainer:extend()
-- ============================================================================
local function make_class(base)
    local cls = {}
    cls.__index = cls
    if base then
        setmetatable(cls, { __index = base })
    end

    function cls:extend(props)
        local sub = props or {}
        sub.__index = sub
        setmetatable(sub, { __index = self })
        return sub
    end

    function cls:new(o)
        local obj = o or {}
        setmetatable(obj, self)
        if type(obj.init) == "function" then
            obj:init()
        end
        return obj
    end

    return cls
end

local WidgetContainer = make_class(nil)
function WidgetContainer:init() end
function WidgetContainer:paintTo() end
function WidgetContainer:getSize()
    return { w = 0, h = 0 }
end

local InputContainer = WidgetContainer:extend()
function InputContainer:init()
    self.ges_events = self.ges_events or {}
end

local FrameContainer = WidgetContainer:extend()
function FrameContainer:getSize()
    local pad = (self.padding or 0) * 2
    local border = (self.bordersize or 0) * 2
    local margin = (self.margin or 0) * 2
    local child = self[1]
    local cw, ch = 0, 0
    if child and type(child.getSize) == "function" then
        local sz = child:getSize()
        cw = sz.w or 0
        ch = sz.h or 0
    end
    return {
        w = self.width or (cw + pad + border + margin),
        h = self.height or (ch + pad + border + margin),
    }
end
function FrameContainer:paintTo(bb, x, y)
    if self[1] and type(self[1].paintTo) == "function" then
        self[1]:paintTo(bb, x, y)
    end
end

local CenterContainer = WidgetContainer:extend()
function CenterContainer:getSize()
    if self.dimen then
        return { w = self.dimen.w or 0, h = self.dimen.h or 0 }
    end
    if self[1] and type(self[1].getSize) == "function" then
        return self[1]:getSize()
    end
    return { w = 0, h = 0 }
end
function CenterContainer:paintTo(bb, x, y)
    if self[1] and type(self[1].paintTo) == "function" then
        self[1]:paintTo(bb, x, y)
    end
end

local VerticalGroup = WidgetContainer:extend()
function VerticalGroup:getSize()
    local max_w, total_h = 0, 0
    for i = 1, #self do
        local child = self[i]
        if child and type(child.getSize) == "function" then
            local sz = child:getSize()
            if (sz.w or 0) > max_w then
                max_w = sz.w or 0
            end
            total_h = total_h + (sz.h or 0)
        end
    end
    return { w = max_w, h = total_h }
end
function VerticalGroup:paintTo(bb, x, y)
    local cur_y = y or 0
    for i = 1, #self do
        local child = self[i]
        if child and type(child.paintTo) == "function" then
            child:paintTo(bb, x or 0, cur_y)
        end
        if child and type(child.getSize) == "function" then
            cur_y = cur_y + (child:getSize().h or 0)
        end
    end
end

local HorizontalGroup = WidgetContainer:extend()
function HorizontalGroup:getSize()
    local total_w, max_h = 0, 0
    for i = 1, #self do
        local child = self[i]
        if child and type(child.getSize) == "function" then
            local sz = child:getSize()
            total_w = total_w + (sz.w or 0)
            if (sz.h or 0) > max_h then
                max_h = sz.h or 0
            end
        end
    end
    return { w = total_w, h = max_h }
end
function HorizontalGroup:paintTo(bb, x, y)
    local cur_x = x or 0
    for i = 1, #self do
        local child = self[i]
        if child and type(child.paintTo) == "function" then
            child:paintTo(bb, cur_x, y or 0)
        end
        if child and type(child.getSize) == "function" then
            cur_x = cur_x + (child:getSize().w or 0)
        end
    end
end

local OverlapGroup = WidgetContainer:extend()
function OverlapGroup:getSize()
    if self.dimen then
        return { w = self.dimen.w or 0, h = self.dimen.h or 0 }
    end
    local max_w, max_h = 0, 0
    for i = 1, #self do
        local child = self[i]
        if child and type(child.getSize) == "function" then
            local sz = child:getSize()
            if (sz.w or 0) > max_w then max_w = sz.w or 0 end
            if (sz.h or 0) > max_h then max_h = sz.h or 0 end
        end
    end
    return { w = max_w, h = max_h }
end
function OverlapGroup:paintTo(bb, x, y)
    for i = 1, #self do
        local child = self[i]
        if child and type(child.paintTo) == "function" then
            child:paintTo(bb, x or 0, y or 0)
        end
    end
end

local VerticalSpan = WidgetContainer:extend()
function VerticalSpan:getSize()
    return { w = 0, h = self.width or 0 }
end

local HorizontalSpan = WidgetContainer:extend()
function HorizontalSpan:getSize()
    return { w = self.width or 0, h = 0 }
end

local LineWidget = WidgetContainer:extend()
function LineWidget:getSize()
    if self.dimen then
        return { w = self.dimen.w or 0, h = self.dimen.h or 1 }
    end
    return { w = 100, h = 1 }
end

local TextWidget = WidgetContainer:extend()
function TextWidget:setText(t)
    self.text = t or ""
end
function TextWidget:getSize()
    local len = type(self.text) == "string" and #self.text or 0
    return {
        w = math.max(40, len * 8),
        h = 28,
    }
end

local TextBoxWidget = WidgetContainer:extend()
function TextBoxWidget:setText(t)
    self.text = t or ""
end
function TextBoxWidget:getSize()
    local w = self.width or 400
    local len = type(self.text) == "string" and #self.text or 0
    local lines = math.max(1, math.ceil((len * 10) / math.max(80, w)))
    return {
        w = w,
        h = lines * 28,
    }
end

local Button = InputContainer:extend()
function Button:init()
    self.ges_events = self.ges_events or {}
    if self.background == nil then
        self.background = 0xFF
    end
    -- Match real KOReader Button:init() ignoring passed fgcolor and initializing label_widget to black
    self.label_widget = TextWidget:new({
        text = self.text or "",
        fgcolor = 0x00,
    })
end
function Button:getSize()
    local len = type(self.text) == "string" and #self.text or 0
    local pad = (self.padding or 4) * 2
    return {
        w = self.width or math.max(60, len * 10 + pad),
        h = 36 + pad,
    }
end
function Button:onTapSelect()
    if self.enabled ~= false and type(self.callback) == "function" then
        self.callback()
        return true
    end
    return false
end

local ButtonTable = WidgetContainer:extend()
function ButtonTable:getSize()
    local rows = type(self.buttons) == "table" and #self.buttons or 1
    return { w = self.width or 400, h = rows * 44 }
end

-- ============================================================================
-- Geometry / Font / Blitbuffer / Size / Screen / Device
-- ============================================================================
local Geom = {}
Geom.__index = Geom
function Geom:new(o)
    o = o or {}
    return setmetatable({
        x = o.x or 0,
        y = o.y or 0,
        w = o.w or 0,
        h = o.h or 0,
    }, Geom)
end

local GestureRange = {}
function GestureRange:new(o)
    return o or {}
end

local Font = {
    getFace = function(_, name, size)
        return { name = name or "cfont", size = size or 16 }
    end,
}

local Blitbuffer = {
    COLOR_WHITE = 0xFF,
    COLOR_BLACK = 0x00,
    COLOR_GRAY = 0x88,
    COLOR_DARK_GRAY = 0x44,
    COLOR_LIGHT_GRAY = 0xCC,
}

local Size = {
    border = { thin = 1, default = 2 },
    padding = { tiny = 4, small = 6, default = 10, large = 16 },
    radius = { default = 6, button = 4 },
}

local Screen = {
    _w = 1264,
    _h = 1680,
    getWidth = function(self) return self._w end,
    getHeight = function(self) return self._h end,
    scaleBySize = function(_, n) return n end,
}

local Device = {
    screen = Screen,
    isTouchDevice = function() return true end,
    hasKeys = function() return true end,
}

-- ============================================================================
-- UIManager with manually advanceable scheduleIn timer queue
-- ============================================================================
local UIManager = {
    _now = 0,
    _seq = 0,
    _timers = {},
    _shown = {},
    _dirty = {},
}

function UIManager:reset()
    self._now = 0
    self._seq = 0
    self._timers = {}
    self._shown = {}
    self._dirty = {}
end

function UIManager:scheduleIn(delay, fn)
    local d = tonumber(delay) or 0
    if d < 0 then d = 0 end
    self._seq = self._seq + 1
    self._timers[#self._timers + 1] = {
        fire_at = self._now + d,
        seq = self._seq,
        fn = fn,
        cancelled = false,
    }
    return fn
end

function UIManager:nextTick(fn)
    return self:scheduleIn(0, fn)
end

function UIManager:unschedule(fn)
    if not fn then return end
    for i = #self._timers, 1, -1 do
        if self._timers[i].fn == fn then
            self._timers[i].cancelled = true
            table.remove(self._timers, i)
        end
    end
end

function UIManager:advanceTime(seconds)
    local target = self._now + (tonumber(seconds) or 0)
    while true do
        local best_idx = nil
        local best_item = nil
        for i, item in ipairs(self._timers) do
            if not item.cancelled and item.fire_at <= target + 1e-9 then
                if best_item == nil
                    or item.fire_at < best_item.fire_at
                    or (item.fire_at == best_item.fire_at and item.seq < best_item.seq)
                then
                    best_idx = i
                    best_item = item
                end
            end
        end
        if not best_idx then
            break
        end
        table.remove(self._timers, best_idx)
        if best_item.fire_at > self._now then
            self._now = best_item.fire_at
        end
        best_item.fn()
    end
    if target > self._now then
        self._now = target
    end
end

function UIManager:pendingTimerCount()
    return #self._timers
end

function UIManager:show(widget)
    for _, w in ipairs(self._shown) do
        if w == widget then
            return
        end
    end
    self._shown[#self._shown + 1] = widget
    if type(widget.onShow) == "function" then
        widget:onShow()
    end
end

function UIManager:close(widget)
    for i = #self._shown, 1, -1 do
        if self._shown[i] == widget then
            table.remove(self._shown, i)
            if type(widget.onCloseWidget) == "function" then
                widget:onCloseWidget()
            end
        end
    end
end

function UIManager:isShown(widget)
    for _, w in ipairs(self._shown) do
        if w == widget then
            return true
        end
    end
    return false
end

function UIManager:setDirty(widget, mode)
    self._dirty[#self._dirty + 1] = { widget = widget, mode = mode }
end

-- ============================================================================
-- InfoMessage / ConfirmBox
-- ============================================================================
local InfoMessage = WidgetContainer:extend()
InfoMessage._history = {}
function InfoMessage:new(o)
    local obj = WidgetContainer.new(self, o)
    InfoMessage._history[#InfoMessage._history + 1] = obj
    return obj
end
function InfoMessage.resetHistory()
    InfoMessage._history = {}
end

local ConfirmBox = WidgetContainer:extend()
ConfirmBox._history = {}
function ConfirmBox:new(o)
    local obj = WidgetContainer.new(self, o)
    ConfirmBox._history[#ConfirmBox._history + 1] = obj
    return obj
end
function ConfirmBox.resetHistory()
    ConfirmBox._history = {}
end

local ButtonDialog = WidgetContainer:extend()
ButtonDialog._history = {}
function ButtonDialog:new(o)
    local obj = WidgetContainer.new(self, o)
    ButtonDialog._history[#ButtonDialog._history + 1] = obj
    return obj
end
function ButtonDialog.resetHistory()
    ButtonDialog._history = {}
end

local InputDialog = WidgetContainer:extend()
InputDialog._history = {}
function InputDialog:new(o)
    local obj = WidgetContainer.new(self, o)
    InputDialog._history[#InputDialog._history + 1] = obj
    return obj
end
function InputDialog:getInputText()
    return self.input or ""
end
function InputDialog:onShowKeyboard()
    self._keyboard_shown = true
end
function InputDialog.resetHistory()
    InputDialog._history = {}
end

local MultiInputDialog = WidgetContainer:extend()
MultiInputDialog._history = {}
function MultiInputDialog:new(o)
    local obj = WidgetContainer.new(self, o)
    MultiInputDialog._history[#MultiInputDialog._history + 1] = obj
    return obj
end
function MultiInputDialog:getFields()
    local vals = {}
    for i, f in ipairs(self.fields or {}) do
        vals[i] = f.text or ""
    end
    return vals
end
function MultiInputDialog:onShowKeyboard()
    self._keyboard_shown = true
end
function MultiInputDialog.resetHistory()
    MultiInputDialog._history = {}
end

local Menu = WidgetContainer:extend()
Menu._history = {}
function Menu:new(o)
    local obj = WidgetContainer.new(self, o)
    Menu._history[#Menu._history + 1] = obj
    return obj
end
function Menu:switchItemTable(title, item_table)
    if title then
        self.title = title
    end
    self.item_table = item_table
end
function Menu:onMenuSelect(item)
    if item and type(item.callback) == "function" then
        item.callback()
        return true
    end
    return false
end
function Menu.resetHistory()
    Menu._history = {}
end

-- ============================================================================
-- NetworkMgr / DocSettings / DataStorage / Dispatcher
-- ============================================================================
local NetworkMgr = {
    _connected = true,
    wifi_prompt_count = 0,
}

function NetworkMgr:reset()
    self._connected = true
    self.wifi_prompt_count = 0
end

function NetworkMgr:setConnected(v)
    self._connected = (v == true)
end

function NetworkMgr:isConnected()
    return self._connected
end

function NetworkMgr:isWifiOn()
    return self._connected
end

function NetworkMgr:turnOnWifiAndWaitForConnection()
    self.wifi_prompt_count = self.wifi_prompt_count + 1
    return self._connected
end

function NetworkMgr:promptWifiOn()
    self.wifi_prompt_count = self.wifi_prompt_count + 1
end

function NetworkMgr:beforeWifiAction()
    self.wifi_prompt_count = self.wifi_prompt_count + 1
end

local DocSettings = {
    _sidecar_map = {},
}

function DocSettings:reset()
    self._sidecar_map = {}
end

function DocSettings:setSidecarDir(file, dir)
    self._sidecar_map[file] = dir
end

function DocSettings:getSidecarDir(file)
    if self._sidecar_map[file] then
        return self._sidecar_map[file]
    end
    return tostring(file) .. ".sdr"
end

local DataStorage = {
    _settings_dir = "/tmp",
}
function DataStorage:getSettingsDir()
    return self._settings_dir
end
function DataStorage:setSettingsDir(dir)
    self._settings_dir = dir
end

local Dispatcher = {
    actions = {},
}
function Dispatcher:reset()
    self.actions = {}
end
function Dispatcher:registerAction(name, def)
    self.actions[name] = def
end

-- ============================================================================
-- ffiutil mock (chunked non-blocking pipe simulation + SIGTERM tracking)
-- ============================================================================
local ffiutil = {
    _is_mock = true,
    _next_pid = 1000,
    _next_fd = 100,
    _procs = {},
    _fds = {},
    _spawned = {},
    _terminated = {},
    _killed = {},
    _script_queue = {},
}

local ffi_mock = {
    _cdefs = {},
    C = {},
}

function ffi_mock.reset()
    ffi_mock._cdefs = {}
    ffi_mock.C = {
        -- Simulate KOReader's preloaded ffi/posix_h.lua already declaring kill()
        kill = function(pid, sig)
            local proc = ffiutil._procs[pid]
            local sig_name = (sig == 15) and "SIGTERM" or ((sig == 9) and "SIGKILL" or ("SIG" .. tostring(sig)))
            ffiutil._terminated[#ffiutil._terminated + 1] = {
                pid = pid,
                signal = sig_name,
                sig = sig,
            }
            if proc then
                if sig == 9 or not proc.ignore_sigterm then
                    proc.terminated = true
                    proc.done = true
                end
            end
            return 0
        end,
    }
end

function ffi_mock.cdef(decl)
    -- Simulate signature conflict if a multi-symbol or kill re-declaration is attempted
    if type(decl) == "string" and decl:find("kill%s*%(") then
        error("redeclaration of 'kill' conflicts with posix_h.lua")
    end
    ffi_mock._cdefs[#ffi_mock._cdefs + 1] = decl
    if type(decl) == "string" then
        for sym in decl:gmatch("([%a_][%w_]*)%s*%(") do
            if not ffi_mock.C[sym] then
                ffi_mock.C[sym] = function() return 0 end
            end
        end
    end
end

function ffiutil.reset()
    ffiutil._next_pid = 1000
    ffiutil._next_fd = 100
    ffiutil._procs = {}
    ffiutil._fds = {}
    ffiutil._spawned = {}
    ffiutil._terminated = {}
    ffiutil._killed = {}
    ffiutil._script_queue = {}
    ffi_mock.reset()
end

function ffiutil.enqueueSubProcessScript(script)
    ffiutil._script_queue[#ffiutil._script_queue + 1] = script
end

function ffiutil.runInSubProcess(child_fn, with_pipe)
    ffiutil._next_pid = ffiutil._next_pid + 1
    local pid = ffiutil._next_pid
    local fd = nil
    local write_fd = nil
    if with_pipe then
        ffiutil._next_fd = ffiutil._next_fd + 1
        fd = ffiutil._next_fd
        write_fd = fd
    end

    local script = table.remove(ffiutil._script_queue, 1) or { chunks = {}, stay_open = false }
    local chunks_copy = {}
    if script.chunks then
        for i, c in ipairs(script.chunks) do
            chunks_copy[i] = c
        end
    end

    local proc = {
        pid = pid,
        fd = fd,
        exe = nil,
        args = nil,
        chunks = chunks_copy,
        chunk_idx = 0,
        done = false,
        terminated = false,
        reaped = false,
        stay_open = script.stay_open == true,
        ignore_sigterm = script.ignore_sigterm == true,
        exit_polls_left = script.exit_polls_left or 0,
        on_spawn = script.on_spawn,
    }
    ffiutil._procs[pid] = proc
    if fd then
        ffiutil._fds[fd] = proc
    end

    if type(child_fn) == "function" then
        child_fn(pid, write_fd)
    end

    ffiutil._spawned[#ffiutil._spawned + 1] = {
        pid = pid,
        exe = proc.exe,
        args = proc.args,
    }
    if type(proc.on_spawn) == "function" then
        proc.on_spawn(proc)
    end

    return pid, fd
end

function ffiutil._mock_exec(write_fd, exe, args)
    local proc = ffiutil._fds[write_fd]
    if proc then
        proc.exe = exe
        proc.args = args
    end
end

-- Returns (chunk_or_nil, eof_boolean)
function ffiutil.readNonBlocking(fd)
    local proc = ffiutil._fds[fd]
    if not proc then
        return nil, true
    end
    if proc.terminated then
        return nil, true
    end
    if proc.chunk_idx < #proc.chunks then
        proc.chunk_idx = proc.chunk_idx + 1
        local data = proc.chunks[proc.chunk_idx]
        if data == "" then
            -- Empty string simulates EAGAIN (no bytes ready on this poll tick)
            return nil, false
        end
        return data, false
    end
    if proc.stay_open then
        return nil, false
    end
    proc.done = true
    return nil, true
end

function ffiutil.closeFD(fd)
    local proc = ffiutil._fds[fd]
    if proc then
        proc.fd_closed = true
    end
    ffiutil._fds[fd] = nil
end

function ffiutil.isSubProcessDone(pid)
    local proc = ffiutil._procs[pid]
    if not proc then
        return true
    end
    local ready = proc.terminated or proc.done or (not proc.stay_open and proc.chunk_idx >= #proc.chunks)
    if not ready then
        return false
    end
    if proc.exit_polls_left > 0 then
        proc.exit_polls_left = proc.exit_polls_left - 1
        return false
    end
    proc.reaped = true
    return true
end

-- Real KOReader ffiutil.terminateSubProcess(pid) sends SIGKILL (9)
function ffiutil.terminateSubProcess(pid)
    local proc = ffiutil._procs[pid]
    if proc then
        proc.terminated = true
        proc.done = true
    end
    local entry = {
        pid = pid,
        signal = "SIGKILL",
        sig = 9,
    }
    ffiutil._terminated[#ffiutil._terminated + 1] = entry
    ffiutil._killed[#ffiutil._killed + 1] = entry
    return true
end

function ffiutil.allReaped()
    for _, proc in pairs(ffiutil._procs) do
        if not proc.reaped then
            return false, proc.pid
        end
    end
    return true
end

-- ============================================================================
-- Install into package.preload so require(...) finds KOReader modules
-- ============================================================================
function M.install(opts)
    opts = opts or {}
    UIManager:reset()
    InfoMessage.resetHistory()
    ConfirmBox.resetHistory()
    ButtonDialog.resetHistory()
    InputDialog.resetHistory()
    MultiInputDialog.resetHistory()
    Menu.resetHistory()
    NetworkMgr:reset()
    DocSettings:reset()
    Dispatcher:reset()
    ffiutil.reset()

    if opts.settings_dir then
        DataStorage:setSettingsDir(opts.settings_dir)
    end

    local modules = {
        ["ui/uimanager"] = UIManager,
        ["ui/widget/container/widgetcontainer"] = WidgetContainer,
        ["ui/widget/container/inputcontainer"] = InputContainer,
        ["ui/widget/container/framecontainer"] = FrameContainer,
        ["ui/widget/container/centercontainer"] = CenterContainer,
        ["ui/widget/verticalgroup"] = VerticalGroup,
        ["ui/widget/horizontalgroup"] = HorizontalGroup,
        ["ui/widget/overlapgroup"] = OverlapGroup,
        ["ui/widget/verticalspan"] = VerticalSpan,
        ["ui/widget/horizontalspan"] = HorizontalSpan,
        ["ui/widget/linewidget"] = LineWidget,
        ["ui/widget/textwidget"] = TextWidget,
        ["ui/widget/textboxwidget"] = TextBoxWidget,
        ["ui/widget/button"] = Button,
        ["ui/widget/buttontable"] = ButtonTable,
        ["ui/widget/buttondialog"] = ButtonDialog,
        ["ui/widget/inputdialog"] = InputDialog,
        ["ui/widget/multiinputdialog"] = MultiInputDialog,
        ["ui/widget/menu"] = Menu,
        ["ui/widget/infomessage"] = InfoMessage,
        ["ui/widget/confirmbox"] = ConfirmBox,
        ["ui/font"] = Font,
        ["ffi/blitbuffer"] = Blitbuffer,
        ["ui/geometry"] = Geom,
        ["ui/gesturerange"] = GestureRange,
        ["ui/size"] = Size,
        ["ui/screen"] = Screen,
        ["device"] = Device,
        ["ui/network/manager"] = NetworkMgr,
        ["docsettings"] = DocSettings,
        ["datastorage"] = DataStorage,
        ["dispatcher"] = Dispatcher,
        ["ffi/util"] = ffiutil,
        ["ffi"] = ffi_mock,
        ["gettext"] = function(s) return s end,
    }

    for name, mod in pairs(modules) do
        package.loaded[name] = nil
        package.preload[name] = function()
            return mod
        end
    end

    return M
end

function M.buildMockUI(opts)
    opts = opts or {}
    local pages_map = opts.pages or {}
    local page_texts = opts.page_texts or {}
    local chapter_texts = opts.chapter_texts or {}
    local toc_entries = opts.toc or {}
    local lazy_toc = opts.lazy_toc == true
    local current_page = opts.initial_page or 1
    local total_pages = opts.total_pages or 100
    local nil_after_last = opts.nil_next_xp_on_last_page ~= false

    local initial_toc = lazy_toc and {} or toc_entries

    local ui
    ui = {
        _main_menu_items = {},
        _highlight_handlers = {},
        document = {
            file = opts.file or "/tmp/book.epub",
            info = { title = opts.title or "测试书籍" },
            getPageCount = function()
                return total_pages
            end,
            getPageXPointer = function(_, pageno)
                if nil_after_last and pageno > total_pages then
                    return nil
                end
                return string.format("xp_page_%d", pageno)
            end,
            getEndXPointer = opts.end_xpointer ~= false and function()
                return opts.end_xpointer or "xp_end"
            end or nil,
            getTextFromPositions = opts.text_from_positions and function(doc, pos0, pos1, do_not_draw_selection)
                doc._last_get_text_from_positions_args = {
                    pos0 = pos0,
                    pos1 = pos1,
                    do_not_draw_selection = do_not_draw_selection,
                }
                assert(do_not_draw_selection == true, "getTextFromPositions must pass do_not_draw_selection = true")
                if type(opts.text_from_positions) == "function" then
                    return opts.text_from_positions(pos0, pos1, do_not_draw_selection, ui.rolling.current_page)
                end
                return opts.text_from_positions
            end or nil,
            getTextFromXPointers = function(_, xp1, xp2)
                local key = tostring(xp1) .. ".." .. tostring(xp2)
                if page_texts[key] ~= nil then
                    return page_texts[key]
                end
                if chapter_texts[key] ~= nil then
                    return chapter_texts[key]
                end
                return page_texts[xp1] or ""
            end,
        },
        -- Real KOReader EPUB uses ReaderRolling (self.ui.rolling without paging or rolling:getCurrentPage)
        rolling = {
            current_page = current_page,
        },
        getCurrentPage = (not opts.no_ui_get_current_page) and function(self)
            return self.rolling.current_page
        end or nil,
        toc = {
            toc = initial_toc,
            fill_called = 0,
            fillToc = function(self)
                self.fill_called = self.fill_called + 1
                self.toc = toc_entries
            end,
            getTocIndexByPage = function(self, pageno)
                if pages_map[pageno] then
                    return pages_map[pageno]
                end
                local best = nil
                for i, entry in ipairs(self.toc) do
                    if entry.page <= pageno then
                        best = entry.chapter_idx or entry.index or i
                    end
                end
                return best
            end,
            getTocTitleByPage = function(self, pageno)
                local list = self.toc
                local best = nil
                for _, entry in ipairs(list) do
                    if entry.page <= pageno then
                        best = entry.title
                    end
                end
                return best or ""
            end,
        },
        menu = {
            registerToMainMenu = function(_, widget)
                if type(widget.addToMainMenu) == "function" then
                    widget:addToMainMenu(ui._main_menu_items)
                end
            end,
        },
        highlight = {
            addToHighlightDialog = function(_, id, fn)
                ui._highlight_handlers[id] = fn
            end,
        },
    }

    function ui:setPage(pageno)
        self.rolling.current_page = pageno
    end

    return ui
end

M.ffi = ffi_mock

M.UIManager = UIManager
M.WidgetContainer = WidgetContainer
M.InputContainer = InputContainer
M.FrameContainer = FrameContainer
M.CenterContainer = CenterContainer
M.VerticalGroup = VerticalGroup
M.HorizontalGroup = HorizontalGroup
M.OverlapGroup = OverlapGroup
M.VerticalSpan = VerticalSpan
M.HorizontalSpan = HorizontalSpan
M.LineWidget = LineWidget
M.TextWidget = TextWidget
M.TextBoxWidget = TextBoxWidget
M.Button = Button
M.ButtonTable = ButtonTable
M.ButtonDialog = ButtonDialog
M.InputDialog = InputDialog
M.MultiInputDialog = MultiInputDialog
M.Menu = Menu
M.InfoMessage = InfoMessage
M.ConfirmBox = ConfirmBox
M.Font = Font
M.Blitbuffer = Blitbuffer
M.Geom = Geom
M.GestureRange = GestureRange
M.Size = Size
M.Screen = Screen
M.Device = Device
M.NetworkMgr = NetworkMgr
M.DocSettings = DocSettings
M.DataStorage = DataStorage
M.Dispatcher = Dispatcher
M.ffiutil = ffiutil

return M