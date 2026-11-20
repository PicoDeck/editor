PICODECK_ROOT ?= $(HOME)/Projects/PicoDeck/picodeck
export PICODECK_ROOT
VERSION := $(shell python3 -c 'import json; print(json.load(open("app.json"))["version"])')

.PHONY: test test32 e2e zip clean

# Host tests: the editor driven with synthetic keys (any Lua 5.4).
test:
	lua tests/unit/run.lua

# The same tests on a Lua built like the device's: 32-bit integers and
# floats (LUA_32BITS), from PicoDeck's Lua sources.
LUA_SRC ?= $(PICODECK_ROOT)/third_party/lua-5.4/src
build/lua32:
	mkdir -p build
	cc -O2 -std=gnu99 -DLUA_32BITS=1 -DLUA_USE_LINUX -w -o $@ \
		$(filter-out $(LUA_SRC)/luac.c,$(wildcard $(LUA_SRC)/*.c)) -lm -ldl

test32: build/lua32
	build/lua32 tests/unit/run.lua


# Simulator tests: needs PicoDeck's simulator (make simulator in $(PICODECK_ROOT)).
e2e:
	SDL_VIDEODRIVER=dummy python3 -m pytest tests/e2e -v

# The release zip, as CI builds it, from files.txt.
zip:
	mkdir -p build
	rm -f build/picodeck-editor-*.zip
	zip -9 build/picodeck-editor-v$(VERSION).zip $$(cat files.txt)

clean:
	rm -rf build
