-- Non-modal corner Pin badge for casebook.koplugin.
-- Supports 4 states: "running", "pending_confirm", "ready", "paused".
-- Compatible with both LuaJIT 2.1 (Lua 5.1) and Lua 5.4.

local ok_bb, Blitbuffer = pcall(require, "ffi/blitbuffer")
if not ok_bb then
    Blitbuffer = require("ui/blitbuffer")
end
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")

local VALID_STATES = {
    running = true,
    pending_confirm = true,
    ready = true,
    paused = true,
}

local STATE_DEFAULT_TEXT = {
    running = "案卷整理中…",
    pending_confirm = "待补齐",
    ready = "案卷就绪",
    paused = "案卷暂停",
}

local STATE_BORDER = {
    running = 1,
    pending_confirm = 2,
    ready = 1,
    paused = 2,
}

local PinWidget = InputContainer:extend({
    modal = false,
    is_shown = false,
    state = "ready",
    text = "",
    on_tap = nil,
})

function PinWidget.new(self_or_opts, maybe_opts)
    local opts = (self_or_opts == PinWidget) and (maybe_opts or {}) or (self_or_opts or {})
    local o = InputContainer.new(PinWidget, {
        modal = false,
        is_shown = false,
        state = opts.state or "ready",
        text = opts.text or "",
        on_tap = opts.on_tap,
        margin_top = opts.margin_top or 18,
        margin_right = opts.margin_right or 24,
        _auto_dismiss_fn = nil,
    })
    o:_buildContent()
    return o
end

function PinWidget:_buildContent()
    local display_text = (type(self.text) == "string" and self.text ~= "")
        and self.text
        or (STATE_DEFAULT_TEXT[self.state] or "")

    self._label = TextWidget:new({
        text = display_text,
        face = Font:getFace("smallinfofont", 15),
        fgcolor = Blitbuffer.COLOR_BLACK,
    })

    local border = STATE_BORDER[self.state] or (Size.border and Size.border.thin or 1)
    local pad = (Size.padding and Size.padding.small) or 6
    local radius = (Size.radius and Size.radius.default) or 6
    local bg = (self.state == "pending_confirm")
        and (Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_WHITE)
        or Blitbuffer.COLOR_WHITE

    self._frame = FrameContainer:new({
        bordersize = border,
        radius = radius,
        padding = pad,
        color = Blitbuffer.COLOR_BLACK,
        background = bg,
        self._label,
    })
    self[1] = self._frame
    self:_recomputeDimen()

    local self_ref = self
    self.ges_events = {
        TapPin = {
            GestureRange:new({
                ges = "tap",
                range = function()
                    return self_ref.dimen
                end,
            }),
        },
    }
end

function PinWidget:_recomputeDimen()
    local sz = self._frame and self._frame:getSize() or { w = 120, h = 36 }
    local screen = Device.screen
    local sw = (screen and screen.getWidth) and screen:getWidth() or 1264
    local w = sz.w or 120
    local h = sz.h or 36
    local x = math.max(8, sw - w - (self.margin_right or 24))
    local y = self.margin_top or 18
    self.dimen = Geom:new({
        x = x,
        y = y,
        w = w,
        h = h,
    })
end

function PinWidget:paintTo(bb, x, y)
    self:_recomputeDimen()
    if self._frame and type(self._frame.paintTo) == "function" then
        self._frame:paintTo(bb, self.dimen.x, self.dimen.y)
    end
end

function PinWidget:getSize()
    if self._frame and type(self._frame.getSize) == "function" then
        return self._frame:getSize()
    end
    return { w = 0, h = 0 }
end

function PinWidget:_cancelAutoDismiss()
    if self._auto_dismiss_fn then
        UIManager:unschedule(self._auto_dismiss_fn)
        self._auto_dismiss_fn = nil
    end
end

function PinWidget:updateState(state, text, on_tap, opts)
    assert(VALID_STATES[state], "invalid PinWidget state: " .. tostring(state))
    self:_cancelAutoDismiss()

    self.state = state
    self.text = text or STATE_DEFAULT_TEXT[state] or ""
    self.on_tap = on_tap
    self.modal = false

    self:_buildContent()

    if not self.is_shown then
        self.is_shown = true
        UIManager:show(self)
    else
        UIManager:setDirty(self, "ui")
    end

    if state == "ready" and opts and opts.auto_dismiss then
        local delay = tonumber(opts.auto_dismiss_delay) or 2
        local self_ref = self
        self._auto_dismiss_fn = function()
            self_ref._auto_dismiss_fn = nil
            self_ref:dismiss()
        end
        UIManager:scheduleIn(delay, self._auto_dismiss_fn)
    end
end

function PinWidget:dismiss()
    self:_cancelAutoDismiss()
    if self.is_shown then
        self.is_shown = false
        UIManager:close(self)
    end
end

function PinWidget:onTapPin()
    if type(self.on_tap) == "function" then
        self.on_tap(self)
        return true
    end
    return false
end

return PinWidget