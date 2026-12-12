TARGET := iphone:clang:latest:14.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = Aweme

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = v41complete
v41complete_FILES = Tweak.xm V41Core.m VideoPipeline.m AudioPipeline.m AVSync.m AudioBus.m PanelUI.m VisualFX.m PlatformAdapter.m
v41complete_FRAMEWORKS = Foundation UIKit CoreGraphics AVFoundation CoreMedia CoreVideo VideoToolbox QuartzCore Accelerate AudioToolbox
v41complete_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-unused-variable -Wno-unused-function -Wno-deprecated-declarations
v41complete_USE_MODULES = 0

include $(THEOS_MAKE_PATH)/tweak.mk
