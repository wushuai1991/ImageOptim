HELPINDEXES=$(addsuffix Help.helpindex, $(wildcard *.lproj/Help/))
SUBMODULES=../Sparkle/Sparkle ../svgcleaner/src

# 签名身份可覆盖：CI 上没有 "Developer ID" 证书，硬编码会让 make 直接失败（exit 75）
CODESIGN_IDENTITY ?= Developer ID

build: all

all: $(SUBMODULES) pngout helpindexes

$(SUBMODULES): ../.gitmodules
	../scripts/fetch-submodule $(shell dirname $@) && touch $@

# pngout 是第三方预编译二进制（上游只提供"当前版本"的固定文件名），
# 因此必须锁哈希：否则上游换包/被投毒时我们无从察觉。
# 升级时先对新 zip 跑 `shasum -a 256`，把结果替换下面这行，并在同一个提交里改 URL/文件名。
PNGOUT_URL ?= https://www.jonof.id.au/files/kenutils/pngout-20230322-mac.zip
PNGOUT_ZIP ?= pngout-20230322-mac.zip
PNGOUT_SHA256 ?= 2e3eb79345206040ae3a0d0d0ecfe9ad01d92fe5002b8a1676a65632a56840e1

# 找不到指定身份时退到 ad-hoc 签名（codesign -s -），保证 arm64 上仍可执行
pngout:
	@if [ ! -f $(PNGOUT_ZIP) ]; then curl -fL --retry 3 -o $(PNGOUT_ZIP) $(PNGOUT_URL); fi
	@echo "$(PNGOUT_SHA256)  $(PNGOUT_ZIP)" | shasum -a 256 -c -
	unzip -p $(PNGOUT_ZIP) pngout-20230322-mac/pngout > pngout
	test -s pngout
	chmod a+rx pngout
	@if codesign -s "$(CODESIGN_IDENTITY)" ./pngout --force 2>/dev/null; then \
		echo "Signed pngout with '$(CODESIGN_IDENTITY)'"; \
	else \
		echo "No '$(CODESIGN_IDENTITY)' identity available, falling back to ad-hoc signature"; \
		codesign -s - ./pngout --force; \
	fi

clean:
	-rm -rf pngout pngout-20230322-mac.zip

install:

helpindexes:: $(HELPINDEXES)

%/Help.helpindex: %/index.html %/prefs.html
	./makehelp.sh $(patsubst %.lproj/Help/Help.helpindex,%,$@)

.PHONY: build all install clean
