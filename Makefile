PICODECK_ROOT ?= $(HOME)/Projects/PicoDeck/picodeck
export PICODECK_ROOT
VERSION := $(shell python3 -c 'import json; print(json.load(open("app.json"))["version"])')

.PHONY: test e2e zip clean

# Host tests: the editor driven with synthetic keys (any Lua 5.4).
test:
	lua tests/unit/run.lua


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
