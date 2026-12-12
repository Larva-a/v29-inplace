TARGET := iphone:clang:latest:14.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = Aweme

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = v40complete
v40complete_FILES = Tweak.xm V40Core.m VideoPipeline.m AudioPipeline.m AVSync.m AudioBus.m PanelUI.m
v40complete_FRAMEWORKS = Foundation UIKit CoreGraphics AVFoundation CoreMedia CoreVideo VideoToolbox QuartzCore Accelerate AudioToolbox
v40complete_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-unused-variable -Wno-unused-function -Wno-deprecated-declarations
v40complete_USE_MODULES = 0

include $(THEOS_MAKE_PATH)/tweak.mk
