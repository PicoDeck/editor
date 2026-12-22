"""Text Editor in the PicoDeck simulator. Moved from PicoDeck's tests/e2e
(test_idle_apps.py, test_terminal.py) when the app got this repo.

It starts in its browser (browser.lua) when there are no recent files; Esc there
goes to the start screen."""
import time

import pytest

from conftest import APP, stage


def _presents_while_idle(sim, seconds=2.0):
    start = sim.present_count()
    time.sleep(seconds)
    return sim.present_count() - start


def _lit_changed_by(sim, key):
    before = sim.screenshot_pil().convert("RGB").tobytes()
    seq = sim.keypress(key)["input_seq"]
    sim.wait_input_consumed(seq)
    time.sleep(0.3)
    return sim.screenshot_pil().convert("RGB").tobytes() != before


def _open_new_file(sim):
    stage(sim)
    sim.launch_app(APP)
    time.sleep(0.6)
    _key(sim, "esc")        # the file browser it starts in, to the start screen
    _key(sim, "enter")      # New file


# Waiting for a key must not redraw and flush the screen flat out: a loop with
# no wait keeps Core 0 and the panel's bus busy on a battery device.

def test_editor_sleeps_until_a_key(simulator):
    _open_new_file(simulator)
    # Twice a second, for the cursor's blink.
    assert _presents_while_idle(simulator) <= 8
    assert _lit_changed_by(simulator, "x")
    simulator.exit_app()
    simulator.wait_for_exit(timeout=10)


def test_editor_cursor_still_blinks_while_idle(simulator):
    _open_new_file(simulator)
    frames = {simulator.screenshot_pil().convert("RGB").tobytes()}
    for _ in range(12):
        time.sleep(0.15)
        frames.add(simulator.screenshot_pil().convert("RGB").tobytes())
    assert len(frames) >= 2
    simulator.exit_app()
    simulator.wait_for_exit(timeout=10)


def _typed_line_shows(sim, first_row_y, last_row):
    """Type more lines than fit, then one more of marks: its row must show."""
    _open_new_file(sim)
    for _ in range(last_row + 6):
        seq = sim.keypress("enter")["input_seq"]
        sim.wait_input_consumed(seq)
    before = sim.screenshot_pil().convert("RGB")
    for ch in "#####":
        seq = sim.keypress(ch)["input_seq"]
        sim.wait_input_consumed(seq)
    time.sleep(0.3)
    after = sim.screenshot_pil().convert("RGB")
    y0 = first_row_y + last_row * 12
    changed = sum(1 for y in range(y0, y0 + 12) for x in range(320)
                  if before.getpixel((x, y)) != after.getpixel((x, y)))
    sim.exit_app()
    sim.wait_for_exit(timeout=10)
    return changed


def test_editor_shows_the_row_it_is_typing_on(simulator):
    """It asked for 24 rows inside bounds that hold 23, so its last row never
    drew: the line being typed at the bottom of the window was invisible."""
    assert _typed_line_shows(simulator, 21, 22) > 20


# ── Editing, end to end ──────────────────────────────────────────────────────
# The editor's logic has host tests (tests/unit); these check it is wired to
# the device: keys reach it, prompts work, files land on the card.

from pathlib import Path

DATA = "data/" + __import__("conftest").APP_ID


def _key(sim, k):
    seq = sim.keypress(k)["input_seq"]
    sim.wait_input_consumed(seq)


def _type(sim, text):
    for ch in text:
        _key(sim, "\n" if ch == "\n" else ch)


def _ctrl(sim, k, shift=False):
    sim.call("inject_button", {"button": "ctrl", "action": "press"})
    if shift:
        sim.call("inject_button", {"button": "shift", "action": "press"})
    _key(sim, k)
    if shift:
        sim.call("inject_button", {"button": "shift", "action": "release"})
    sim.call("inject_button", {"button": "ctrl", "action": "release"})


def _home(sim):
    """Home is Shift+Tab on the PicoCalc keyboard."""
    sim.call("inject_button", {"button": "shift", "action": "press"})
    _key(sim, "tab")
    sim.call("inject_button", {"button": "shift", "action": "release"})


def _rows(sim):
    time.sleep(0.3)
    return sim.get_terminal_buffer()["lines"]


def _card(sim, rel):
    return Path(sim.sd_card_path) / rel


def _quit(sim):
    sim.exit_app()
    sim.wait_for_exit(timeout=10)


def test_type_save_and_find_it_on_the_card(simulator):
    _open_new_file(simulator)
    _type(simulator, "hello\nworld")
    _ctrl(simulator, "s")
    time.sleep(0.3)
    _type(simulator, "t.txt\n")
    time.sleep(0.3)
    assert _card(simulator, DATA + "/t.txt").read_text() == "hello\nworld\n"
    _quit(simulator)


def test_undo_takes_back_a_word(simulator):
    _open_new_file(simulator)
    _type(simulator, "one two")
    assert _rows(simulator)[0] == "one two"
    _ctrl(simulator, "z")
    assert _rows(simulator)[0] == "one"
    _ctrl(simulator, "y")
    assert _rows(simulator)[0] == "one two"
    _quit(simulator)


def test_replace_all_and_save(simulator):
    stage(simulator)
    path = _card(simulator, DATA + "/pets.txt")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("a cat\nthe cat sat\n")
    simulator.launch_app(APP)
    time.sleep(0.8)
    _type(simulator, "pets")       # the browser finds it from the card's root
    time.sleep(0.3)
    _key(simulator, "enter")
    time.sleep(0.4)
    assert _rows(simulator)[0] == "a cat"
    _ctrl(simulator, "r")
    _type(simulator, "cat\ndog\n")
    _key(simulator, "a")           # replace all
    _ctrl(simulator, "s")
    time.sleep(0.3)
    assert path.read_text() == "a dog\nthe dog sat\n"
    _quit(simulator)


def test_recent_files_start_screen(simulator):
    test_type_save_and_find_it_on_the_card(simulator)
    simulator.launch_app(APP)
    time.sleep(0.8)
    rows = _rows(simulator)
    assert any("t.txt" in r for r in rows), rows
    _key(simulator, "enter")       # the newest recent file is selected
    rows = _rows(simulator)
    assert rows[:2] == ["hello", "world"]
    _quit(simulator)


def test_help_list_turns_on_line_numbers(simulator):
    _open_new_file(simulator)
    _type(simulator, "abc")
    _key(simulator, "f1")
    _type(simulator, "line num")
    _key(simulator, "\n")
    assert _rows(simulator)[0].strip() == "1 abc"
    _quit(simulator)


def test_find_as_you_type_then_type_over_the_match(simulator):
    _open_new_file(simulator)
    _type(simulator, "hello world")
    _ctrl(simulator, "f")
    _type(simulator, "wor\n")
    _type(simulator, "X")
    assert _rows(simulator)[0] == "hello Xld"
    _quit(simulator)


def test_complete_a_word(simulator):
    _open_new_file(simulator)
    _type(simulator, "elephant\nel")
    _ctrl(simulator, "]")
    assert _rows(simulator)[1] == "elephant"
    _quit(simulator)


def test_unsaved_work_survives_an_exit_from_the_system_menu(simulator):
    """After 8 s without keys a copy of unsaved work goes to the data dir; an
    exit that skips the editor's own quit leaves it, and the next start
    offers it first."""
    _open_new_file(simulator)
    _type(simulator, "precious")
    time.sleep(9.5)
    data = _card(simulator, DATA)
    assert any(p.name.startswith("recover-") for p in data.iterdir())
    _quit(simulator)                     # the system's exit: no save prompt
    simulator.launch_app(APP)
    time.sleep(0.8)
    rows = _rows(simulator)
    assert any("Recover Untitled" in r for r in rows), rows
    _key(simulator, "enter")
    assert _rows(simulator)[0] == "precious"
    _quit(simulator)


def test_a_held_arrow_repeats(simulator):
    stage(simulator)
    path = _card(simulator, DATA + "/many.txt")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(f"line {i}\n" for i in range(1, 80)))
    simulator.launch_app(APP, file="/" + DATA + "/many.txt")
    time.sleep(0.8)
    simulator.call("inject_button", {"button": "down", "action": "press"})
    time.sleep(1.2)
    simulator.call("inject_button", {"button": "down", "action": "release"})
    time.sleep(0.2)
    moved = simulator.get_terminal_buffer()["cursor_y"]
    # one press, then a repeat every 45 ms after 350 ms: well past 5 lines
    assert 8 <= moved <= 22, moved
    time.sleep(0.5)
    assert simulator.get_terminal_buffer()["cursor_y"] == moved   # it stops
    _quit(simulator)


def test_keys_typed_fast_after_ctrl_f_go_into_the_prompt(simulator):
    _open_new_file(simulator)
    _type(simulator, "abc x")
    _home(simulator)
    # Ctrl+F and the next key in one poll, without waiting in between
    simulator.call("inject_button", {"button": "ctrl", "action": "press"})
    simulator.keypress("f")
    simulator.call("inject_button", {"button": "ctrl", "action": "release"})
    seq = simulator.keypress("x")["input_seq"]
    simulator.wait_input_consumed(seq)
    _key(simulator, "\n")
    _type(simulator, "X")
    assert _rows(simulator)[0] == "abc X"
    _quit(simulator)


def test_a_macro_replays_what_was_typed_into_a_prompt(simulator):
    _open_new_file(simulator)
    _type(simulator, "ab ab")
    _home(simulator)
    _key(simulator, "f8")                  # record
    _ctrl(simulator, "f")
    _type(simulator, "b\n")
    _type(simulator, "Z")
    _key(simulator, "f8")                  # stop
    assert _rows(simulator)[0] == "aZ ab"
    _key(simulator, "f9")                  # play: finds the next b, types Z
    assert _rows(simulator)[0] == "aZ aZ"
    _ctrl(simulator, "z")                  # one undo takes the playback back
    assert _rows(simulator)[0] == "aZ ab"
    _quit(simulator)


def test_opened_with_a_file_goes_straight_to_it_and_saves_to_it(simulator):
    # as the File Manager opens it (sys.open): APP_FILE names the file
    path = _card(simulator, "data/notes/todo.txt")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("milk\neggs\n")
    stage(simulator)
    simulator.launch_app(APP, file="/data/notes/todo.txt")
    time.sleep(0.8)
    assert _rows(simulator)[:2] == ["milk", "eggs"]   # no start screen, no browser
    _type(simulator, "tea ")
    _ctrl(simulator, "s")
    time.sleep(0.3)
    assert path.read_text() == "tea milk\neggs\n"
    _quit(simulator)


def test_the_manifest_opens_text_files():
    import json
    from conftest import REPO
    opens = json.loads((REPO / "app.json").read_text())["opens"]
    assert {"txt", "md", "json", "csv", "log", "ini", "cfg", "lua"} <= set(opens)


# ── Running (F5) ─────────────────────────────────────────────────────────────
# A real trip: sys.open ends the editor, runs the target and starts the editor
# again, which reopens its files.

LOOP = """picocalc.sys.log("RAN " .. APP_ID)
while true do
    picocalc.input.update()
    if picocalc.input.getButtonsPressed() & picocalc.input.BTN_ESC ~= 0 then return end
    picocalc.sys.sleep(10)
end
"""


def _write(sim, rel, text):
    path = _card(sim, rel)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


def _lua_default(sim, app):
    """The card's choice of app for .lua files ("" for Run script), with both
    apps seen: a new one makes the firmware ask once."""
    import json
    from conftest import APP_ID
    _write(sim, "system/file-types.json", json.dumps(
        {"lua": {"default": app, "seen": ["builtin:run-script", APP_ID]}}))


def _wait_rows(sim, check, timeout=6):
    end = time.time() + timeout
    while time.time() < end:
        try:
            rows = _rows(sim)
            if check(rows):
                return rows
        except RuntimeError:      # no terminal while the script runs
            pass
    raise AssertionError("the editor did not come back")


def test_run_a_script_and_come_back_to_the_same_files(simulator):
    _write(simulator, "data/p/hello.lua", LOOP)
    _write(simulator, "data/q/other.txt", "other\n")
    stage(simulator)
    _lua_default(simulator, "")
    simulator.launch_app(APP, file="/data/q/other.txt")
    time.sleep(0.8)
    _type(simulator, "unsaved ")
    _key(simulator, "f5")                  # not Lua: refused, nothing lost
    assert _rows(simulator)[0] == "unsaved other"
    assert _card(simulator, "data/q/other.txt").read_text() == "other\n"
    simulator.exit_app()
    simulator.wait_for_exit(timeout=10)

    simulator.launch_app(APP, file="/data/p/hello.lua")
    time.sleep(0.8)
    _type(simulator, "x=1 ")
    _key(simulator, "f5")
    simulator.wait_for_log("RAN script.hello", timeout=6)
    assert _card(simulator, "data/p/hello.lua").read_text().startswith("x=1 picocalc")
    simulator.keypress("esc")
    _wait_rows(simulator, lambda r: r[0].startswith("x=1 picocalc"))
    assert not _card(simulator, DATA + "/session.txt").exists()
    _quit(simulator)


def test_run_an_app_folder_and_come_back_at_the_error(simulator):
    _write(simulator, "data/game/app.json", '{"id": "dev.game", "name": "Game"}')
    _write(simulator, "data/game/main.lua", 'require("lib.util").go()\n')
    _write(simulator, "data/game/lib/util.lua",
           "local M = {}\nfunction M.go()\n    return M.a.b\nend\nreturn M\n")
    stage(simulator)
    simulator.launch_app(APP, file="/data/game/main.lua")
    time.sleep(0.8)
    _key(simulator, "f5")
    _wait_rows(simulator, lambda r: r[0].startswith("local M"))
    _type(simulator, "--here")             # the cursor is on the error's line
    assert _rows(simulator)[2].startswith("--here")
    simulator.exit_app()
    simulator.wait_for_exit(timeout=10)


def test_run_asks_when_the_editor_is_the_default_for_lua(simulator):
    from conftest import APP_ID
    _write(simulator, "data/p/hello.lua", LOOP)
    stage(simulator)
    _lua_default(simulator, APP_ID)
    simulator.launch_app(APP, file="/data/p/hello.lua")
    time.sleep(0.8)
    _key(simulator, "f5")
    simulator.wait_for_log(r"\[OPEN\] list \.lua", timeout=6)
    simulator.keypress("down")
    time.sleep(0.2)
    simulator.keypress("enter")
    simulator.wait_for_log("RAN script.hello", timeout=6)
    simulator.keypress("esc")
    _wait_rows(simulator, lambda r: r[0].startswith("picocalc"))
    _quit(simulator)


# ── The browser (Ctrl+O) ─────────────────────────────────────────────────────

def _project(sim):
    _write(sim, "data/game/app.json", '{"id": "dev.game", "name": "Game"}')
    _write(sim, "data/game/main.lua", 'require("lib.util")\n')
    _write(sim, "data/game/lib/util.lua", "return {}\n")
    stage(sim)
    sim.launch_app(APP, file="/data/game/lib/util.lua")
    time.sleep(0.8)


def test_the_browser_shows_the_app_folder_and_finds_a_file(simulator):
    _project(simulator)
    _ctrl(simulator, "o")
    rows = [r.rstrip() for r in _rows(simulator)[:6]]
    assert rows[0] == " /data/game"
    assert rows[1].split() == ["../", "up"]
    assert rows[2].strip() == "- lib/"
    assert rows[3].split() == ["util.lua", "10", "B", "[open]"]
    assert rows[4].split()[0] == "app.json"
    _type(simulator, "mai")
    assert _rows(simulator)[0].rstrip() == " Find: mai"
    _key(simulator, "enter")
    assert _rows(simulator)[0].startswith("require")
    _quit(simulator)
    simulator.wait_for_exit(timeout=10)


def test_the_browser_makes_renames_and_deletes_on_the_card(simulator):
    _project(simulator)
    game = _card(simulator, "data/game")
    _ctrl(simulator, "o")
    _ctrl(simulator, "n")
    _type(simulator, "sub/new.lua\n")         # a file, and the folder it is in
    time.sleep(0.3)
    assert (game / "lib/sub/new.lua").read_text() == ""
    _type(simulator, "x = 1")
    _ctrl(simulator, "s")
    _ctrl(simulator, "o")
    _ctrl(simulator, "r")
    for _ in range(7):
        _key(simulator, "backspace")
    _type(simulator, "old.lua\n")
    time.sleep(0.3)
    assert (game / "lib/sub/old.lua").read_text() == "x = 1\n"
    assert not (game / "lib/sub/new.lua").exists()
    _key(simulator, "left")                   # its folder
    _key(simulator, "del")
    _key(simulator, "enter")                  # Enter is No
    assert (game / "lib/sub/old.lua").exists()
    _key(simulator, "del")
    _key(simulator, "y")
    time.sleep(0.3)
    assert not (game / "lib/sub").exists()
    assert (game / "lib/util.lua").exists()
    simulator.exit_app()
    simulator.wait_for_exit(timeout=10)


# ── The function list (Ctrl+Shift+L) ─────────────────────────────────────────

def test_the_function_list_opens_on_the_current_one_and_narrows(simulator):
    body = "".join(f"local function step{i}(a)\n    return a + {i}\nend\n\n" for i in range(1, 41))
    _write(simulator, "data/long.lua", body)
    stage(simulator)
    simulator.launch_app(APP, file="/data/long.lua")
    time.sleep(0.8)
    _ctrl(simulator, "l")
    _type(simulator, "158\n")
    _ctrl(simulator, "l", shift=True)
    rows = _rows(simulator)
    assert any(r.split() == ["step40(a)", "157"] for r in rows), rows
    _type(simulator, "step23")
    rows = [r.split() for r in _rows(simulator)[:3]]
    assert rows[0] == ["Find:", "step23"] and rows[1] == ["step23(a)", "89"] and not rows[2]
    _key(simulator, "enter")
    buf = simulator.get_terminal_buffer()
    assert any(r.startswith("local function step23(a)") for r in _rows(simulator))
    assert buf["cursor_x"] == len("local function ")
    _quit(simulator)
    simulator.wait_for_exit(timeout=10)


# ── Go to definition (Ctrl+Shift+D) ──────────────────────────────────────────

def test_go_to_definition_opens_the_module_and_comes_back(simulator):
    _write(simulator, "data/game/app.json", '{"id": "dev.game", "name": "Game"}')
    _write(simulator, "data/game/lib/util.lua", "local M = {}\n\nfunction M.clamp(v)\nend\nreturn M\n")
    _write(simulator, "data/game/main.lua", 'local util = require("lib.util")\nutil.clamp(1)\n')
    stage(simulator)
    simulator.launch_app(APP, file="/data/game/main.lua")
    time.sleep(0.8)
    _ctrl(simulator, "l")
    _type(simulator, "2:6\n")
    _ctrl(simulator, "d", shift=True)
    time.sleep(0.4)
    buf = simulator.get_terminal_buffer()
    assert _rows(simulator)[2].startswith("function M.clamp(v)")
    assert (buf["cursor_x"], buf["cursor_y"]) == (len("function M."), 2)
    _ctrl(simulator, "e")                 # the open files: both are there
    rows = _rows(simulator)
    assert any("main.lua" in r for r in rows) and any("util.lua" in r for r in rows), rows
    _key(simulator, "esc")
    _quit(simulator)
    simulator.wait_for_exit(timeout=10)


# ── Replace in files (Ctrl+Shift+R) ──────────────────────────────────────────

def test_replace_in_files_on_the_card_and_undone_after_a_restart(simulator):
    _write(simulator, "data/game/app.json", '{"id": "dev.game", "name": "Game"}')
    _write(simulator, "data/game/main.lua", "speed(1)\nprint(speed)\n")
    util = _card(simulator, "data/game/lib/util.lua")
    util.parent.mkdir(parents=True, exist_ok=True)
    util.write_bytes(b"-- speed\r\nreturn speed\nend_of speed")      # mixed line ends
    main = _card(simulator, "data/game/main.lua")
    stage(simulator)
    simulator.launch_app(APP, file="/data/game/main.lua")
    time.sleep(0.8)
    _ctrl(simulator, "r", shift=True)
    _type(simulator, "speed\nvelo\n")
    _key(simulator, "enter")              # in the app's folder
    time.sleep(0.4)
    rows = [r.rstrip() for r in _rows(simulator)[:8]]
    assert rows[0] == " speed -> velo"
    assert rows[1].split() == ["[x]", "lib/util.lua", "3"]
    assert rows[2] == "   [x] 1 -- speed"
    assert rows[5].split() == ["[x]", "main.lua", "2"]
    _key(simulator, "tab")
    assert _rows(simulator)[2].rstrip() == "   [x] 1 -- velo"
    _key(simulator, "down")
    _type(simulator, " ")                 # not the first one
    _key(simulator, "enter")
    _key(simulator, "enter")              # Enter is No
    assert "speed" in main.read_text()
    _key(simulator, "enter")
    _key(simulator, "y")
    time.sleep(0.5)
    assert main.read_text() == "velo(1)\nprint(velo)\n"
    assert util.read_bytes() == b"-- speed\r\nreturn velo\nend_of velo"
    assert _rows(simulator)[0].startswith("velo(1)")
    _quit(simulator)
    simulator.wait_for_exit(timeout=10)

    simulator.launch_app(APP, file="/data/game/main.lua")
    time.sleep(0.8)
    _ctrl(simulator, "p")
    _type(simulator, "undo the last")
    _key(simulator, "enter")
    _key(simulator, "y")
    time.sleep(0.4)
    assert main.read_text() == "speed(1)\nprint(speed)\n"
    assert util.read_bytes() == b"-- speed\r\nreturn speed\nend_of speed"
    _quit(simulator)
    simulator.wait_for_exit(timeout=10)


# ── Run here (Ctrl+Shift+P), and completion from the firmware's tables ───────

def test_run_here_shows_output_and_goes_to_an_error(simulator):
    _write(simulator, "data/t/a.lua", "for i = 1, 3 do print(i, i * i) end\nerror('oops')\n")
    stage(simulator)
    simulator.launch_app(APP, file="/data/t/a.lua")
    time.sleep(0.8)
    _ctrl(simulator, "p", shift=True)
    time.sleep(0.3)
    rows = [r.strip() for r in _rows(simulator)[:6]]
    assert rows[1:5] == ["1       1", "2       4", "3       9", "a.lua:2: oops"], rows
    _key(simulator, "enter")
    assert simulator.get_terminal_buffer()["cursor_y"] == 1
    _quit(simulator)
    simulator.wait_for_exit(timeout=10)


def test_a_program_that_never_ends_is_exited_with_the_work_kept(simulator):
    _write(simulator, "data/t/a.lua", "while true do end\n")
    stage(simulator)
    simulator.launch_app(APP, file="/data/t/a.lua")
    time.sleep(0.8)
    _type(simulator, " ")
    _ctrl(simulator, "p", shift=True)
    time.sleep(0.5)
    simulator.exit_app()
    simulator.wait_for_exit(timeout=10)
    data = _card(simulator, DATA)
    assert any("while true" in p.read_text() for p in data.glob("recover-*.txt"))


def test_completion_lists_what_the_firmware_has(simulator):
    _write(simulator, "data/t/a.lua", "local fs = picocalc.fs\nfs.readF\n")
    stage(simulator)
    simulator.launch_app(APP, file="/data/t/a.lua")
    time.sleep(0.8)
    _ctrl(simulator, "l")
    _type(simulator, "2:9\n")
    _ctrl(simulator, "]")
    assert _rows(simulator)[1].rstrip() == "fs.readFile"
    simulator.exit_app()
    simulator.wait_for_exit(timeout=10)


# ── Esc: one step back ───────────────────────────────────────────────────────

def test_esc_goes_to_the_start_screen_and_back_and_quits_from_there(simulator):
    _write(simulator, "data/t/a.lua", "one\n")
    stage(simulator)
    simulator.launch_app(APP, file="/data/t/a.lua")
    time.sleep(0.8)
    _type(simulator, "x")
    _key(simulator, "esc")
    rows = _rows(simulator)
    assert "New file" in rows[1] and "Open a file" in rows[2] and "a.lua [+]" in rows[3], rows
    assert any(p.name.startswith("recover-") for p in _card(simulator, DATA).iterdir())
    _key(simulator, "enter")               # the file is the one selected
    assert _rows(simulator)[0] == "xone"
    _ctrl(simulator, "z")                  # and has its undo history
    assert _rows(simulator)[0] == "one"
    _key(simulator, "esc")
    _key(simulator, "up")
    _key(simulator, "enter")               # the browser
    _key(simulator, "esc")                 # back to the start screen
    assert "New file" in _rows(simulator)[1]
    _key(simulator, "esc")                 # and out: nothing is unsaved
    simulator.wait_for_exit(timeout=10)


def test_the_system_menu_saves_from_the_start_screen(simulator):
    path = _write(simulator, "data/t/a.lua", "one\n")
    stage(simulator)
    simulator.launch_app(APP, file="/data/t/a.lua")
    time.sleep(0.8)
    _type(simulator, "x")
    _key(simulator, "esc")
    simulator.keypress("menu")
    time.sleep(0.4)
    _key(simulator, "enter")
    time.sleep(0.5)
    assert _card(simulator, "data/t/a.lua").read_text() == "xone\n"
    assert _rows(simulator)[0] == "xone"      # the file, not a screen in the way
    _quit(simulator)


# ── The first screen, shown while the editor loads ───────────────────────────

# Holds the loading, with the recent files on the screen, for two seconds.
SLOW_LOAD = """do local real = require
function require(name)
    if name == "buffer" and not SLOWED then SLOWED = true; picocalc.sys.sleep(2000) end
    return real(name)
end end
"""


def _launch_slowly(sim, font=0):
    _write(sim, "data/t/a.lua", "aaa\n")
    _write(sim, "data/t/b.lua", "bbb\n")
    _write(sim, DATA + "/state.txt",
           f"set font {font}\nrecent 1 1 /data/t/a.lua\nrecent 1 1 /data/t/b.lua\n")
    stage(sim, prepend=SLOW_LOAD)
    sim.launch_app(APP)
    time.sleep(1.0)


@pytest.mark.parametrize("font", [0, 1])
def test_the_list_shown_while_loading_is_the_real_one(simulator, font):
    _launch_slowly(simulator, font)
    # all but the header's clock and the bar, which says "Loading..." at first
    def parts():
        shot = simulator.screenshot_pil().convert("RGB")
        return shot.crop((0, 0, 200, 21)), shot.crop((0, 21, 320, 302))
    early = parts()
    assert len(set(early[1].getdata())) > 3             # a list, not a blank
    time.sleep(2.2)
    late = parts()
    assert early[0].tobytes() == late[0].tobytes(), "the title"
    assert early[1].tobytes() == late[1].tobytes(), "the list"
    _key(simulator, "enter")
    assert _rows(simulator)[0] == "aaa"
    _quit(simulator)


def test_keys_pressed_while_loading_count(simulator):
    _launch_slowly(simulator)
    for key in ("down", "up", "down", "enter"):
        simulator.keypress(key)
        time.sleep(0.1)
    _wait_rows(simulator, lambda r: r[0] == "bbb")
    _quit(simulator)


def test_esc_while_loading_quits(simulator):
    _launch_slowly(simulator)
    simulator.keypress("esc")
    simulator.wait_for_exit(timeout=5)
    assert "recent 1 1 /data/t/a.lua" in _card(simulator, DATA + "/state.txt").read_text()
