-- The functions of a file (or its headings, sections, targets, rules), found
-- line by line with patterns rather than a parser: the text may be half
-- typed. Which one a line is in comes from the indentation. Pure Lua.

local syntax = require("syntax")

local M = {}

local find, match, sub = string.find, string.match, string.sub

local function set(words)
    local t = {}
    for w in words:gmatch("%S+") do t[w] = true end
    return t
end

-- What a language's list holds; no entry: nothing to list.
M.NOUNS = {
    lua = "function", python = "function", c = "function", js = "function", sh = "function",
    markdown = "heading", ini = "section", make = "target", css = "rule",
}

-- In these an item ends where the indentation comes back to its own; in the
-- others only where the next item starts.
local BY_INDENT = set "lua python c js sh css"

-- ── Finding one ──────────────────────────────────────────────────────────────
-- Each finder takes a line (and the context) and returns the column of the
-- name, the name, and the column its parameters start at, if it has any.

local FIND = {}

local LUA = {
    "^%s*local%s+function%s+()([%w_]+)%s*()",
    "^%s*function%s+()([%w_%.:]+)%s*()",
    "^%s*local%s+()([%w_]+)%s*=%s*function%s*()%(",
    "^%s*()([%a_][%w_%.]*)%s*=%s*function%s*()%(",
    "^%s*()(%b[])%s*=%s*function%s*()%(",
}
function FIND.lua(line)
    if not find(line, "function", 1, true) then return end
    for _, p in ipairs(LUA) do
        local x, name, args = match(line, p)
        if x then return x, name, args end
    end
    -- a call that is given a name and a function, as in test("...", function()
    local callee, args = match(line, "^([%a_][%w_%.:]*)%s*%(%s*([\"'].-),%s*function%s*%(")
    if callee and find(args, "^([\"']).-%1") then return 1, callee .. " " .. args end
end

function FIND.python(line)
    local x, name, args = match(line, "^%s*def%s+()([%w_]+)%s*()")
    if not x then x, name, args = match(line, "^%s*async%s+def%s+()([%w_]+)%s*()") end
    if x then return x, name, args end
    x, name = match(line, "^%s*class%s+()([%w_]+)")
    if x then return x, "class " .. name end
end

local JS_PREFIX = set "export default async public private protected static abstract readonly override get set"
local JS_NOT = set "if for while switch catch function return with else do new await typeof"
function FIND.js(line)
    local i = find(line, "%S")
    while true do      -- past "export default async"
        local w, after = match(line, "^(%a+)%s+()[%w_$#*]", i)
        if not w or not JS_PREFIX[w] then break end
        i = after
    end
    local x, name, args = match(line, "^function%s*%*?%s*()([%w_$]+)%s*()%(", i)
    if x then return x, name, args end
    x, name = match(line, "^class%s+()([%w_$]+)", i)
    if x then return x, "class " .. name end
    -- name = function, name: function, name = (a) =>, name = a =>
    local value
    local j = match(line, "^const%s+()", i) or match(line, "^let%s+()", i) or match(line, "^var%s+()", i) or i
    x, name, value = match(line, "^()([%w_$#%.]+)%s*[=:]%s*()", j)
    if x then
        value = match(line, "^async%s+()", value) or value
        args = match(line, "^function%s*%*?%s*[%w_$]*%s*()%(", value)
        if args then return x, name, args end
        if find(line, "^%b()[^=]*=>", value) then return x, name, value end
        if find(line, "^[%w_$]+%s*=>", value) then return x, name end
        return
    end
    -- a method
    if i > 1 then
        x, name, args = match(line, "^%*?%s*()([%w_$#]+)%s*()%b()[^;=]*{", i)
        if x and not JS_NOT[name] then return x, name, args end
    end
end

-- C: a definition is a name and "(" with a "{" before any ";", here or on
-- the lines after it. ctx.inside: directly in a class or namespace.
local C_SKIP = set "__attribute__ __declspec alignas _Alignas"
local C_TYPES = { "struct", "union", "class", "namespace", "enum" }
local function opens(ctx, y, from)
    for yy = y, math.min(#ctx.lines, y + 12) do
        local c = match(ctx.lines[yy], "[;{]", yy == y and from or 1)
        if c then return c == "{" end
    end
    return false
end
function FIND.c(line, ctx, y)
    local first = find(line, "[^%s]")
    if first > 1 and not ctx.inside then return end
    if sub(line, first, first) == "}" then return end
    for _, kw in ipairs(C_TYPES) do
        local after = match(line, "%f[%w_]" .. kw .. "%s+()")
        if after then
            after = match(line, "^class%s+()", after) or after
            local x, name, rest = match(line, "^()([%a_][%w_:]*)%s*(.*)$", after)
            if x and (find(rest, "^:?[^;=()]*{") or (not find(rest, "[%w;=()*]") and opens(ctx, y, x))) then
                return x, kw .. " " .. name, nil, kw ~= "enum"
            end
        end
    end
    local i = 1
    while true do
        local x, name, args = match(line, "()([%a_~][%w_:~]*)%s*()%(", i)
        if not x or find(sub(line, 1, x - 1), "=", 1, true) then return end
        if ctx.lang.types[name] or C_SKIP[name] then
            -- int (*f)(void), __attribute__((x)): not the name
            i = C_SKIP[name] and match(line, "^%b()()", args) or args + 1
        elseif ctx.lang.keywords[name] then
            return
        else
            -- __not_in_flash_func(name)(int a)
            local ix, inner, iargs = match(line, "^%(%s*()([%a_][%w_]*)%s*%)%s*()%(", args)
            if ix then x, name, args = ix, inner, iargs end
            -- further in, a call can come before a "{" too: if (a &&\n b(c) > d) {
            local rest = first > 1 and match(line, "^%b()(.*)$", args)
            if rest and not find(rest, "^[%w_%s]*[:{]") and not find(rest, "^[%w_%s]*$") then return end
            if opens(ctx, y, args) then return x, name, args end
            return
        end
    end
end

function FIND.sh(line)
    local x, name = match(line, "^%s*function%s+()([^%s(){}]+)")
    if not x then x, name = match(line, "^%s*()([%w_][%w_%-%.:]*)%s*%(%s*%)") end
    return x, name
end

function FIND.markdown(line, ctx, y)
    local hashes, x, name = match(line, "^ ? ? ?(#+)%s+()(.-)%s*#*%s*$")
    if hashes and #hashes <= 6 and name ~= "" then return x, name, nil, nil, #hashes - 1 end
    if find(line, "^%w") and find(ctx.lines[y + 1] or "", "^===+%s*$") then
        return 1, match(line, "^(.-)%s*$"), nil, nil, 0
    end
end

function FIND.ini(line)
    local x, name = match(line, "^%s*()%[+([^%[%]]+)%]")
    if x then return x, name end
    return match(line, "^%s*()([%a_][%w_%-%.]*):%s*$")      -- YAML: a key with a block under it
end

function FIND.make(line)
    local x, name, after = match(line, "^()([%w_%.%-%%/$][%w_%.%-%%/$%(%) ]-)%s*::?()")
    if x and sub(line, after, after) ~= "=" and not find(name, "^%.[A-Z]+") then return x, name end
end

function FIND.css(line)
    return match(line, "^%s*()([^%s{}/][^{}]-)%s*{")
end

-- ── The list ─────────────────────────────────────────────────────────────────

-- Is column x of a line that starts in plain code in a comment or a string?
local function quoted(lang, line, x)
    -- nothing before it that could open one: most lines
    if not find(sub(line, 1, x - 1), "[\"'`/#%-]") then return false end
    local spans = {}
    syntax.highlight(lang, line, "", spans)
    for _, sp in ipairs(spans) do
        if x >= sp[1] and x <= sp[2] then return sp[3] == "com" or sp[3] == "str" end
    end
    return false
end

local function width(indent)
    if find(indent, "\t", 1, true) then indent = indent:gsub("\t", "    ") end
    return #indent
end

-- What a line that starts an item has in it, where a plain search can tell.
local HAS = { lua = { "function" }, python = { "def ", "class " } }

-- list(key, lines, states) -> the items in order, or nil when the language
-- has none. states[y] is the highlighter's state where line y starts. An item is { y, last, x, name, label, level }: the
-- lines it covers, where its name is, and how deep it is in others.
function M.list(key, lines, states)
    local finder = FIND[key]
    if not finder then return nil end
    local lang = syntax.get(key)
    local ctx = { lines = lines, lang = lang }
    local count = #lines
    local by_indent = BY_INDENT[key]
    local comment = lang.line_comment
    local list, stack = {}, {}
    local typedef

    local function pop(w, y, closes)
        while #stack > 0 and stack[#stack].w >= w do
            local it = table.remove(stack)
            it.last = (closes and it.w == w) and y or y - 1
        end
    end
    local function add(it, w)
        it.w, it.level = w, #stack
        list[#list + 1] = it
        stack[#stack + 1] = it
    end

    -- Most lines neither start an item nor end one: tell those cheaply.
    local has = HAS[key]
    local has1, has2 = has and has[1], has and has[2]
    local function dull(text, first)
        local top = stack[#stack]
        if top and first - 1 <= top.w then return false end      -- may end it
        if has1 then
            return not (find(text, has1, 1, true) or has2 and find(text, has2, 1, true))
        end
        return key == "c" and first > 1 and not (top and top.holds)
    end

    for y = 1, count do
        local text = lines[y]
        local first = find(text, "%S")
        if first and not dull(text, first) and states[y] == "" and
           not (comment and key ~= "ini" and sub(text, first, first + #comment - 1) == comment) then
            local w = width(sub(text, 1, first - 1))
            local c = sub(text, first, first)
            -- "{" and ")" on their own line go on with what is above them,
            -- as do C's directives and labels
            local goes_on = c == "{" or c == ")" or
                (key == "c" and (c == "#" or find(text, "^%s*[%w_]+%s*:%s*$")))
            if by_indent and not goes_on then
                pop(w, y, c == "}" or find(text, "^end%f[^%w_]", first))
            end
            if not goes_on then
                local top = stack[#stack]
                ctx.inside = top and top.holds
                local x, name, args, holds, level = finder(text, ctx, y)
                if x and not (by_indent and quoted(lang, text, x)) then
                    if not by_indent then
                        w = level or w
                        pop(w, y)
                    end
                    local label = name
                    if args and sub(text, args, args) == "(" then
                        label = name .. (match(text, "^%b()", args) or sub(text, args) .. " ..")
                    end
                    add({ y = y, x = x, name = name, label = (label:gsub("%s+", " ")), holds = holds }, w)
                elseif key == "c" and w == 0 then
                    -- typedef struct { ... } name;
                    if find(text, "^typedef%s+%a+%s*{?%s*$") then typedef = y
                    elseif c == "}" and typedef then
                        name = match(text, "^}%s*([%a_][%w_]*)")
                        if name then
                            add({ y = typedef, x = 1, name = name, label = "typedef " .. name }, 0)
                            table.remove(stack).last = y
                        end
                        typedef = nil
                    end
                end
            end
        end
    end
    pop(-1, count + 1)
    return list
end

-- The items called word (the last part of their name), without going through
-- the rest: { y, x, name, label }, x being where the word itself is.
function M.find(key, lines, word)
    local finder = FIND[key]
    local out = {}
    if not finder then return out end
    local lang = syntax.get(key)
    local ctx = { lines = lines, lang = lang, inside = true }
    for y, text in ipairs(lines) do
        if find(text, word, 1, true) then
            local x, name, args = finder(text, ctx, y)
            if x and match(name, "([%w_$]+)$") == word and M.is_code(key, lines, y, x) then
                out[#out + 1] = { y = y, x = find(text, name, 1, true) and x + #name - #word or x,
                                  name = name, label = name .. (args and match(text, "^%b()", args) or "") }
            end
        end
    end
    return out
end

-- Is line y, column x code: not in a comment or a string?
function M.is_code(key, lines, y, x)
    local lang, st = syntax.get(key), ""
    for i = 1, y - 1 do st = syntax.next_state(key, lang, lines[i], st) end
    return st == "" and not quoted(lang, lines[y], x)
end

-- The index of the item line y is in, the innermost; else the last one
-- before it. nil when all come after.
function M.at(list, y)
    local before
    for i = #list, 1, -1 do
        local it = list[i]
        if it.y <= y then
            if y <= it.last then return i end
            before = before or i
        end
    end
    return before
end

return M
