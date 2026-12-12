TARGET := iphone:clang:latest:14.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = Aweme

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = v33unified
v33unified_FILES = Tweak.xm VideoPipeline.m AudioPipeline.m
v33unified_FRAMEWORKS = Foundation AVFoundation CoreMedia CoreVideo VideoToolbox QuartzCore Accelerate AudioToolbox
v33unified_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-unused-variable -Wno-deprecated-declarations
v33unified_USE_MODULES = 0

include $(THEOS_MAKE_PATH)/tweak.mk
