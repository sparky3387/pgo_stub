# Self-contained Linux PRX build for the libScePlayGo replacement module.
#
#   make                 build the module into out/payload-sdk
#   make verify          build, then check the result against the .pemd
#   make clean
#   ./build.sh           build the nolog and log variants, the way the
#                        Windows solution builds ReleaseNoLog and ReleaseLog
#
# The Windows Prospero solution is unaffected and remains the reference; this
# route produces the same module with ps5-payload-sdk and upstream LLD, neither
# of which can read a .pemd or emit SCE dynamic entries.
# tools/playgo_prx_meta.py closes both gaps.

PS5_PAYLOAD_SDK ?= /opt/ps5-payload-sdk
PYTHON ?= python3
BUILD_MAKEFILE := $(lastword $(MAKEFILE_LIST))

include $(PS5_PAYLOAD_SDK)/toolchain/prospero.mk

LLVM_BINDIR := $(shell $(PS5_PAYLOAD_SDK)/bin/prospero-llvm-config --bindir)
PRX_LD := $(LLVM_BINDIR)/ld.lld

# Overridable so build.sh can give each variant its own tree. Two builds that
# differ only by a -D must not be able to see each other's objects.
OUT ?= out/payload-sdk
OBJ := $(OUT)/obj
GEN := $(OBJ)/generated
CRT_DIR := $(OBJ)/sce-crt

TARGET := libScePlayGo
PEMD := pemd/$(TARGET).pemd

# THE ORDER IS THE ABI: it assigns module ids 1..n and library ids 0..n-1, and
# the single export library then takes id n+1. Appending a module is safe;
# inserting one renumbers every library after it, which links and diffs clean
# by NID while asking the loader for the wrong library.
#
# libkernel and libSceLibcInternal, in that order, are what the module built by
# the Prospero toolchain declares -- read back off a built .prx, not assumed.
PRX_IMPORT_MODULES := libkernel libSceLibcInternal libSceIpmi libSceSystemService

SOURCES := library.cpp
OBJECTS := $(patsubst %.cpp,$(OBJ)/%.o,$(SOURCES))
RENAMED := $(patsubst $(OBJ)/%.o,$(OBJ)/nids/%.o,$(OBJECTS))

# The fself version the Windows route stamps. Raising it would refuse to load
# on the firmware this module exists for.
FSELF_VERSION := 0x02000001

COMMON_DEFS := -DNDEBUG
COMMON_FLAGS := \
  -fPIC -fplt -O3 -fno-strict-aliasing \
  -ffunction-sections -fdata-sections -fvisibility=hidden \
  $(COMMON_DEFS)

# EXTRA_DEFS is the ONE difference between the nolog and log variants;
# build.sh passes -DPLAYGO_ENABLE_LOGGING=1 for the second, exactly as the
# solution sets it per configuration.
EXTRA_DEFS ?=

CXXFLAGS += -std=c++17 -fno-exceptions -fno-rtti -fvisibility-inlines-hidden \
            -fno-stack-protector $(COMMON_FLAGS) $(EXTRA_DEFS)

CRT_CFLAGS := -std=c11 -O2 -fPIC -fplt -ffreestanding -fno-stack-protector \
              -fno-asynchronous-unwind-tables -fno-unwind-tables \
              -fvisibility=hidden

CRT_OBJECTS := $(CRT_DIR)/crti.o $(CRT_DIR)/crtbeginS.o \
               $(CRT_DIR)/crtendS.o $(CRT_DIR)/crtn.o
CRT_RENAMED := $(patsubst $(CRT_DIR)/%.o,$(OBJ)/nids/sce-crt/%.o,$(CRT_OBJECTS))

PRX_SCRIPT_SOURCE := ps5/prx/prx.script
STUB_SOS := $(foreach m,$(PRX_IMPORT_MODULES),$(GEN)/$(m).prx.so)

GENERATED_INPUTS := \
  $(GEN)/$(TARGET).rename.txt $(GEN)/$(TARGET).exports.rsp \
  $(GEN)/$(TARGET).version.script $(GEN)/$(TARGET).aliases.txt \
  $(GEN)/$(TARGET).metadata.S $(GEN)/$(TARGET).meta.json \
  $(foreach m,$(PRX_IMPORT_MODULES),$(GEN)/$(m).imports.S) \
  $(foreach m,$(PRX_IMPORT_MODULES),$(GEN)/$(m).imports.txt)

.DELETE_ON_ERROR:
.SECONDARY:
.DEFAULT_GOAL := all
.PHONY: all clean verify print-vars

all: $(OUT)/$(TARGET).sprx

$(OBJ)/%.o: %.cpp $(BUILD_MAKEFILE)
	@mkdir -p $(dir $@)
	$(CXX) $(CXXFLAGS) -MD -MP -c $< -o $@

$(CRT_DIR)/%.o: ps5/crt/%.c $(BUILD_MAKEFILE)
	@mkdir -p $(dir $@)
	$(CC) $(CRT_CFLAGS) -c $< -o $@

$(CRT_DIR)/%.o: ps5/crt/%.S $(BUILD_MAKEFILE)
	@mkdir -p $(dir $@)
	$(CC) -c $< -o $@

# ONE relocatable object first, so `nm -u` reports what is genuinely
# unresolved. Run per-object it also lists every cross-object reference, and
# those would be classified as firmware imports.
$(OBJ)/link/$(TARGET).combined.o: $(OBJECTS) $(CRT_OBJECTS)
	@mkdir -p $(dir $@)
	$(PRX_LD) -m elf_x86_64 -r -o $@ $(OBJECTS) $(CRT_OBJECTS)

$(GEN)/$(TARGET).undefined.txt: $(OBJ)/link/$(TARGET).combined.o
	@mkdir -p $(dir $@)
	$(NM) -u -j $< | LC_ALL=C sort -u > $@

$(GEN)/$(TARGET).stamp: \
    $(GEN)/$(TARGET).undefined.txt $(PEMD) \
    tools/generate_playgo_exports.py tools/playgo_prx_meta.py \
    tools/make_playgo_libc_internal_stub.py $(BUILD_MAKEFILE)
	@mkdir -p $(GEN)
	$(PYTHON) tools/generate_playgo_exports.py \
	  --pemd $(PEMD) --target $(TARGET) \
	  --import-modules "$(PRX_IMPORT_MODULES)" \
	  --undefined $(GEN)/$(TARGET).undefined.txt \
	  --response $(GEN)/$(TARGET).exports.rsp \
	  --version-script $(GEN)/$(TARGET).version.script \
	  --rename-map $(GEN)/$(TARGET).rename.txt \
	  --alias-list $(GEN)/$(TARGET).aliases.txt \
	  --metadata-asm $(GEN)/$(TARGET).metadata.S \
	  --stub-dir $(GEN) \
	  --meta-json $(GEN)/$(TARGET).meta.json
	@touch $@

$(GENERATED_INPUTS): $(GEN)/$(TARGET).stamp
	@test -f $@ || { echo "missing generated PRX input: $@" >&2; exit 1; }

$(OBJ)/nids/%.o: $(OBJ)/%.o $(GEN)/$(TARGET).rename.txt
	@mkdir -p $(dir $@)
	cp $< $@
	$(OBJCOPY) @$(GEN)/$(TARGET).rename.txt $@

$(OBJ)/nids/sce-crt/%.o: $(CRT_DIR)/%.o $(GEN)/$(TARGET).rename.txt
	@mkdir -p $(dir $@)
	cp $< $@
	$(OBJCOPY) @$(GEN)/$(TARGET).rename.txt $@

# Exports that two libraries share become a second symbol on the definition
# that is already there. This has to happen after the rename, and before the
# link asks the version script to export both names.
$(OBJ)/nids/$(TARGET).aliases.stamp: \
    $(RENAMED) $(GEN)/$(TARGET).aliases.txt tools/add_alias_symbols.py
	$(PYTHON) tools/add_alias_symbols.py --objcopy $(OBJCOPY) \
	  --aliases $(GEN)/$(TARGET).aliases.txt $(RENAMED)
	@touch $@

# One shared object per imported module. Their sonames become the module's
# DT_SCE_NEEDED_MODULE entries and their symbols carry the importing NIDs.
$(GEN)/%.prx.so: $(GEN)/%.imports.S $(BUILD_MAKEFILE)
	$(CC) -shared -nostdlib -nodefaultlibs \
	  -Wl,--hash-style=sysv -Wl,-soname,$*.prx -o $@ $<

$(GEN)/$(TARGET).metadata.o: $(GEN)/$(TARGET).metadata.S
	$(CC) -c $< -o $@

$(GEN)/prx.script: \
    $(PRX_SCRIPT_SOURCE) $(GEN)/$(TARGET).meta.json \
    tools/prepare_prx_link_script.py $(BUILD_MAKEFILE)
	@mkdir -p $(dir $@)
	$(PYTHON) tools/prepare_prx_link_script.py $(PRX_SCRIPT_SOURCE) $@ \
	  --meta-json $(GEN)/$(TARGET).meta.json

# --no-as-needed around the stubs, or a module that imports nothing from one of
# them drops the DT_SCE_NEEDED_MODULE entry and the id arithmetic shifts.
$(OBJ)/link/$(TARGET).prx: \
    $(RENAMED) $(CRT_RENAMED) $(GEN)/$(TARGET).metadata.o \
    $(OBJ)/nids/$(TARGET).aliases.stamp $(STUB_SOS) \
    $(GEN)/prx.script $(GEN)/$(TARGET).exports.rsp \
    $(GEN)/$(TARGET).version.script tools/stamp_payload_prx.py $(BUILD_MAKEFILE)
	@mkdir -p $(dir $@)
	$(PRX_LD) -m elf_x86_64 --shared --eh-frame-hdr -mllvm -emulated-tls \
	  -T $(GEN)/prx.script --hash-style=sysv --build-id=sha1 -z relro \
	  -z max-page-size=0x4000 -z common-page-size=0x4000 \
	  --version-script=$(GEN)/$(TARGET).version.script -o $@ \
	  $(OBJ)/nids/sce-crt/crti.o $(OBJ)/nids/sce-crt/crtbeginS.o \
	  $(RENAMED) $(GEN)/$(TARGET).metadata.o \
	  $(OBJ)/nids/sce-crt/crtendS.o $(OBJ)/nids/sce-crt/crtn.o \
	  --no-as-needed $(STUB_SOS) --as-needed \
	  @$(GEN)/$(TARGET).exports.rsp
	$(PYTHON) tools/stamp_payload_prx.py $@ \
	  --meta-json $(GEN)/$(TARGET).meta.json

# lld hashes the literal short name in .dynstr; the loader hashes the EXPANDED
# name. Every lld-linked PRX has its exports in the wrong .hash buckets until
# this puts them back.
$(OUT)/$(TARGET).prx: $(OBJ)/link/$(TARGET).prx $(GEN)/$(TARGET).meta.json tools/prx_hash_fix.py
	@mkdir -p $(dir $@)
	$(PYTHON) tools/prx_hash_fix.py $< $@ \
	  --meta-json $(GEN)/$(TARGET).meta.json

$(OUT)/$(TARGET).sprx: $(OUT)/$(TARGET).prx tools/make_fself.py
	$(PYTHON) tools/make_fself.py $< $@ --ptype fake \
	  --app-version $(FSELF_VERSION) --fw-version $(FSELF_VERSION)

verify: all
	$(PYTHON) tools/verify_payload_prx.py --out $(OUT) --modules $(TARGET) \
	  --import-modules "$(PRX_IMPORT_MODULES)"

clean:
	rm -rf $(OUT)

print-vars:
	@echo "PS5_PAYLOAD_SDK=$(PS5_PAYLOAD_SDK)"
	@echo "OUT=$(OUT)"
	@echo "TARGET=$(TARGET)"
	@echo "PRX_IMPORT_MODULES=$(PRX_IMPORT_MODULES)"
	@echo "EXTRA_DEFS=$(EXTRA_DEFS)"

-include $(OBJECTS:.o=.d)
