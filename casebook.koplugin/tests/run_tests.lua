-- Pure Lua test runner & assertion library (compatible with LuaJIT 2.1 / Lua 5.1 and Lua 5.4)

local unpack = table.unpack or unpack

local function get_script_dir()
    local info = debug.getinfo(1, "S")
    local src = info and info.source or ""
    if src:sub(1, 1) == "@" then
        src = src:sub(2)
    end
    local dir = src:match("^(.*)[/\\][^/\\]+$")
    if not dir or dir == "" then
        return "."
    end
    return dir
end

local TESTS_DIR = get_script_dir()
local PLUGIN_DIR = TESTS_DIR:match("^(.*)[/\\]tests$") or "."

-- Ensure plugin modules and test helpers can be required from any working directory
package.path = PLUGIN_DIR .. "/?.lua;"
    .. PLUGIN_DIR .. "/?/init.lua;"
    .. TESTS_DIR .. "/?.lua;"
    .. package.path

local M = {}
local registered_tests = {}

local function format_val(v)
    if type(v) == "string" then
        return string.format("%q", v)
    elseif type(v) == "table" then
        local parts = {}
        local count = 0
        for k, val in pairs(v) do
            count = count + 1
            if count > 12 then
                parts[#parts + 1] = "..."
                break
            end
            parts[#parts + 1] = tostring(k) .. "=" .. format_val(val)
        end
        return "{" .. table.concat(parts, ", ") .. "}"
    end
    return tostring(v)
end

function M.test(name, fn)
    registered_tests[#registered_tests + 1] = { name = name, fn = fn }
end

function M.assert_eq(actual, expected, msg)
    if actual ~= expected then
        local prefix = msg and (msg .. ": ") or ""
        error(prefix .. "expected " .. format_val(expected) .. ", got " .. format_val(actual), 2)
    end
end

function M.assert_true(cond, msg)
    if not cond then
        error((msg or "expected truthy value") .. ", got " .. format_val(cond), 2)
    end
end

function M.assert_false(cond, msg)
    if cond then
        error((msg or "expected falsy value") .. ", got " .. format_val(cond), 2)
    end
end

function M.assert_nil(val, msg)
    if val ~= nil then
        local prefix = msg and (msg .. ": ") or ""
        error(prefix .. "expected nil, got " .. format_val(val), 2)
    end
end

function M.assert_not_nil(val, msg)
    if val == nil then
        error((msg or "expected non-nil value") .. ", got nil", 2)
    end
end

-- Expose globals for convenience in test files
test = M.test
assert_eq = M.assert_eq
assert_true = M.assert_true
assert_false = M.assert_false
assert_nil = M.assert_nil
assert_not_nil = M.assert_not_nil
M.PLUGIN_DIR = PLUGIN_DIR
M.TESTS_DIR = TESTS_DIR

local function discover_test_files()
    local files = {}
    local p = io.popen('ls -1 "' .. TESTS_DIR .. '" 2>/dev/null')
    if p then
        for line in p:lines() do
            if line:match("^test_.*%.lua$") then
                files[#files + 1] = TESTS_DIR .. "/" .. line
            end
        end
        p:close()
    end
    table.sort(files)
    return files
end

local function run_all()
    local files = discover_test_files()
    if #files == 0 then
        io.stderr:write("No test_*.lua files found in " .. TESTS_DIR .. "\n")
        os.exit(1)
    end

    for _, path in ipairs(files) do
        local chunk, load_err = loadfile(path)
        if not chunk then
            io.stderr:write("[LOAD FAIL] " .. path .. ": " .. tostring(load_err) .. "\n")
            os.exit(1)
        end
        local ok, exec_err = pcall(chunk)
        if not ok then
            io.stderr:write("[EXEC FAIL] " .. path .. ": " .. tostring(exec_err) .. "\n")
            os.exit(1)
        end
    end

    local passed = 0
    local failed = 0
    for _, item in ipairs(registered_tests) do
        local ok, err = pcall(item.fn)
        if ok then
            passed = passed + 1
            io.stdout:write("[PASS] " .. item.name .. "\n")
        else
            failed = failed + 1
            io.stdout:write("[FAIL] " .. item.name .. "\n  " .. tostring(err) .. "\n")
        end
    end

    io.stdout:write(string.format("\nSummary: %d passed, %d failed, %d total\n",
        passed, failed, passed + failed))
    if failed > 0 then
        os.exit(1)
    end
end

local mod_arg = ...
local is_required = (type(mod_arg) == "string")
    and (mod_arg == "run_tests" or mod_arg == "tests.run_tests")
if not is_required then
    run_all()
end

return M
