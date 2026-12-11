ARCHS := arm64 arm64e
TARGET := iphone:clang:16.5:14.0
INSTALL_TARGET_PROCESSES := SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME := TrollVNCDevicePointer
TrollVNCDevicePointer_FILES := DevicePointer.m
TrollVNCDevicePointer_CFLAGS += -fobjc-arc -I../../src
TrollVNCDevicePointer_FRAMEWORKS := UIKit QuartzCore
TrollVNCDevicePointer_CODESIGN_FLAGS += -S

include $(THEOS_MAKE_PATH)/tweak.mk
