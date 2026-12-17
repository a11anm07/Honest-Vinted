NAME        := HonestVinted
BUILD       := build
SOURCES     := src/Tweak.m src/HVRewriter.m src/HVQRCache.m src/SideloadFixes.m src/HVDiagnostics.m src/KeychainFix.m src/HVBlocker.m src/HVMenu.m src/HVLabels.m
BUILD_TAG   := $(shell git rev-parse --short HEAD 2>/dev/null || echo dev)
MIN_IOS     := 15.0

IOS_SDK     := $(shell xcrun --sdk iphoneos --show-sdk-path 2>/dev/null)
IOS_CC      := xcrun --sdk iphoneos clang
WARN        := -Wall -Wextra -Wno-unused-parameter -Werror

.PHONY: all dylib dylib-debug test clean

all: dylib

dylib: $(BUILD)/$(NAME).dylib

# Same, plus the on-screen diagnostics badge.
dylib-debug: $(BUILD)/$(NAME)-debug.dylib

IOS_FLAGS = -arch arm64 -isysroot "$(IOS_SDK)" -miphoneos-version-min=$(MIN_IOS) \
	-fobjc-arc -O2 $(WARN) -dynamiclib -DHV_BUILD='"$(BUILD_TAG)"' \
	-install_name @rpath/$(NAME).dylib \
	-framework Foundation -framework UIKit -framework CoreGraphics -framework Security -framework CoreText

$(BUILD)/$(NAME).dylib: $(SOURCES) src/HVRewriter.h src/HVQRCache.h src/HVDiagnostics.h src/HVBlocker.h
	@mkdir -p $(BUILD)
	$(IOS_CC) $(IOS_FLAGS) -DHV_BADGE=0 -o $@ $(SOURCES)
	codesign --force --sign - $@

$(BUILD)/$(NAME)-debug.dylib: $(SOURCES) src/HVRewriter.h src/HVQRCache.h src/HVDiagnostics.h src/HVBlocker.h
	@mkdir -p $(BUILD)
	$(IOS_CC) $(IOS_FLAGS) -DHV_BADGE=1 -o $@ $(SOURCES)
	codesign --force --sign - $@

# Rewriter logic tests, built for and run on the macOS host.
test: $(BUILD)/rewriter-tests
	./$(BUILD)/rewriter-tests

$(BUILD)/rewriter-tests: tests/RewriterTests.m src/HVRewriter.m src/HVRewriter.h src/HVQRCache.m src/HVQRCache.h src/HVBlocker.m src/HVBlocker.h
	@mkdir -p $(BUILD)
	xcrun clang -fobjc-arc -O1 -g $(WARN) -framework Foundation -o $@ tests/RewriterTests.m src/HVRewriter.m src/HVQRCache.m src/HVBlocker.m

clean:
	rm -rf $(BUILD)
