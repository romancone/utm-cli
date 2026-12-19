# utm-cli: build, test, install, uninstall. Needs the Swift toolchain of the Xcode Command Line Tools.
PREFIX ?= /usr/local
BIN = .build/release/utm-cli

.PHONY: build test install uninstall clean
build:
	swift build -c release --product utm-cli

test:
	swift build -c release
	swift run -c release utm-cli-tests
	sh tests/control-endpoint.sh $(BIN)

# Installs one file. Nothing named "utm" is installed and utmctl is left alone.
install: build
	install -d "$(PREFIX)/bin"
	install -m 755 $(BIN) "$(PREFIX)/bin/utm-cli"
	@echo "installed: $(PREFIX)/bin/utm-cli   (first steps: utm-cli doctor)"

# Removes the one installed file. Your state folder (~/.utm-cli: instances, keys, grants) is yours: remove instances
# with utm-cli first, then delete the folder yourself. See README.md, "Uninstall".
uninstall:
	rm -f "$(PREFIX)/bin/utm-cli"
	@echo "removed: $(PREFIX)/bin/utm-cli   (the state folder ~/.utm-cli was not touched)"

clean:
	rm -rf .build
