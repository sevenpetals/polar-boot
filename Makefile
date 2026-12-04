# polar-boot — bare-metal build (Embedded Swift, aarch64-none-none-elf).
# Optional: set REMOTE=user@host for `make remote` to sync and run QEMU tests.

# Swift toolchain with Embedded support (6.2+). Override with TOOLCHAIN=...;
# default: swift-6.2 if present, else swift-latest, else the newest one installed.
TOOLCHAIN ?= $(firstword $(wildcard $(HOME)/Library/Developer/Toolchains/swift-6.2-RELEASE.xctoolchain) \
                        $(wildcard $(HOME)/Library/Developer/Toolchains/swift-latest.xctoolchain) \
                        $(lastword $(sort $(wildcard $(HOME)/Library/Developer/Toolchains/swift-*.xctoolchain))))
SWIFTC    ?= $(if $(TOOLCHAIN),$(TOOLCHAIN)/usr/bin/swiftc,swiftc)
CLANG     ?= $(if $(TOOLCHAIN),$(TOOLCHAIN)/usr/bin/clang,clang)
ifeq ($(origin LD),default)
LD        := $(if $(TOOLCHAIN),$(TOOLCHAIN)/usr/bin/ld.lld,ld.lld)
endif
OBJCOPY   ?= $(if $(TOOLCHAIN),$(TOOLCHAIN)/usr/bin/llvm-objcopy,llvm-objcopy)
OBJDUMP   ?= $(if $(TOOLCHAIN),$(TOOLCHAIN)/usr/bin/llvm-objdump,llvm-objdump)
SIZE      := $(OBJDUMP) -h
SHA       := $(if $(shell command -v shasum 2>/dev/null),shasum,$(if $(shell command -v sha256sum 2>/dev/null),sha256sum,sha256 -q))

REMOTE      ?= user@build-host
# One tree per caller, because `remote` rsyncs with --delete: two jobs sharing a
# directory do not collide loudly, they silently build each other's source. The
# default keeps the historic path so an interactive `make remote` lands where it
# always has; a scheduler passes REMOTE_DIR=github/polar-boot-runs/<run id>.
REMOTE_DIR  ?= github/polar-boot

TARGET   := polar-boot
# SELFTEST=1 builds a variant that deliberately faults at the end (Tools/qemu-test.sh).
# M6 HDMI and USB-C DP are enabled by default (hdmi=0 / dp=0 opt out).
# DPLIGHT remains a compatibility build-directory selector; display startup
# runs once through the ordinary payload policy, including DPLIGHT builds.
BUILD    := build$(if $(SELFTEST),/selftest)$(if $(VHE),/vhe)$(if $(SPLASH_FRAMES),/anim)$(if $(DPLIGHT),/dplight)
LDSCRIPT := Linker/apple-silicon.ld

# BuildStamp.swift is excluded: the swift.o rule generates a hashed copy in
# $(BUILD)/gen and compiles that instead (the checked-in one is the host default).
SWIFT_SRCS := $(shell find Sources -name '*.swift' ! -name 'BuildStamp.swift' | sort)
GEN_STAMP  := $(BUILD)/gen/BuildStamp.swift
# Short git hash, plus -dirty when the tree has uncommitted changes; "unknown"
# where there is no .git (e.g. a `make remote` tree, which rsyncs without it).
GITHASH    := $(shell git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)$(shell git diff --quiet HEAD 2>/dev/null || echo -dirty)
ASM_SRCS   := $(wildcard Assembly/*.S)
C_SRCS     := $(shell find Sources -name '*.c' | sort)
ASM_OBJS   := $(patsubst Assembly/%.S,$(BUILD)/asm/%.o,$(ASM_SRCS))
C_OBJS     := $(patsubst Sources/%.c,$(BUILD)/c/%.o,$(C_SRCS))
SWIFT_OBJ  := $(BUILD)/swift.o

SWIFTFLAGS := -target aarch64-none-none-elf \
              -enable-experimental-feature Embedded \
              -enable-experimental-feature Extern \
              -enable-experimental-feature Volatile \
              -wmo -parse-as-library -Osize \
              -Xcc -ffreestanding -Xcc -mgeneral-regs-only -Xcc -fPIE \
              -Xfrontend -function-sections \
              -Xfrontend -disable-stack-protector \
              -module-name PolarBoot $(if $(SELFTEST),-D SELFTEST) $(if $(DEBUG_RX),-D DEBUG_RX) $(if $(VHE),-D VHE) \
              $(if $(SPLASH_FRAMES),-D SPLASH_ANIMATION) $(if $(DPLIGHT),-D DP_AUTOLIGHT)
CFLAGS     := -target aarch64-none-elf -ffreestanding -nostdlib -mgeneral-regs-only -fPIE \
              -fno-stack-protector -Os -Wall -ffunction-sections -fdata-sections
ASFLAGS    := -target aarch64-none-elf -c $(if $(EARLY_DEBUG),-DEARLY_DEBUG)
LDFLAGS    := -T $(LDSCRIPT) -nostdlib --gc-sections -pie --no-dynamic-linker -z norelro -z max-page-size=0x4000 \
              --orphan-handling=error

.PHONY: all clean qemu test test-unit test-selftest test-el1 test-vhe test-monitor test-boot test-darwin disasm remote size
all: $(BUILD)/$(TARGET).elf $(BUILD)/$(TARGET).bin $(BUILD)/$(TARGET).macho size

# The splash image. **Nothing on the machine parses anything** — the artwork is
# rasterised here, on the host, and only pixels are compiled in: headerless
# premultiplied RGBA8, exactly SPLASH_W * SPLASH_H * 4 bytes per frame, which is
# what `Framebuffer.blit` has always drawn.
#
#     make SPLASH=~/Desktop/Daemon-phk.svg SPLASH_W=191 SPLASH_H=208
#     make SPLASH=art/logo.raw            SPLASH_W=256 SPLASH_H=256
#     make SPLASH_FRAMES=~/art/jump       SPLASH_W=191 SPLASH_H=256 SPLASH_MS=100
#
# A `.raw` is taken as already-rasterised and used as is, so artwork can come
# from anywhere that can export RGBA8. Anything else goes through `svg2raw`,
# which needs AppKit and is therefore built with the *host* swiftc rather than
# the embedded toolchain.
#
# SPLASH_FRAMES names a directory of frames, `*.svg` or `*.raw`, taken in name
# order (00.svg, 01.svg, ...) and all of the same size; frame 0 is the still,
# and the rest play at SPLASH_MS per frame, stepped from the console path while
# the boot goes on (`SplashAnimation`). It is a build variant of its own —
# `-D SPLASH_ANIMATION`, in build/anim — so the images the test suite runs never
# carry a frame stepper. `Tools/splash_frames.py` makes a jump cycle out of a
# single SVG.
#
# Off unless asked for: with no SPLASH the header is 0x0, `drawSplash()` returns
# false, and the image is 155 KB smaller.
SPLASH_W   ?= 191
SPLASH_H   ?= 208
SPLASH_MS  ?= 100
$(BUILD)/svg2raw: Tools/svg2raw.swift
	@mkdir -p $(BUILD)
	swiftc -O $< -o $@
ifdef SPLASH_FRAMES
SPLASH_SRCS := $(sort $(wildcard $(SPLASH_FRAMES)/*.svg $(SPLASH_FRAMES)/*.raw))
ifeq ($(SPLASH_SRCS),)
$(error SPLASH_FRAMES=$(SPLASH_FRAMES) holds no *.svg or *.raw)
endif
SPLASH_N   := $(words $(SPLASH_SRCS))
SPLASH_FRAME_RAWS := $(foreach f,$(SPLASH_SRCS),$(if $(filter .raw,$(suffix $(f))),$(f),$(BUILD)/splash/$(basename $(notdir $(f))).raw))
SPLASH_RAW := $(BUILD)/splash.raw
$(BUILD)/splash/%.raw: $(SPLASH_FRAMES)/%.svg $(BUILD)/svg2raw
	@mkdir -p $(dir $@)
	$(BUILD)/svg2raw $< $@ $(SPLASH_W) $(SPLASH_H)
$(SPLASH_RAW): $(SPLASH_FRAME_RAWS)
	cat $^ > $@
else ifdef SPLASH
SPLASH_N   := 1
ifeq ($(suffix $(SPLASH)),.raw)
SPLASH_RAW := $(SPLASH)
else
SPLASH_RAW := $(BUILD)/splash.raw
$(SPLASH_RAW): $(SPLASH) $(BUILD)/svg2raw
	$(BUILD)/svg2raw $(SPLASH) $@ $(SPLASH_W) $(SPLASH_H)
endif
endif
ifdef SPLASH_RAW
SPLASH_FLAGS := -DSPLASH_W=$(SPLASH_W) -DSPLASH_H=$(SPLASH_H) -DSPLASH_N=$(SPLASH_N) -DSPLASH_MS=$(SPLASH_MS) \
                -DSPLASH_RAW=\"$(abspath $(SPLASH_RAW))\"
# A blob that is not exactly W*H*4*N would be drawn as garbage, or read off the
# end of .rodata. Refuse instead.
#
# In its own target rather than a recipe on splash.o: a recipe there would
# *override* the `$(BUILD)/asm/%.o: Assembly/%.S` pattern rule, and the object
# would never be assembled at all. The comparison is `-ne`, not `!=`, because
# `wc -c` pads its output and the string form fails on equal numbers.
$(BUILD)/splash.checked: $(SPLASH_RAW)
	@mkdir -p $(dir $@)
	@n=`wc -c < $<`; e=$$(( $(SPLASH_W) * $(SPLASH_H) * 4 * $(SPLASH_N) )); \
	 if [ "$$n" -ne "$$e" ]; then \
	     echo "$<: $$n bytes, expected $$e for $(SPLASH_N) x $(SPLASH_W)x$(SPLASH_H) RGBA8" >&2; \
	     exit 1; \
	 fi; \
	 echo "splash: $(SPLASH_N) frame(s) of $(SPLASH_W)x$(SPLASH_H) RGBA8, $$n bytes, $(SPLASH_MS) ms/frame"
	@touch $@

$(BUILD)/asm/splash.o: $(SPLASH_RAW) $(BUILD)/splash.checked
endif

$(BUILD)/asm/%.o: Assembly/%.S
	@mkdir -p $(dir $@)
	$(CLANG) $(ASFLAGS) $(if $(filter splash.o,$(notdir $@)),$(SPLASH_FLAGS)) -o $@ $<

$(BUILD)/c/%.o: Sources/%.c
	@mkdir -p $(dir $@)
	$(CLANG) $(CFLAGS) -c -o $@ $<

# Content, not timestamps.
#
# mtime granularity here is one second and a whole-module compile is faster than
# that, so a file edited in the same second as the last build is "not newer" and
# make skips it — you then debug the previous binary. Not hypothetical: it cost
# two wrong conclusions in one session, once an entry-point change that was
# never assembled and once an exception handler reverted for failing a test it
# had never been part of.
#
# The digest is compared inside the recipe rather than through a stamp file with
# a `.PHONY` prerequisite, because make stats the stamp *before* running that
# prerequisite and then compares against the cached time — the stamp updates and
# the object still does not rebuild.
#
# This recipe deliberately does **not** delete the ELF. An earlier version did,
# as insurance against the same one-second collision one level down, and it
# broke the build outright on a tree with a pre-existing `build/`: make had
# already stat'd the ELF and cached "up to date", so deleting it from inside a
# prerequisite's recipe meant the link never ran and `size` failed on a missing
# file. The insurance was not needed either — a recompile takes twenty seconds,
# so the object's new mtime is comfortably past the old ELF's. The collision
# only ever existed between the sources and the object, which the digest covers.
.PHONY: swift-object
swift-object: ;

$(SWIFT_OBJ): swift-object
	@mkdir -p $(BUILD)/gen
	@printf 'enum BuildStamp { static let version: StaticString = "polar-boot 0.1 %s" }\n' "$(GITHASH)" > $(GEN_STAMP)
	@h=`cat $(SWIFT_SRCS) $(GEN_STAMP) | $(SHA) | cut -d' ' -f1`; \
	 if [ ! -f $@ ] || [ "`cat $(BUILD)/swift.stamp 2>/dev/null`" != "$$h" ]; then \
	     echo "$(SWIFTC) $(SWIFTFLAGS) -c <$(words $(SWIFT_SRCS)) sources + BuildStamp $(GITHASH)> -o $@"; \
	     $(SWIFTC) $(SWIFTFLAGS) -c $(SWIFT_SRCS) $(GEN_STAMP) -o $@ || exit 1; \
	     echo "$$h" > $(BUILD)/swift.stamp; \
	 fi

$(BUILD)/$(TARGET).elf: $(ASM_OBJS) $(C_OBJS) $(SWIFT_OBJ) $(LDSCRIPT)
	$(LD) $(LDFLAGS) -Map $(BUILD)/$(TARGET).map -o $@ $(ASM_OBJS) $(C_OBJS) $(SWIFT_OBJ)

$(BUILD)/$(TARGET).bin: $(BUILD)/$(TARGET).elf Tools/padimage.py
	$(OBJCOPY) -O binary $< $@
	python3 Tools/padimage.py $@

# iBoot-loadable wrapper (real iBoot, qemu-sptm -M darwin)
$(BUILD)/$(TARGET).macho: $(BUILD)/$(TARGET).bin Tools/mkmacho.py
	python3 Tools/mkmacho.py $< $@

size: $(BUILD)/$(TARGET).elf
	@$(SIZE) $<

disasm: $(BUILD)/$(TARGET).elf
	$(OBJDUMP) -d --no-show-raw-insn $< | less

qemu: $(BUILD)/$(TARGET).bin
	Tools/qemu-run.sh

test: test-unit test-selftest test-el1 test-vhe test-monitor test-boot test-darwin

# Host-side unit tests of the pure files (Package.swift), no hardware.
HOST_SWIFT ?= $(if $(wildcard /usr/bin/swift),/usr/bin/swift,$(if $(TOOLCHAIN),$(TOOLCHAIN)/usr/bin/swift,swift))
SWIFT_TEST_FLAGS ?=
test-unit:
	$(HOST_SWIFT) test $(SWIFT_TEST_FLAGS)

test-selftest:
	$(MAKE) SELFTEST=1 $(BUILD)/selftest/$(TARGET).bin
	ELF=build/selftest/$(TARGET).bin Tools/qemu-test.sh

# Same selftest + monitor entered at EL1 (QEMU virt without virtualization),
# the mode a guest of the m1n1 hypervisor runs in.
test-el1:
	$(MAKE) SELFTEST=1 $(BUILD)/selftest/$(TARGET).bin
	EL=1 ELF=build/selftest/$(TARGET).bin Tools/qemu-test.sh
	EL=1 python3 Tools/qemu-monitor-test.py $(BUILD)/$(TARGET).bin

# EL2 with VHE forced on, the configuration Apple cores require.
test-vhe:
	$(MAKE) VHE=1 $(BUILD)/vhe/$(TARGET).bin
	VHE=1 python3 Tools/qemu-monitor-test.py $(BUILD)/vhe/$(TARGET).bin

test-monitor: $(BUILD)/$(TARGET).bin
	python3 Tools/qemu-monitor-test.py $(BUILD)/$(TARGET).bin

# Needs an AArch64 Linux Image (default: ~/polar-boot-assets/linux-arm64-Image,
# e.g. Debian's netboot `linux`). Skipped when absent.
LINUX_IMAGE ?= $(HOME)/polar-boot-assets/linux-arm64-Image
LINUX_INITRD ?= $(HOME)/polar-boot-assets/initrd-arm64.gz
# jprx/qemu-sptm `-M darwin` with a dt_fixup'd Apple device tree. Skipped when absent.
QEMU_DARWIN   ?= $(HOME)/github/darwin-vm/qemu-sptm/build/qemu-system-aarch64
DARWIN_ASSETS ?= $(HOME)/polar-boot-assets/darwin
test-darwin: $(BUILD)/$(TARGET).macho
	@if [ -x "$(QEMU_DARWIN)" ] && [ -f "$(DARWIN_ASSETS)/dtree" ]; then \
	QEMU_DARWIN="$(QEMU_DARWIN)" DARWIN_ASSETS="$(DARWIN_ASSETS)" python3 Tools/qemu-darwin-test.py $(BUILD)/$(TARGET).macho; \
	else echo "test-darwin: skipped (need $(QEMU_DARWIN) and $(DARWIN_ASSETS)/dtree)"; fi
test-boot: $(BUILD)/$(TARGET).bin
	@if [ -f "$(LINUX_IMAGE)" ]; then python3 Tools/qemu-boot-test.py $(BUILD)/$(TARGET).bin "$(LINUX_IMAGE)" "$(LINUX_INITRD)" \
		&& FREEBSD=1 python3 Tools/qemu-boot-test.py $(BUILD)/$(TARGET).bin "$(LINUX_IMAGE)"; \
	else echo "test-boot: skipped, no $(LINUX_IMAGE)"; fi

clean:
	rm -rf $(BUILD)

# Sync to a remote build/CI host and run Tools/ci-run.sh there.
remote:
	ssh $(REMOTE) 'mkdir -p $(REMOTE_DIR)'
	rsync -a --delete --exclude build --exclude .build --exclude .git ./ $(REMOTE):$(REMOTE_DIR)/
	ssh $(REMOTE) 'cd $(REMOTE_DIR) && sh Tools/ci-run.sh'
