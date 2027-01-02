build: all

all: patched

patched: orig/src
	-rm -rf gifsicle
	cp -R orig gifsicle
	touch patched

orig/src: ../.gitmodules
	../scripts/fetch-submodule orig && touch orig/src

clean:
	-rm -rf patched gifsicle

.PHONY: build all install clean
