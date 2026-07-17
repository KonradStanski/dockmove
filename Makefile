PREFIX ?= /usr/local
BINDIR ?= $(PREFIX)/bin
DESTDIR ?=

.PHONY: all build install uninstall clean

all: build

build:
	./build.sh

install: build
	install -d "$(DESTDIR)$(BINDIR)"
	install -m 755 build/dockmove "$(DESTDIR)$(BINDIR)/dockmove"
	install -m 755 build/dockmove-payload.dylib "$(DESTDIR)$(BINDIR)/dockmove-payload.dylib"

uninstall:
	rm -f "$(DESTDIR)$(BINDIR)/dockmove"
	rm -f "$(DESTDIR)$(BINDIR)/dockmove-payload.dylib"

clean:
	rm -rf build .tmp
