ODIN      ?= odin
CLANG     ?= clang
LD_LLD    ?= $(shell command -v ld.lld 2>/dev/null || for p in /opt/homebrew/bin/ld.lld /opt/homebrew/opt/lld/bin/ld.lld /opt/homebrew/opt/lld@*/bin/ld.lld /usr/local/bin/ld.lld /usr/local/opt/lld/bin/ld.lld /usr/local/opt/lld@*/bin/ld.lld; do if [ -x "$$p" ]; then echo "$$p"; break; fi; done)
CODESIGN  ?= codesign
ODIN_MIN_OS ?= 15.0

BUILD_DIR ?= build
CACHE_DIR ?= .cache
BIN       := $(BUILD_DIR)/dokar
VZ_OBJ    := $(BUILD_DIR)/vz_bridge.o
INIT_OBJ  := $(BUILD_DIR)/init.o
INIT_BIN  := $(BUILD_DIR)/init
KERNEL    := $(CACHE_DIR)/Image
INITRD    := $(CACHE_DIR)/initramfs.cpio
VZ_LDFLAGS := -extra-linker-flags:"$(CURDIR)/$(VZ_OBJ) -framework Virtualization -framework Foundation"

.PHONY: all build vz-bridge test test-desktop kernel kernel-custom init initrd run install install-app install-cli release uninstall uninstall-app install-docker-shim uninstall-docker-shim clean clean-all

all: build

$(VZ_OBJ): src/vz/vz_bridge.m src/vz/vz_bridge.h
	@mkdir -p $(BUILD_DIR)
	$(CLANG) -fobjc-arc -O2 -mmacosx-version-min=$(ODIN_MIN_OS) -c src/vz/vz_bridge.m -o $(VZ_OBJ)

vz-bridge: $(VZ_OBJ)

build: $(VZ_OBJ)
	@mkdir -p $(BUILD_DIR)
	$(ODIN) build src -out:$(BIN) -o:speed -minimum-os-version:$(ODIN_MIN_OS) $(VZ_LDFLAGS)
	$(CODESIGN) --entitlements packaging/entitlements.plist --force -s - $(BIN)
	@ls -lh $(BIN)

test: $(VZ_OBJ)
	$(ODIN) test src -minimum-os-version:$(ODIN_MIN_OS) $(VZ_LDFLAGS)
	$(ODIN) test src/vz -minimum-os-version:$(ODIN_MIN_OS) $(VZ_LDFLAGS)
	$(ODIN) test src/vmm -minimum-os-version:$(ODIN_MIN_OS) $(VZ_LDFLAGS)
	$(ODIN) test src/hv
	$(ODIN) test src/fdt
	$(ODIN) test src/loader
	$(ODIN) test src/cpio
	$(ODIN) test src/device
	$(ODIN) test src/virtio
	$(ODIN) test src/net
	$(ODIN) test src/ext2
	$(ODIN) test src/oci
	$(ODIN) test src/snapshot
	$(ODIN) test src/build
	$(ODIN) test src/docker_api -minimum-os-version:$(ODIN_MIN_OS) $(VZ_LDFLAGS)

test-desktop:
	go -C desktop test -count=1 ./...

kernel:
	sh scripts/fetch-kernel.sh $(CACHE_DIR)

kernel-custom:
	sh scripts/build-kernel.sh $(CACHE_DIR)

init:
	@mkdir -p $(BUILD_DIR)
	@if [ -z "$(LD_LLD)" ]; then echo "error: ld.lld not found in PATH or Homebrew lld paths (install via Homebrew: brew install lld)" >&2; exit 1; fi
	$(ODIN) build guest -target:linux_arm64 -build-mode:obj -bedrock -no-crt -no-thread-local -default-to-nil-allocator -no-entry-point -no-rtti -o:size -out:$(INIT_OBJ)
	$(LD_LLD) -static -s --gc-sections -e _start $(INIT_OBJ) -o $(INIT_BIN)
	@rm -f $(INIT_OBJ)
	@ls -lh $(INIT_BIN)

initrd: build init
	@mkdir -p $(CACHE_DIR)
	@if [ -f "$(CACHE_DIR)/kernel.version" ] && grep -q '^dokar-monolithic-' "$(CACHE_DIR)/kernel.version"; then \
		$(BIN) pack-initrd --init $(INIT_BIN) --out $(INITRD); \
	else \
		$(BIN) pack-initrd --init $(INIT_BIN) --modules-dir $(CACHE_DIR)/modules --out $(INITRD); \
	fi

run: build kernel initrd
	$(BIN) boot --kernel $(KERNEL) --initrd $(INITRD)

install:
	sh scripts/install.sh

install-app:
	sh scripts/install.sh --app

install-cli:
	sh scripts/install.sh --cli-only

release:
	bash scripts/release-app.sh

uninstall:
	sh scripts/install.sh --uninstall

uninstall-app:
	sh scripts/install.sh --uninstall-app

install-docker-shim:
	sh scripts/install.sh --docker-shim

uninstall-docker-shim:
	sh scripts/install.sh --uninstall-docker-shim

clean:
	rm -rf $(BUILD_DIR)

clean-all: clean
	rm -rf $(CACHE_DIR)
