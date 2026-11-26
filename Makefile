PREFIX ?= /usr/local
BINDIR ?= $(PREFIX)/bin
DESTDIR ?=

.PHONY: all build install uninstall clean

all: build

build:
	./build.sh

install: build
	PREFIX="$(PREFIX)" BINDIR="$(BINDIR)" DESTDIR="$(DESTDIR)" \
		./scripts/install-bazel.sh bazel-bin/dockmove bazel-bin/dockmove-payload.dylib

uninstall:
	rm -f "$(DESTDIR)$(BINDIR)/dockmove"
	rm -f "$(DESTDIR)$(BINDIR)/dockmove-payload.dylib"

clean:
	bazel clean
