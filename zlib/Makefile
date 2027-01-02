# zlib is not built here! It's included as part of libpng instead.

VERSION=1.3.2
TARBALL=/tmp/zlib-$(VERSION).tar.gz

build: all

all: zlib.h

zlib.h:
	curl -fL --retry 3 -o $(TARBALL) https://github.com/madler/zlib/releases/download/v$(VERSION)/zlib-$(VERSION).tar.gz
	tar xzf $(TARBALL) --strip-components=1 --exclude='*/contrib' --exclude='*/test' --exclude='*/examples' --exclude='*/doc' zlib-$(VERSION)/*.c zlib-$(VERSION)/*.h
	touch zlib.h

clean:
	-rm -f adler32.c compress.c crc32.c deflate.c infback.c inffast.c inflate.c inftrees.c trees.c uncompr.c zutil.c zlib.h zconf.h
	-rm -f gzclose.c gzguts.h gzlib.c gzread.c gzwrite.c

install:

.PHONY: build all install clean
