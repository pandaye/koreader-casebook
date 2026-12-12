local ok, gettext = pcall(require, "gettext")
local _ = (ok and type(gettext) == "function") and gettext or function(s) return s end

return {
    name = "casebook",
    fullname = _("案卷手册"),
    description = _("零剧透中文推理与群像小说案卷手册"),
    version = "0.1.0",
}
