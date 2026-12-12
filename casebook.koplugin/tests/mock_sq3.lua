-- Mock of KOReader's lua-ljsqlite3 backed by real SQLite via python3 sqlite3 module.
-- Compatible with both LuaJIT 2.1 (Lua 5.1) and Lua 5.4.

local M = {}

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

local function json_encode(v)
    local tv = type(v)
    if v == nil then
        return "null"
    elseif tv == "boolean" then
        return v and "true" or "false"
    elseif tv == "number" then
        return tostring(v)
    elseif tv == "string" then
        return json_escape_str(v)
    elseif tv == "table" then
        if v.__is_array then
            local items = {}
            local n = v.n or #v
            for i = 1, n do
                items[i] = json_encode(v[i])
            end
            return "[" .. table.concat(items, ",") .. "]"
        end
        local arr, n = is_array(v)
        if arr then
            local items = {}
            for i = 1, n do
                items[i] = json_encode(v[i])
            end
            return "[" .. table.concat(items, ",") .. "]"
        end
        local items = {}
        for k, val in pairs(v) do
            items[#items + 1] = json_escape_str(tostring(k)) .. ":" .. json_encode(val)
        end
        return "{" .. table.concat(items, ",") .. "}"
    end
    error("unsupported type for json_encode: " .. tv)
end

local function json_decode(str)
    local pos = 1
    local len = #str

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
        pos = pos + 1 -- skip opening quote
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
        return tonumber(str:sub(s, e))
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

    return parse_value()
end

local PY_RUNNER = [[
import json, os, sqlite3, sys, urllib.parse

req_path = sys.argv[1]
with open(req_path, "r", encoding="utf-8") as f:
    req = json.load(f)

db_path = req["db_path"]
mode = req.get("mode", "rwc")
op = req["op"]
pragmas = req.get("pragmas", [])
sql = req.get("sql", "")
params = req.get("params", [])

try:
    abs_path = os.path.abspath(db_path)
    if mode == "ro":
        if not os.path.exists(abs_path):
            raise sqlite3.OperationalError("unable to open database file")
        uri = "file:" + urllib.parse.quote(abs_path) + "?mode=ro"
        conn = sqlite3.connect(uri, uri=True)
    elif mode == "rw":
        if not os.path.exists(abs_path):
            raise sqlite3.OperationalError("unable to open database file")
        uri = "file:" + urllib.parse.quote(abs_path) + "?mode=rw"
        conn = sqlite3.connect(uri, uri=True)
    else:
        conn = sqlite3.connect(abs_path)

    for p in pragmas:
        conn.execute(p)

    if op == "open":
        conn.close()
        print(json.dumps({"ok": True}))
    elif op == "exec":
        conn.executescript(sql)
        conn.commit()
        conn.close()
        print(json.dumps({"ok": True}))
    elif op == "query":
        cur = conn.execute(sql, params)
        rows = []
        if cur.description is not None:
            for r in cur.fetchall():
                rows.append(list(r))
        else:
            conn.commit()
        conn.close()
        print(json.dumps({"ok": True, "rows": rows}))
    else:
        conn.close()
        print(json.dumps({"ok": False, "error": "unknown op: " + str(op)}))
except Exception as e:
    print(json.dumps({"ok": False, "error": str(e)}))
]]

local tmp_counter = 0
local function write_temp_file(content)
    tmp_counter = tmp_counter + 1
    local tmp = os.tmpname()
    local f, err = io.open(tmp, "w")
    if not f then
        error("mock_sq3 failed to create temp file: " .. tostring(err))
    end
    f:write(content)
    f:close()
    return tmp
end

local function invoke_python(req)
    local req_path = write_temp_file(json_encode(req))
    local py_path = write_temp_file(PY_RUNNER)
    local cmd = string.format('python3 "%s" "%s" 2>&1', py_path, req_path)
    local p = io.popen(cmd, "r")
    local out = p and p:read("*a") or ""
    if p then
        p:close()
    end
    os.remove(req_path)
    os.remove(py_path)

    local ok, decoded = pcall(json_decode, out)
    if not ok or type(decoded) ~= "table" then
        error("mock_sq3 python bridge error: " .. tostring(out))
    end
    if not decoded.ok then
        error("sqlite3 error: " .. tostring(decoded.error))
    end
    return decoded
end

local Stmt = {}
Stmt.__index = Stmt

function Stmt:bind(...)
    if self._closed then
        error("cannot bind closed statement")
    end
    local n = select("#", ...)
    local arr = { __is_array = true, n = n }
    for i = 1, n do
        arr[i] = select(i, ...)
    end
    self._params = arr
    self._rows = nil
    self._idx = 0
    return self
end

function Stmt:reset()
    if self._closed then
        error("cannot reset closed statement")
    end
    self._rows = nil
    self._idx = 0
    return self
end

function Stmt:step()
    if self._closed then
        error("cannot step closed statement")
    end
    if self._conn._closed then
        error("cannot step on closed connection")
    end
    if self._rows == nil then
        local res = invoke_python({
            db_path = self._conn._db_path,
            mode = self._conn._mode,
            op = "query",
            pragmas = self._conn._pragmas,
            sql = self._sql,
            params = self._params,
        })
        self._rows = res.rows or {}
        self._idx = 0
    end
    self._idx = self._idx + 1
    if self._idx <= #self._rows then
        return self._rows[self._idx]
    end
    return nil
end

function Stmt:close()
    self._closed = true
    self._rows = nil
end

local Conn = {}
Conn.__index = Conn

function Conn:exec(sql)
    if self._closed then
        error("cannot exec on closed connection")
    end
    invoke_python({
        db_path = self._db_path,
        mode = self._mode,
        op = "exec",
        pragmas = self._pragmas,
        sql = sql,
    })
    -- Record PRAGMA assignments so subsequent queries on this connection retain session settings
    for line in (sql .. "\n"):gmatch("([^\r\n;]+)") do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed ~= "" and trimmed:upper():match("^PRAGMA%s+[%w_]+%s*=") then
            self._pragmas[#self._pragmas + 1] = trimmed
        end
    end
    return true
end

function Conn:prepare(sql)
    if self._closed then
        error("cannot prepare on closed connection")
    end
    return setmetatable({
        _conn = self,
        _sql = sql,
        _params = { __is_array = true, n = 0 },
        _rows = nil,
        _idx = 0,
        _closed = false,
    }, Stmt)
end

function Conn:close()
    self._closed = true
end

function M.open(db_path, mode)
    if type(db_path) ~= "string" or db_path == "" then
        error("invalid db_path")
    end
    local open_mode = mode or "rwc"
    local pragmas = { __is_array = true, n = 0 }
    invoke_python({
        db_path = db_path,
        mode = open_mode,
        op = "open",
        pragmas = pragmas,
    })
    return setmetatable({
        _db_path = db_path,
        _mode = open_mode,
        _pragmas = {},
        _closed = false,
    }, Conn)
end

return M
