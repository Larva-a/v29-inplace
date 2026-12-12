TARGET := iphone:clang:latest:14.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = Aweme

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = v35unified
v35unified_FILES = Tweak.xm VideoPipeline.m AudioPipeline.m
v35unified_FRAMEWORKS = Foundation AVFoundation CoreMedia CoreVideo VideoToolbox QuartzCore Accelerate AudioToolbox
v35unified_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-unused-variable -Wno-unused-function -Wno-deprecated-declarations
v35unified_USE_MODULES = 0

include $(THEOS_MAKE_PATH)/tweak.mk
