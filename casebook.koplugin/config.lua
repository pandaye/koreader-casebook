-- Configuration manager for casebook.koplugin (<settings_dir>/casebook.json).
-- Compatible with both LuaJIT 2.1 (Lua 5.1) and Lua 5.4.

local M = {}

M.DEFAULTS = {
    api_key = "",
    base_url = "https://api.deepseek.com/chat/completions",
    model = "deepseek-chat",
    auto_sync_max_chapters = 2,
}

local function codepoint_to_utf8(cp)
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(
            0xC0 + math.floor(cp / 0x40),
            0x80 + (cp % 0x40)
        )
    elseif cp < 0x10000 then
        return string.char(
            0xE0 + math.floor(cp / 0x1000),
            0x80 + (math.floor(cp / 0x40) % 0x40),
            0x80 + (cp % 0x40)
        )
    else
        return string.char(
            0xF0 + math.floor(cp / 0x40000),
            0x80 + (math.floor(cp / 0x1000) % 0x40),
            0x80 + (math.floor(cp / 0x40) % 0x40),
            0x80 + (cp % 0x40)
        )
    end
end

local function json_escape_str(s)
    local out = { '"' }
    for i = 1, #s do
        local b = s:byte(i)
        if b == 34 then
            out[#out + 1] = '\\"'
        elseif b == 92 then
            out[#out + 1] = '\\\\'
        elseif b == 8 then
            out[#out + 1] = '\\b'
        elseif b == 12 then
            out[#out + 1] = '\\f'
        elseif b == 10 then
            out[#out + 1] = '\\n'
        elseif b == 13 then
            out[#out + 1] = '\\r'
        elseif b == 9 then
            out[#out + 1] = '\\t'
        elseif b < 32 then
            out[#out + 1] = string.format("\\u%04x", b)
        else
            out[#out + 1] = string.char(b)
        end
    end
    out[#out + 1] = '"'
    return table.concat(out)
end

local function is_array(t)
    local max_idx = 0
    local count = 0
    for k, _ in pairs(t) do
        if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
            return false, 0
        end
        if k > max_idx then
            max_idx = k
        end
        count = count + 1
    end
    if count == 0 then
        return false, 0
    end
    return max_idx == count, max_idx
end

local function fallback_encode(v, indent)
    indent = indent or 0
    local tv = type(v)
    if v == nil then
        return "null"
    elseif tv == "boolean" then
        return v and "true" or "false"
    elseif tv == "number" then
        if v ~= v or v == math.huge or v == -math.huge then
            return "null"
        end
        return tostring(v)
    elseif tv == "string" then
        return json_escape_str(v)
    elseif tv == "table" then
        local arr, n = is_array(v)
        local pad = string.rep("  ", indent)
        local child_pad = string.rep("  ", indent + 1)
        if arr then
            local items = {}
            for i = 1, n do
                items[i] = child_pad .. fallback_encode(v[i], indent + 1)
            end
            return "[\n" .. table.concat(items, ",\n") .. "\n" .. pad .. "]"
        end
        local keys = {}
        for k, val in pairs(v) do
            if type(k) == "string" and val ~= nil then
                keys[#keys + 1] = k
            end
        end
        table.sort(keys)
        if #keys == 0 then
            return "{}"
        end
        local items = {}
        for _, k in ipairs(keys) do
            items[#items + 1] = child_pad .. json_escape_str(k) .. ": " .. fallback_encode(v[k], indent + 1)
        end
        return "{\n" .. table.concat(items, ",\n") .. "\n" .. pad .. "}"
    end
    error("unsupported JSON value type: " .. tv)
end

local function fallback_decode(str)
    if type(str) ~= "string" then
        error("expected JSON string")
    end
    local pos = 1
    local len = #str

    -- Strip UTF-8 BOM if present
    if str:sub(1, 3) == "\239\187\191" then
        pos = 4
    end

    local function skip_ws()
        while pos <= len do
            local b = str:byte(pos)
            if b == 32 or b == 9 or b == 10 or b == 13 then
                pos = pos + 1
            else
                break
            end
        end
    end

    local parse_value

    local function parse_string()
        pos = pos + 1
        local chunks = {}
        while pos <= len do
            local b = str:byte(pos)
            if b == 34 then
                pos = pos + 1
                return table.concat(chunks)
            elseif b == 92 then
                pos = pos + 1
                local esc = str:sub(pos, pos)
                pos = pos + 1
                if esc == '"' or esc == "\\" or esc == "/" then
                    chunks[#chunks + 1] = esc
                elseif esc == "b" then
                    chunks[#chunks + 1] = "\b"
                elseif esc == "f" then
                    chunks[#chunks + 1] = "\f"
                elseif esc == "n" then
                    chunks[#chunks + 1] = "\n"
                elseif esc == "r" then
                    chunks[#chunks + 1] = "\r"
                elseif esc == "t" then
                    chunks[#chunks + 1] = "\t"
                elseif esc == "u" then
                    local hex = str:sub(pos, pos + 3)
                    pos = pos + 4
                    local cp = tonumber(hex, 16)
                    if not cp then
                        error("invalid \\u escape")
                    end
                    if cp >= 0xD800 and cp <= 0xDBFF and str:sub(pos, pos + 1) == "\\u" then
                        local hex2 = str:sub(pos + 2, pos + 5)
                        local cp2 = tonumber(hex2, 16)
                        if cp2 and cp2 >= 0xDC00 and cp2 <= 0xDFFF then
                            pos = pos + 6
                            cp = 0x10000 + (cp - 0xD800) * 0x400 + (cp2 - 0xDC00)
                        end
                    end
                    chunks[#chunks + 1] = codepoint_to_utf8(cp)
                else
                    error("invalid escape: \\" .. esc)
                end
            else
                local next_special = str:find('["\\]', pos)
                if not next_special then
                    error("unterminated string")
                end
                if next_special > pos then
                    chunks[#chunks + 1] = str:sub(pos, next_special - 1)
                end
                pos = next_special
            end
        end
        error("unterminated string")
    end

    local function parse_number()
        local s, e = str:find("^-?%d+%.?%d*[eE]?[+-]?%d*", pos)
        if not s then
            error("invalid number at " .. pos)
        end
        pos = e + 1
        local n = tonumber(str:sub(s, e))
        if not n then
            error("invalid number literal")
        end
        return n
    end

    local function parse_array()
        pos = pos + 1
        local arr = {}
        local idx = 0
        skip_ws()
        if str:sub(pos, pos) == "]" then
            pos = pos + 1
            return arr
        end
        while true do
            idx = idx + 1
            arr[idx] = parse_value()
            skip_ws()
            local ch = str:sub(pos, pos)
            if ch == "]" then
                pos = pos + 1
                return arr
            elseif ch == "," then
                pos = pos + 1
            else
                error("expected ',' or ']' at " .. pos)
            end
        end
    end

    local function parse_object()
        pos = pos + 1
        local obj = {}
        skip_ws()
        if str:sub(pos, pos) == "}" then
            pos = pos + 1
            return obj
        end
        while true do
            skip_ws()
            if str:sub(pos, pos) ~= '"' then
                error("expected string key at " .. pos)
            end
            local key = parse_string()
            skip_ws()
            if str:sub(pos, pos) ~= ":" then
                error("expected ':' at " .. pos)
            end
            pos = pos + 1
            obj[key] = parse_value()
            skip_ws()
            local ch = str:sub(pos, pos)
            if ch == "}" then
                pos = pos + 1
                return obj
            elseif ch == "," then
                pos = pos + 1
            else
                error("expected ',' or '}' at " .. pos)
            end
        end
    end

    parse_value = function()
        skip_ws()
        local ch = str:sub(pos, pos)
        if ch == '"' then
            return parse_string()
        elseif ch == "{" then
            return parse_object()
        elseif ch == "[" then
            return parse_array()
        elseif ch == "t" and str:sub(pos, pos + 3) == "true" then
            pos = pos + 4
            return true
        elseif ch == "f" and str:sub(pos, pos + 4) == "false" then
            pos = pos + 5
            return false
        elseif ch == "n" and str:sub(pos, pos + 3) == "null" then
            pos = pos + 4
            return nil
        else
            return parse_number()
        end
    end

    local result = parse_value()
    skip_ws()
    if pos <= len then
        error("unexpected trailing data at " .. pos)
    end
    return result
end

local function get_json_codec()
    local ok, rapidjson = pcall(require, "rapidjson")
    if ok and rapidjson and type(rapidjson.encode) == "function" and type(rapidjson.decode) == "function" then
        return {
            encode = function(t) return rapidjson.encode(t, { pretty = true }) end,
            decode = rapidjson.decode,
        }
    end
    local ok2, json = pcall(require, "json")
    if ok2 and json and type(json.encode) == "function" and type(json.decode) == "function" then
        return {
            encode = json.encode,
            decode = json.decode,
        }
    end
    return {
        encode = fallback_encode,
        decode = fallback_decode,
    }
end

local function copy_defaults()
    local cfg = {}
    for k, v in pairs(M.DEFAULTS) do
        cfg[k] = v
    end
    return cfg
end

local function merge_with_defaults(src)
    local cfg = copy_defaults()
    if type(src) ~= "table" then
        return cfg
    end
    for k, v in pairs(src) do
        if v ~= nil then
            cfg[k] = v
        end
    end
    if type(cfg.api_key) ~= "string" then
        cfg.api_key = M.DEFAULTS.api_key
    end
    if type(cfg.base_url) ~= "string" or cfg.base_url == "" then
        cfg.base_url = M.DEFAULTS.base_url
    end
    if type(cfg.model) ~= "string" or cfg.model == "" then
        cfg.model = M.DEFAULTS.model
    end
    local max_ch = tonumber(cfg.auto_sync_max_chapters)
    if max_ch == nil or max_ch < 0 then
        cfg.auto_sync_max_chapters = M.DEFAULTS.auto_sync_max_chapters
    else
        cfg.auto_sync_max_chapters = math.floor(max_ch)
    end
    return cfg
end

function M.getConfigPath(settings_dir)
    if type(settings_dir) ~= "string" or settings_dir == "" then
        return "casebook.json"
    end
    local clean = settings_dir:gsub("[/\\]+$", "")
    if clean == "" then
        return "/casebook.json"
    end
    return clean .. "/casebook.json"
end

function M.load(settings_dir)
    local path = M.getConfigPath(settings_dir)
    local f = io.open(path, "r")
    if not f then
        return copy_defaults()
    end
    local content = f:read("*a")
    f:close()
    if not content or content == "" then
        return copy_defaults()
    end
    local codec = get_json_codec()
    local ok, parsed = pcall(codec.decode, content)
    if not ok or type(parsed) ~= "table" then
        return copy_defaults()
    end
    return merge_with_defaults(parsed)
end

function M.save(settings_dir, cfg)
    local path = M.getConfigPath(settings_dir)
    local normalized = merge_with_defaults(cfg)
    local codec = get_json_codec()
    local ok, encoded = pcall(codec.encode, normalized)
    if not ok then
        return false, "failed to encode config: " .. tostring(encoded)
    end

    local tmp_path = path .. ".tmp"
    local f, open_err = io.open(tmp_path, "w")
    if not f then
        return false, tostring(open_err)
    end
    local write_ok, write_err = f:write(encoded .. "\n")
    f:close()
    if not write_ok then
        os.remove(tmp_path)
        return false, tostring(write_err)
    end

    local rename_ok, rename_err = os.rename(tmp_path, path)
    if not rename_ok then
        os.remove(tmp_path)
        return false, tostring(rename_err)
    end
    return true
end

function M.encodeJson(val)
    local codec = get_json_codec()
    return codec.encode(val)
end

function M.decodeJson(str)
    local codec = get_json_codec()
    return codec.decode(str)
end

return M
