-- Host unit tests: lua tests/unit/run.lua [filter]
local here = arg[0]:match("^(.*)/[^/]*$") or "."
package.path = here .. "/../../?.lua;" .. here .. "/?.lua;" .. package.path

local H = require("harness")
local tu = require("textutil")
local Buffer = require("buffer")
local fileio = require("fileio")
local Editor = require("editor")
local View = require("view")
local syntax = require("syntax")

local test, eq, ok, lines = H.test, H.eq, H.ok, H.lines

-- An editor on a fresh memfs, with one document holding `text`.
local function make(text, script, files)
    local fs = H.memfs(files or {})
    fileio.fs = fs
    local host = H.host(script)
    local ed = Editor.new(host)
    if text then
        fs.files["/t/a.txt"] = text
        fs.dirs["/t"] = true
        ed:open_path("/t/a.txt")
    else
        ed:new_file()
    end
    return ed, fs, host
end

local function buf_lines(ed) return ed.doc.buf.lines end
local function cur(ed) return ed.doc.cy, ed.doc.cx end

-- ── textutil ─────────────────────────────────────────────────────────────────

test("utf8 stepping", function()
    local s = "a\195\169b\226\128\153c"   -- a é b ' c
    eq(tu.next_pos(s, 1), 2)
    eq(tu.next_pos(s, 2), 4)
    eq(tu.next_pos(s, 5), 8)
    eq(tu.prev_pos(s, 8), 5)
    eq(tu.prev_pos(s, 4), 2)
    eq(tu.prev_pos(s, 2), 1)
    -- a stray continuation byte is one char
    eq(tu.next_pos("\128x", 1), 2)
end)

test("cells: tabs, non-ascii, columns", function()
    local info = tu.cells("\tab", 4)
    eq(info.text, "    ab")
    eq(tu.col_of("\tab", 2, 4), 4)
    eq(tu.x_of_col("\tab", 2, 4), 1)   -- inside the tab
    eq(tu.x_of_col("\tab", 4, 4), 2)
    local s = "x\195\169y"
    eq(tu.cells(s, 4).text, "xey")
    eq(tu.col_of(s, 4, 4), 2)
    eq(tu.x_of_col(s, 2, 4), 4)
    eq(tu.cells("a\1b", 4).text, "a?b")
    ok(tu.cells("a\1b", 4).dim[2])
    eq(tu.col_of("abc", 4, 4), 3)
end)

test("wrap segments", function()
    local segs = tu.wrap_segments("hello world this is", 8)
    eq(segs[1], 0)
    eq(segs[2], 6)   -- after "hello "
    eq(#tu.wrap_segments("short", 8), 1)
    local long = string.rep("x", 20)
    local s2 = tu.wrap_segments(long, 8)
    eq(#s2, 3)
end)

test("word motion", function()
    local l = "foo bar.baz  qux"
    eq(tu.next_word(l, 1), 5)
    eq(tu.next_word(l, 5), 8)
    eq(tu.next_word(l, 8), 9)
    eq(tu.prev_word(l, 14), 9)
    eq(tu.prev_word(l, 5), 1)
end)

-- ── buffer ───────────────────────────────────────────────────────────────────

test("buffer insert/delete multiline and undo", function()
    local b = Buffer.new({ "hello", "world" })
    b:begin("edit", 1, 3)
    local y, x = b:insert(1, 3, "XX\nYY")
    b:finish(y, x)
    lines(b.lines, { "heXX", "YYllo", "world" })
    eq(y, 2); eq(x, 3)
    b:begin("edit", 1, 2)
    local t = b:delete(1, 2, 3, 2)
    b:finish(1, 2)
    eq(t, "eXX\nYYllo\nw")
    lines(b.lines, { "horld" })
    b:undo()
    lines(b.lines, { "heXX", "YYllo", "world" })
    b:undo()
    lines(b.lines, { "hello", "world" })
    b:redo(); b:redo()
    lines(b.lines, { "horld" })
end)

test("buffer modified tracks the save point", function()
    local b = Buffer.new({ "a" })
    ok(not b:modified())
    b:insert(1, 2, "b")
    ok(b:modified())
    b:mark_saved()
    ok(not b:modified())
    b:insert(1, 3, "c")
    ok(b:modified())
    b:undo()
    ok(not b:modified(), "undo back to the save")
    b:undo()
    ok(b:modified(), "undo past the save")
end)

test("buffer set_line records minimal change", function()
    local b = Buffer.new({ "local x = 1" })
    b:set_line(1, "local y = 1")
    eq(b.lines[1], "local y = 1")
    b:undo()
    eq(b.lines[1], "local x = 1")
end)

-- ── editing ──────────────────────────────────────────────────────────────────

test("typing and word-level undo", function()
    local ed = make(nil)
    ed:type("hello world")
    lines(buf_lines(ed), { "hello world" })
    ed:key("C-z")
    lines(buf_lines(ed), { "hello" })
    ed:key("C-z")
    lines(buf_lines(ed), { "" })
    ed:key("C-y")
    lines(buf_lines(ed), { "hello" })
end)

test("enter auto-indents, and after an opener adds a level", function()
    local ed = make(nil)
    ed.settings.expand_tabs = true
    ed.doc.lang = syntax.get("lua"); ed.doc.lang_key = "lua"
    ed:type("if x then\nfoo()\n")
    lines(buf_lines(ed), { "if x then", "    foo()", "    " })
end)

test("enter between braces puts the closer on its own line", function()
    local ed = make(nil)
    ed.doc.lang = syntax.get("c"); ed.doc.lang_key = "c"
    ed:type("f() {}")
    ed:key("left")
    ed:key("enter")
    lines(buf_lines(ed), { "f() {", "\t", "}" })
    eq(ed.doc.cy, 2); eq(ed.doc.cx, 2)
end)

test("closing brace on an indented line dedents", function()
    local ed = make(nil)
    ed.doc.lang = syntax.get("c"); ed.doc.lang_key = "c"
    ed:type("x {\n")
    ed:type("}")
    lines(buf_lines(ed), { "x {", "}" })
end)

test("backspace joins lines and deletes utf8 chars whole", function()
    local ed = make("ab\n\195\169x\n")
    ed.doc.cy, ed.doc.cx = 2, 3
    ed:key("bksp")
    lines(buf_lines(ed), { "ab", "x" })
    ed:key("bksp")
    lines(buf_lines(ed), { "abx" })
    eq(ed.doc.cx, 3)
end)

test("smart backspace with spaces removes a level", function()
    local ed = make(nil)
    ed.settings.expand_tabs = true
    ed:key("tab")
    lines(buf_lines(ed), { "    " })
    ed:key("char", " ")
    ed:key("bksp")
    lines(buf_lines(ed), { "    " })
    ed:key("bksp")
    lines(buf_lines(ed), { "" })
end)

test("cut lines accumulate, paste puts them back", function()
    local ed = make("one\ntwo\nthree\nfour\n")
    ed:key("C-k"); ed:key("C-k")
    lines(buf_lines(ed), { "three", "four" })
    eq(ed.clip.text, "one\ntwo\n")
    ed:key("down")
    ed:key("C-u")
    lines(buf_lines(ed), { "three", "one", "two", "four" })
    ed:key("C-z")
    lines(buf_lines(ed), { "three", "four" })
end)

test("mark, move, copy, paste", function()
    local ed = make("hello world\n")
    ed:key("C-space")
    for _ = 1, 5 do ed:key("right") end
    eq(ed:selected_text(), "hello")
    ed:key("C-c")
    ok(not ed:selection(), "copy clears the mark")
    ed:key("end")
    ed:key("C-v")
    lines(buf_lines(ed), { "hello worldhello" })
end)

test("select all then type replaces everything", function()
    local ed = make("a\nb\nc")
    ed:key("C-a")
    ed:type("z")
    lines(buf_lines(ed), { "z" })
end)

test("a transient selection goes on a move", function()
    local ed = make("abc def\n")
    ed:key("C-a")
    ed:key("left")
    ok(not ed:selection())
    eq(ed.doc.cy, 1); eq(ed.doc.cx, 1)
end)

test("indent and unindent a selection", function()
    local ed = make("a\nb\nc\n")
    ed:key("C-space"); ed:key("down"); ed:key("down")
    ed:key("tab")
    lines(buf_lines(ed), { "\ta", "\tb", "c" })
    ed:key("A-tab")
    lines(buf_lines(ed), { "a", "b", "c" })
end)

test("duplicate and move lines", function()
    local ed = make("one\ntwo\n")
    ed:key("C-d")
    lines(buf_lines(ed), { "one", "one", "two" })
    eq(ed.doc.cy, 2)
    ed:key("A-down")
    lines(buf_lines(ed), { "one", "two", "one" })
    eq(ed.doc.cy, 3)
    ed:key("A-up"); ed:key("A-up")
    lines(buf_lines(ed), { "one", "one", "two" })
    eq(ed.doc.cy, 1)
end)

test("comment toggle (lua)", function()
    local ed = make("  a = 1\n  b = 2\n")
    ed.doc.path = "/t/a.lua"; ed.doc.lang = syntax.get("lua"); ed.doc.lang_key = "lua"
    ed:key("C-space"); ed:key("down"); ed:key("down")
    ed:key("C-/")
    lines(buf_lines(ed), { "  -- a = 1", "  -- b = 2" })
    ed:key("C-/")
    lines(buf_lines(ed), { "  a = 1", "  b = 2" })
end)

test("justify a paragraph", function()
    local ed = make("one two three\nfour five six seven\n\nnext\n")
    ed.settings.fill_col = 10
    ed:key("C-j")
    lines(buf_lines(ed), { "one two", "three four", "five six", "seven", "", "next" })
end)

test("justify keeps a comment prefix", function()
    local ed = make("-- aaa bbb ccc ddd\n")
    ed.settings.fill_col = 12
    ed:key("C-j")
    lines(buf_lines(ed), { "-- aaa bbb", "-- ccc ddd" })
end)

test("overwrite mode", function()
    local ed = make("abc\n")
    ed:key("insert")
    ed:type("XY")
    lines(buf_lines(ed), { "XYc" })
end)

test("delete word back and forward", function()
    local ed = make("foo bar baz\n")
    ed.doc.cx = 8
    ed:key("C-bksp")
    lines(buf_lines(ed), { "foo  baz" })
    ed:key("C-del")
    lines(buf_lines(ed), { "foo baz" })
end)

-- ── search and replace ───────────────────────────────────────────────────────

test("find, find next, wraps", function()
    local ed = make("foo\nbar foo\nfoo\n", { prompt = { "foo" } })
    ed.doc.cy, ed.doc.cx = 2, 1
    ed:key("C-f")
    eq(ed.doc.my, 2); eq(ed.doc.mx, 5)
    ed:key("C-g")
    eq(ed.doc.cy, 3); eq(ed.doc.mx, 1)
    ed:key("C-g")
    eq(ed.doc.cy, 1)
    eq(ed.msg, "Search wrapped  (1 of 3)")
    ed:key("C-S-g")
    eq(ed.doc.cy, 3)
end)

test("find is case-insensitive unless toggled; whole words", function()
    local ed = make("Foo food foo\n", { prompt = { "foo", "foo" } })
    ed:key("C-f")
    eq(ed.doc.mx, 1)
    ed.search.word = true
    ed.search.case = true
    ed.doc.cy, ed.doc.cx = 1, 1
    ed:clear_mark()
    ed:key("C-f")
    eq(ed.doc.mx, 10)
end)

test("find not found", function()
    local ed = make("abc\n", { prompt = { "zzz" } })
    ed:key("C-f")
    eq(ed.msg, "Not found: zzz")
    ok(not ed:selection())
end)

test("replace all, one undo", function()
    local ed = make("a cat, a cat\ncat\n", { prompt = { "cat", "dog" }, ask = { "a" } })
    ed:key("C-r")
    lines(buf_lines(ed), { "a dog, a dog", "dog" })
    eq(ed.msg, "Replaced 3 matches")
    ed:key("C-z")
    lines(buf_lines(ed), { "a cat, a cat", "cat" })
end)

test("replace asks per match and wraps around once", function()
    local ed = make("x1 x2\nx3\n", { prompt = { "x", "y" }, ask = { "y", "n", "y" } })
    ed.doc.cy, ed.doc.cx = 1, 4
    ed:key("C-r")
    -- from x2: y, x3: n, then wraps to x1: y
    lines(buf_lines(ed), { "y1 y2", "x3" })
end)

test("replace with lua pattern captures", function()
    local ed = make("key=val\n", { prompt = { "(%w+)=(%w+)", "%2=%1" }, ask = { "a" } })
    ed.search.pattern = true
    ed:key("C-r")
    lines(buf_lines(ed), { "val=key" })
end)

test("goto line and column", function()
    local ed = make("a\nb\nc\nd\n", { prompt = { "3:1", "-1", "nope" } })
    ed:key("C-l")
    eq(ed.doc.cy, 3)
    ed:key("C-l")
    eq(ed.doc.cy, 4)
    ed:key("C-l")
    ok(ed.msg_err)
end)

test("matching bracket", function()
    local ed = make("f(a, {b}\n)\n")
    ed.doc.cx = 2
    ed:key("A-]")
    eq(ed.doc.cy, 2); eq(ed.doc.cx, 1)
    ed:key("A-]")
    eq(ed.doc.cy, 1); eq(ed.doc.cx, 2)
end)

-- ── files ────────────────────────────────────────────────────────────────────

test("save keeps a trailing newline and writes atomically", function()
    local ed, fs = make("one\ntwo\n")
    ed:type("X")
    ok(ed.doc.buf:modified())
    ed:key("C-s")
    eq(fs.files["/t/a.txt"], "Xone\ntwo\n")
    ok(not fs.files["/t/a.txt~new"])
    ok(not ed.doc.buf:modified())
end)

test("no trailing newline stays that way; CRLF round trip", function()
    local ed, fs = make("a\r\nb")
    ok(ed.doc.crlf)
    lines(buf_lines(ed), { "a", "b" })
    ed:type("Z")
    ed:key("C-s")
    eq(fs.files["/t/a.txt"], "Za\r\nb")
end)

test("save untitled prompts for a name relative to the last dir", function()
    local ed, fs = make(nil, { prompt = { "notes.txt" } })
    ed.last_dir = "/docs"
    fs.dirs["/docs"] = true
    ed:type("hi")
    ed:key("C-s")
    eq(fs.files["/docs/notes.txt"], "hi\n")
    eq(ed.doc.path, "/docs/notes.txt")
end)

test("save as: // restarts at the root; a missing folder is made", function()
    local ed, fs = make(nil, { prompt = { "/data/editor//new/dir/n.txt" }, ask = { "y" } })
    ed:type("x")
    ed:key("C-s")
    eq(fs.files["/new/dir/n.txt"], "x\n")
end)

test("save as onto an existing file asks", function()
    local ed, fs = make("x\n", { prompt = { "/t/b.txt" }, ask = { "n" } }, { ["/t/b.txt"] = "old" })
    ed:key("C-S-s")
    eq(fs.files["/t/b.txt"], "old")
    eq(ed.msg, "Not saved")
end)

test("a failed write leaves the file alone", function()
    local ed, fs = make("keep\n")
    ed:type("X")
    fs.short_write = true
    ed:key("C-s")
    eq(fs.files["/t/a.txt"], "keep\n")
    ok(ed.msg_err)
    ok(ed.doc.buf:modified())
end)

test("backup on save", function()
    local ed, fs = make("v1\n")
    ed.settings.backup = true
    ed:type("2")
    ed:key("C-s")
    eq(fs.files["/t/a.txt~"], "v1\n")
    eq(fs.files["/t/a.txt"], "2v1\n")
end)

test("open a second file, switch, close asks to save", function()
    local ed, fs = make("first\n", { browse = { "/t/b.txt" }, ask = { "c", "n" } },
        { ["/t/b.txt"] = "second\n" })
    ed:key("C-o")
    eq(#ed.docs, 2)
    eq(ed.doc.path, "/t/b.txt")
    ed:type("!")
    ed:key("C-q")            -- cancel
    eq(#ed.docs, 2)
    ed:key("C-q")            -- no
    eq(#ed.docs, 1)
    eq(ed.doc.path, "/t/a.txt")
    eq(fs.files["/t/b.txt"], "second\n")
end)

test("opening into a pristine untitled doc replaces it", function()
    local ed = make(nil, { browse = { "/t/b.txt" } }, { ["/t/b.txt"] = "b\n" })
    ed:key("C-o")
    eq(#ed.docs, 1)
end)

test("closing the last file quits", function()
    local ed = make("x\n")
    ed:key("C-q")
    ok(ed.quit)
end)

-- the start screen's rows, and the one selected
local function home_rows(items, opts)
    local out = {}
    for i, it in ipairs(items) do out[i] = (i == opts.selected and "> " or "") .. it.label end
    return out
end

test("esc in a file: the start screen, the file still open; esc there quits", function()
    local rows
    local ed, fs = make("x\n", { pick = { function(_, items, opts) rows = home_rows(items, opts); return opts.selected end,
        false }, ask = { "c", "n" } }, { ["/t/b.txt"] = "b\n" })
    fs.mkdir("/data/editor")
    local a = ed.doc
    ed:open_path("/t/b.txt"); local b = ed.doc
    ed:switch_to(a); ed:type("new"); ed:key("esc")
    lines(rows, { "New file", "Open a file...", "> a.txt [+]", "b.txt" })
    eq(ed.doc, a); ok(not ed.quit); eq(#ed.docs, 2); eq(a.buf:line(1), "newx")
    eq(#ed:recoveries(), 1, "kept while the screen is up, and not offered there")
    ed:key("C-z"); eq(a.buf:line(1), "x", "undo is still there"); ed:key("C-y")
    ed:key("esc"); ok(not ed.quit, "asked, and cancelled"); ok(#ed.docs >= 1)
    ed.host.script.pick = { false }
    ed:key("esc"); ok(ed.quit); eq(ed.recent[1].path, "/t/a.txt")
end)

test("start screen: the browser's esc comes back to it", function()
    local seen = {}
    local function look(answer)
        return function(_, items, opts) seen[#seen + 1] = home_rows(items, opts)[opts.selected]; return answer end
    end
    local ed = make(nil, { browse = { false, false, "/t/b.txt" }, pick = { look(2), look(2) } }, { ["/t/b.txt"] = "b\n" })
    ed:home(true)
    lines(seen, { "> New file", "> Open a file..." })
    eq(ed.doc.path, "/t/b.txt"); eq(#ed.docs, 1)
end)

test("start screen: esc quits at once with nothing open; new file uses the empty one", function()
    local ed = make(nil, { browse = { false }, pick = { false } })
    ed:home(true); ok(ed.quit)
    ed = make(nil, { pick = { 1, 1 } })
    ed:key("esc"); eq(#ed.docs, 1); ok(not ed.quit)
    ed:type("x"); ed:key("esc"); eq(#ed.docs, 2); eq(ed.doc.buf:line(1), "")
end)

test("start screen: gives way to the system menu, and shows an error in the editor", function()
    local ed = make("x\n", { pick = { false } })
    local waiting = false
    ed.host.pending = function() return waiting end
    ed.host.pick = function() waiting = "save"; return nil end
    ed:key("esc"); ok(not ed.quit); eq(#ed.docs, 1)
    ed = make("x\n", { pick = { 4 } }, { ["/t/d/x"] = "" })
    ed.recent = { { path = "/t/d", y = 1, x = 1 } }
    ed:key("esc"); ok(ed.msg_err); eq(ed.doc.path, "/t/a.txt")
end)

test("esc clears a selection first", function()
    local ed = make("x\n")
    ed:key("C-a")
    ed:key("esc")
    ok(not ed.quit)
    ok(not ed:selection())
end)

test("big files open read-only in the pager", function()
    local parts = {}
    for i = 1, 1000 do parts[#parts + 1] = "line " .. i end
    local text = table.concat(parts, "\n") .. "\n"
    local old = Editor.EDIT_LIMIT
    Editor.EDIT_LIMIT = 1000
    local ed = make(text, { prompt = { "line 777" } })
    Editor.EDIT_LIMIT = old
    ok(ed.doc.readonly)
    eq(ed.doc.buf:count(), 1000)
    eq(ed.doc.buf:line(500), "line 500")
    eq(ed.doc.buf:line(1), "line 1")
    eq(ed.doc.buf:line(1000), "line 1000")
    ed:type("x")
    ok(ed.msg_err)
    ed:key("C-f")
    eq(ed.doc.cy, 777)
end)

test("restores the cursor of a recent file", function()
    local ed, fs = make("a\nb\nc\n")
    ed.doc.cy = 3
    ed:key("C-q")
    local ed2 = Editor.new(H.host())
    ed2:load_state(ed:state_text())
    ed2:open_path("/t/a.txt")
    eq(ed2.doc.cy, 3)
end)

test("state round trip", function()
    local ed = make(nil)
    ed.settings.wrap = true
    ed.settings.tab_width = 8
    ed.hist.find = { "b", "a" }
    ed.last_dir = "/x y"
    local ed2 = Editor.new(H.host())
    ed2:load_state(ed:state_text())
    eq(ed2.settings.wrap, true)
    eq(ed2.settings.tab_width, 8)
    eq(ed2.hist.find[1], "b")
    eq(ed2.hist.find[2], "a")
    eq(ed2.last_dir, "/x y")
end)

-- ── view ─────────────────────────────────────────────────────────────────────

test("view shows lines and places the cursor", function()
    local ed = make("hello\n\tworld\n")
    ed.doc.cy, ed.doc.cx = 2, 2
    local rows, cx, cy = View.render(ed)
    eq(View.strip(rows[1]):gsub("%s+$", ""), "hello")
    eq(View.strip(rows[2]):gsub("%s+$", ""), "    world")
    eq(cx, 4); eq(cy, 1)
end)

test("view with line numbers", function()
    local ed = make("a\nb\n")
    ed.settings.line_numbers = true
    ed.doc.cy, ed.doc.cx = 2, 2
    local rows, cx = View.render(ed)
    eq(View.strip(rows[1]), " 1 a")
    eq(cx, 4)
end)

test("no wrap: scrolls horizontally", function()
    local ed = make(string.rep("x", 100) .. "\n")
    ed:key("end")
    local rows, cx = View.render(ed)
    ok(ed.doc.left > 0)
    ok(cx < 53)
end)

test("no wrap: lines past the edges are marked", function()
    local ed = make(string.rep("x", 60) .. "\nshort\n")
    eq(View.text(ed)[1], string.rep("x", 52) .. ">")
    ed:key("end")
    local t = View.text(ed)
    eq(t[1]:sub(1, 1), "<")
    eq(t[1]:sub(-1), "x")
end)

test("wrap: up/down move by screen rows", function()
    local ed = make(string.rep("abcd ", 30) .. "\nend\n")
    ed.settings.wrap = true
    ed:scroll_to_cursor()
    local t = View.text(ed)
    ok(#t[1] <= 53)
    ok(t[2] ~= "")
    ed:key("down")
    eq(ed.doc.cy, 1)
    ok(ed.doc.cx > 40)
    ed:key("down"); ed:key("down")
    eq(ed.doc.cy, 2)
end)

test("scrolls down to keep the cursor visible", function()
    local parts = {}
    for i = 1, 100 do parts[i] = "l" .. i end
    local ed = make(table.concat(parts, "\n"))
    for _ = 1, 30 do ed:key("down") end
    eq(ed.doc.cy, 31)
    eq(ed.doc.top_y, 31 - 23 + 1)
    local t = View.text(ed)
    eq(t[23], "l31")
    ed:key("pgdn")
    ok(ed.doc.cy > 50)
end)

test("view: whitespace display", function()
    local ed = make("a\t b  \n")
    ed.settings.whitespace = true
    ed.doc.cy = 1
    eq(View.text(ed)[1], "a>   b..")
end)

test("view: selection and syntax colours land on the right text", function()
    local ed = make("local hello\n")
    ed.doc.path = "/t/a.lua"; ed.doc.lang = syntax.get("lua"); ed.doc.lang_key = "lua"
    ed.settings.hl_line = false
    ed.doc.my, ed.doc.mx, ed.doc.cy, ed.doc.cx = 1, 8, 1, 11
    local row = View.render(ed)[1]
    local kw = require("rows").fg_code(View.theme.kw)
    local sel = require("rows").bg_code(View.theme.sel_bg)
    ok(row:find(kw .. require("rows").bg_code(View.theme.bg) .. "local", 1, true), row)
    ok(row:find(sel .. "ell", 1, true), row)
    eq(View.strip(row), "local hello")
end)

test("view: a selected line end shows one cell", function()
    local ed = make("ab\ncd\n")
    ed.settings.hl_line = false
    ed.doc.my, ed.doc.mx, ed.doc.cy, ed.doc.cx = 1, 1, 2, 1
    local t = View.text(ed)
    eq(View.strip(View.render(ed)[1]), "ab ")
end)

test("view: warming the next page leaves the shown rows alone", function()
    local parts = {}
    for i = 1, 80 do parts[i] = "local x" .. i .. " = " .. i end
    local ed = make(table.concat(parts, "\n"))
    ed.doc.lang = syntax.get("lua"); ed.doc.lang_key = "lua"
    local before = View.text(ed)
    local y, seg = View.warm(ed, 24, 1, 23)
    eq(y, 47)
    eq(View.warm(ed, 70, 1, 23), nil)
    local _, _, _, changed = View.render(ed)
    for r = 1, 23 do ok(not changed[r], "row " .. r .. " changed") end
    lines(View.text(ed), before)
end)

test("syntax: lua tokens and block comment state", function()
    local lang = syntax.get("lua")
    local spans = {}
    local st = syntax.highlight(lang, 'local s = "x" -- hi', "", spans)
    eq(st, "")
    eq(spans[1][3], "kw")
    eq(spans[2][3], "str")
    eq(spans[3][3], "com")
    st = syntax.highlight(lang, "x = 1 --[[ open", "", {})
    eq(st, "c:]]")
    st = syntax.highlight(lang, "still ]] y", st, {})
    eq(st, "")
    eq(syntax.next_state("lua", lang, "plain line", ""), "")
end)

test("syntax: detection", function()
    eq(syntax.detect("/a/b.lua"), "lua")
    eq(syntax.detect("/a/Makefile"), "make")
    eq(syntax.detect("/a/x", "#!/usr/bin/env python3"), "python")
    eq(syntax.detect("/a/x.unknown"), "text")
end)

test("view caches syntax state across lines", function()
    local ed = make("a --[[\nb\n]] c\n")
    ed.doc.path = "/t/a.lua"; ed.doc.lang = syntax.get("lua"); ed.doc.lang_key = "lua"
    eq(ed:syn_state(2), "c:]]")
    eq(ed:syn_state(4), "")
    ed.doc.cy, ed.doc.cx = 1, 3
    ed:type("x")
    eq(ed:syn_state(2), "c:]]")
end)

test("palette runs a command", function()
    local ed = make("x\n", { pick = { function(title, items)
        for i, it in ipairs(items) do if it.id == "toggle_wrap" then return i end end
    end } })
    ed:key("f1")
    eq(ed.settings.wrap, true)
end)

test("word completion, nearest first, cycling", function()
    local ed = make("alpha alphabet\nalpine\n\n")
    ed.doc.cy, ed.doc.cx = 3, 1
    ed:type("al")
    ed:key("C-]")
    eq(ed.doc.buf:line(3), "alpine")
    ed:key("C-]")
    eq(ed.doc.buf:line(3), "alpha")
    ed:key("C-]")
    eq(ed.doc.buf:line(3), "alphabet")
    ed:key("C-z")
    eq(ed.doc.buf:line(3), "al")
end)

test("incremental find moves as you type; Esc goes back", function()
    local ed
    ed = make("one two\nthree two\n", { prompt = {
        function(label, default, opts)
            opts.on_change("t")
            eq(ed.doc.my, 1); eq(ed.doc.mx, 5)
            opts.on_change("th")
            eq(ed.doc.cy, 2); eq(ed.doc.mx, 1)
            opts.on_change("thx")
            ok(not ed:selection())
            return nil
        end,
        function(label, default, opts)
            opts.on_change("thr")
            return "thr"
        end } })
    ed:key("C-f")
    eq(ed.doc.cy, 1); eq(ed.doc.cx, 1)
    ok(not ed:selection())
    ed:key("C-f")
    eq(ed.doc.cy, 2); eq(ed.doc.mx, 1); eq(ed.doc.cx, 4)
    eq(ed.search.text, "thr")
end)

test("bookmarks move with the text and jump", function()
    local ed = make("a\nb\nc\nd\n")
    ed.doc.cy = 3
    ed:key("A-insert")
    ok(ed.doc.buf:is_marked(3))
    ed.doc.cy, ed.doc.cx = 1, 1
    ed:key("enter")                  -- a line above: the mark moves down
    ok(ed.doc.buf:is_marked(4))
    ed.doc.cy, ed.doc.cx = 1, 1
    ed:key("A-pgdn")
    eq(ed.doc.cy, 4)
    local _, gutter = ed:geometry()
    eq(gutter, 1)
    eq(View.text(ed)[4], "*c")
end)

test("macro: record keys, play them as one undo", function()
    local ed = make("x\ny\nz\n")
    ed:key("f8")
    ed:key("home"); ed:type("- "); ed:key("down")
    ed:key("f8")
    eq(#ed.macro, 4)
    ed:key("f9"); ed:key("f9")
    lines(buf_lines(ed), { "- x", "- y", "- z" })
    ed:key("C-z")
    lines(buf_lines(ed), { "- x", "- y", "z" })
end)

test("indentation is detected per file", function()
    local ed = make("a\n  b\n    c\n  d\n")
    eq(ed.doc.indent_spaces, true); eq(ed.doc.indent_width, 2)
    ed.doc.cy, ed.doc.cx = 2, 3
    ed:key("tab")
    eq(ed.doc.buf:line(2), "    b")
    local ed2 = make("x\n\ty\n\tz\n\t\tw\n")
    eq(ed2.doc.indent_spaces, false)
    local ed3 = make("x\n")
    eq(ed3.doc.indent_spaces, nil)
end)

test("recovery copies: written when modified, dropped on save, reopened", function()
    local ed, fs = make("one\n")
    fs.dirs["/data/editor"] = true
    eq(ed:autosave(), 0)
    ed:type("X")
    eq(ed:autosave(), 1)
    eq(ed:autosave(), 0)                       -- up to date
    local rec = ed:recoveries()
    eq(#rec, 1)
    eq(rec[1].path, "/t/a.txt")
    -- the next start: the copy opens as a modified document
    local ed2 = Editor.new(H.host())
    local d = ed2:open_recovery(rec[1])
    eq(d.buf:line(1), "Xone")
    ok(d.buf:modified())
    eq(d.path, "/t/a.txt")
    ed:key("C-s")
    eq(#ed:recoveries(), 0)
end)

test("recovery: an untitled file, then dropped when closed unsaved", function()
    local ed, fs = make(nil, { ask = { "n" } })
    fs.dirs["/data/editor"] = true
    ed:type("draft")
    eq(ed:autosave(), 1)
    local rec = ed:recoveries()
    eq(rec[1].path, nil)
    eq(rec[1].name, "Untitled")
    ed:key("C-q")
    eq(#ed:recoveries(), 0)
end)

test("find shows which match of how many", function()
    local ed = make("a x\nx\nb x\n", { prompt = { "x" } })
    ed:key("C-f")
    eq(ed.msg, "1 of 3")
    ed:key("C-g")
    eq(ed.msg, "2 of 3")
end)

test("back and forward after jumps", function()
    local parts = {}
    for i = 1, 50 do parts[i] = "l" .. i end
    local ed = make(table.concat(parts, "\n"), { prompt = { "40" } })
    ed.doc.cy = 5
    ed:key("C-l")
    eq(ed.doc.cy, 40)
    ed:key("C-home")
    eq(ed.doc.cy, 1)
    ed:key("A-left")
    eq(ed.doc.cy, 40)
    ed:key("A-left")
    eq(ed.doc.cy, 5)
    ed:key("A-right")
    eq(ed.doc.cy, 40)
end)

test("syntax check: lua error jumps to its line; saving reports it", function()
    local ed = make("local a = 1\nlocal = 2\n")
    ed.doc.path = "/t/a.lua"; ed.doc.lang = syntax.get("lua"); ed.doc.lang_key = "lua"
    ed:key("C-t")
    eq(ed.doc.cy, 2)
    ok(ed.msg:find("^Line 2: "), ed.msg)
    ed:key("end")
    ed:type("=")
    ed:key("C-s")
    ok(ed.msg:find("^Saved, but line 2"), ed.msg)
    ed.doc.buf:set_line(2, "local b = 2")
    ed:key("C-t")
    eq(ed.msg, "Lua syntax OK")
end)

test("hard wrap while typing", function()
    local ed = make(nil)
    ed.settings.hard_wrap = true
    ed.settings.fill_col = 10
    ed:type("  one two three")
    lines(buf_lines(ed), { "  one two", "  three" })
    eq(ed.doc.cy, 2); eq(ed.doc.cx, 8)
    ed:key("C-z")
    lines(buf_lines(ed), { "  one two" })
end)

test("auto-pair: pairs, steps over, deletes empty pairs", function()
    local ed = make(nil)
    ed.settings.auto_pair = true
    ed:type("f(")
    lines(buf_lines(ed), { "f()" })
    eq(ed.doc.cx, 3)
    ed:type("x)")
    lines(buf_lines(ed), { "f(x)" })
    eq(ed.doc.cx, 5)
    ed:type(" (")
    ed:key("bksp")
    lines(buf_lines(ed), { "f(x) " })
    ed:type("it's")
    lines(buf_lines(ed), { "f(x) it's" })
end)

test("view only stops edits", function()
    local ed = make("x\n")
    ed:run("view_only")
    ed:type("a")
    lines(buf_lines(ed), { "x" })
    ok(ed.msg_err)
end)

test("find in files lists matches and opens one at its line", function()
    local files = {
        ["/p/a.lua"] = "local x = 1\nprint(x)\n",
        ["/p/sub/b.txt"] = "nothing\nhere x marks\n",
        ["/p/img.png"] = "x x x",
        ["/p/.git/c"] = "x",
    }
    local ed = make(nil, { prompt = { "x", "/p" }, pick = { function(title, items)
        eq(#items, 3)
        eq(items[3].label, "b.txt:2  here x marks")
        return 3
    end } }, files)
    ed:key("C-S-f")
    eq(ed.doc.path, "/p/sub/b.txt")
    eq(ed.doc.cy, 2)
    eq(ed:selected_text(), "x")
end)

test("cut to end of line and file; insert by code", function()
    local ed = make("abc\ndef\nghi\n", { prompt = { "U+00E9" } })
    ed.doc.cx = 2
    ed:key("A-k")
    lines(buf_lines(ed), { "a", "def", "ghi" })
    eq(ed.clip.text, "bc")
    ed.doc.cy, ed.doc.cx = 2, 2
    ed:key("A-t")
    lines(buf_lines(ed), { "a", "d" })
    eq(ed.clip.text, "ef\nghi")
    ed:key("A-v")
    eq(ed.doc.buf:line(2), "d\195\169")
end)

test("write the selection to a file", function()
    local ed, fs = make("one\ntwo\nthree\n", { prompt = { "part.txt" } })
    ed:key("C-space"); ed:key("down"); ed:key("down")
    ed:run("write_selection")
    eq(fs.files["/t/part.txt"], "one\ntwo\n")
end)

test("user key bindings", function()
    local bad = Editor.load_keys("# mine\nbind C-q quit\nunbind C-z\nbind C-x nonsense\n")
    eq(#bad, 1)
    eq(Editor.KEYMAP["C-q"], "quit")
    eq(Editor.KEYMAP["C-z"], nil)
    Editor.KEYMAP["C-q"] = "close"; Editor.KEYMAP["C-z"] = "undo"
    table.remove(Editor.CMDS.quit.keys, 1)
end)

-- ── Regressions from the review of 2026-11-21 ──

test("review: undo and redo inside a macro play back as recorded", function()
    local ed = make("x\n")
    ed:key("end")
    ed:key("f8"); ed:type("a"); ed:key("C-y"); ed:key("f8")
    ed:key("C-z")
    ed:key("f9")
    ok(ed.doc.cy and ed.doc.cx, "cursor set")
    ed:key("right")
    local ed2 = make("x\n")
    ed2:key("end")
    ed2:key("f8"); ed2:type("a\nb"); ed2:key("C-z"); ed2:key("f8")
    lines(buf_lines(ed2), { "xa", "" })
    ed2:key("f9")
    lines(buf_lines(ed2), { "xa", "a", "" })
    ed2:key("C-z")
    lines(buf_lines(ed2), { "xa", "" })
end)

test("review: copy, find twice and macros in a read-only file", function()
    local parts = {}
    for i = 1, 300 do parts[i] = "row " .. i end
    local old = Editor.EDIT_LIMIT
    Editor.EDIT_LIMIT = 100
    local ed = make(table.concat(parts, "\n") .. "\n", { prompt = { "row 2", "row 3" } })
    Editor.EDIT_LIMIT = old
    ok(ed.doc.readonly)
    eq(ed.doc.buf:count(), 300)
    ed:key("C-f")
    ed:key("C-c")
    eq(ed.clip.text, "row 2")
    ed:key("C-f")
    eq(ed.doc.cy, 3)
    ed:key("f8"); ed:key("down"); ed:key("f8")
    ed:key("f9")
    ok(not ed.playing)
end)

test("review: a ^ pattern matches only at the line start", function()
    local ed = make("abc\nfoofoo\n", { prompt = { "^.", "X", "^foo" }, ask = { "a" } })
    ed.search.pattern = true
    ed:key("C-r")
    lines(buf_lines(ed), { "Xbc", "Xoofoo" })
    ed.doc.cy, ed.doc.cx = 2, 1
    ed.doc.buf:set_line(2, "foofoo")
    ed:key("C-f")
    eq(ed.doc.mx, 1)
    ed:key("C-g")
    eq(ed.doc.mx, 1)
end)

test("review: wrap mode, down across a tab at a wrap boundary", function()
    local ed = make(string.rep("a", 50) .. "\t" .. string.rep("b", 30) .. "\nend\n")
    ed.settings.wrap = true
    ed.settings.tab_width = 8
    ed:key("down")
    ok(ed.doc.cx > 51, "moved onto the second row")
    ed:key("down")
    eq(ed.doc.cy, 2)
end)

test("review: cutting the last lines keeps their order", function()
    local ed = make("a\nb\nc\n")
    ed.doc.cy = 3
    ed:key("C-k"); ed:key("C-k")
    lines(buf_lines(ed), { "a" })
    eq(ed.clip.text, "b\nc\n")
    ed:key("C-u")
    lines(buf_lines(ed), { "a", "b", "c" })
end)

test("review: justify keeps text that looks like a marker", function()
    local ed = make("The value is\n-5 degrees and\n#3 on the list\n\nsecond para\nhere\n")
    ed.settings.fill_col = 72
    ed:key("C-a")
    ed:key("C-j")
    lines(buf_lines(ed), { "The value is -5 degrees and #3 on the list", "", "second para here" })
end)

test("review: revert drops the recovery copy", function()
    local ed, fs = make("one\n", { ask = { "y" } })
    fs.dirs["/data/editor"] = true
    ed:type("X")
    ed:autosave()
    eq(#ed:recoveries(), 1)
    ed:run("revert")
    eq(#ed:recoveries(), 0)
end)

test("review: odd files round-trip byte for byte", function()
    for _, text in ipairs({ "\n", "\r\n", "a\r", "a\r\nb\r", "", "a\n\n" }) do
        local ed, fs = make(text)
        ed:type("Z"); ed:key("bksp")
        ed.doc.buf:mark_unsaved()
        ed:key("C-s")
        eq(fs.files["/t/a.txt"], text, string.format("%q", text))
    end
end)

test("review: a recovered CRLF file without a final newline stays so", function()
    local ed, fs = make("a\r\nb")
    fs.dirs["/data/editor"] = true
    ed:type("Z")
    ed:autosave()
    local ed2 = Editor.new(H.host())
    local d = ed2:open_recovery(ed:recoveries()[1])
    ed2:key("C-s")
    eq(fs.files["/t/a.txt"], "Za\r\nb")
end)

test("review: opening a file with a recovery copy offers it", function()
    local ed, fs = make("one\n")
    fs.dirs["/data/editor"] = true
    ed:type("X")
    ed:autosave()
    local ed2 = Editor.new(H.host({ ask = { "y" } }))
    ed2:open_path("/t/a.txt")
    eq(ed2.doc.buf:line(1), "Xone")
    ok(ed2.doc.buf:modified())
    local ed3 = Editor.new(H.host({ ask = { "n" } }))
    ed3:open_path("/t/a.txt")
    eq(ed3.doc.buf:line(1), "one")
    eq(#ed3:recoveries(), 0)
end)

-- ── Regressions from the second review ──

test("review2: cutting down to the last line keeps the order", function()
    local ed = make("L1\nL2\nL3\nL4\nL5\n")
    ed.doc.cy = 3
    ed:key("C-k"); ed:key("C-k"); ed:key("C-k")
    eq(ed.clip.text, "L3\nL4\nL5\n")
end)

test("review2: back lands on a character start; the mark moves with edits", function()
    local ed = make("ab\nz\n")
    ed.doc.cx = 2
    ed:key("C-end"); ed:key("up"); ed:key("home"); ed:key("del")
    ed:type("\195\169")      -- not via type: insert the two bytes as one char
    ed:key("A-left")
    ed:type("X")
    ok(utf8.len(ed.doc.buf:line(1)), "valid UTF-8: " .. ed.doc.buf:line(1))
    local ed2 = make("(\195\169\"\n")
    ed2.doc.cx = 2
    ed2:key("C-space")
    ed2:key("bksp")
    ed2:key("end")
    ed2:type('"')
    ok(utf8.len(ed2.doc.buf:line(1)), "valid UTF-8 after a selection delete")
end)

test("review2: keys.txt keeps the help list right", function()
    Editor.load_keys("bind C-t quit\nunbind C-s\n")
    local function has(id, k)
        for _, x in ipairs(Editor.CMDS[id].keys) do if x == k then return true end end
    end
    ok(not has("check", "C-t")); ok(has("quit", "C-t")); ok(not has("save", "C-s"))
    Editor.load_keys("bind C-t check\nbind C-s save\n")
    ok(has("check", "C-t")); ok(not has("quit", "C-t")); ok(has("save", "C-s"))
end)

test("review2: view only blocks undo", function()
    local ed = make("x\n")
    ed:type("XYZ")
    ed:run("view_only")
    ed:key("C-z")
    eq(ed.doc.buf:line(1), "XYZx")
end)

test("review2: a #! script passes the Lua check", function()
    local ed = make("#!/usr/bin/env lua\nprint(1)\n")
    ed.doc.lang, ed.doc.lang_key = syntax.get("lua"), "lua"
    eq((ed:check()), true)
end)

test("review2: justify leaves bullets, long comments and shebangs alone", function()
    local function j(text, width, lang)
        local ed = make(text)
        if lang then ed.doc.lang, ed.doc.lang_key = syntax.get(lang), lang end
        ed.settings.fill_col = width
        ed:key("C-a"); ed:key("C-j")
        return buf_lines(ed)
    end
    lines(j("  * one two three four\n", 12), { "  * one two", "    three", "    four" })
    lines(j("  * a\n  * b\n", 40), { "  * a", "  * b" })
    lines(j("--[[ text\nmore ]]\n", 40, "lua"), { "--[[ text more ]]" })
    lines(j(" * c one\n * c two\n", 40, "c"), { " * c one c two" })
end)

test("review2: insert by code refuses what it cannot encode", function()
    for _, code in ipairs({ "FFFFFFFF", "100000041", "0" }) do
        local ed = make("x\n", { prompt = { code } })
        ed:key("A-v")
        eq(ed.doc.buf:line(1), "x")
        ok(ed.msg_err)
    end
end)

test("goto percent", function()
    local ed = make(string.rep("l\n", 100), { prompt = { "50%" } })
    ed:key("C-l")
    eq(ed.doc.cy, 50)
end)

test("help lists every command once, in its section", function()
    local ed = make(nil)
    local seen = {}
    for _, it in ipairs(ed:palette_items()) do
        if it.header then ok(it.label ~= "Other", "a command has no section") end
        if it.id then
            ok(not seen[it.id], "listed twice: " .. it.id)
            seen[it.id] = true
        end
    end
    for _, id in ipairs(Editor.ORDER) do
        if not Editor.CMDS[id].hidden then ok(seen[id], "not listed: " .. id) end
    end
end)

test("every key binding names a command", function()
    for k, id in pairs(Editor.KEYMAP) do ok(Editor.CMDS[id], k .. " -> " .. id) end
end)

test("macro playback through a host key queue merges its undo steps", function()
    local ed = make("x\n")
    local queue = {}
    ed.host.feed_keys = function(list) for i = #list, 1, -1 do table.insert(queue, 1, list[i]) end end
    ed.host.records_keys = false
    ed:key("end")
    ed:key("f8"); ed:type("ab"); ed:key("f8")
    ed:key("f9")
    while #queue > 0 do local k = table.remove(queue, 1); ed:key(k[1], k[2]) end
    lines(buf_lines(ed), { "xabab" })
    ok(not ed.playing)
    ed:key("C-z")
    lines(buf_lines(ed), { "xab" })
end)

-- ── Running ──

local runner = require("runner")

-- An editor over files, with a host.run that notes what it was given.
local function run_ed(files, open, script)
    files["/data/editor/x"] = ""
    local ed, fs, host = make(nil, script, files)
    host.run = function(target, session)
        host.ran, host.session = target, session
        return false, "test"
    end
    for _, p in ipairs(open) do ok(ed:open_path(p), p) end
    return ed, fs, host
end
local function app_files()
    return { ["/p/app.json"] = "{}", ["/p/main.lua"] = "local a = 1\n",
             ["/p/lib/util.lua"] = "return {}\n", ["/q/one.lua"] = "local b = 2\n",
             ["/q/two.lua"] = "local c = 3\n", ["/q/notes.md"] = "hi\n" }
end

test("run: an app folder from any file in it, else the script", function()
    local ed, _, host = run_ed(app_files(), { "/p/lib/util.lua" })
    ed:key("f5"); eq(host.ran, "/p")
    ed:key("C-f5"); eq(host.ran, "/p/lib/util.lua")
    ed:open_path("/q/one.lua")
    ed:key("f5"); eq(host.ran, "/q/one.lua")
    eq(ed.msg, "Cannot run: test")
    host.ran = nil
    ed:open_path("/q/notes.md")
    ed:key("f5"); eq(host.ran, nil); ok(ed.msg_err)
end)

test("run: app.json with nothing to run is not an app folder", function()
    local ed, _, host = run_ed({ ["/p/app.json"] = "{}", ["/p/x.lua"] = "" }, { "/p/x.lua" })
    ed:key("f5"); eq(host.ran, "/p/x.lua")
end)

test("run: saves what it uses, keeps the rest unsaved, and all come back", function()
    local ed, fs, host = run_ed(app_files(), { "/q/one.lua", "/p/main.lua", "/p/lib/util.lua" })
    ed:type("--u ")                                      -- util.lua: used
    ed:switch_to(ed:find_doc("/q/one.lua")); ed:type("--o ")   -- not used
    ed:new_file(); ed:type("scratch")
    ed:switch_to(ed:find_doc("/p/main.lua"))
    ed.doc.cx = 7
    ed.doc.buf:toggle_mark(1)
    ed:key("f5")
    eq(host.ran, "/p")
    eq(fs.files["/p/lib/util.lua"], "--u return {}\n")
    eq(fs.files["/q/one.lua"], "local b = 2\n", "a file the run does not use")

    local ed2 = Editor.new(H.host({}))
    ed2:new_file()
    ok(runner.finish(ed2, host.session, nil))
    eq(#ed2.docs, 4)
    eq(ed2.doc.path, "/p/main.lua")
    eq(ed2.doc.cx, 7)
    ok(ed2.doc.buf:is_marked(1), "bookmark")
    local one = ed2:find_doc("/q/one.lua")
    ok(one.buf:modified()); eq(one.buf:line(1), "--o local b = 2")
    eq(ed2.docs[4].path, nil); eq(ed2.docs[4].buf:line(1), "scratch")
    eq(ed2.msg, "Back from p")
end)

test("run: a syntax error stops it, at the line", function()
    local files = app_files()
    files["/p/main.lua"] = "local a = 1\nlocal = 2\n"
    local ed, _, host = run_ed(files, { "/p/main.lua" })
    ed:key("f5")
    eq(host.ran, nil); eq(ed.doc.cy, 2); ok(ed.msg:find("^Not run: line 2"), ed.msg)
end)

test("run: stops when a file cannot be saved or kept", function()
    local ed, fs, host = run_ed(app_files(), { "/p/main.lua" })
    ed:type("x = 1 ")
    fs.fail_write = "main.lua"
    ed:key("f5"); eq(host.ran, nil); ok(ed.msg_err)
    fs.fail_write = "recover-"
    ed:new_file(); ed:type("scratch"); ed:switch_to(ed.docs[1])
    ed:key("f5"); eq(host.ran, nil); eq(ed.msg, "Save Untitled first: it cannot be kept")
end)

test("run: an untitled file is saved first", function()
    local ed, fs, host = run_ed(app_files(), {}, { prompt = { false, "/q/new.lua" } })
    ed:type("x = 1")
    ed:key("f5"); eq(host.ran, nil)
    ed:key("f5"); eq(host.ran, "/q/new.lua"); eq(fs.files["/q/new.lua"], "x = 1\n")
end)

local function entry(msg, kind)
    return "--- " .. (kind or "LUA ERROR") .. " [My [x] App] ---\nRuntime error:\n" .. msg ..
        "\nHeap: free=5668K largest=5198K frag=9%\n\n"
end

test("run: back at the error's line, in a file that was not open", function()
    local ed, _, host = run_ed(app_files(), { "/p/main.lua" })
    ed:key("f5")
    local ed2 = Editor.new(H.host({})); ed2:new_file()
    runner.finish(ed2, host.session, entry("/p/main.lua:9: old") .. entry("/p/lib/util.lua:1: attempt to: x"))
    eq(ed2.doc.path, "/p/lib/util.lua"); eq(ed2.doc.cy, 1)
    eq(ed2.msg, "attempt to: x"); ok(ed2.msg_err)
    ed2:switch_to(ed2:find_doc("/p/main.lua"))
    ed2:run("run_error"); eq(ed2.doc.path, "/p/lib/util.lua")
end)

test("run: an error with no place, or in a file that is gone, is shown", function()
    for _, m in ipairs({ "not enough memory", "/p/gone.lua:3: boom" }) do
        local ed, _, host = run_ed(app_files(), { "/p/main.lua" })
        ed:key("f5")
        local ed2 = Editor.new(H.host({})); ed2:new_file()
        runner.finish(ed2, host.session, entry(m, "APP FAILED"))
        eq(ed2.doc.path, "/p/main.lua"); eq(ed2.msg, m)
    end
end)

test("run: a path Lua cut short is found again", function()
    local dir = "/data/net.picodeck.editor/projects/a_long_name/game"
    local path = dir .. "/lib/things/player.lua"
    fileio.fs = H.memfs({ [path] = "", [dir .. "/main.lua"] = "" })
    for _, p in ipairs({ path, dir .. "/main.lua" }) do
        local f = load("error('x')", "@" .. p)
        local _, err = pcall(f)
        local short = err:match("^(.-):1: x$")
        eq(runner.full_path(short, dir), p)
    end
    eq(runner.full_path("...ects/a_long_name/game/none.lua", dir), nil)
    eq(runner.full_path("/none.lua", dir), nil)
end)

test("run: text that is no session restores nothing", function()
    local ed = make("x\n")
    eq(runner.finish(ed, "junk\n", nil), false)
    eq(runner.finish(ed, nil, nil), false)
end)

-- ── The browser ──

local function tree_ed(open, script)
    local files = app_files()
    files["/p/.hidden"] = "h"
    files["/apps/editor/main.lua"] = ""
    files["/system/config.json"] = "{}"
    local ed, fs, host = run_ed(files, open, script)
    host.own_dirs = { "/apps/editor", "/data/editor" }
    return ed, fs, host
end
local function names(view)
    local out = {}
    for _, r in ipairs(view:visible(99)) do out[#out + 1] = (r.selected and ">" or "") .. r.left end
    return out
end

test("browser: starts at the app folder, on the file being edited", function()
    local seen
    local ed = tree_ed({ "/p/lib/util.lua" }, { keys = { function(v) seen = names(v); return { "esc" } end } })
    ed:key("C-o")
    lines(seen, { "../", "- lib/", ">    util.lua", "  app.json", "  main.lua" })
    eq(ed.doc.path, "/p/lib/util.lua")
end)

test("browser: up to the whole card, and into another folder", function()
    local seen
    local ed = tree_ed({ "/p/main.lua" }, { keys = {
        { "left", "end", "right", "right", "enter" },                      -- /, then system/
        function(v) seen = v.tree.root; return { "esc" } end } })
    ed:key("C-o")
    eq(ed.doc.path, "/system/config.json")
    ed:switch_to(ed.docs[1])
    ed:key("C-o")
    eq(seen, "/p", "a file in an app: its folder again, not the card")
end)

test("browser: left closes a folder, then goes to the one above", function()
    local ed = tree_ed({ "/p/lib/util.lua" }, { keys = { function(v)
        v:key("left"); eq(names(v)[2], ">- lib/")
        v:key("left"); eq(names(v)[2], ">+ lib/")
        v:key("left"); eq(v:heading(), "/")
        eq(v.rows[v.sel].path, "/p")
        return {}
    end } })
    ed:key("C-o")
end)

test("browser: typing finds files anywhere under the root", function()
    local ed = tree_ed({ "/p/main.lua" }, { keys = { { "=util", "enter" }, function(v)
        v:key("char", "u"); v:key("char", "t"); v:key("char", "l")          -- letters in order
        eq(v.rows[1].path, "/p/lib/util.lua")
        v:key("char", "z"); eq(#v.rows, 0); v:key("enter"); ok(not v.done)
        eq((v:footer()), "No match")
        v:key("esc"); eq(v:heading(), "/p"); ok(not v.done)
        v:key("char", "%"); eq(#v.rows, 0)
        return {}
    end } })
    ed:key("C-o")
    eq(ed.doc.path, "/p/lib/util.lua")
    ed:key("C-o")
end)

test("browser: a name that starts with the text comes first", function()
    local ed, fs
    ed, fs = tree_ed({ "/p/main.lua" }, { keys = { function(v)
        fs.files["/p/domain.lua"] = ""; fs.files["/p/main_menu/z.lua"] = ""
        v:key("char", "m"); v:key("char", "a"); v:key("char", "i")
        eq(v.rows[1].path, "/p/main.lua"); eq(v.rows[2].path, "/p/domain.lua")
        eq(v.rows[3].path, "/p/main_menu/z.lua")
        return {}
    end } })
    ed:key("C-o")
end)

test("browser: a search that stops early says so", function()
    local Browser = require("browser")
    local max = Browser.MAX_FILES
    Browser.MAX_FILES = 2
    local ed = tree_ed({ "/p/main.lua" }, { keys = { function(v)
        v:key("char", "l"); eq((v:footer()), "Enter: open  (not all files read)")
        return {}
    end } })
    ed:key("C-o")
    Browser.MAX_FILES = max
end)

test("browser: hidden names on Ctrl+H, remembered", function()
    local ed = tree_ed({ "/p/main.lua" }, { keys = { function(v)
        ok(not table.concat(names(v), " "):find("%.hidden"))
        v:key("C-h"); ok(table.concat(names(v), " "):find("%.hidden"))
        return {}
    end } })
    ed:key("C-o")
    ok(ed:state_text():find("set hidden_files 1"))
end)

test("browser: new file opens, new folder stays in the tree", function()
    local ed, fs = tree_ed({ "/p/lib/util.lua" }, { keys = { { "C-n" }, { "C-n" }, { "C-n" } },
        prompt = { "deep/new.lua", "art/", "util.lua" } })
    ed:key("C-o")
    eq(ed.doc.path, "/p/lib/deep/new.lua"); ok(fs.files["/p/lib/deep/new.lua"])
    ed:switch_to(ed.docs[1])
    ed:key("C-o"); ok(fs.dirs["/p/lib/art"]); eq(ed.doc.path, "/p/lib/util.lua")
    fs.files["/p/lib/util.lua"] = "keep"
    ed:key("C-o"); eq(fs.files["/p/lib/util.lua"], "keep")
    eq(ed.host.view.result, nil)
end)

test("browser: bad names are refused", function()
    local notes = {}
    local ed = tree_ed({ "/p/main.lua" }, { prompt = { "a:b", "..", "  " }, keys = { function(v)
        for i = 1, 3 do v:key("C-n"); notes[i] = v.note_err end
        return {}
    end } })
    ed:key("C-o")
    ok(notes[1] and notes[2] and notes[3])
end)

test("browser: rename takes the open file, its bookmarks and its unsaved work along", function()
    local ed, fs = tree_ed({ "/p/lib/util.lua" }, { prompt = { "tool.md" }, keys = { { "C-r" } } })
    ed:type("new ")
    ed:autosave()
    ed:key("C-o")
    eq(fs.files["/p/lib/util.lua"], nil); eq(fs.files["/p/lib/tool.md"], "return {}\n")
    eq(ed.doc.path, "/p/lib/tool.md"); eq(ed.doc.lang_key, "markdown")
    eq(ed.recent[1].path, "/p/lib/tool.md")
    ok(ed.doc.buf:modified())
    eq(#ed:recoveries(), 1); eq(ed:recoveries()[1].path, "/p/lib/tool.md")
    eq(ed:title(ed.doc), "p/lib/tool.md")
end)

test("browser: a folder moves with its open files", function()
    local ed, fs = tree_ed({ "/p/lib/util.lua" },
        { prompt = { "/q" }, keys = { { "left", "C-r" } } })            -- into q, which is there
    ed:key("C-o")
    eq(fs.files["/q/lib/util.lua"], "return {}\n"); eq(ed.doc.path, "/q/lib/util.lua")
end)

test("browser: rename changes only the case, never replaces, never nests", function()
    local ed, fs = tree_ed({ "/p/main.lua" }, { prompt = { "Main.lua", "app.json", "lib/in" }, keys = { { "C-r" },
        function(v) v:key("C-r"); ok(v.note_err); return {} end,
        function(v) v:select("/p/lib"); v:key("C-r"); ok(v.note_err); return {} end } })
    ed:key("C-o"); ok(fs.files["/p/Main.lua"]); eq(fs.files["/p/main.lua"], nil)
    ed:key("C-o"); eq(fs.files["/p/app.json"], "{}")
    ed:key("C-o"); ok(fs.files["/p/lib/util.lua"])
end)

test("browser: delete asks, and an open file is then unsaved", function()
    local asked = {}
    local ed, fs = tree_ed({ "/p/lib/util.lua" }, {
        ask = { "n", function(q, c) asked = { q, c[1][1] }; return "y" end, "y" },
        keys = { { "left", "del" }, { "left", "del" } } })
    ed:key("C-o"); ok(fs.files["/p/lib/util.lua"])
    ed:key("C-o"); eq(fs.files["/p/lib/util.lua"], nil); eq(fs.dirs["/p/lib"], nil)
    eq(asked[1], "Delete lib/ and 1 file?"); eq(asked[2], "n", "Enter keeps it")
    ok(ed.doc.buf:modified(), "still open, unsaved")
    ed.host.script.prompt = { function(_, default) return default end }
    ed.host.script.ask = { "y" }
    ed:key("C-s"); eq(fs.files["/p/lib/util.lua"], "return {}\n", "saved again, folder and all")
end)

test("browser: the card's own folders and the editor's are kept", function()
    local ed, fs = tree_ed({ "/p/main.lua" }, { keys = { function(v)
        v:go_up()
        for _, p in ipairs({ "/apps", "/data", "/system", "/system/config.json", "/apps/editor", "/data/editor" }) do
            v:reveal(p)
            eq(v.rows[v.sel].path, p)
            v:key("del"); ok(v.note_err, p)
            v:key("C-r"); ok(v.note_err, p)
        end
        return {}
    end } })
    ed:key("C-o")
    ok(fs.files["/system/config.json"])
end)

test("titles: from the app folder, or with the folder for two of a name", function()
    local ed = tree_ed({ "/p/lib/util.lua", "/q/one.lua" })
    eq(ed:title(ed.docs[1]), "p/lib/util.lua"); eq(ed:title(ed.docs[2]), "one.lua")
    fileio.fs.files["/r/one.lua"] = ""
    ed:open_path("/r/one.lua")
    eq(ed:title(ed.docs[2]), "q/one.lua"); eq(ed:title(ed.docs[3]), "r/one.lua")
end)

test("find in files sees unsaved text", function()
    local ed = tree_ed({ "/p/main.lua" }, { prompt = { "zebra", "/p" }, pick = { function(_, items)
        eq(#items, 1); return 1
    end } })
    ed:type("--zebra ")
    ed:key("C-S-f")
    eq(ed.doc.path, "/p/main.lua"); eq(ed:selected_text(), "zebra")
end)

-- ── The function list ──

local outline = require("outline")
local function listed(key, text)
    local l = {}
    for s in (text .. "\n"):gmatch("(.-)\n") do l[#l + 1] = s end
    local lang, st = syntax.get(key), { "" }
    for y = 1, #l do st[y + 1] = syntax.next_state(key, lang, l[y], st[y]) end
    local list = outline.list(key, l, st)
    local out = {}
    for i, it in ipairs(list) do
        out[i] = string.rep(" ", it.level) .. it.label .. " " .. it.y .. "-" .. it.last
        ok(l[it.y]:sub(it.x, it.x) ~= " ", it.label)
    end
    return out, list
end

test("functions: Lua", function()
    lines(listed("lua", [==[
local function a(x, y)
    local b = function() return 1 end
    if x then
        function M.c:d(...)
        end
    end
end

M.e = function(
    x)
end
local f = 1 -- function g()
-- function h()
--[[
function i()
]]
local s = "function j()"
local t = {
    k = function(z) end,
    ["l"] = function() end,
}
cmd("save", "Save file", function(ed)
end)
print("x, function(")
x:gsub("a", 1)]==]),
        { "a(x, y) 1-7", " b() 2-2", " M.c:d(...) 4-5", "M.e( .. 9-11", "k(z) 19-19", '["l"]() 20-20',
          'cmd "save", "Save file" 22-23' })
end)

test("functions: C", function()
    lines(listed("c", [==[
#include <x.h>
static int early(void);
static int add(int a,
               int b)
{
    if (a) { return foo(a); }
#ifdef X
    b++;
out:
    return a + b;
}
int table[] = { F(1), F(2) };
int v = call(1);
struct point {
    int x;
    void (*fn)(int);
};
struct point *p;
typedef struct {
    int y;
} size_t2;
static void __not_in_flash_func(fast)(int n) {
}
__attribute__((noinline)) void slow(void) {
}
/* int no(void) {
} */
class Foo : public Bar {
public:
    Foo(int a) : x(a) {}
    int get() const { return x; }
    int decl();
};]==]),
        { "add(int a, .. 3-11", "struct point 14-17", "typedef size_t2 19-21", "fast(int n) 22-23",
          "slow(void) 24-25", "class Foo 28-33", " Foo(int a) 30-30", " get() 31-31" })
end)

test("functions: Python and JavaScript", function()
    lines(listed("python", [==[
class A(B):
    """
def no(): pass
    """
    def __init__(self, x):
        pass

    async def go(self): pass
def f(a,
      b):
    def g(): pass
    return 1
x = 1]==]),
        { "class A 1-8", " __init__(self, x) 5-7", " go(self) 8-8", "f(a, .. 9-12", " g() 11-11" })
    lines(listed("js", [==[
export default async function main(a) {
  if (a) { b(); }
  while (x) {
  }
}
const f = (a, b) => a + b;
let g = async x => {
};
const n = call(1);
class A extends B {
  constructor(x) {
  }
  static async get(y) {
  }
  this.z = 1;
}
var o = {
  h: function (q) {
  },
};]==]),
        { "main(a) 1-5", "f(a, b) 6-6", "g 7-8", "class A 10-16", " constructor(x) 11-12", " get(y) 13-14",
          "h(q) 18-19" })
end)

test("functions: headings, sections, targets, rules, shell", function()
    lines(listed("markdown", "Top\n===\ntext\n# A #\n## B\n```\n# no\n```\n### C\n# D"),
        { "Top 1-3", "A 4-9", " B 5-9", "  C 9-9", "D 10-10" })
    lines(listed("ini", "[one]\na=1\n; [no]\n[two]\nb=2"), { "one 1-3", "two 4-5" })
    lines(listed("ini", "a: 1\nb:\n  c:\n    d: 1\ne:\n  f: 2"), { "b 2-4", " c 3-4", "e 5-6" })
    lines(listed("make", "X := 1\nall: a.o\n\tcc\n.PHONY: all\n%.o: %.c\n\tcc"), { "all 2-4", "%.o 5-6" })
    lines(listed("css", "a, b {\n  c: d;\n}\n@media x {\n  .e { f: g }\n}"),
        { "a, b 1-3", "@media x 4-6", " .e 5-5" })
    lines(listed("sh", "foo() {\n  bar\n}\nfunction baz {\n}\necho $(x)"), { "foo 1-3", "baz 4-5" })
end)

test("functions: the one a line is in", function()
    local _, l = listed("lua", "\nfunction a()\n  local function b()\n  end\n  x()\nend\n\nx()\nfunction c() end")
    local function name(y) local i = outline.at(l, y); return i and l[i].name end
    eq(name(1), nil); eq(name(2), "a"); eq(name(4), "b"); eq(name(5), "a"); eq(name(6), "a")
    eq(name(8), "b", "after them all: the last before it"); eq(name(9), "c")
end)

test("functions: the list opens at the cursor's, goes there, and back", function()
    local seen
    local ed = make("local function a()\nend\nlocal function b(x)\n  y()\nend\n", { pick = {
        function(title, items, opts) seen = { title, items[2].label, items[2].right, items[2].key, opts.selected }; return 1 end,
        function(_, items) return #items end } })
    ed.doc.lang, ed.doc.lang_key = syntax.get("lua"), "lua"
    ed.doc.cy = 4
    ed:key("C-S-l")
    lines(seen, { "2 functions in a.txt", "b(x)", "3", "b", 2 })
    eq(ed.doc.cy, 1); eq(ed.doc.cx, 16)
    ed:key("A-left"); eq(ed.doc.cy, 4)
    ed:key("C-home"); ed:key("enter"); ed:type("function new() end")
    ed:key("A-f")
    eq(ed.doc.cy, 4, "seen after an edit")
end)

test("functions: says so when there are none", function()
    local ed = make("hello\n")
    ed:key("C-S-l"); eq(ed.msg, "Nothing to list in Text")
    ed.doc.lang, ed.doc.lang_key = syntax.get("lua"), "lua"
    ed:key("C-S-l"); eq(ed.msg, "No functions in this file")
end)

-- ── Go to definition ──

-- Open files[1]'s path, put the cursor on the "|" in its text, go, and give
-- "file:line:the text from the cursor on" (or the message, when it stayed).
local function defines(files, path, script)
    local text = files[path]
    local before = text:match("^(.-)|")
    files[path] = text:gsub("|", "", 1)
    files["/data/editor/x"] = ""
    local ed = make(nil, script, files)
    ed:open_path(path)
    local d = ed.doc
    d.cy = select(2, before:gsub("\n", "")) + 1
    d.cx = #before:match("[^\n]*$") + 1
    local y, x = d.cy, d.cx
    ed.msg = nil
    ed:key("C-S-d")
    if ed.doc == d and d.cy == y and d.cx == x then return ed.msg, ed end
    return ed.doc.path:match("[^/]*$") .. ":" .. ed.doc.cy .. ":" ..
        ed.doc.buf:line(ed.doc.cy):sub(ed.doc.cx), ed
end
local function lua_def(text, script) return (defines({ ["/t/m.lua"] = text }, "/t/m.lua", script)) end

test("definition: Lua locals and parameters, as the scope has them", function()
    eq(lua_def("local a = 1\nlocal a = 2\nprint(|a)"), "m.lua:2:a = 2")
    eq(lua_def("local a = 1\nif x then\n  local a = 2\nend\nprint(|a)"), "m.lua:1:a = 1")
    eq(lua_def("local a = 1\nfunction f(b, a)\n  return a|\nend"), "m.lua:2:a)")
    eq(lua_def("local a = 1\nfunction f(a)\nend\nprint(a|)"), "m.lua:1:a = 1")
    eq(lua_def("for i, v in ipairs(t) do\n  print(|v)\nend"), "m.lua:1:v in ipairs(t) do")
    eq(lua_def("for i = 1, 3 do\n  print(|i)\nend"), "m.lua:1:i = 1, 3 do")
    eq(lua_def("local a = 1\nlocal a = |a + 1"), "m.lua:1:a = 1")
    eq(lua_def("local x <const>, y = 1, 2\nprint(|y)"), "m.lua:1:y = 1, 2")
    eq(lua_def("local function f(n)\n  return |f(n - 1)\nend"), "m.lua:1:f(n)")
    eq(lua_def("t.each(function(k) return |k end)"), "m.lua:1:k) return k end)")
    eq(lua_def("local |a = 1"), "a is defined here")
    eq(lua_def("local n = 1\n-- see |n"), "m.lua:1:n = 1")
end)

test("definition: Lua functions and fields of this file", function()
    eq(lua_def("function go()\nend\n|go()"), "m.lua:1:go()")
    eq(lua_def("local M = {}\nfunction M.go()\nend\nM.|go()"), "m.lua:2:go()")
    eq(lua_def("function A:go()\nend\nfunction B:go()\nend\nfunction B:x()\n  self:|go()\nend"), "m.lua:3:go()")
    eq(lua_def("local M = {}\nM.SIZE = 3\nprint(M.|SIZE)"), "m.lua:2:SIZE = 3")
    eq(lua_def("--[[\nfunction go()\n]]\nlocal s = 'function go()'\nM.go = function()\nend\nq.|go()"), "m.lua:5:go = function()")
    eq(lua_def("function M.|go()\nend"), "go is defined here")
    local seen
    eq(lua_def("function A:go()\nend\nfunction B:go(x)\nend\nq:|go()", { pick = { function(title, items)
        seen = { title, items[1].label, items[2].label, items[2].right }
        return 2
    end } }), "m.lua:3:go(x)")
    lines(seen, { "2 definitions of go", "A:go()", "B:go(x)", "m.lua:3" })
end)

test("definition: what is not there says why", function()
    eq(lua_def("|print(1)"), "print is built in")
    eq(lua_def("string.|format('x')"), "string.format is built in")
    eq(lua_def("local pc = picocalc\nlocal fs, sys = pc.fs, pc.sys\nsys.|sleep(1)"), "picocalc.sys.sleep is built in")
    eq(lua_def("|nothing()"), "No definition of nothing found")
    eq(lua_def("|local x"), "local is part of Lua")
    eq(lua_def("x = |  + 1"), "No name at the cursor")
    eq(lua_def("require('|gone')"), "No file for gone")
    eq((defines({ ["/t/a.txt"] = "|word" }, "/t/a.txt")), "No definitions in Text")
end)

local function game(main)
    return { ["/p/app.json"] = "{}", ["/p/main.lua"] = main,
        ["/p/lib/util.lua"] = "local M = {}\nM.MAX = 4\nfunction M.clamp(v)\nend\nreturn M\n",
        ["/p/player.lua"] = "local Player = {}\nfunction Player.new()\nend\nfunction Player:clamp()\nend\nreturn Player\n",
        ["/p/other.txt"] = "function hidden()", ["/system/lib/ui.lua"] = "local M = {}\nfunction M.box()\nend\nreturn M\n" }
end

test("definition: through require to the module's file", function()
    local function at(main) return (defines(game(main), "/p/main.lua")) end
    eq(at("local util = require('|lib.util')"), "util.lua:1:local M = {}")
    eq(at("local util = require('lib.util')\nutil.|clamp(1)"), "util.lua:3:clamp(v)")
    eq(at("local util = require('lib.util')\nprint(util.|MAX)"), "util.lua:2:MAX = 4")
    eq(at("local a, util = f(1, 2), require('lib.util')\nutil.|clamp(1)"), "util.lua:3:clamp(v)")
    eq(at("local P = require('player')\nlocal p = P.new()\nfunction f()\n  p:|clamp()\nend"), "player.lua:4:clamp()")
    eq(at("local ui = require('ui')\nui.|box()"), "ui.lua:2:box()")
end)

test("definition: anywhere in the project, and back", function()
    local got, ed = defines(game("local x = 1\nthing.player:|new()"), "/p/main.lua")
    eq(got, "player.lua:2:new()")
    ed:key("A-left")
    eq(ed.doc.path, "/p/main.lua"); eq(ed.doc.cy, 2)
    eq((defines(game("|hidden()"), "/p/main.lua")), "No definition of hidden found", "not another language's files")
end)

test("definition: another file's locals are its own; a string's methods built in", function()
    local function at(main, more)
        local files = game(main)
        files["/p/z.lua"] = more
        return (defines(files, "/p/main.lua"))
    end
    local z = "local n, sub = 1, 2\nn = n + 1\nlocal function step()\n  n = n - 1\nend\nfunction Z.find(s) end\ncount = 1\n" ..
        "local t = {\n  size = 4,\n}\nfunction Buffer:put()\nend\nfunction Other:put()\nend\n"
    eq(at("print(|n)", z), "No definition of n found")
    eq(at("|step()", z), "No definition of step found")
    eq(at("print(|count)", z), "z.lua:7:count = 1")
    eq(at("print(t.|size)", z), "z.lua:9:size = 4,")
    eq(at("s:|find('x')", z), "string.find is built in")
    eq(at("s:|find('x')", z .. "function Grid:find(x)\nend\n"), "z.lua:15:find(x)")
    eq(at("d.buf:|put()", z), "z.lua:11:put()")
end)

test("definition: an open file is read as it is in the editor", function()
    local files = game("thing:fresh()")
    files["/data/editor/x"] = ""
    local ed = make(nil, nil, files)
    ed:open_path("/p/player.lua"); ed:type("function Player:fresh() end "); ed:open_path("/p/main.lua")
    ed.doc.cx = 8
    ed:key("A-o")
    eq(ed.doc.path, "/p/player.lua"); eq(ed.doc.cx, 17)
end)

test("definition: C", function()
    local h = "#define LIMIT 10\ntypedef struct {\n  int a;\n} point_t;\nenum { RED,\n  GREEN,\n};\nint sum(int a, int b);\n"
    local c = "#include \"x.h\"\nstatic int count = 0;\nint sum(int a, int b) {\n  int total = a + b;\n  return total;\n}\n"
    local function at(tail) return (defines({ ["/c/x.h"] = h, ["/c/a.c"] = c .. tail }, "/c/a.c")) end
    eq(at("int z = |sum(1, 2);"), "a.c:3:sum(int a, int b) {")
    eq(at("int z = |LIMIT;"), "x.h:1:LIMIT 10")
    eq(at("|point_t p;"), "x.h:4:point_t;")
    eq(at("int z = |GREEN;"), "x.h:6:GREEN,")
    eq(at("void f(void) {\n  |count++;\n}"), "a.c:2:count = 0;")
    eq(at("int w(void) {\n  if (z &&\n      |sum(1, 2) > 3) {\n  }\n}"), "a.c:3:sum(int a, int b) {")
    eq((defines({ ["/c/x.h"] = h, ["/c/a.c"] = "#include \"|x.h\"\n" }, "/c/a.c")), "x.h:1:#define LIMIT 10")
    eq((defines({ ["/c/a.c"] = c:gsub("return total", "return |total") }, "/c/a.c")), "a.c:4:total = a + b;")
    eq((defines({ ["/c/a.c"] = c:gsub("a %+ b", "a + |b") }, "/c/a.c")), "a.c:3:b) {")
end)

test("definition: Python and JavaScript", function()
    local py = "import helpers\nclass A:\n  def go(self, n):\n    m = n\n    self.go(m)\n"
    local function at(text) return (defines({ ["/y/helpers.py"] = "def aid():\n  pass\n", ["/y/a.py"] = text }, "/y/a.py")) end
    eq(at((py:gsub("self%.go", "self.|go"))), "a.py:3:go(self, n):")
    eq(at((py:gsub("%(m%)", "(|m)"))), "a.py:4:m = n")
    eq(at((py:gsub("= n", "= |n"))), "a.py:3:n):")
    eq(at(py .. "helpers.|aid()"), "helpers.py:1:aid():")
    eq(at("import |helpers"), "helpers.py:1:def aid():")
    local js = { ["/j/b.js"] = "export function aid() {\n}\n", ["/j/a.js"] = "import { aid } from './|b';\n" }
    eq((defines(js, "/j/a.js")), "b.js:1:export function aid() {")
    eq((defines({ ["/j/a.js"] = "const f = (q) => {\n  let z = q;\n  return |z;\n};" }, "/j/a.js")), "a.js:2:z = q;")
end)

-- ── Replace in files ──

local function rf_files()
    return { ["/p/app.json"] = "{}", ["/p/main.lua"] = "foo(1)\nlocal a = foo + food\n",
        ["/p/lib/util.lua"] = "-- foo\r\nreturn foo, foo\r\nend_\nlast foo", ["/p/pic.png"] = "foo",
        ["/q/x.lua"] = "foo\n" }
end
local function rf(files, open, script)
    files["/data/editor/x"] = ""
    local ed, fs, host = make(nil, script, files)
    host.data_dir = function() return "/data/editor" end
    for _, p in ipairs(open) do ok(ed:open_path(p), p) end
    return ed, fs, host
end

test("replace in files: shows every match, writes only when confirmed", function()
    local asked, left
    local ed, fs = rf(rf_files(), { "/q/x.lua" }, { prompt = { "foo", "bar", "/p" },
        ask = { function(q, c) asked = { q, c[1][1] }; return "n" end },
        keys = { function(v)
            left = {}
            for i, r in ipairs(v:visible(22)) do left[i] = r.left .. "|" .. r.right end
            eq(v.title, "Replace 7 of 7"); eq((v:heading()), "foo -> bar")
            return { "enter", "esc" }
        end } })
    ed:key("C-S-r")
    lines(left, { "[x] lib/util.lua|4", "  [x] 1 -- foo|", "  [x] 2 return foo, foo|", "  [x] 2 return foo, foo|",
        "  [x] 4 last foo|", "[x] main.lua|3", "  [x] 1 foo(1)|", "  [x] 2 local a = foo + food|",
        "  [x] 2 local a = foo + food|" })
    lines(asked, { "Replace 7 in 2 files?", "n" })
    eq(ed.msg, "Nothing replaced"); eq(fs.files["/p/main.lua"], "foo(1)\nlocal a = foo + food\n")
end)

test("replace in files: only the ticked ones, every other byte as it was", function()
    local before = rf_files()
    local ed, fs = rf(rf_files(), { "/q/x.lua" }, { prompt = { "foo", "quux", "/p" }, ask = { "y", "y" },
        keys = { { "down", "down", " ", "end", " ", "enter" } } })
    ed:key("C-S-r")
    eq(fs.files["/p/lib/util.lua"], "-- quux\r\nreturn foo, quux\r\nend_\nlast quux")
    eq(fs.files["/p/main.lua"], "quux(1)\nlocal a = quux + food\n")
    eq(fs.files["/p/pic.png"], "foo"); eq(fs.files["/q/x.lua"], "foo\n")
    eq(ed.msg, "Replaced 5 in 2 files (undo: Ctrl+P)")
    ed:run("replace_undo")
    for p, text in pairs(before) do eq(fs.files[p], text, p) end
    eq(ed.msg, "Undone in 2 files")
    ed:run("replace_undo"); eq(ed.msg, "No replace in files to undo")
end)

test("replace in files: open files change in the editor", function()
    local ed, fs = rf(rf_files(), { "/p/lib/util.lua", "/p/main.lua" }, { prompt = { "foo", "bar", "/p" },
        ask = { "y", "y" }, keys = { { "enter" } } })
    ed:type("x")                                    -- main.lua: unsaved work
    ed.docs[1].cy, ed.docs[1].cx = 4, 9
    ed:key("C-S-r")
    eq(fs.files["/p/main.lua"], "foo(1)\nlocal a = foo + food\n", "not saved for the user")
    eq(ed.doc.buf:line(1), "xbar(1)"); ok(ed.doc.buf:modified())
    ok(not ed.docs[1].buf:modified(), "saved: it had nothing unsaved")
    ok(fs.files["/p/lib/util.lua"]:find("last bar", 1, true))
    ok(ed.msg:find("1 not saved yet"), ed.msg)
    ed:key("C-z"); eq(ed.doc.buf:line(1), "xfoo(1)"); eq(ed.doc.buf:line(2), "local a = foo + food")
    ed:key("C-y"); eq(ed.doc.buf:line(1), "xbar(1)")
    ed:run("replace_undo")
    eq(ed.doc.buf:line(1), "xfoo(1)"); ok(fs.files["/p/lib/util.lua"]:find("last foo", 1, true))
end)

test("replace in files: a line changed since is not undone", function()
    local ed, fs = rf(rf_files(), { "/q/x.lua" }, { prompt = { "foo", "bar", "/p" }, ask = { "y", "y" },
        keys = { { "enter" } } })
    ed:key("C-S-r")
    fs.files["/p/main.lua"] = "bar(2)\nlocal a = bar + bard\n"
    ed:run("replace_undo")
    eq(fs.files["/p/main.lua"], "bar(2)\nlocal a = foo + food\n")
    eq(ed.msg, "Undone in 2 files; 1 line changed since")
end)

test("replace in files: patterns, whole words, deleting", function()
    local function run(needle, repl, set, text)
        local files = { ["/p/app.json"] = "{}", ["/p/main.lua"] = text }
        local ed, fs = rf(files, {}, { prompt = { needle, repl, "/p" }, ask = { "y" }, keys = { { "enter" } } })
        for k, v in pairs(set) do ed.search[k] = v end
        ed:key("C-S-r")
        return fs.files["/p/main.lua"], ed.msg
    end
    eq(run("(%w+)=(%w+)", "%2=%1", { pattern = true }, "a=b c=d\n"), "b=a d=c\n")
    eq(run("^%s+", "", { pattern = true }, "  x  y\n"), "x  y\n")
    eq(run("foo", "%1", {}, "Foo food\n"), "%1 %1d\n")
    eq(run("foo", "bar", { word = true, case = true }, "Foo food foo\n"), "Foo food bar\n")
    eq(run("foo", "aafoo", {}, "foofoo\n"), "aafooaafoo\n")
    local text, msg = run("(", "x", { pattern = true }, "a(\n")
    eq(text, "a(\n"); eq(msg, "Bad pattern: (")
    text, msg = run("end", "en", {}, "do end\n")
    eq(text, "do en\n"); ok(msg:find("^Replaced 1 in 1 file, but main.lua:"), msg)
    text, msg = run("same", "same", {}, "same\n")
    eq(msg, "Nothing to replace under /p")
end)

test("replace in files: too many, too big, view only, and the system's", function()
    local files = rf_files()
    files["/p/big.lua"] = ("foo\n"):rep(70000)
    local ed, fs = rf(files, { "/p/main.lua" }, { prompt = { "foo", "bar", "/p", "x", "y", "/p", "foo", "bar", "/" },
        keys = { function(v)
            eq((v:footer()), "2 files left out: too big or view only"); eq(v.total, 4)
            v:key("char", "a"); v:key("enter"); eq((v:footer()), "Nothing is ticked")
            return {}
        end, function(v)
            for _, g in ipairs(v.groups) do
                if g.name:find("^/system") or g.name:find("^/data/editor") then eq(g.on, 0, g.name)
                else eq(g.on, #g.matches, g.name) end
            end
            return {}
        end } })
    ed.doc.view_only = true
    ed:key("C-S-r")
    fs.files["/p/many.txt"] = ("x\n"):rep(1001)
    ed:key("C-S-r"); eq(ed.msg, "Over 1000 matches: narrow it down")
    fs.files["/system/config.json"] = "foo"; fs.files["/data/editor/state.txt"] = "foo"
    ed:key("C-S-r"); eq(fs.files["/system/config.json"], "foo")
end)

test("replace in files: nothing is written without the undo note, or past a failed write", function()
    local ed, fs = rf(rf_files(), {}, { prompt = { "foo", "bar", "/p", "foo", "bar", "/p" }, ask = { "y", "y", "y" },
        keys = { { "enter" }, { "enter" } } })
    local open = fs.open
    fs.open = function(p, m) if m == "w" and p:find("undo") then return nil, "full" end; return open(p, m) end
    ed:key("C-S-r")
    ok(ed.msg:find("^Nothing replaced")); eq(fs.files["/p/lib/util.lua"], rf_files()["/p/lib/util.lua"])
    fs.open = function(p, m) if m == "w" and p:find("main") then return nil, "full" end; return open(p, m) end
    ed:key("C-S-r")
    eq(ed.msg, "Stopped at main.lua: full"); eq(fs.files["/p/main.lua"], rf_files()["/p/main.lua"])
    ok(fs.files["/p/lib/util.lua"]:find("bar"))
    fs.open = open
    ed:run("replace_undo")
    eq(fs.files["/p/lib/util.lua"], rf_files()["/p/lib/util.lua"]); eq(ed.msg, "Undone in 1 file")
end)

test("replace in files: the list's keys, the preview, long lines", function()
    local long = ("abc "):rep(30) .. "foo tail"
    local ed = rf({ ["/p/app.json"] = "{}", ["/p/a.lua"] = "foo\n\tfoo\n", ["/p/b.lua"] = long }, {},
        { prompt = { "foo", "NEW", "/p" }, keys = { function(v)
            v:key("right"); eq(v.sel, 4); v:key("left"); eq(v.sel, 1)
            v:key("char", " "); eq(v.title, "Replace 1 of 3"); eq(v:visible(22)[1].left, "[ ] a.lua")
            v:key("down"); v:key("char", " "); eq(v.sel, 3); eq(v:visible(22)[1].left, "[-] a.lua")
            eq(v:visible(22)[1].right, "1/2"); eq(v:visible(22)[3].left, "  [ ] 2 foo")
            v:key("char", "a"); eq(v.on, 3); v:key("char", "a"); eq(v.on, 0)
            v:key("tab")
            local r = v:visible(22)[5]
            eq(r.left:sub(r.mark[1], r.mark[2]), "NEW"); ok(r.mark[2] <= 50, r.mark[2])
            v:key("tab"); r = v:visible(22)[5]
            eq(r.left:sub(r.mark[1], r.mark[2]), "foo")
            return {}
        end } })
    ed:key("C-S-r")
end)

-- ── Run here ──

local function here(text, before, files)
    local seen, ed
    files = files or {}
    files["/p/app.json"], files["/p/main.lua"] = "{}", text
    ed = make(nil, { keys = { function(v)
        seen = {}
        for i, r in ipairs(v.rows) do seen[i] = r.text end
        return { v.error_at and "enter" or "esc" }
    end } }, files)
    ed.host.globals = { picocalc = { fs = { delete = print, SEEK = 2 }, sys = { exit = print, getTimeMs = print } } }
    fileio.fs.mkdir("/data/editor")
    ed:open_path("/p/main.lua")
    if before then before(ed) end
    ed:key("C-S-p")
    return seen, ed
end

test("run here: what it prints, and what it returns", function()
    lines(here("print('a', 1, nil)\nprint()\nprint('x\\ny')\nreturn 1 + 1, 'z'"), { "a       1       nil", "", "x", "y", "= 2", "= z" })
    lines(here("local x = 1"), { "(it printed nothing)" })
    lines(here("#!/bin/lua\nprint(('ab'):rep(30))"), { ("ab"):rep(30):sub(1, 51), ("ab"):rep(30):sub(52) })
end)

test("run here: an error leads to its line, here and in a module", function()
    local seen, ed = here("print(1)\nlocal t\nt.x = 1")
    ok(seen[2]:find("^main.lua:3: attempt to index")); eq(ed.doc.cy, 3)
    seen, ed = here("print(")
    ok(seen[1]:find("^main.lua:1: ")); eq(ed.doc.cy, 1)
    seen, ed = here("require('lib.u').go()", nil, { ["/p/lib/u.lua"] = "local M = {}\nfunction M.go()\n  error('bad')\nend\nreturn M" })
    eq(seen[1], "lib/u.lua:3: bad"); eq(ed.doc.path, "/p/lib/u.lua"); eq(ed.doc.cy, 3)
    ok(here("require('gone')")[1]:find("module 'gone' not found"))
    ok(here("error({})")[1]:find("^error: table"))
end)

test("run here: the selection, an expression or lines", function()
    local text = "local a = 2\nprint(3 * 4)\nprint(5)\nboom()\n"
    lines(here(text, function(ed) ed:select_match(2, 7, 11) end), { "= 12" })
    local seen = here(text, function(ed) ed.doc.my, ed.doc.mx, ed.doc.cy, ed.doc.cx = 3, 1, 4, 7 end)
    eq(seen[1], "5"); ok(seen[2]:find("^main.lua:4: "), seen[2])
end)

test("run here: reads the editor's text, writes nothing", function()
    local seen, ed = here("x", function(ed) ed:key("C-a"); ed:type("print('new')") end)
    eq(seen[1], "new"); eq(fileio.fs.files["/p/main.lua"], "x"); ok(ed.doc.buf:modified())
end)

test("run here: the editor is out of its reach", function()
    local seen
    lines(here("print(x, Editor)\nx = 1\nprint(_G.x, load('return x')())"), { "nil     nil", "1       1" })
    eq(rawget(_G, "x"), nil)
    seen = here("local fs = picocalc.fs\nprint(fs.SEEK, picocalc.sys.getTimeMs() > 0)\nfs.delete('/p/main.lua')")
    eq(seen[1], "2       true"); eq(seen[2], "main.lua:3: picocalc.fs.delete needs a real run: F5")
    ok(here("picocalc.sys.exit()")[1]:find("picocalc.sys.exit needs a real run", 1, true))
    lines(here("print(io, os, debug, package)"), { "nil     nil     nil     nil" })
    local len = string.len
    here("function string.trim(s) return s end\nstring.len = nil\ngetmetatable('').__index = nil\nmath.pi = 3\nprint(1)")
    eq(string.len, len); eq(string.trim, nil); ok(("x"):rep(2) == "xx"); ok(math.pi > 3.1)
    here("setmetatable(table, { __index = error })\nerror('x')"); eq(getmetatable(table), nil)
end)

test("run here: stops a program that prints for ever, and on Esc", function()
    local seen = here("while true do print('x') end")
    eq(#seen, 2001); eq(seen[2001], "Stopped after 2000 lines")
    seen = here("while true do pcall(print, 'x'); n = (n or 0) + 1; if n > 3000 then break end end")
    eq(seen[#seen], "Stopped after 2000 lines", "also when it catches the error")
    seen = here("while true do print('x') end", function(ed) ed.host.progress = function() return true end end)
    eq(seen[#seen], "Stopped"); eq(#seen, 16)
end)

-- ── Completing members ──

local function complete(text, script, files)
    files = files or {}
    files["/p/app.json"] = "{}"
    local before = text:match("^(.-)|")
    files["/p/main.lua"] = text:gsub("|", "", 1)
    local ed = make(nil, script, files)
    ed.host.globals = { string = string, picocalc = { fs = { read = print, readFile = print, exists = print },
        input = { BTN_ESC = 16 }, sys = { sleep = print } } }
    ed:open_path("/p/main.lua")
    local d = ed.doc
    d.cy = select(2, before:gsub("\n", "")) + 1
    d.cx = #before:match("[^\n]*$") + 1
    ed:key("C-]")
    return d.buf:line(d.cy), ed
end

test("complete: what the system's tables have", function()
    local seen
    local function first(title, items)
        seen = { title }
        for _, it in ipairs(items) do seen[#seen + 1] = it.label .. " " .. it.right end
        return 2
    end
    eq(complete("picocalc.fs.|", { pick = { first } }), "picocalc.fs.read")
    lines(seen, { "picocalc.fs.", "exists ()", "read ()", "readFile ()" })
    eq(complete("local pc = picocalc\nlocal fs, sys = pc.fs, pc.sys\nx = fs.re|(1)", { pick = { first } }), "x = fs.readFile(1)")
    local text, ed = complete("local sys = picocalc.sys\nsys.SL|")
    eq(text, "sys.sleep"); ed:key("C-z"); eq(ed.doc.buf:line(2), "sys.SL")
    complete("picocalc.input.|x", { pick = { false } })
    eq(complete("picocalc.input.|"), "picocalc.input.BTN_ESC")
    eq(complete("picocalc.fs.ex|", { pick = {} }), "picocalc.fs.exists")
end)

test("complete: a module's, and self's", function()
    local util = { ["/p/lib/util.lua"] = "local M = {}\nM.MAX = 3\nfunction M.clamp(v, lo)\nend\n-- M.old = 1\nlocal function no() end\nreturn M\n" }
    local seen
    eq(complete("local util = require('lib.util')\nutil.|", { pick = { function(_, items)
        seen = {}
        for i, it in ipairs(items) do seen[i] = it.label .. " " .. it.right end
        return 2
    end } }, util), "util.clamp")
    lines(seen, { "MAX ", "clamp (v, lo)" })
    eq(complete("function A:jump()\nend\nfunction B:run()\nend\nfunction A:x()\n  self:j|\nend"), "  self:jump")
end)

test("complete: words of the file, when the table is not known", function()
    eq(complete("speed = 1\nthing.sp|"), "thing.speed")
    eq(complete("speed = 1\nx = a..sp|"), "x = a..speed")
    local _, ed = complete("thing.|"); eq(ed.msg, "No word to complete")
end)

-- ── What the review found ──

local function deleting(script)
    script.ask = { "y" }
    local ed, fs = tree_ed({ "/p/main.lua", "/p/lib/util.lua" }, script)
    fs.mkdir("/data/editor")
    ed.host.run = function() return false, "cancelled" end
    return ed, fs
end

test("a deleted file stays deleted: a run does not save it again", function()
    local ed, fs = deleting({ keys = { { "del" } } })
    ed:key("C-o")
    eq(fs.files["/p/lib/util.lua"], nil); eq(ed:doc_name(), "util.lua (deleted)")
    ed:switch_to(ed:find_doc("/p/main.lua")); ed:key("f5")
    eq(ed.msg, "Not run"); eq(fs.files["/p/lib/util.lua"], nil)
    eq(#ed:recoveries(), 1, "its text is kept")
end)

test("another file given a deleted one's name is not written over", function()
    local ed, fs = deleting({ prompt = { "lib/util.lua" }, keys = { function(v)
        v:key("del"); v:select("/p/app2.lua"); v:key("C-r"); return {}
    end } })
    fs.files["/p/app2.lua"] = "return 2\n"
    ed:key("C-o")
    eq(fs.files["/p/lib/util.lua"], "return 2\n")
    ed:switch_to(ed:find_doc("/p/main.lua")); ed:key("f5")
    eq(fs.files["/p/lib/util.lua"], "return 2\n")
    ok(ed:open_path("/p/lib/util.lua")); eq(ed.doc.buf:line(1), "return 2"); eq(#ed.docs, 3)
end)

test("a name that an open file waits to be saved under is not given away", function()
    local err = {}
    local ed, fs = tree_ed({ "/p/main.lua", "/p/new.lua" }, { prompt = { "new.lua", "NEW.lua" }, keys = { function(v)
        v:select("/p/main.lua"); v:key("C-r"); err[1] = v.note
        v:key("C-n"); err[2] = v.note
        return {}
    end } })
    ed:key("C-o")
    eq(err[1], "new.lua is open: close it first"); eq(err[2], "NEW.lua is open, not saved yet")
    ok(fs.files["/p/main.lua"]); eq(fs.files["/p/new.lua"], nil)
end)

test("save as: not over a file that is open too", function()
    local ed, fs = tree_ed({ "/p/main.lua", "/p/lib/util.lua" }, { prompt = { "/p/MAIN.lua" } })
    local was = fs.files["/p/main.lua"]
    ed:run("save_as")
    ok(ed.msg_err); eq(fs.files["/p/main.lua"], was); eq(ed.doc.path, "/p/lib/util.lua")
end)

test("one file under two spellings is one document", function()
    local ed, fs = tree_ed({ "/p/lib/util.lua" }, { prompt = { "tool.lua" }, keys = { { "C-r" } } })
    ed:type("-- ")
    local d = ed.doc
    eq(ed:open_path("/P/Lib/Util.lua"), d); eq(#ed.docs, 1)
    ed.doc.path = "/p/LIB/UTIL.lua"          -- opened by a name typed so
    ed:key("C-o")
    eq(fs.files["/p/lib/util.lua"], nil); eq(d.path, "/p/lib/tool.lua")
    ed:key("C-s"); eq(fs.files["/p/lib/tool.lua"], "-- return {}\n")
end)

test("definition: a module open under another spelling keeps its changes", function()
    local ed = make(nil, nil, { ["/p/app.json"] = "{}", ["/p/main.lua"] = "local u = require('util')\n",
        ["/p/Util.lua"] = "return {}\n" })
    ed:open_path("/p/Util.lua"); ed:type("-- mine "); local d = ed.doc
    ed:open_path("/p/main.lua"); ed.doc.cx = 20
    ed:key("C-S-d")
    eq(ed.doc, d); eq(#ed.docs, 2)
end)

test("recovery: a copy opened beside its open file keeps a copy of its own", function()
    local ed, fs = make("one\n"); fs.mkdir("/data/editor")
    ed:type("x"); ed:autosave()
    local item = ed:recoveries()[1]
    local a = ed.doc
    local b = ed:open_recovery(item)
    eq(b.path, nil); a.buf:mark_unsaved(); ed:autosave()
    ok(a.recover_file ~= b.recover_file); eq(#ed:recoveries(), 2)
    ed:drop_recovery(b); ok(fs.files[a.recover_file])
end)

test("run here: not while unsaved work cannot be kept", function()
    local ed = make(nil, { keys = {} }, { ["/p/main.lua"] = "print(1)" })
    ed:open_path("/p/main.lua"); ed:type(" ")
    fileio.fs.fail_write = "recover"
    ed:key("C-S-p"); eq(ed.msg, "Save main.lua first: it cannot be kept")
end)

test("run here: the editor's collector is left alone", function()
    ok(tonumber(here("collectgarbage('stop')\ncollectgarbage('incremental')\ncollectgarbage()\nprint(collectgarbage('count'))")[1]))
    ok(collectgarbage("isrunning"))
    local seen = table.concat((here("collectgarbage('what')"))); ok(seen:find("invalid option"), seen)
end)

test("browser: ../ moves a file up; a missing folder is said to be missing", function()
    local note
    local ed, fs = tree_ed({ "/p/lib/util.lua" }, { prompt = { "gone/", "../" }, keys = { function(v)
        v:key("C-r"); note = v.note; v:key("C-r"); return {}
    end } })
    ed:key("C-o")
    eq(note, "No folder /p/lib/gone"); eq(fs.files["/p/util.lua"], "return {}\n"); eq(ed.doc.path, "/p/util.lua")
end)

test("browser: a search over long names is quick", function()
    local files = { ["/p/app.json"] = "{}", ["/p/main.lua"] = "" }
    for i = 1, 600 do files["/p/node_modules/some-module-" .. i .. "/dist/esm/internal/helpers/index.test.js"] = "" end
    local ed = make(nil, { keys = { function(v)
        v:set_filter("mnjs"); ok(#v.rows > 0)
        local t = os.clock(); v:set_filter("eessttq"); ok(os.clock() - t < 0.5); eq(#v.rows, 0)
        return {}
    end } }, files)
    ed:open_path("/p/main.lua"); ed:key("C-o")
end)

-- Every bound key is one the device's keyboard can send (app.lua's
-- translate): no Shift+Up/Down (those are PgUp/PgDn), no Shift with a
-- symbol (the symbol itself comes), no F10 (the menu).
test("bindings are keys the keyboard can send", function()
    for k in pairs(Editor.KEYMAP) do
        ok(not k:find("S%-up$") and not k:find("S%-down$"), k)
        ok(not k:find("S%-[^%a]$") or k:find("S%-%a$"), k)
        ok(not k:find("S%-tab$") and not k:find("S%-del$") and not k:find("S%-enter$"), k)
        ok(not k:find("f10"), k)
    end
end)

test("key labels", function()
    eq(Editor.key_label("C-S-s"), "Ctrl+Shift+S")
    eq(Editor.key_label("A-x"), "Alt+X")
    eq(Editor.key_label("pgdn"), "PgDn")
    eq(Editor.key_label("f8"), "Shift+F3")
    eq(Editor.key_label("C-f8"), "Ctrl+Shift+F3")
    eq(Editor.key_label("A-insert"), "Alt+I")
end)

local filter = arg[1]
os.exit(H.run(filter) and 0 or 1)
