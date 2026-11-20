-- Syntax highlighting: a small tokenizer per language, run one line at a
-- time. A line's tokens depend on the state its previous line left (inside a
-- block comment or a long string), so highlight() takes that state and
-- returns the next one. States are strings, so they compare with ==: "" is
-- the plain state. Pure Lua.
--
-- Roles (view.lua gives each a colour): kw keyword, ty type/constant,
-- fn function name, str string, num number, com comment, pre preprocessor
-- or decorator, op punctuation that matters (headings, list markers),
-- key a JSON/INI key, add / del diff lines, hd heading.

local M = {}

local function set(words)
    local t = {}
    for w in words:gmatch("%S+") do t[w] = true end
    return t
end

local LANGS = {}
M.langs = LANGS

LANGS.lua = {
    name = "Lua",
    line_comment = "--",
    keywords = set[[and break do else elseif end for function goto if in local
        not or repeat return then until while]],
    types = set[[nil true false self _ENV _G]],
    builtins = set[[assert collectgarbage error getmetatable ipairs load next
        pairs pcall print rawequal rawget rawlen rawset require select
        setmetatable tonumber tostring type xpcall string table math utf8
        coroutine picocalc]],
    strings = { ['"'] = true, ["'"] = true },
    long_brackets = true,
    indent_after = { "then%s*$", "do%s*$", "else%s*$", "repeat%s*$", "{%s*$",
                     "%(%s*$", "function[%w_%.:%s]*%b()%s*$" },
}

LANGS.python = {
    name = "Python",
    line_comment = "#",
    keywords = set[[and as assert async await break class continue def del elif
        else except finally for from global if import in is lambda nonlocal
        not or pass raise return try while with yield match case]],
    types = set[[None True False self cls int str float bool list dict set
        tuple bytes object]],
    builtins = set[[print len range open enumerate zip map filter sorted min
        max sum abs isinstance hasattr getattr setattr super type repr iter
        next any all]],
    strings = { ['"'] = true, ["'"] = true },
    triple = true,
    decorator = true,
    indent_after = { ":%s*$", "[%(%[{]%s*$" },
}

LANGS.c = {
    name = "C",
    line_comment = "//",
    block = { "/*", "*/" },
    keywords = set[[auto break case const continue default do else enum extern
        for goto if inline register restrict return sizeof static struct
        switch typedef union volatile while class namespace public private
        protected template typename virtual override new delete this using
        try catch throw constexpr nullptr operator friend]],
    types = set[[void char short int long float double signed unsigned bool
        size_t ssize_t uint8_t uint16_t uint32_t uint64_t int8_t int16_t
        int32_t int64_t uintptr_t intptr_t NULL true false FILE auto]],
    strings = { ['"'] = true, ["'"] = true },
    preproc = true,
    indent_after = { "{%s*$", "%(%s*$", "%[%s*$" },
}

LANGS.js = {
    name = "JavaScript",
    line_comment = "//",
    block = { "/*", "*/" },
    keywords = set[[break case catch class const continue debugger default
        delete do else export extends finally for function if import in
        instanceof let new return super switch this throw try typeof var void
        while with yield async await of from static get set interface type
        enum implements]],
    types = set[[true false null undefined NaN Infinity number string boolean
        any unknown never object]],
    builtins = set[[console window document Math JSON Object Array String
        Number Promise Map Set Date RegExp Error]],
    strings = { ['"'] = true, ["'"] = true, ["`"] = true },
    indent_after = { "{%s*$", "%(%s*$", "%[%s*$" },
}

LANGS.json = {
    name = "JSON",
    types = set[[true false null]],
    strings = { ['"'] = true },
    json = true,
    indent_after = { "{%s*$", "%[%s*$" },
}

LANGS.sh = {
    name = "Shell",
    line_comment = "#",
    keywords = set[[if then else elif fi case esac for while until do done in
        function select return exit break continue local export readonly
        declare unset shift source alias set]],
    builtins = set[[echo printf cd pwd test read eval exec trap wait kill
        true false]],
    strings = { ['"'] = true, ["'"] = true, ["`"] = true },
    vars = true,
    indent_after = { "then%s*$", "do%s*$", "{%s*$", "else%s*$" },
}

LANGS.make = {
    name = "Makefile",
    line_comment = "#",
    keywords = set[[ifeq ifneq ifdef ifndef else endif include define endef
        export override .PHONY]],
    strings = { ['"'] = true, ["'"] = true },
    vars = true,
    make = true,
}

LANGS.ini = {
    name = "Config",
    line_comment = "#",
    alt_comment = ";",
    types = set[[true false yes no on off null]],
    strings = { ['"'] = true, ["'"] = true },
    ini = true,
}

LANGS.markdown = { name = "Markdown", markdown = true }

LANGS.html = {
    name = "HTML",
    block = { "<!--", "-->" },
    strings = { ['"'] = true, ["'"] = true },
    markup = true,
}

LANGS.css = {
    name = "CSS",
    block = { "/*", "*/" },
    strings = { ['"'] = true, ["'"] = true },
    css = true,
    indent_after = { "{%s*$" },
}

LANGS.diff = { name = "Diff", diff = true }

LANGS.text = { name = "Text", plain = true }

local EXT = {
    lua = "lua", py = "python", pyw = "python", c = "c", h = "c", cpp = "c",
    cc = "c", cxx = "c", hpp = "c", hh = "c", ino = "c", cs = "c", java = "c",
    go = "c", rs = "c", swift = "c", kt = "c", js = "js", mjs = "js",
    cjs = "js", ts = "js", tsx = "js", jsx = "js", json = "json",
    sh = "sh", bash = "sh", zsh = "sh", mk = "make", ini = "ini",
    cfg = "ini", conf = "ini", toml = "ini", properties = "ini",
    env = "ini", yml = "ini", yaml = "ini", md = "markdown",
    markdown = "markdown", html = "html", htm = "html", xml = "html",
    svg = "html", css = "css", diff = "diff", patch = "diff", txt = "text",
}

-- Language key for a file path and its first line.
function M.detect(path, first_line)
    if path then
        local name = path:match("[^/]*$"):lower()
        if name == "makefile" or name == "gnumakefile" then return "make" end
        if name:match("^%.%w*rc$") or name == ".profile" then return "sh" end
        local ext = name:match("%.([%w]+)$")
        if ext and EXT[ext] then return EXT[ext] end
    end
    if first_line then
        local sb = first_line:match("^#!%s*(%S+)")
        if sb then
            local prog = sb:match("[^/]*$")
            if prog == "env" then prog = first_line:match("^#!%s*%S+%s+(%S+)") or "" end
            if prog:find("python") then return "python" end
            if prog:find("lua") then return "lua" end
            if prog:find("sh") then return "sh" end
        end
    end
    return "text"
end

function M.get(key) return LANGS[key] or LANGS.text end

-- The characters that can start a token in the generic tokenizer: words,
-- numbers, quotes, comment and long-string openers, variables.
local function esc(c) return (c:gsub("%W", "%%%0")) end
for _, lang in pairs(LANGS) do
    local set = { "%w_%." }
    if lang.strings then for q in pairs(lang.strings) do set[#set + 1] = esc(q) end end
    if lang.line_comment then set[#set + 1] = esc(lang.line_comment:sub(1, 1)) end
    if lang.alt_comment then set[#set + 1] = esc(lang.alt_comment) end
    if lang.block then set[#set + 1] = esc(lang.block[1]:sub(1, 1)) end
    if lang.long_brackets then set[#set + 1] = "%[" end
    if lang.vars then set[#set + 1] = "%$" end
    lang.start_pat = "[" .. table.concat(set) .. "]"
end

-- ── Tokenizer ────────────────────────────────────────────────────────────────
-- highlight(lang, line, state, spans) appends {s, e, role} byte spans to
-- spans (when given) and returns the state at the end of the line.

local find, sub, byte = string.find, string.sub, string.byte

local function push(spans, s, e, role)
    if spans and e >= s then spans[#spans + 1] = { s, e, role } end
end

-- End of a quoted string starting at i (the quote), honouring backslashes.
-- Returns the end index, and false when the line ended first.
local function string_end(line, i, q)
    local j = i + 1
    local len = #line
    while j <= len do
        local b = byte(line, j)
        if b == 92 then j = j + 2          -- backslash
        elseif b == q then return j, true
        else j = j + 1 end
    end
    return len, false
end

local function number_end(line, i)
    local e = select(2, find(line, "^0[xX][%x_]+", i))
    if e then return e end
    e = select(2, find(line, "^%d[%d_]*%.?[%d_]*", i))
    if not e then e = select(2, find(line, "^%.%d+", i)) end
    if not e then return nil end
    local e2 = select(2, find(line, "^[eE][%+%-]?%d+", e + 1))
    if e2 then e = e2 end
    local e3 = select(2, find(line, "^[uUlLfF]+", e + 1))
    return e3 or e
end

-- State strings: "" plain, "c:<close>" in a comment, "s:<close>" in a
-- string, "m:code" in a Markdown fence.
local function close_state(lang, line, i, state, spans)
    local kind, close = sub(state, 1, 1), sub(state, 3)
    local role = kind == "c" and "com" or "str"
    local s, e = find(line, close, i, true)
    if not s then
        push(spans, i, #line, role)
        return #line + 1, state
    end
    push(spans, i, e, role)
    return e + 1, ""
end

local function generic(lang, line, state, spans)
    local i, len = 1, #line
    if state ~= "" then
        i, state = close_state(lang, line, i, state, spans)
        if state ~= "" then return state end
    end
    local kws, types, builtins = lang.keywords, lang.types, lang.builtins
    local lc, alt = lang.line_comment, lang.alt_comment
    local block = lang.block
    local first_word = true
    -- leading # directive / decorator
    if lang.preproc then
        local s, e = find(line, "^%s*#%s*[%a_]+")
        if s then
            -- #include <x> or "x": the rest of the line
            local cs = find(line, "//", e + 1, true) or find(line, "/*", e + 1, true)
            local stop = cs and cs - 1 or len
            if find(line, "^%s*#%s*include", 1) then
                push(spans, s, e, "pre")
                push(spans, e + 1, stop, "str")
                i = stop + 1
            else
                push(spans, s, e, "pre")
                i = e + 1
            end
        end
    end
    if lang.decorator then
        local s, e = find(line, "^%s*@[%w_%.]+")
        if s then push(spans, s, e, "pre"); i = e + 1 end
    end
    if lang.ini then
        local s, e = find(line, "^%s*%[[^%]]*%]")
        if s then push(spans, s, e, "hd"); i = e + 1 end
        if i == 1 then
            local ks, ke = find(line, "^%s*[%w_%.%-\"']+%s*[=:]")
            if ks and not find(line, "^%s*[#;]") then
                local kend = select(2, find(line, "^%s*[%w_%.%-\"']+", ks))
                push(spans, ks, kend, "key")
                i = ke + 1
            end
        end
    end
    if lang.make then
        local s, e = find(line, "^[%w_%.%-%%/%$%(%) ]+:")
        if s and not find(line, "^[^:]*[:+?]?=") then
            push(spans, s, e - 1, "fn")
            i = e + 1
        else
            local vs, ve = find(line, "^%s*[%w_]+%s*[:+?]?=")
            if vs then
                push(spans, vs, select(2, find(line, "^%s*[%w_]+", vs)), "key")
                i = ve + 1
            end
        end
    end

    local start_pat = lang.start_pat
    while i <= len do
        -- jump to the next character that can start a token
        local nx = find(line, start_pat, i)
        if not nx then break end
        i = nx
        local b = byte(line, i)
        local c = sub(line, i, i)
        -- comments
        if lc and sub(line, i, i + #lc - 1) == lc then
            if lang.long_brackets then
                local s, e, eq = find(line, "^%-%-%[(=*)%[", i)
                if s then
                    local close = "]" .. eq .. "]"
                    local cs, ce = find(line, close, e + 1, true)
                    if cs then
                        push(spans, i, ce, "com")
                        i = ce + 1
                        goto continue
                    end
                    push(spans, i, len, "com")
                    return "c:" .. close
                end
            end
            push(spans, i, len, "com")
            return ""
        end
        if alt and c == alt and (i == 1 or find(sub(line, 1, i - 1), "^%s*$")) then
            push(spans, i, len, "com")
            return ""
        end
        if block and sub(line, i, i + #block[1] - 1) == block[1] then
            local cs, ce = find(line, block[2], i + #block[1], true)
            if cs then
                push(spans, i, ce, "com")
                i = ce + 1
                goto continue
            end
            push(spans, i, len, "com")
            return "c:" .. block[2]
        end
        -- strings
        if lang.long_brackets and b == 91 then  -- [
            local s, e, eq = find(line, "^%[(=*)%[", i)
            if s then
                local close = "]" .. eq .. "]"
                local cs, ce = find(line, close, e + 1, true)
                if cs then
                    push(spans, i, ce, "str")
                    i = ce + 1
                    goto continue
                end
                push(spans, i, len, "str")
                return "s:" .. close
            end
        end
        if lang.strings and lang.strings[c] then
            if lang.triple then
                local q3 = c .. c .. c
                if sub(line, i, i + 2) == q3 then
                    local cs, ce = find(line, q3, i + 3, true)
                    if cs then
                        push(spans, i, ce, "str")
                        i = ce + 1
                        goto continue
                    end
                    push(spans, i, len, "str")
                    return "s:" .. q3
                end
            end
            local e = string_end(line, i, b)
            local role = "str"
            if lang.json then
                local after = find(line, "^%s*:", e + 1)
                if after then role = "key" end
            end
            push(spans, i, e, role)
            i = e + 1
            goto continue
        end
        -- shell / make variables
        if lang.vars and b == 36 then  -- $
            local s, e = find(line, "^%$[%w_]+", i)
            if not s then s, e = find(line, "^%$%b{}", i) end
            if not s then s, e = find(line, "^%$%b()", i) end
            if not s then s, e = find(line, "^%$[@#%?%*!%$%d]", i) end
            if s then
                push(spans, s, e, "ty")
                i = e + 1
                goto continue
            end
        end
        -- numbers
        if (b >= 48 and b <= 57) or (b == 46 and find(line, "^%.%d", i)) then
            local prev = i > 1 and byte(line, i - 1) or 32
            local word_before = (prev >= 65 and prev <= 90) or (prev >= 97 and prev <= 122) or prev == 95
            if not word_before then
                local e = number_end(line, i)
                if e then
                    push(spans, i, e, "num")
                    i = e + 1
                    goto continue
                end
            end
        end
        -- words
        if (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 then
            local s, e = find(line, "^[%w_]+", i)
            local w = sub(line, s, e)
            local role
            if kws and kws[w] then role = "kw"
            elseif types and types[w] then role = "ty"
            elseif builtins and builtins[w] then role = "fn"
            elseif find(line, "^%s*%(", e + 1) then role = "fn"
            elseif lang.sh_words and first_word then role = "fn" end
            if role then push(spans, s, e, role) end
            first_word = false
            i = e + 1
            goto continue
        end
        i = i + 1
        ::continue::
    end
    return ""
end

local function markdown(lang, line, state, spans)
    if state == "m:code" then
        if find(line, "^%s*```") or find(line, "^%s*~~~") then
            push(spans, 1, #line, "pre")
            return ""
        end
        push(spans, 1, #line, "str")
        return state
    end
    if find(line, "^%s*```") or find(line, "^%s*~~~") then
        push(spans, 1, #line, "pre")
        return "m:code"
    end
    if find(line, "^#+%s") or find(line, "^#+$") then
        push(spans, 1, #line, "hd")
        return ""
    end
    if find(line, "^%s*>") then
        push(spans, 1, #line, "com")
        return ""
    end
    if find(line, "^%s*[-*_]%s*[-*_]%s*[-*_][-*_%s]*$") then
        push(spans, 1, #line, "op")
        return ""
    end
    local s, e = find(line, "^%s*[-*+]%s")
    if not s then s, e = find(line, "^%s*%d+[.)]%s") end
    local i = 1
    if s then
        push(spans, s, e, "op")
        i = e + 1
    end
    local len = #line
    while i <= len do
        local b = byte(line, i)
        if b == 96 then  -- `code`
            local cs = find(line, "`", i + 1, true)
            if cs then push(spans, i, cs, "str"); i = cs + 1 else i = i + 1 end
        elseif b == 42 or b == 95 then  -- * or _
            local mark = sub(line, i, i)
            local dbl = sub(line, i, i + 1) == mark .. mark
            local open = dbl and mark .. mark or mark
            local cs = find(line, open, i + #open, true)
            if cs and cs > i + #open then
                push(spans, i, cs + #open - 1, dbl and "kw" or "ty")
                i = cs + #open
            else
                i = i + 1
            end
        elseif b == 91 then  -- [text](url)
            local ls, le = find(line, "^%b[]%b()", i)
            if ls then
                local te = select(2, find(line, "^%b[]", i))
                push(spans, i, te, "fn")
                push(spans, te + 1, le, "com")
                i = le + 1
            else
                i = i + 1
            end
        else
            i = i + 1
        end
    end
    return ""
end

local function markup(lang, line, state, spans)
    local i, len = 1, #line
    if state ~= "" then
        i, state = close_state(lang, line, 1, state, spans)
        if state ~= "" then return state end
    end
    while i <= len do
        local s = find(line, "<", i, true)
        if not s then break end
        if sub(line, s, s + 3) == "<!--" then
            local cs, ce = find(line, "-->", s + 4, true)
            if not cs then
                push(spans, s, len, "com")
                return "c:-->"
            end
            push(spans, s, ce, "com")
            i = ce + 1
        else
            local ns, ne = find(line, "^</?[%w_:%-!?]+", s)
            if ns then
                push(spans, ns, ne, "kw")
                local j = ne + 1
                while j <= len do
                    local b = byte(line, j)
                    if b == 62 then push(spans, j, j, "kw"); j = j + 1; break end
                    if b == 34 or b == 39 then
                        local e = string_end(line, j, b)
                        push(spans, j, e, "str")
                        j = e + 1
                    else
                        local as, ae = find(line, "^[%w_:%-]+", j)
                        if as then push(spans, as, ae, "ty"); j = ae + 1 else j = j + 1 end
                    end
                end
                i = j
            else
                i = s + 1
            end
        end
    end
    return ""
end

local function css(lang, line, state, spans)
    local i, len = 1, #line
    if state ~= "" then
        i, state = close_state(lang, line, 1, state, spans)
        if state ~= "" then return state end
    end
    while i <= len do
        local b = byte(line, i)
        if sub(line, i, i + 1) == "/*" then
            local cs, ce = find(line, "*/", i + 2, true)
            if not cs then push(spans, i, len, "com"); return "c:*/" end
            push(spans, i, ce, "com")
            i = ce + 1
        elseif b == 34 or b == 39 then
            local e = string_end(line, i, b)
            push(spans, i, e, "str")
            i = e + 1
        elseif b == 35 and find(line, "^#%x+", i) then
            local e = select(2, find(line, "^#%x+", i))
            push(spans, i, e, "num")
            i = e + 1
        elseif (b >= 48 and b <= 57) then
            local e = select(2, find(line, "^[%d%.]+[%a%%]*", i))
            push(spans, i, e, "num")
            i = e + 1
        else
            local s, e = find(line, "^[%w_%-]+%s*:", i)
            if s and not find(line, "{", e, true) then
                push(spans, s, e - 1, "key")
                i = e + 1
            else
                i = i + 1
            end
        end
    end
    return ""
end

local function diff(lang, line, state, spans)
    local c = sub(line, 1, 1)
    if sub(line, 1, 3) == "+++" or sub(line, 1, 3) == "---" then
        push(spans, 1, #line, "hd")
    elseif c == "+" then push(spans, 1, #line, "add")
    elseif c == "-" then push(spans, 1, #line, "del")
    elseif sub(line, 1, 2) == "@@" then push(spans, 1, #line, "pre")
    elseif find(line, "^diff ") or find(line, "^index ") then push(spans, 1, #line, "hd")
    end
    return ""
end

function M.highlight(lang, line, state, spans)
    if lang.plain then return "" end
    if lang.markdown then return markdown(lang, line, state, spans) end
    if lang.markup then return markup(lang, line, state, spans) end
    if lang.css then return css(lang, line, state, spans) end
    if lang.diff then return diff(lang, line, state, spans) end
    return generic(lang, line, state, spans)
end

-- The state after a line, cheaply: lines that cannot open or close a
-- multi-line construct keep the plain state without being tokenized.
local TRIGGER = {
    lua = "%[=*%[", c = "/%*", js = "/%*", css = "/%*", python = "[\"'][\"'][\"']",
    html = "<!%-%-", markdown = "[`~][`~][`~]",
}
function M.next_state(lang_key, lang, line, state)
    if state == "" then
        if lang.plain or lang.diff then return "" end
        local trig = TRIGGER[lang_key]
        if not trig or not find(line, trig) then return "" end
    end
    return M.highlight(lang, line, state, nil)
end

return M
