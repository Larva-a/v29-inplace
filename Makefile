TARGET := iphone:clang:latest:14.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = Aweme

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = v39unified
v39unified_FILES = Tweak.xm VideoPipeline.m AudioPipeline.m PanelUI.m
v39unified_FRAMEWORKS = Foundation UIKit CoreGraphics AVFoundation CoreMedia CoreVideo VideoToolbox QuartzCore Accelerate AudioToolbox
v39unified_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-unused-variable -Wno-unused-function -Wno-deprecated-declarations
v39unified_USE_MODULES = 0

include $(THEOS_MAKE_PATH)/tweak.mk
