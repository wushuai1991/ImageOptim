VERSION=1.6.54
TARBALL=/tmp/libpng-$(VERSION).tar.gz
OPTIPNG_FILENAME=$(TARBALL)
URL=https://downloads.sourceforge.net/project/libpng/libpng16/$(VERSION)/libpng-$(VERSION).tar.gz

build: all

all: png.h

png.h: $(TARBALL)
	tar xzf $(TARBALL) --strip-components=1 --exclude='*/contrib' --exclude='*/tests' --exclude='*/test' --exclude='*/projects' --exclude='Makefile*' libpng-$(VERSION)/*.c libpng-$(VERSION)/*.h libpng-$(VERSION)/scripts/pnglibconf.h.prebuilt
	mv scripts/pnglibconf.h.prebuilt pnglibconf.h
	sed -i.bak -e 's/#define PNG_MNG_FEATURES_SUPPORTED/#undef PNG_MNG_FEATURES_SUPPORTED/' -e 's/#define PNG_ARM_NEON_OPT [1-9]/#define PNG_ARM_NEON_OPT 0/' pnglibconf.h && rm pnglibconf.h.bak
	echo '\n#define PNG_ARM_NEON_OPT 0' >> pnglibconf.h
	sed -i.bak 's/defined(TARGET_OS_MAC)/0/' pngconf.h && rm pngconf.h.bak
	touch png.h

$(TARBALL):
	curl -fL --retry 3 -A ImageOptim-download-tools/1.0 -o $(TARBALL) $(URL)

clean:
	rm -f *.c png.h pnglibconf.h pngconf.h pngpriv.h pngdebug.h pnginfo.h pnglibconf.h.prebuilt

install:

.PHONY: build all install clean
