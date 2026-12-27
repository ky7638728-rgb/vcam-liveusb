ARCHS = arm64 arm64e
TARGET := iphone:clang:16.5:16.0
INSTALL_TARGET_PROCESSES = mediaserverd
THEOS_PACKAGE_SCHEME ?= rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = vcamliveusb

vcamliveusb_FILES = Tweak.x \
	VCLiveSource.m \
	VCH264Decoder.m \
	VCamImageRenderer.m

vcamliveusb_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
vcamliveusb_FRAMEWORKS = Foundation UIKit CoreMedia CoreVideo VideoToolbox CoreImage CoreGraphics QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk
