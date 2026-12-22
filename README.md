# Text Editor

A nano-style text editor for [PicoDeck](https://picodeck.net) on the
ClockworkPi PicoCalc. It edits any file on the SD card (it has the
`root-filesystem` requirement).

- Several files open at once, with a recent-files list that remembers where
  you were in each file
- Undo and redo
- Cut, copy and paste. Cutting with nothing selected cuts the whole line,
  and several cuts in a row collect together, as in nano.
- Selection with a mark (Ctrl+Space, then move), since the keyboard has no
  Shift+arrows
- Find (case, Lua pattern and whole-word options) with a match count, find
  next and previous, replace with a confirmation for each match or all at
  once, go to line, and back/forward through the places you jumped from
- A list of the file's functions (Ctrl+Shift+L), opened on the one you are in.
  Typing narrows it. Markdown headings, INI and YAML sections, Makefile targets
  and CSS rules are listed the same way.
- Replace in files (Ctrl+Shift+R): lists every match under a folder first, and
  writes only the ones left ticked, after asking. The last one can be undone,
  also after running the program or restarting the editor.
- Go to definition (Ctrl+Shift+D): from a name to the function, variable or
  parameter it stands for, in this file or another of the project, and from a
  `require` or `#include` to the file. Alt+Left comes back.
- A syntax check for Lua (compiled, not run) and JSON, on Ctrl+T and after
  every save
- Syntax colours for Lua, Python, C/C++, JavaScript/JSON, shell, Makefiles,
  INI/TOML/YAML, Markdown, HTML/XML, CSS and diffs
- Auto-indent, smart Home, a closing brace that dedents, comment toggling,
  justify, move or duplicate lines, sort, change case and trim whitespace
- Word completion from the file's own words, bookmarks, and keyboard
  macros (record, then replay as one undoable step)
- Word wrap, line numbers, whitespace display and a current-line highlight
- Optional: hard wrap while typing (Alt+L, at the justify width),
  auto-closing brackets and quotes, and a view-only mode per file
- Tabs and UTF-8 shown properly and saved back unchanged; CRLF files stay
  CRLF
- Saves are atomic: the file is written beside the old one, then swapped in,
  with an optional backup (`file~`)
- Unsaved work is copied to the card after 8 s without a key, and offered
  back at the next start if the editor did not close normally (a flat
  battery, Exit App from the system menu)
- A browser for the whole card (Ctrl+O): a folder tree that starts at the app
  folder you are working in, where typing finds any file below by part of its
  name. It makes, renames, moves and deletes files and folders.
- Runs what you are editing (F5): the app folder the file is in (the nearest
  one above it with `app.json` and `main.lua`), else the file itself as a
  script. When it ends, the editor comes back with the same files open, on the
  line of the error if there was one.
- Each file keeps its own indentation: tabs, or spaces and how many
- Files too big to load (over 1 MB, or more than memory allows) open
  read-only, a screen at a time
- Opens text files from the File Manager (or any app that calls
  `picocalc.sys.open`): .txt, .md, .json, .csv, .log, .ini, .cfg and .lua.
  A .lua file runs by default; pick the editor from "Open with..." (F3).
  Quitting goes back to the app that opened it.
- F1 lists every command and its keys. Type to filter the list, then press
  Enter to run the selected command.

## Keys

The PicoCalc keyboard has no Home, End or Page keys of its own. Shift turns
other keys into them: Shift+Tab is **Home**, Shift+Del is **End**,
Shift+Up/Down are **PgUp/PgDn**, and Shift+Enter is **Insert**.

| File | |
|---|---|
| Ctrl+S | Save (asks for a name the first time) |
| Ctrl+Shift+S, Alt+S | Save as |
| Ctrl+O | The browser: open, find, make, rename, delete (below) |
| Ctrl+Shift+O | Open by path |
| Ctrl+N | New file |
| Ctrl+E | Switch between open and recent files |
| Alt+. / Alt+, | Next / previous open file |
| Ctrl+Q | Close the file (the editor quits after the last one) |
| Alt+Q | Quit, asking about each unsaved file |

| Edit | |
|---|---|
| Ctrl+Z / Ctrl+Y | Undo / redo |
| Ctrl+Space, Ctrl+B | Set the mark: moving then selects |
| Ctrl+A | Select all |
| Ctrl+X, Ctrl+K | Cut (the line when nothing is selected) |
| Ctrl+C | Copy (the line when nothing is selected) |
| Ctrl+V, Ctrl+U | Paste |
| Ctrl+D | Duplicate the line or selection |
| Alt+Up / Alt+Down | Move lines up / down |
| Tab / Ctrl+Tab | Indent / unindent (the selected lines) |
| Ctrl+/ | Comment or uncomment lines |
| Ctrl+] | Complete the word from words in the file (again for the next). In Lua, after `picocalc.fs.`, a name for it, a module or `self.`: list what it has |
| Ctrl+J | Justify the paragraph |
| Ctrl+Bksp / Ctrl+Del | Delete a word back / forward |
| Alt+K / Alt+T | Cut to the end of the line / of the file |
| Alt+V | Insert a character by its code (`e9`, `U+00B0`) |
| Insert (Shift+Enter) | Overwrite mode |

| Search | |
|---|---|
| Ctrl+F, Ctrl+W | Find, moving to the first match as you type. In the prompt: Ctrl+E case, Ctrl+R Lua pattern, Ctrl+T whole word |
| Ctrl+G / Ctrl+Shift+G | Find next / previous |
| Ctrl+R, Ctrl+H | Replace (Y yes, N no, A all, Q stop) |
| Ctrl+Shift+F | Find in files under a folder (open files as they are in the editor); Enter opens a match at its line |
| Ctrl+Shift+E | The find-in-files results again |
| Ctrl+Shift+R | Replace in files (below) |
| Ctrl+L | Go to line (`120`, `120:8`, `-1` for the last line, `50%`) |
| Ctrl+Shift+L, Alt+F | List the functions (headings, sections, targets, rules); type to narrow, Enter goes there |
| Ctrl+Shift+D, Alt+O | Go to the definition of the name at the cursor, or the file a `require` or `#include` names |
| Alt+] | Jump to the matching bracket |
| Alt+Left / Alt+Right | Back / forward through jumps (go to line, functions, definitions, find, bracket, bookmarks, files) |
| Ctrl+T | Check Lua or JSON syntax and go to the error (saving checks too) |
| Alt+I | Bookmark the line (bookmarks move with the text) |
| Alt+Shift+Down / Up | Next / previous bookmark |

| In the replace list | |
|---|---|
| Space | Tick or untick the match, or all of a file on its row |
| A | Tick or untick everything |
| Tab | Show the lines as they are, or as they will be |
| Left / Right | Previous / next file |
| Enter | Replace what is ticked, after asking |
| Esc | Leave everything as it is |

An open file changes in the editor, and is saved unless it had unsaved changes
already. *Undo the last replace in files* (Ctrl+P) puts the lines back that
have not been edited since. Files over 256 KB, binary and hidden files are
left out, and matches in `/system` start unticked.

| In the browser | |
|---|---|
| Type | Find files under the top folder by name; Esc goes back to the tree |
| Enter | Open the file; open or close the folder |
| Right / Left | Open a folder / close it, then go to the one above |
| Ctrl+N | New file here, `sub/name` in a folder; `name/` makes a folder |
| Ctrl+R | Rename; `sub/`, `../` or a whole path moves it |
| Del | Delete, after asking |
| Ctrl+H | Show or hide names that start with a dot |

It will not rename or delete the card's top folders, anything in `/system`, or
the editor's own folders. A search reads at most 2000 file names. A file that
is open when it is deleted stays open, unsaved: Ctrl+S asks where to put it.

| Run | |
|---|---|
| F5 | Save and run the app folder, or the script |
| Ctrl+F5 | Run this file only, as a script |
| Ctrl+Shift+P | Run the file or the selection here, as plain Lua, and show what it prints (below) |

A program's `print` goes to the USB console, so after F5 it is not seen here.
Ctrl+Shift+P is for trying things out: it runs what is in the editor, saved or
not, with Lua's own functions, `require` and a clock, and lists the output and
the values returned. The rest of `picocalc` needs a real run. Esc stops a
program that prints; one that loops without printing is ended with *Exit* in
the system menu, and unsaved files are offered again at the next start. It does
not start while unsaved work is too big to be copied for that (512 KB).

F5 saves the files it runs. Unsaved work in other files is kept and comes back
unsaved; undo history does not survive a run. A script on its own can only
`require` files beside it, and `print` goes to the USB serial log. If you made
another app the default for `.lua` files, F5 asks: choose Run script. (The
firmware also asks once after the editor is first installed.)

| View and moving | |
|---|---|
| F1, Ctrl+P | Help: every command and its keys |
| F2 / F3 / F4 | Word wrap / line numbers / font |
| Ctrl+Left / Ctrl+Right | Word left / right |
| Home (Shift+Tab) | Start of the text, then of the line |
| End (Shift+Del) | End of the line |
| PgUp / PgDn, Ctrl+Up / Ctrl+Down | Page up / down |
| Esc | Drop the selection, then go to the start screen (the files stay open); there, quit |
| F8 (Shift+F3) / F9 (Shift+F4) | Record keys (again to stop) / play them back |

In prompts, Up and Down step through the history, Tab completes a path, and
`//` starts the path again at `/`. The system menu has Save, Save all and
quit, and Quit without saving.

Keys can be rebound in `/data/net.picodeck.editor/keys.txt`, one per line:
`bind C-q quit` or `unbind C-w` (the command names are in `editor.lua`'s
`cmd(...)` calls).

Settings, recent files and prompt history are kept in
`/data/net.picodeck.editor/state.txt`, and the clipboard in `clipboard.txt`
beside it.

## Install

From the **App Store** on the device (firmware 0.7.0 or later), or copy the
files listed in `files.txt` to `/apps/editor/` on the SD card.

## Development

`make test` runs the host tests (`lua tests/unit/run.lua`; any Lua 5.4).
`main.lua` draws the first screen and loads the rest, `app.lua` is the device
side and `screen.lua` the drawing they share. Everything else is plain Lua with
no device calls, so the tests drive the whole editor with synthetic keys, an
in-memory filesystem and a scripted host. `make test32` runs them on a Lua built from PicoDeck's sources
with the device's 32-bit integers and floats, which a desktop Lua does not
catch (a decimal literal over 2^31 is a float there).

`make e2e` runs the tests in PicoDeck's simulator. It needs a PicoDeck
checkout with the simulator built (`make simulator` there), at
`~/Projects/PicoDeck/picodeck` or `$PICODECK_ROOT`.

`make zip` builds the release zip from `files.txt`, as CI does. A tag
`v<version>` matching `app.json`'s version publishes it as a release, which
the PicoDeck store lists.

The app was part of the [PicoDeck repository](https://github.com/PicoDeck/picodeck)
until version 1.0.1; its history came with it.
