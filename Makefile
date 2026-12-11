TARGET := iphone:clang:latest:14.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = Aweme

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = v29inplace
v29inplace_FILES = Tweak.xm VideoPipeline.m
v29inplace_FRAMEWORKS = Foundation AVFoundation CoreMedia CoreVideo VideoToolbox QuartzCore Accelerate
v29inplace_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-unused-variable -Wno-deprecated-declarations
v29inplace_USE_MODULES = 0

include $(THEOS_MAKE_PATH)/tweak.mk
