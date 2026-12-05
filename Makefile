BUILDROOT_DIR ?= $(CURDIR)/../buildroot
BUILDROOT_REV := c92cc8796ed951f0604e9272677a9cdfcd93680f
BUILDROOT_CCACHE ?= $(HOME)/.buildroot-ccache
BUILD_DIR ?= $(CURDIR)/build
OUT_DIR ?= $(BUILD_DIR)/buildroot
OVERLAY_DIR ?= $(BUILD_DIR)/overlay
STATIC_OVERLAY_DIR := $(CURDIR)/overlays/rootfs-overlay
SDK_WORK ?= $(BUILD_DIR)/sdk
DRV_WORK ?= $(BUILD_DIR)/penglai-enclave-driver
QEMU_DIR ?= $(BUILD_DIR)/qemu
QEMU_SRC := $(CURDIR)/riscv-qemu
QEMU_BIN := $(QEMU_DIR)/riscv64-softmmu/qemu-system-riscv64
LINUX_SRC := $(CURDIR)/linux
OPENSBI_SRC := $(CURDIR)/opensbi
SDK_SRC := $(CURDIR)/sdk
DRV_SRC := $(CURDIR)/penglai-enclave-driver
LINUX_DIR := $(OUT_DIR)/build/linux-custom
TARGET_CROSS := $(OUT_DIR)/host/bin/riscv64-buildroot-linux-gnu-
TARGET_CC := $(TARGET_CROSS)gcc
TARGET_LD := $(TARGET_CROSS)ld
TARGET_AR := $(TARGET_CROSS)ar
TARGET_RANLIB := $(TARGET_CROSS)ranlib
BEEBS_DIR ?= $(CURDIR)/../beebs
BEEBS_DEPS := $(shell find "$(BEEBS_DIR)/include" "$(BEEBS_DIR)/src" -type f)
M5_GUEST_SRC := $(CURDIR)/../scripts/m5_guest.c
EAPP_ARCH_FLAGS := -march=rv64imafd -mabi=lp64d
EAPP_CFLAGS = -nostdinc $(EAPP_ARCH_FLAGS) -mno-relax \
	-isystem $$($(TARGET_CC) -print-file-name=include) \
	-I$(SDK_WORK)/musl/arch/riscv64 -I$(SDK_WORK)/musl/arch/generic \
	-I$(SDK_WORK)/musl/obj/include -I$(SDK_WORK)/musl/include \
	-I$(SDK_WORK)/lib/app/include -Wall -g
JOBS ?= $(shell nproc)
GEM5_BINARY ?= $(CURDIR)/../gem5/build/SPMP/gem5.opt
GEM5_CONFIG := $(CURDIR)/scripts/gem5-fs.py
M5TERM := $(CURDIR)/../gem5/util/term/m5term
GEM5_CKPT_DIR ?= $(BUILD_DIR)/gem5-ckpt
GEM5_OUTDIR ?= $(CURDIR)/m5out
GEM5_SCRIPT ?=
QEMU_RUN_ARGS = -nographic -M virt -m "$(or $(MEMORY),2G)" -smp "$(or $(CPUS),1)" \
	-bios "$(OUT_DIR)/images/fw_jump.bin" -kernel "$(OUT_DIR)/images/Image" \
	-drive file="$(OUT_DIR)/images/rootfs.ext2",format=raw,id=hd0 -device virtio-blk-device,drive=hd0 \
	-append "root=/dev/vda rw console=ttyS0"
export FORCE_UNSAFE_CONFIGURE=1

.PHONY: all build config sdk qemu-build run-qemu checkpoint-gem5 run-gem5

all: build

$(BUILD_DIR)/local.mk: Makefile
	mkdir -p "$(BUILD_DIR)"
	printf 'LINUX_OVERRIDE_SRCDIR = %s\nOPENSBI_OVERRIDE_SRCDIR = %s\n' "$(LINUX_SRC)" "$(OPENSBI_SRC)" > "$@"

$(OUT_DIR)/.config: $(CURDIR)/overlays/spmp_defconfig $(CURDIR)/overlays/linux_defconfig $(BUILD_DIR)/local.mk
	@test "$$(git -c safe.directory="$(abspath $(BUILDROOT_DIR))" -C "$(BUILDROOT_DIR)" rev-parse HEAD)" = "$(BUILDROOT_REV)" || { echo "Buildroot must be initialized at $(BUILDROOT_REV)" >&2; exit 1; }
	@git -c safe.directory="$(abspath $(BUILDROOT_DIR))" -C "$(BUILDROOT_DIR)" diff --quiet HEAD -- . || { echo "Pinned Buildroot source has tracked local changes." >&2; exit 1; }
	mkdir -p "$(OVERLAY_DIR)"
	$(MAKE) -C "$(BUILDROOT_DIR)" O="$(OUT_DIR)" BR2_DEFCONFIG="$(CURDIR)/overlays/spmp_defconfig" defconfig
	"$(BUILDROOT_DIR)/utils/config" --file "$(OUT_DIR)/.config" \
		--set-str BR2_LINUX_KERNEL_CUSTOM_CONFIG_FILE "$(CURDIR)/overlays/linux_defconfig" \
		--set-str BR2_PACKAGE_OVERRIDE_FILE "$(BUILD_DIR)/local.mk" \
		--set-str BR2_ROOTFS_OVERLAY "$(STATIC_OVERLAY_DIR) $(OVERLAY_DIR)" \
		--set-str BR2_CCACHE_DIR "$(BUILDROOT_CCACHE)"
	$(MAKE) -C "$(BUILDROOT_DIR)" O="$(OUT_DIR)" olddefconfig

config: $(OUT_DIR)/.config

$(BUILD_DIR)/.base.stamp: $(OUT_DIR)/.config
	$(MAKE) -C "$(BUILDROOT_DIR)" O="$(OUT_DIR)" -j$(JOBS) toolchain linux opensbi
	touch "$@"

$(BUILD_DIR)/.sdk.stamp: $(BUILD_DIR)/.base.stamp $(BEEBS_DEPS) $(M5_GUEST_SRC) Makefile
	mkdir -p "$(SDK_WORK)" "$(DRV_WORK)" "$(OVERLAY_DIR)"
	find "$(OVERLAY_DIR)" -mindepth 1 -delete
	rsync -a --delete --exclude=.git "$(SDK_SRC)/" "$(SDK_WORK)/"
	rsync -a --delete --exclude=.git "$(DRV_SRC)/" "$(DRV_WORK)/"
	find "$(SDK_WORK)" "$(DRV_WORK)" -type f \( -name '*.o' -o -name '*.a' -o -name '*.ko' \) -delete
	PATH="$(OUT_DIR)/host/bin:$$PATH" $(MAKE) -C "$(LINUX_DIR)" ARCH=riscv CROSS_COMPILE="$(TARGET_CROSS)" M="$(DRV_WORK)" -j$(JOBS) modules
	cd "$(SDK_WORK)/musl" && CC="$(TARGET_CC)" CFLAGS="$(EAPP_ARCH_FLAGS) -mno-relax" ./configure --disable-shared --target=riscv64
	PENGLAI_SDK="$(SDK_WORK)" $(MAKE) -C "$(SDK_WORK)/musl" -j$(JOBS) CC="$(TARGET_CC)" CROSS_COMPILE="$(TARGET_CROSS)" AR="$(TARGET_AR)" RANLIB="$(TARGET_RANLIB)" CFLAGS="$(EAPP_ARCH_FLAGS) -mno-relax"
	PENGLAI_SDK="$(SDK_WORK)" $(MAKE) -C "$(SDK_WORK)/lib/app" -j$(JOBS) CC="$(TARGET_CC)" AR="$(TARGET_AR)" GCC="$(TARGET_CC)" CFLAGS="$(EAPP_CFLAGS)"
	PENGLAI_SDK="$(SDK_WORK)" $(MAKE) -C "$(SDK_WORK)/lib/host" -j$(JOBS) GCC="$(TARGET_CC)" ARC="$(TARGET_AR)" GCCFLAGS="-Wall -Werror -shared -fPIC -I include/"
	PENGLAI_SDK="$(SDK_WORK)" $(MAKE) -C "$(SDK_WORK)/demo/prime" -j$(JOBS) CC="$(TARGET_CC)" LINK="$(TARGET_LD)" AR="$(TARGET_AR)" ARCH_FLAGS="$(EAPP_ARCH_FLAGS)" CFLAGS="$(EAPP_CFLAGS)"
	PENGLAI_SDK="$(SDK_WORK)" $(MAKE) -C "$(SDK_WORK)/demo/host" -j$(JOBS) CC="$(TARGET_CC)"
	PENGLAI_SDK="$(SDK_WORK)" $(MAKE) -C "$(SDK_WORK)/demo/beebs" -j$(JOBS) BEEBS_DIR="$(BEEBS_DIR)" CC="$(TARGET_CC)" LINK="$(TARGET_LD)" AR="$(TARGET_AR)" ARCH_FLAGS="$(EAPP_ARCH_FLAGS)" EAPP_CFLAGS="$(EAPP_CFLAGS)"
	install -d "$(OVERLAY_DIR)/usr/bin"
	"$(TARGET_CC)" -O2 -static -Wall -Wextra "$(M5_GUEST_SRC)" -o "$(OVERLAY_DIR)/usr/bin/m5"
	KVER="$$(cat "$(LINUX_DIR)/include/config/kernel.release")"; \
	install -D -m 0644 "$(DRV_WORK)/penglai.ko" "$(OVERLAY_DIR)/lib/modules/$$KVER/extra/penglai.ko"; \
	install -D -m 0644 "$(DRV_WORK)/penglai.ko" "$(OUT_DIR)/target/lib/modules/$$KVER/extra/penglai.ko"
	install -D -m 0755 "$(SDK_WORK)/demo/host/host" "$(OVERLAY_DIR)/usr/share/penglai/spmp/host"
	install -D -m 0644 "$(SDK_WORK)/demo/prime/prime" "$(OVERLAY_DIR)/usr/share/penglai/spmp/prime"
	install -d "$(OVERLAY_DIR)/usr/share/penglai/spmp/beebs"
	install -m 0755 "$(SDK_WORK)/demo/beebs/beebs-runner" "$(OVERLAY_DIR)/usr/share/penglai/spmp/beebs/beebs-runner"
	install -m 0755 "$(SDK_WORK)/demo/beebs/run-beebs.sh" "$(OVERLAY_DIR)/usr/share/penglai/spmp/beebs/run-beebs.sh"
	for b in bubblesort compress dijkstra insertsort nsichneu qsort statemate tarai; do \
		install -m 0644 "$(SDK_WORK)/demo/beebs/beebs-$$b" "$(OVERLAY_DIR)/usr/share/penglai/spmp/beebs/beebs-$$b"; \
		install -m 0755 "$(SDK_WORK)/demo/beebs/beebs-$$b-plain" "$(OVERLAY_DIR)/usr/share/penglai/spmp/beebs/beebs-$$b-plain"; \
	done
	touch "$@"

sdk: $(BUILD_DIR)/.sdk.stamp

$(OUT_DIR)/images/rootfs.ext2: $(BUILD_DIR)/.sdk.stamp $(STATIC_OVERLAY_DIR)/etc/init.d/S50tee $(STATIC_OVERLAY_DIR)/etc/init.d/S99gem5
	$(MAKE) -C "$(BUILDROOT_DIR)" O="$(OUT_DIR)" -j$(JOBS)

$(QEMU_DIR)/config-host.mak:
	mkdir -p "$(QEMU_DIR)"
	cd "$(QEMU_DIR)" && "$(QEMU_SRC)/configure" --target-list=riscv64-softmmu \
		--disable-werror --disable-docs --disable-capstone --disable-git-update \
		--disable-gtk --disable-sdl

$(QEMU_BIN): $(QEMU_DIR)/config-host.mak
	$(MAKE) -C "$(QEMU_DIR)" -j$(JOBS) riscv64-softmmu/all

qemu-build: $(QEMU_BIN)

build: $(OUT_DIR)/images/rootfs.ext2 $(QEMU_BIN)

run-qemu: build
	"$(QEMU_BIN)" $(QEMU_RUN_ARGS)

$(GEM5_CKPT_DIR)/m5.cpt: $(OUT_DIR)/images/rootfs.ext2 $(OUT_DIR)/build/linux-custom/vmlinux $(OUT_DIR)/images/fw_jump.elf
	mkdir -p "$(GEM5_CKPT_DIR)" "$(BUILD_DIR)/m5out-ckpt"
	"$(GEM5_BINARY)" -d "$(BUILD_DIR)/m5out-ckpt" "$(GEM5_CONFIG)" \
		--cpu atomic \
		--buildroot-dir "$(OUT_DIR)" \
		--save-checkpoint "$(GEM5_CKPT_DIR)"

checkpoint-gem5: $(GEM5_CKPT_DIR)/m5.cpt

run-gem5: $(GEM5_CKPT_DIR)/m5.cpt
ifneq ($(strip $(GEM5_SCRIPT)),)
	mkdir -p "$(GEM5_OUTDIR)"
	"$(GEM5_BINARY)" -d "$(GEM5_OUTDIR)" "$(GEM5_CONFIG)" \
		--cpu minor \
		--buildroot-dir "$(OUT_DIR)" \
		--checkpoint "$(GEM5_CKPT_DIR)" \
		--readfile "$(abspath $(GEM5_SCRIPT))"
else
	mkdir -p "$(GEM5_OUTDIR)"
	: > "$(GEM5_OUTDIR)/board.platform.terminal"
	$(MAKE) -C "$(CURDIR)/../gem5/util/term"
	@"$(GEM5_BINARY)" -d "$(GEM5_OUTDIR)" --listener-mode=on "$(GEM5_CONFIG)" \
		--cpu minor \
		--buildroot-dir "$(OUT_DIR)" \
		--checkpoint "$(GEM5_CKPT_DIR)" & \
	sim_pid=$$!; \
	trap 'kill "$$sim_pid" 2>/dev/null || true; wait "$$sim_pid" 2>/dev/null || true' EXIT; \
	until grep -Fq 'login:' "$(GEM5_OUTDIR)/board.platform.terminal" 2>/dev/null; do \
		if ! kill -0 "$$sim_pid" 2>/dev/null; then \
			echo "gem5 exited before login prompt"; \
			wait "$$sim_pid"; \
			exit 1; \
		fi; \
		sleep 0.2; \
	done; \
	"$(M5TERM)" localhost 3456
endif
