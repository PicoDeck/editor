-- Text Editor for PicoDeck: the device side. The editor itself (editor.lua)
-- knows nothing of the screen or keyboard; this file turns keyboard events
-- into key names, draws the document through the terminal widget, and gives
-- the editor its prompts, dialogs and lists.

local pc    = picocalc
local disp  = pc.display
local input = pc.input
local fs    = pc.fs
local sys   = pc.sys
local ui    = pc.ui

-- Compiling the modules takes over a second on the device: show the app's
-- frame first, so the launch answers at once.
do
    disp.clear(disp.BLACK)
    ui.drawHeader("Text Editor")
    disp.fillRect(0, 302, 320, 18, disp.rgb(20, 20, 60))
    disp.fillRect(0, 302, 320, 1, disp.rgb(60, 60, 100))
    disp.drawText(6, 307, "Loading...", disp.rgb(150, 150, 165), disp.rgb(20, 20, 60))
    disp.flush()
end

local Editor = require("editor")
local View   = require("view")
local fileio = require("fileio")
local runner = require("runner")
local tu     = require("textutil")

fileio.fs = fs

-- ── Screen ───────────────────────────────────────────────────────────────────
-- Header 0-20 (ui.drawHeader), 23 terminal rows of 12 px from 21, the footer
-- bar 302-319 (the same bar ui.drawFooter draws).

local COLS, ROWS = 53, 23
local TOP = 21
local FOOT_Y = 302
local TERM_END = TOP + ROWS * 12

local C_BAR    = disp.rgb(20, 20, 60)
local C_BORDER = disp.rgb(60, 60, 100)
local C_TEXT   = disp.WHITE
local C_DIM    = disp.rgb(150, 150, 165)
local C_ACCENT = disp.rgb(240, 200, 90)
local C_ERR    = disp.rgb(255, 120, 110)
local C_FIELD  = disp.rgb(8, 8, 28)
local C_SEL    = disp.rgb(44, 78, 150)
local C_ON     = disp.rgb(120, 220, 140)

local MSG_MS   = 4000
local AUTOSAVE_MS = 8000  -- unsaved work is copied after this long without keys
local IDLE_MS  = 520    -- just past the cursor's 500 ms blink; also the clock

local FONTS = { [0] = "scientifica", [1] = "scientifica_bold" }

local term = pc.terminal.new(COLS, ROWS, 1)
term:setRenderBounds(TOP, FOOT_Y)
term:setLineNumbers(false)
term:setScrollbar(false)
term:setScrollbarColors(disp.rgb(40, 40, 56), disp.rgb(130, 130, 150))
term:setWordWrap(false)
term:setCursorVisible(true)
term:setCursorBlink(true)
term:setColors(disp.rgb(214, 214, 214), disp.BLACK)

local ed      -- the Editor
local cur_font = -1

local function now() return sys.getTimeMs() end

-- ── Drawing ──────────────────────────────────────────────────────────────────

local function apply_font()
    local f = ed.settings.font
    if f ~= cur_font then
        term:setFont(FONTS[f] or FONTS[0])
        cur_font = f
    end
end

-- Write rows to the terminal: all of them (after term:clear), or with
-- `changed` only those that differ from what it holds.
local ERASE = "\27[2K"
local function put_rows(rows, changed)
    if not changed then term:clear() end
    for r = 1, #rows do
        if not changed then
            if rows[r] ~= "" then
                term:setCursor(0, r - 1)
                term:write(rows[r])
            end
        elseif changed[r] then
            term:setCursor(0, r - 1)
            term:write(ERASE .. rows[r])
        end
    end
end

-- Show the terminal. With a scrollbar its last column is the bar's, which is
-- thinner than the column: the renderer leaves the rest as it was.
local SB_X = 320 - 6
local function render_term(sb)
    if sb then disp.fillRect(SB_X, TOP, 6, ROWS * 12, disp.BLACK) end
    term:render()
    disp.fillRect(0, TERM_END, 320, FOOT_Y - TERM_END, disp.BLACK)
end

local function draw_header(title)
    if not title then
        local d = ed.doc
        local name = tu.cells(ed:title(d), 4).text      -- the font is ASCII: one cell a char
        local flag = d.readonly and " [RO]" or (d.buf:modified() and " [+]" or "")
        local pre = #ed.docs > 1 and string.format("%d/%d ", ed:doc_index(d) or 1, #ed.docs) or ""
        local room = 34 - #pre - #flag
        if #name > room then      -- the file's own name matters most
            local base = tu.cells(ed:doc_name(d), 4).text
            if #base + 2 <= room then name = ".." .. name:sub(-(room - 2))
            else name = base:sub(1, room - 2) .. ".." end
        end
        title = pre .. name .. flag
    end
    ui.drawHeader(title)
end

-- What the document view shows: when it has not changed (an idle redraw
-- for the cursor blink and the clock), the terminal already holds it.
local last_sig, term_dirty = nil, true
local last_cx, last_cy = nil, nil
local last_sb = false
local function b(v) return v and 1 or 0 end
local function doc_sig()
    local d = ed.doc
    local s = ed.search
    local st = ed.settings
    return table.concat({ tostring(d), d.buf.version or 0, d.buf.marks_v or 0, d.cy, d.cx, d.my or 0,
        d.mx or 0, d.top_y, d.top_seg, d.left, b(s.active), s.text or "",
        b(s.case), b(s.pattern), b(s.word), b(st.wrap), b(st.line_numbers),
        st.tab_width, b(st.syntax), b(st.whitespace), b(st.hl_line), d.lang_key,
        st.font }, ",")
end

local function draw_doc(show_cursor)
    apply_font()
    local d = ed.doc
    local sig = doc_sig()
    if sig ~= last_sig or term_dirty then
        local rows, changed
        rows, last_cx, last_cy, changed = View.render(ed)
        local _, _, _, sb = ed:geometry()
        last_sb = sb > 0
        term:setScrollbar(last_sb)
        if last_sb then term:setScrollInfo(d.buf:count(), d.top_y - 1) end
        put_rows(rows, not term_dirty and changed or nil)
        last_sig, term_dirty = sig, false
    end
    local cx, cy = last_cx, last_cy
    if show_cursor and cy then
        term:setCursorVisible(true)
        term:setCursor(cx, cy)
    else
        term:setCursorVisible(false)
    end
    render_term(last_sb)
end

local function bar()
    disp.fillRect(0, FOOT_Y, 320, 18, C_BAR)
    disp.fillRect(0, FOOT_Y, 320, 1, C_BORDER)
end

local TY = FOOT_Y + 5   -- text baseline row in the bar

local function fit(s, chars)
    if #s <= chars then return s end
    if chars < 3 then return s:sub(1, chars) end
    return s:sub(1, chars - 2) .. ".."
end

local function draw_status()
    bar()
    local d = ed.doc
    local col = tu.col_of(d.buf:line(d.cy), d.cx, ed.settings.tab_width) + 1
    local right = string.format("%d:%d", d.cy, col)
    local n = d.buf:count()
    if n > ROWS then right = right .. string.format(" %d%%", (d.cy * 100) // n) end
    local rw = disp.textWidth(right)
    disp.drawText(320 - 6 - rw, TY, right, C_DIM, C_BAR)
    local room = (320 - 6 - rw - 12) // 6
    if ed.msg and now() - ed.msg_time < MSG_MS then
        disp.drawText(6, TY, fit(ed.msg, room), ed.msg_err and C_ERR or C_TEXT, C_BAR)
        return
    end
    local parts = { d.lang.name }
    local spaces, iw = ed:indent_style()
    parts[#parts + 1] = spaces and (iw .. "sp") or "tab"
    if d.crlf then parts[#parts + 1] = "CRLF" end
    if ed.recording then parts[#parts + 1] = "REC" end
    local y1, x1, y2, x2 = ed:selection()
    if y1 then
        if y1 == y2 then
            local n = utf8.len(d.buf:line(y1):sub(x1, x2 - 1)) or (x2 - x1)
            parts[#parts + 1] = "SEL " .. n .. " ch"
        else
            parts[#parts + 1] = "SEL " .. (y2 - y1 + (x2 > 1 and 1 or 0)) .. " ln"
        end
    elseif d.my and d.sticky then
        parts[#parts + 1] = "MARK"
    end
    if ed.overwrite then parts[#parts + 1] = "OVR" end
    if d.readonly or d.view_only then parts[#parts + 1] = "RO" end
    local left = table.concat(parts, " ")
    disp.drawText(6, TY, fit(left, room), C_ACCENT, C_BAR)
    local hint = "F1 help"
    local x = 6 + disp.textWidth(fit(left, room)) + 12
    if x + disp.textWidth(hint) < 320 - 6 - rw - 6 then
        disp.drawText(x, TY, hint, C_DIM, C_BAR)
    end
end

-- Frame timing, while /data/<app id>/timing.on exists: the frames that
-- handled keys are summed and logged once the keys stop for 2 s.
local TIMING = fs.exists(fs.appPath("timing.on"))
local t_keys = 0
local tstat = { n = 0, keys = 0, doc = 0, rest = 0, max = 0, last_key = 0 }

-- While the keys are idle, the pages above and below the screen are
-- rendered into the view's caches a few rows at a time, so Page Up/Down
-- (and scrolling onto them) mostly finds them ready.
local warm = nil
local WARM_ROWS = 6
local warm_dirty = true   -- set by the main loop when keys or actions ran
local function warm_step()
    local d = ed.doc
    if not d then return false end
    if not warm_dirty and (not warm or #warm.jobs == 0) then return false end
    warm_dirty = false
    local sig = doc_sig()
    if not warm or warm.sig ~= sig then
        local rows, _, w = ed:geometry()
        local by, bseg = ed:step_rows(d.top_y, d.top_seg, rows, w)
        local ay, aseg = ed:step_rows(d.top_y, d.top_seg, -rows, w)
        warm = { sig = sig, jobs = {} }
        if by ~= d.top_y or bseg ~= d.top_seg then
            warm.jobs[#warm.jobs + 1] = { y = by, seg = bseg, left = rows }
        end
        if ay ~= d.top_y or aseg ~= d.top_seg then
            warm.jobs[#warm.jobs + 1] = { y = ay, seg = aseg, left = rows }
        end
    end
    local job = warm.jobs[1]
    if not job then return false end
    local ny, nseg = View.warm(ed, job.y, job.seg, WARM_ROWS)
    job.left = job.left - WARM_ROWS
    if not ny or job.left <= 0 then table.remove(warm.jobs, 1) else job.y, job.seg = ny, nseg end
    return true
end

local function draw_editor()
    local t0 = TIMING and sys.getTimeUs()
    draw_header()
    draw_doc(true)
    local t1 = TIMING and sys.getTimeUs()
    draw_status()
    disp.flush()
    if TIMING then
        local t2 = sys.getTimeUs()
        if t_keys > 0 then
            local total = t_keys + t2 - t0
            tstat.n = tstat.n + 1
            tstat.keys = tstat.keys + t_keys
            tstat.doc = tstat.doc + (t1 - t0)
            tstat.rest = tstat.rest + (t2 - t1)
            if total > tstat.max then tstat.max = total end
            tstat.last_key = now()
        elseif tstat.n > 0 and now() - tstat.last_key > 2000 then
            local m = sys.getMemInfo()
            sys.log(string.format("TIMING %d key frames: keys %d us, doc %d us, rest %d us avg; worst %d us; free %d KB",
                tstat.n, tstat.keys // tstat.n, tstat.doc // tstat.n, tstat.rest // tstat.n,
                tstat.max, (m.psram_free or 0) // 1024))
            tstat = { n = 0, keys = 0, doc = 0, rest = 0, max = 0, last_key = 0 }
        end
        t_keys = 0
    end
end

-- ── Keys ─────────────────────────────────────────────────────────────────────
-- Event keycodes (src/drivers/keyboard.h) to key names. Under Shift the
-- keyboard sends other codes for some keys (Shift+Tab is Home, Shift+Del End,
-- Shift+Up/Down PgUp/PgDn, Shift+Enter Insert, Shift+F1-F4 F6-F9) and nothing
-- for Shift+Left/Right; the simulator sends the plain key with Shift held,
-- folded here to the same names.

local KEYS = {
    [0xB5] = "up", [0xB6] = "down", [0xB4] = "left", [0xB7] = "right",
    [0x0A] = "enter", [0x0D] = "enter", [0xB1] = "esc", [0x08] = "bksp",
    [0x09] = "tab", [0xD4] = "del", [0xD1] = "insert", [0xD2] = "home",
    [0xD5] = "end", [0xD6] = "pgup", [0xD7] = "pgdn",
    [0x81] = "f1", [0x82] = "f2", [0x83] = "f3", [0x84] = "f4", [0x85] = "f5",
    [0x86] = "f6", [0x87] = "f7", [0x88] = "f8", [0x89] = "f9",
}
local SHIFTED = { tab = "home", del = "end", up = "pgup", down = "pgdn",
    enter = "insert", f1 = "f6", f2 = "f7", f3 = "f8", f4 = "f9" }
local SHIFT_CODE = { home = true, ["end"] = true, pgup = true, pgdn = true,
    insert = true, f6 = true, f7 = true, f8 = true, f9 = true }
local NO_REPEAT = { esc = true, insert = true, f1 = true, f2 = true, f3 = true,
    f4 = true, f5 = true, f6 = true, f7 = true, f8 = true, f9 = true }

local BTN_CTRL, BTN_ALT, BTN_SHIFT = input.BTN_CTRL, input.BTN_ALT, input.BTN_SHIFT

-- Event -> key name (and the char for "char"), or nil.
local function translate(ev)
    local mods = ev.mods or 0
    local ctrl = mods & BTN_CTRL ~= 0
    local alt = mods & BTN_ALT ~= 0
    local shift = mods & BTN_SHIFT ~= 0
    local key = ev.key or 0
    if ev.type == "down" then
        local name = KEYS[key]
        if not name then return nil end
        if ev["repeat"] and NO_REPEAT[name] then return nil end
        local base = name
        local shifted = SHIFT_CODE[name]
        if shift and SHIFTED[name] then name = SHIFTED[name]; shifted = true end
        local prefix = (ctrl and "C-" or "") .. (alt and "A-" or "")
        if shift and not shifted then prefix = prefix .. "S-" end
        return prefix .. name, nil, base
    elseif ev.type == "char" then
        if key < 0x20 or key > 0x7E then return nil end
        if ctrl or alt then
            local c = string.char(key)
            local name = (ctrl and "C-" or "") .. (alt and "A-" or "")
            if shift and c:match("%a") then name = name .. "S-" end
            if key == 0x20 then return name .. "space" end
            return name .. c:lower()
        end
        return "char", ev.char
    end
    return nil
end

-- Read the keys that arrived. Returns a list of {name, ch}.
-- A held arrow, Backspace or Del repeats here, faster than the keyboard's
-- own 10 a second: after REPEAT_DELAY, every REPEAT_RATE ms while the key
-- is down. The keyboard's repeats of that key (fresh presses with no
-- release between) are dropped, but they also show it is still held: the
-- driver cannot always see a release (one under Shift comes as another
-- key's code, or as nothing), so the repeat also stops when Shift, Alt or
-- Ctrl changes, when any other key arrives, and when the keyboard's repeats
-- stop coming for REPEAT_ALIVE ms.
local REPEAT_DELAY, REPEAT_RATE, REPEAT_ALIVE = 350, 45, 1200
local REPEATS = { up = true, down = true, left = true, right = true, bksp = true, del = true }
local MOD_MASK = BTN_SHIFT | BTN_ALT | BTN_CTRL
local held = nil   -- { key, name, next = ms, seen = ms, mods }

local function read_keys()
    input.update()
    local out = {}
    while true do
        local ev = input.pollEvent()
        if not ev then break end
        if ev.type == "up" then
            if held and ev.key == held.key then held = nil end
        else
            local name, ch, base = translate(ev)
            if held and held.key == ev.key and ev.type == "down" then
                held.seen = now()     -- the keyboard's own repeat
                name = nil
            elseif ev.type == "down" and REPEATS[base] and name then
                held = { key = ev.key, name = name, next = now() + REPEAT_DELAY, seen = now(),
                         mods = input.getButtons() & MOD_MASK }
            elseif held and name and not (ev.type == "char" and ev.key == held.key) then
                held = nil            -- another key (a modifier's own events are not)
            end
            if name then out[#out + 1] = { name, ch } end
        end
    end
    if held then
        local t = now()
        if not input.isKeyDown(held.key) or (input.getButtons() & MOD_MASK) ~= held.mods or
           t - held.seen > REPEAT_ALIVE then
            held = nil
        elseif t >= held.next then
            out[#out + 1] = { held.name }
            held.next = t + REPEAT_RATE
        end
    end
    return out
end

-- Keys wait in one queue that the main loop and every modal (prompt, ask,
-- pick) take from, a key at a time: a key typed just after one that opens
-- a prompt goes into the prompt, and the keys after a modal closes carry
-- on in order. While a macro records, every key taken is recorded, those
-- typed into prompts too; playing one puts its keys back into the queue.
local key_queue = {}

local function poll_keys()
    local ks = read_keys()
    for i = 1, #ks do key_queue[#key_queue + 1] = ks[i] end
end

local MACRO_KEYS = { macro_record = true, macro_play = true }
local function pop_key()
    local k = table.remove(key_queue, 1)
    if k and ed and ed.recording and not ed.playing and not k.fed then
        local id = k[1] ~= "char" and Editor.KEYMAP[k[1]]
        if not (id and MACRO_KEYS[id]) then ed.macro_rec[#ed.macro_rec + 1] = { k[1], k[2] } end
    end
    return k
end

-- Are more keys waiting? (Reads the keyboard when the queue is empty.)
local function more_keys()
    if #key_queue == 0 then poll_keys() end
    return #key_queue > 0
end

-- The next key, redrawing with draw() now and then (the cursor blink).
local function next_key(draw)
    local last = now()
    while true do
        if #key_queue == 0 then poll_keys() end
        local k = pop_key()
        if k then return k end
        local t = now()
        if t - last >= IDLE_MS then
            draw()
            last = t
        else
            sys.sleep(16)
        end
    end
end

-- What a prompt or question is asked over: the document, or the list that
-- asked it.
local backdrop = nil
local function draw_behind()
    if backdrop then backdrop() else draw_header(); draw_doc(false) end
end

-- ── Prompt (one line in the bar) ─────────────────────────────────────────────

local function complete_path(text)
    local dir, prefix = text:match("^(.*/)([^/]*)$")
    if not dir then return nil end
    local list_dir = dir == "/" and "/" or dir:sub(1, -2)
    local ok, entries = pcall(fs.listDir, list_dir)
    if not ok or type(entries) ~= "table" then return nil end
    local lp = prefix:lower()
    local matches = {}
    for _, e in ipairs(entries) do
        if e.name:sub(1, #lp):lower() == lp then
            matches[#matches + 1] = e.name .. (e.is_dir and "/" or "")
        end
    end
    table.sort(matches, function(a, b) return a:lower() < b:lower() end)
    return dir, prefix, matches
end

local function common_prefix(list)
    local p = list[1] or ""
    for i = 2, #list do
        local s = list[i]
        local n = 0
        while n < #p and n < #s and p:sub(n + 1, n + 1):lower() == s:sub(n + 1, n + 1):lower() do
            n = n + 1
        end
        p = p:sub(1, n)
    end
    return p
end

local function prompt(label, default, opts)
    opts = opts or {}
    local text = default or ""
    local pos = #text + 1
    local selected = opts.select and #text > 0
    local hist = opts.history or {}
    local hi = 0
    local edit_text = text
    local cycle = nil     -- path completion: { list, i, dir }
    local note = nil
    local toggles = opts.toggles or {}

    local function draw()
        draw_behind()
        bar()
        local x = 6
        disp.drawText(x, TY, label, C_ACCENT, C_BAR)
        x = x + disp.textWidth(label) + 6
        -- toggles on the right
        local tx = 320 - 6
        for i = #toggles, 1, -1 do
            local t = toggles[i]
            local s = t.label
            tx = tx - disp.textWidth(s)
            disp.drawText(tx, TY, s, t.get() and C_ON or C_BORDER, C_BAR)
            tx = tx - 6
        end
        if note then
            tx = tx - disp.textWidth(note)
            disp.drawText(tx, TY, note, C_DIM, C_BAR)
            tx = tx - 6
        end
        local room = (tx - x - 4) // 6
        if room < 4 then room = 4 end
        local shown = tu.cells(text, 4).text
        local ccol = tu.col_of(text, pos, 4)
        local start = 0
        if ccol >= room then start = ccol - room + 1 end
        local vis = shown:sub(start + 1, start + room)
        disp.fillRect(x - 2, FOOT_Y + 3, room * 6 + 4, 12, C_FIELD)
        disp.drawText(x, TY, vis, C_TEXT, selected and C_SEL or C_FIELD)
        local cxp = x + (ccol - start) * 6
        local under = shown:sub(ccol + 1, ccol + 1)
        if under == "" then under = " " end
        disp.fillRect(cxp, FOOT_Y + 4, 6, 10, C_TEXT)
        disp.drawText(cxp, TY, under, C_FIELD, C_TEXT)
        disp.flush()
    end

    local function set(t, p)
        text = t
        pos = p or #t + 1
        selected = false
    end

    local reported = text   -- what on_change last saw (the default counts)
    local toggled = false
    draw()
    while true do
        local k = next_key(draw)
        local name, ch = k[1], k[2]
        local handled = false
        for _, t in ipairs(toggles) do
            for _, tk in ipairs(t.keys) do
                if tk == name then t.set(not t.get()); handled = true; toggled = true end
            end
        end
        if name ~= "tab" then cycle = nil; note = nil end
        if handled then
            -- a toggle
        elseif name == "enter" then
            return text
        elseif name == "esc" then
            return nil
        elseif name == "char" then
            if selected then set("", 1) end
            text = text:sub(1, pos - 1) .. ch .. text:sub(pos)
            pos = pos + #ch
        elseif name == "bksp" then
            if selected then set("", 1)
            elseif pos > 1 then
                local p = tu.prev_pos(text, pos)
                text = text:sub(1, p - 1) .. text:sub(pos)
                pos = p
            end
        elseif name == "del" then
            if selected then set("", 1)
            elseif pos <= #text then
                text = text:sub(1, pos - 1) .. text:sub(tu.next_pos(text, pos))
            end
        elseif name == "C-k" then
            set(text:sub(1, pos - 1), pos)
        elseif name == "left" then
            selected = false
            pos = tu.prev_pos(text, pos)
        elseif name == "right" then
            selected = false
            pos = tu.next_pos(text, pos)
        elseif name == "C-left" then
            selected = false
            pos = tu.prev_word(text, pos)
        elseif name == "C-right" then
            selected = false
            pos = tu.next_word(text, pos)
        elseif name == "home" or name == "C-a" then
            selected = false
            pos = 1
        elseif name == "end" or name == "C-e" then
            selected = false
            pos = #text + 1
        elseif name == "up" then
            if hi == 0 then edit_text = text end
            if hi < #hist then hi = hi + 1; set(hist[hi]) end
        elseif name == "down" then
            if hi > 0 then
                hi = hi - 1
                set(hi == 0 and edit_text or hist[hi])
            end
        elseif name == "C-v" or name == "C-u" then
            local clip = (ed.clip.text or ""):match("^[^\n]*")
            if selected then set("", 1) end
            text = text:sub(1, pos - 1) .. clip .. text:sub(pos)
            pos = pos + #clip
        elseif name == "tab" and opts.complete == "path" then
            if cycle then
                cycle.i = cycle.i % #cycle.list + 1
                set(cycle.dir .. cycle.list[cycle.i])
                note = cycle.i .. "/" .. #cycle.list
            else
                local p = ed:resolve(text) or text
                if text:sub(-1) == "/" and p:sub(-1) ~= "/" then p = p .. "/" end
                local dir, prefix, matches = complete_path(p)
                if dir and #matches == 1 then
                    set(dir .. matches[1])
                elseif dir and #matches > 1 then
                    local cp = common_prefix(matches)
                    if #cp > #prefix then
                        set(dir .. cp)
                        note = #matches .. " matches"
                    else
                        cycle = { list = matches, i = 1, dir = dir }
                        set(dir .. matches[1])
                        note = "1/" .. #matches
                    end
                else
                    note = "no match"
                end
            end
        end
        if not more_keys() then
            if opts.on_change and (text ~= reported or toggled) then
                reported = text
                toggled = false
                opts.on_change(text)
            end
            draw()
        end
    end
end

-- ── Ask (a choice in the bar) ────────────────────────────────────────────────

local function ask(question, choices)
    local function draw()
        draw_behind()
        bar()
        local x = 6
        disp.drawText(x, TY, question, C_ACCENT, C_BAR)
        x = x + disp.textWidth(question) + 8
        for _, c in ipairs(choices) do
            local k, label = c[1]:upper(), c[2]
            if x + disp.textWidth(k .. " " .. label) > 318 then
                label = ""
            end
            disp.drawText(x, TY, k, C_TEXT, C_SEL)
            x = x + 8
            if label ~= "" then
                disp.drawText(x, TY, label, C_DIM, C_BAR)
                x = x + disp.textWidth(label) + 8
            end
        end
        disp.flush()
    end
    draw()
    while true do
        local k = next_key(draw)
        local name, ch = k[1], k[2]
        if name == "esc" then return nil end
        if name == "enter" then return choices[1][1] end
        if name == "char" then
            local l = ch:lower()
            for _, c in ipairs(choices) do
                if c[1] == l then return l end
            end
        end
    end
end

-- ── Pick (a list in the terminal area) ───────────────────────────────────────

local theme = View.theme
local C_RIGHT_SEL = { 190, 200, 230 }
local function list_row(left, right, selected, dim, width, header, dir, mark)
    local chars, fgs, bgs = {}, {}, {}
    local bg = selected and theme.sel_bg or theme.bg
    local lfg = dim and theme.dim or theme.fg
    if header then lfg = theme.op; bg = theme.line_bg elseif dir then lfg = theme.key end
    -- one cell a character (the font is ASCII), so the columns line up
    left = tu.cells(left, 4).text
    right = tu.cells(right or "", 4).text
    local maxr = math.max(0, width - #left - 3)
    if #right > maxr then right = maxr > 3 and (".." .. right:sub(-(maxr - 2))) or "" end
    left = left:sub(1, width - 1)
    local n = 0
    local function put(s, fg)
        for i = 1, #s do n = n + 1; chars[n] = s:sub(i, i); fgs[n] = fg; bgs[n] = bg end
    end
    put(" " .. left, lfg)
    -- a part of it in a colour of its own: { first, last, role }
    for i = mark and mark[1] + 1 or 1, mark and math.min(mark[2] + 1, n) or 0 do fgs[i] = theme[mark[3]] end
    local pad = width - n - #right
    if pad > 0 then put(string.rep(" ", pad), lfg) end
    put(right, selected and C_RIGHT_SEL or theme.gutter_fg)
    return View.encode(chars, fgs, bgs, n)
end

-- The line above a list: its filter, or what it says without one.
local function filter_row(text, typed, width)
    local chars, fgs, bgs = {}, {}, {}
    local s = tu.cells(text, 4).text
    if #s > width then s = ".." .. s:sub(-(width - 2)) end
    for i = 1, width do
        chars[i] = i <= #s and s:sub(i, i) or " "
        fgs[i] = (typed and i > 7) and theme.fg or theme.op
        bgs[i] = theme.line_bg
    end
    return View.encode(chars, fgs, bgs, width)
end

-- Rows in the terminal area, with a scrollbar when there are more than fit:
-- top is the first shown of total, shown how many fit.
local function draw_rows(rows, total, top, shown)
    local sb = total > shown
    term:setScrollbar(sb)
    if sb then term:setScrollInfo(total, top - 1) end
    put_rows(rows)
    term_dirty = true
    term:setCursorVisible(false)
    render_term(sb)
end

local function pick(title, items, opts)
    opts = opts or {}
    local filter = ""
    local vis = {}
    local sel = 1
    local top = 1
    local show_filter = opts.filter
    local list_rows = show_filter and ROWS - 1 or ROWS

    -- headers are shown but never selected; tips can be (to scroll to
    -- them) but Enter does nothing there
    local function choosable(vi)
        local it = vis[vi] and items[vis[vi]]
        return it and not it.header
    end
    -- the next selectable row from sel in dir, wrapping round (up/down)
    local function step(dir)
        local n = #vis
        if n == 0 then return end
        local s = sel
        for _ = 1, n do
            s = s + dir
            if s < 1 then s = n elseif s > n then s = 1 end
            if choosable(s) then sel = s; return end
        end
    end
    -- a selectable row at or near sel, looking in dir first, no wrapping
    local function settle(dir)
        local n = #vis
        if n == 0 then sel = 1; return end
        if sel > n then sel = n end
        if sel < 1 then sel = 1 end
        if choosable(sel) then return end
        for _, d in ipairs({ dir or 1, -(dir or 1) }) do
            local s = sel + d
            while s >= 1 and s <= n do
                if choosable(s) then sel = s; return end
                s = s + d
            end
        end
    end

    local function refilter()
        vis = {}
        local f = filter:lower()
        for i, it in ipairs(items) do
            if f == "" then
                vis[#vis + 1] = i
            elseif opts.starts then
                if it.label:lower():sub(1, #f) == f then vis[#vis + 1] = i end
            elseif not it.header and ((it.key or it.label):lower():find(f, 1, true) or
               (it.right and it.right:lower():find(f, 1, true))) then
                vis[#vis + 1] = i
            end
        end
        settle(1)
    end

    if opts.selected then sel = opts.selected end
    refilter()
    -- a selection further down is shown with what is around it
    if sel > list_rows then top = math.min(sel - list_rows // 2, #vis - list_rows + 1) end

    local function draw()
        draw_header(title)
        apply_font()
        if sel < top then top = sel end
        if sel > top + list_rows - 1 then top = sel - list_rows + 1 end
        -- the header just above the selection stays in view
        if top == sel and sel > 1 and items[vis[sel - 1]] and items[vis[sel - 1]].header then
            top = sel - 1
        end
        if top < 1 then top = 1 end
        local sb = #vis > list_rows
        local width = COLS - (sb and 1 or 0)
        local rows = {}
        if show_filter then
            rows[1] = filter_row(" Find: " .. (filter == "" and "(type to filter)" or filter), filter ~= "", width)
        end
        for r = 1, list_rows do
            local vi = top + r - 1
            local it = vis[vi] and items[vis[vi]]
            if it then
                rows[#rows + 1] = list_row(it.label, it.right, vi == sel and not it.header,
                    it.dim or it.info, width, it.header)
            else
                rows[#rows + 1] = ""
            end
        end
        draw_rows(rows, #vis, top, list_rows)
        bar()
        disp.drawText(6, TY, #vis == 0 and "No match" or "Enter: choose  Esc: back", C_DIM, C_BAR)
        local pos = #vis > 0 and (sel .. "/" .. #vis) or "0"
        disp.drawText(320 - 6 - disp.textWidth(pos), TY, pos, C_DIM, C_BAR)
        disp.flush()
    end

    draw()
    while true do
        local k = next_key(draw)
        local name, ch = k[1], k[2]
        local n = #vis
        if name == "esc" then
            if filter ~= "" then filter = ""; refilter() else return nil end
        elseif name == "enter" then
            local it = vis[sel] and items[vis[sel]]
            if it and not it.header and not it.info then return vis[sel] end
        elseif name == "up" then step(-1)
        elseif name == "down" then step(1)
        elseif name == "pgup" or name == "C-up" then sel = math.max(1, sel - list_rows); settle(-1)
        elseif name == "pgdn" or name == "C-down" then sel = math.min(n, sel + list_rows); settle(1)
        elseif name == "home" then sel = 1; top = 1; settle(1)
        elseif name == "end" then sel = n; settle(-1)
        elseif name == "bksp" then
            if #filter > 0 then filter = filter:sub(1, -2); refilter() end
        elseif name == "char" and show_filter then
            filter = filter .. ch
            sel = 1
            top = 1
            refilter()
        end
        if not more_keys() then draw() end
    end
end

-- A list that keeps its own rows and takes its own keys (browser.lua), until
-- it is done.
local function list(view)
    local shown = ROWS - 1
    local function body()
        draw_header(view.title)
        apply_font()
        local vis = view:visible(shown)
        local total = #view.rows
        local width = COLS - (total > shown and 1 or 0)
        local text, typed = view:heading()
        local rows = { filter_row((typed and " Find: " or " ") .. text, typed, width) }
        for _, r in ipairs(vis) do
            rows[#rows + 1] = list_row(r.left, r.right, r.selected, r.dim, width, false, r.dir, r.mark)
        end
        for i = #rows + 1, ROWS do rows[i] = "" end
        draw_rows(rows, total, view.top, shown)
    end
    local function draw()
        body()
        bar()
        local pos = #view.rows > 0 and (view.sel .. "/" .. #view.rows) or "0"
        local rw = disp.textWidth(pos)
        disp.drawText(320 - 6 - rw, TY, pos, C_DIM, C_BAR)
        local text, is_err = view:footer()
        disp.drawText(6, TY, fit(text, (320 - 6 - rw - 12) // 6), is_err and C_ERR or C_DIM, C_BAR)
        disp.flush()
    end
    backdrop = body
    draw()
    while true do
        local k = next_key(draw)
        view:key(k[1], k[2])
        if view.done then break end
        if not more_keys() then draw() end
    end
    backdrop = nil
end

-- ── Progress ─────────────────────────────────────────────────────────────────

-- Returns true when Esc was pressed (a search through files stops then).
local last_progress = nil
local function progress(label, done, total)
    local t = now()
    if last_progress and t - last_progress < 150 then return false end
    last_progress = t
    -- an Esc stops it; other keys wait their turn
    poll_keys()
    local cancel = false
    for i = #key_queue, 1, -1 do
        if key_queue[i][1] == "esc" then table.remove(key_queue, i); cancel = true end
    end
    bar()
    local pct = total > 0 and math.floor(done / total * 100) or 0
    disp.drawText(6, TY, string.format("%s  %d%%", label, pct), C_TEXT, C_BAR)
    disp.fillRect(220, FOOT_Y + 6, 94, 6, C_FIELD)
    disp.fillRect(220, FOOT_Y + 6, (94 * pct) // 100, 6, C_ACCENT)
    disp.flush()
    return cancel
end

-- ── Host ─────────────────────────────────────────────────────────────────────

local STATE_PATH = fs.appPath("state.txt")
local CLIP_PATH = fs.appPath("clipboard.txt")

local host = {}
host.now = now
host.records_keys = true     -- main.lua records macros as keys leave the queue
-- Put keys at the front of the queue (a macro playing back).
function host.feed_keys(list)
    for i = #list, 1, -1 do table.insert(key_queue, 1, list[i]) end
end
host.prompt = prompt
host.ask = ask
host.pick = pick
host.list = list
host.progress = progress
function host.default_dir()
    return (fs.appPath("x"):gsub("/x$", ""))
end
host.data_dir = host.default_dir
host.own_dirs = { APP_DIR, host.default_dir() }     -- the browser keeps these
function host.json_error(text)
    if not pc.json then return nil end
    local ok, v, err = pcall(pc.json.decode, text)
    if not ok then return tostring(v) end
    if v == nil and err then return err end
    return nil
end
function host.mem_free()
    local m = sys.getMemInfo()
    return m and m.psram_free
end
function host.clock()
    local c = sys.getClock()
    if not c or not c.synced then return c end
    c.text = string.format("%02d:%02d", c.hour, c.min)
    if c.epoch and c.epoch > 0 then
        -- the date from the epoch in the configured time zone (minutes)
        local off = pc.sysconfig and tonumber(pc.sysconfig.get("tz_offset") or "")
        local days
        if off then
            days = (c.epoch + off * 60) // 86400
        else
            days = c.epoch // 86400
            local h_utc = (c.epoch % 86400) // 3600
            local shift = c.hour - h_utc
            if shift > 12 then days = days - 1 elseif shift < -12 then days = days + 1 end
        end
        local z = days + 719468
        local era = z // 146097
        local doe = z - era * 146097
        local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
        local y = yoe + era * 400
        local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
        local mp = (5 * doy + 2) // 153
        local d = doy - (153 * mp + 2) // 5 + 1
        local m = mp < 10 and mp + 3 or mp - 9
        if m <= 2 then y = y + 1 end
        c.text = string.format("%04d-%02d-%02d %02d:%02d", y, m, d, c.hour, c.min)
    end
    return c
end

local function read_file(path)
    if not fs.exists(path) then return nil end
    local ok, data = pcall(fs.readFile, path)
    if ok then return data end
    return nil
end

local function write_file(path, data)
    local f = fs.open(path, "w")
    if not f then return false end
    local ok = fs.write(f, data) == #data
    fs.close(f)
    return ok
end

local last_state_save = nil
local function save_state(force)
    if not ed.state_dirty and not force then return end
    local t = now()
    if not force and last_state_save and t - last_state_save < 1000 then return end
    last_state_save = t
    ed.state_dirty = false
    write_file(STATE_PATH, ed:state_text())
end

-- limit: a bigger clipboard is not kept (a run keeps more, to give it back).
local function save_clip(limit)
    if not ed.clip_dirty then return end
    ed.clip_dirty = false
    local text = ed.clip.text or ""
    if #text > (limit or 64 * 1024) then
        -- too big to keep: the old one must not come back either
        if fs.exists(CLIP_PATH) then fs.delete(CLIP_PATH) end
        return
    end
    write_file(CLIP_PATH, (ed.clip.linewise and "lines\n" or "chars\n") .. text)
end

local function load_clip()
    local data = read_file(CLIP_PATH)
    if not data then return end
    local kind, text = data:match("^(%a+)\n(.*)$")
    if kind then ed.clip = { text = text, linewise = kind == "lines" } end
end

-- ── Running ──
-- sys.open ends the editor, runs the script or app folder, and starts the
-- editor again with APP_RETURNED. The session waits in session.txt, after a
-- line with the error log's length, so what the run added to it is known.

local SESSION_PATH = fs.appPath("session.txt")
local ERROR_LOG = "/system/error.log"
local RUN_SCRIPT = "builtin:run-script"

-- Its size; 0 when there is none yet (fs.size gives -1).
local function error_log_size() return math.max(0, fs.size(ERROR_LOG) or 0) end

-- Is some app, not the firmware's Run script, the default for .lua files
-- (this editor, say)? Then the "Open with..." list is asked for: without it
-- F5 would open the file in that app.
local function lua_opens_elsewhere()
    local text = pc.json and read_file("/system/file-types.json")
    if not text then return false end
    local ok, types = pcall(pc.json.decode, text)
    local lua = ok and type(types) == "table" and types.lua
    local app = type(lua) == "table" and lua.default
    return type(app) == "string" and app ~= "" and app ~= RUN_SCRIPT
end

-- Does not return when it runs; else false and why not.
function host.run(target, session)
    if not sys.open then return false, "needs firmware 0.7.0" end
    if not write_file(SESSION_PATH, "errors " .. error_log_size() .. "\n" .. session) then
        return false, "the card is full?"
    end
    save_state(true)
    save_clip(1024 * 1024)
    local ask = not fs.isDir(target) and lua_opens_elsewhere()
    local _, why = sys.open(target, { ask = ask })
    fs.delete(SESSION_PATH)
    input.clearState()
    return false, why
end

-- Back from a run. False when there is no session to go back to.
local function return_from_run()
    local text = read_file(SESSION_PATH)
    if not text then return false end
    fs.delete(SESSION_PATH)      -- first: a session that fails is not tried again
    local was, session = text:match("^errors (%d+)\n(.*)$")
    if not was then return false end
    was = tonumber(was)
    local size, log = error_log_size(), nil
    if size < was then was = 0 end     -- the firmware emptied it: it was full
    if size > was then
        local f = fs.open(ERROR_LOG, "r")
        if f then
            fs.seek(f, was)
            log = fs.read(f, 4096)
            fs.close(f)
        end
    end
    ed:new_file()        -- a header to draw while the files load
    return runner.finish(ed, session, log)
end

-- Modified documents to <path>.save (or the data dir) when the app fails.
local function emergency_save()
    for i, d in ipairs(ed.docs or {}) do
        if d.buf.modified and d.buf:modified() and d.buf.lines then
            local path = d.path and (d.path .. ".save") or
                fs.appPath(string.format("untitled-%d.save", i))
            pcall(fileio.save, path, d.buf.lines, { trailing_nl = true })
        end
    end
end

-- ── Main ─────────────────────────────────────────────────────────────────────

local pending = nil   -- a system menu item's action, run by the main loop

local function start_screen()
    local recs = ed:recoveries()
    if #ed.recent == 0 and #recs == 0 then
        local p = ed:browse("Text Editor")
        if not (p and ed:open_path(p)) then ed:new_file() end
        return
    end
    local items = {}
    for _, r in ipairs(recs) do
        items[#items + 1] = { label = "Recover " .. r.name, right = "unsaved changes", rec = r }
    end
    local first = #items + 1
    items[#items + 1] = { label = "New file", right = "" }
    items[#items + 1] = { label = "Open a file...", right = "browse the card", browse = true }
    for _, r in ipairs(ed.recent) do
        items[#items + 1] = { label = fileio.basename(r.path), right = r.path, path = r.path }
    end
    -- the editor has no document yet: give the header something to show
    ed:new_file()
    local sel = #recs > 0 and 1 or math.min(#items, first + 2)
    local i = pick("Text Editor", items, { selected = sel, filter = true })
    if not i then return end
    local it = items[i]
    if it.rec then
        ed:open_recovery(it.rec)
    elseif it.browse then
        local p = ed:browse("Open")
        if p then ed:open_path(p) end
    elseif it.path then
        ed:open_path(it.path)
    end
end

local function run_key(name, ch)
    local ok, err = pcall(ed.key, ed, name, ch)
    if not ok then
        backdrop = nil
        -- the OS's exit signal (a light userdata) is not ours to catch
        if type(err) ~= "string" then error(err, 0) end
        local d = ed.doc
        if d and d.buf and d.buf.group then d.buf:finish(d.cy, d.cx) end
        -- a macro playing back stops here (its end marker still runs)
        for i = #key_queue, 1, -1 do
            if key_queue[i].fed and key_queue[i][1] ~= "__macro_end" then table.remove(key_queue, i) end
        end
        sys.log("editor error: " .. tostring(err))
        ed:error("Error: " .. tostring(err))
    end
end

local function main()
    -- the lines of a file are long-lived and every keystroke's garbage is
    -- young: generational collection halves the worst frame on the device
    collectgarbage("generational")
    ed = Editor.new(host)
    ed.rows, ed.cols = ROWS, COLS
    ed:load_state(read_file(STATE_PATH))
    if not read_file(STATE_PATH) and pc.sysconfig then
        -- the font setting before 2.0 lived in the system config
        local f = tonumber(pc.sysconfig.get("editor_font") or "")
        if f == 1 then ed.settings.font = 1 end
    end
    load_clip()
    apply_font()
    local keys_text = read_file(fs.appPath("keys.txt"))
    if keys_text then
        local bad = Editor.load_keys(keys_text)
        if #bad > 0 then ed:error("keys.txt: cannot use: " .. bad[1]) end
    end

    sys.addMenuItem("Save", function() pending = "save" end)
    sys.addMenuItem("Save all and quit", function() pending = "save_quit" end)
    sys.addMenuItem("Quit without saving", function()
        save_state(true)
        for _, d in ipairs(ed.docs) do ed:drop_recovery(d) end
        sys.exit()
    end)

    if APP_RETURNED and return_from_run() then
        -- the files are open again
    elseif APP_FILE then
        -- opened with a file (the File Manager, sys.open): straight to it.
        -- The empty document gives a recovery question a header to draw.
        ed:new_file()
        ed:open_path(APP_FILE)
    else
        start_screen()
    end
    if not ed.doc then ed:new_file() end

    local last_draw = now()
    local drawn_msg = nil
    local last_key = now()
    draw_editor()
    while not ed.quit do
        poll_keys()
        local had = #key_queue > 0
        if had then last_key = now(); warm_dirty = true end
        local tk = TIMING and had and sys.getTimeUs()
        while #key_queue > 0 and not ed.quit do
            local k = pop_key()
            run_key(k[1], k[2])
        end
        if tk then t_keys = t_keys + sys.getTimeUs() - tk end
        if pending then
            local p = pending
            pending = nil
            warm_dirty = true
            local ok, err = pcall(function()
                if p == "save" then ed:save_doc(ed.doc)
                elseif p == "save_quit" then
                    for _, d in ipairs(ed.docs) do
                        if d.buf:modified() then ed:switch_to(d); ed:save_doc(d) end
                    end
                    ed:quit_all()
                end
            end)
            if not ok then
                if type(err) ~= "string" then error(err, 0) end
                ed:error("Error: " .. err)
            end
        end
        if ed.quit then break end
        save_state(false)
        -- copies of unsaved work, once the keys have stopped for a while
        if now() - last_key > AUTOSAVE_MS then
            last_key = now()
            local ok, err = pcall(ed.autosave, ed)
            if not ok then
                if type(err) ~= "string" then error(err, 0) end
                sys.log("autosave: " .. err)
            end
        end
        local t = now()
        local msg_gone = ed.msg and drawn_msg == ed.msg_time and t - ed.msg_time >= MSG_MS
        if had or t - last_draw >= IDLE_MS or msg_gone then
            draw_editor()
            last_draw = t
            drawn_msg = (ed.msg and t - ed.msg_time < MSG_MS) and ed.msg_time or nil
        elseif t - last_key < 150 or not warm_step() then
            sys.sleep(16)
        end
    end
    save_state(true)
    save_clip()
end

local ok, err = pcall(main)
if not ok then
    if type(err) == "string" then pcall(emergency_save) end
    error(err, 0)
end
