CC := xcrun clang
ARCH := -arch x86_64
WARN := -Wall -Wextra -Werror
OBJC_FLAGS := $(ARCH) -O2 $(WARN) -fobjc-arc
C_FLAGS := $(ARCH) -O2 $(WARN)

BUILD_DIR := build
TARGET := $(BUILD_DIR)/sidecar_x264_patch.dylib
WATCH_UNLOCK_TARGET := $(BUILD_DIR)/watch_unlock_bt_patch.dylib

# Resolve x264 installation:
# 1) Explicit X264_PREFIX env/make arg (prefers static libx264.a if present)
# 2) pkg-config x264
# 3) Homebrew $(brew --prefix x264)
ifdef X264_PREFIX
  X264_CFLAGS := -I$(X264_PREFIX)/include
  X264_LIBS := $(if $(wildcard $(X264_PREFIX)/lib/libx264.a),$(X264_PREFIX)/lib/libx264.a,-L$(X264_PREFIX)/lib -lx264)
else
  PKG_X264 := $(shell pkg-config --exists x264 2>/dev/null && echo 1)
  ifeq ($(PKG_X264),1)
    X264_CFLAGS := $(shell pkg-config --cflags x264)
    X264_LIBS := $(shell pkg-config --libs x264)
  else
    BREW_X264 := $(shell brew --prefix x264 2>/dev/null)
    ifneq ($(BREW_X264),)
      X264_CFLAGS := -I$(BREW_X264)/include
      X264_LIBS := -L$(BREW_X264)/lib -lx264
    else
      X264_CFLAGS := -I/usr/local/include
      X264_LIBS := -L/usr/local/lib -lx264
    endif
  endif
endif

FRAMEWORKS := -framework Foundation -framework CoreFoundation -framework CoreGraphics \
              -framework CoreMedia -framework CoreVideo -framework VideoToolbox \
              -framework Accelerate -framework Metal

OBJS := $(BUILD_DIR)/inline_hook.o \
        $(BUILD_DIR)/fls_strip.o \
        $(BUILD_DIR)/nvenc_encoder.o \
        $(BUILD_DIR)/x264_encoder.o \
        $(BUILD_DIR)/sidecar_patch.o

.PHONY: all watch-unlock test clean

all: $(TARGET) $(WATCH_UNLOCK_TARGET)

watch-unlock: $(WATCH_UNLOCK_TARGET)

$(BUILD_DIR):
	@mkdir -p $(BUILD_DIR)

$(BUILD_DIR)/inline_hook.o: src/inline_hook.c src/inline_hook.h | $(BUILD_DIR)
	$(CC) $(C_FLAGS) -c $< -o $@

$(BUILD_DIR)/fls_strip.o: src/fls_strip.m src/fls_strip.h | $(BUILD_DIR)
	$(CC) $(OBJC_FLAGS) -c $< -o $@

$(BUILD_DIR)/nvenc_encoder.o: src/nvenc_encoder.m src/nvenc_encoder.h | $(BUILD_DIR)
	$(CC) $(OBJC_FLAGS) -c $< -o $@

$(BUILD_DIR)/x264_encoder.o: src/x264_encoder.m src/x264_encoder.h | $(BUILD_DIR)
	$(CC) $(OBJC_FLAGS) $(X264_CFLAGS) -c $< -o $@

$(BUILD_DIR)/sidecar_patch.o: src/sidecar_patch.m src/fls_strip.h src/inline_hook.h src/nvenc_encoder.h src/x264_encoder.h | $(BUILD_DIR)
	$(CC) $(OBJC_FLAGS) -c $< -o $@

$(TARGET): $(OBJS)
	$(CC) $(ARCH) -dynamiclib $^ $(X264_LIBS) -lm $(FRAMEWORKS) -o $@
	codesign --force --sign - $@

$(BUILD_DIR)/watch_unlock_bt_patch.o: src/watch_unlock_bt_patch.c src/watch_unlock_bt_patch.h | $(BUILD_DIR)
	$(CC) $(C_FLAGS) -c $< -o $@

$(WATCH_UNLOCK_TARGET): $(BUILD_DIR)/watch_unlock_bt_patch.o
	$(CC) $(ARCH) -dynamiclib $^ -o $@
	codesign --force --sign - $@

$(BUILD_DIR)/test_fls_strip: tests/test_fls_strip.m src/fls_strip.m src/fls_strip.h | $(BUILD_DIR)
	$(CC) $(OBJC_FLAGS) -Isrc tests/test_fls_strip.m src/fls_strip.m -framework Foundation -o $@

$(BUILD_DIR)/test_inline_hook: tests/test_inline_hook.c src/inline_hook.c src/inline_hook.h | $(BUILD_DIR)
	$(CC) $(C_FLAGS) -Isrc tests/test_inline_hook.c src/inline_hook.c -o $@

$(BUILD_DIR)/test_nvenc_align: tests/test_nvenc_align.c $(BUILD_DIR)/nvenc_encoder.o src/nvenc_encoder.h | $(BUILD_DIR)
	$(CC) $(C_FLAGS) -Isrc tests/test_nvenc_align.c $(BUILD_DIR)/nvenc_encoder.o $(FRAMEWORKS) -o $@

$(BUILD_DIR)/test_watch_unlock_bt_patch: tests/test_watch_unlock_bt_patch.c $(BUILD_DIR)/watch_unlock_bt_patch.o src/watch_unlock_bt_patch.h | $(BUILD_DIR)
	$(CC) $(C_FLAGS) -Isrc tests/test_watch_unlock_bt_patch.c $(BUILD_DIR)/watch_unlock_bt_patch.o -o $@

test: $(BUILD_DIR)/test_fls_strip $(BUILD_DIR)/test_inline_hook $(BUILD_DIR)/test_nvenc_align $(BUILD_DIR)/test_watch_unlock_bt_patch
	./$(BUILD_DIR)/test_fls_strip
	./$(BUILD_DIR)/test_inline_hook
	./$(BUILD_DIR)/test_nvenc_align
	./$(BUILD_DIR)/test_watch_unlock_bt_patch

clean:
	rm -rf $(BUILD_DIR)
