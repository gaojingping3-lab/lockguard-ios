TARGET := iphone:clang:16.5:15.0
ARCHS := arm64 arm64e
THEOS_PACKAGE_SCHEME ?= rootless
export THEOS_PACKAGE_SCHEME

INSTALL_TARGET_PROCESSES := SpringBoard mediaserverd cameracaptured

include $(THEOS)/makefiles/common.mk

TWEAK_NAME := LockGuard

LockGuard_FILES := Tweak.m \
	LockGuardConfig.m \
	LockGuardDaemonHook.m \
	LockGuardCapture.m \
	LockGuardAlarm.m \
	LockGuardMonitor.m
LockGuard_CFLAGS := -fobjc-arc -Wno-error=deprecated-declarations
LockGuard_FRAMEWORKS := UIKit Foundation AVFoundation AVFAudio AudioToolbox CoreMotion Photos CoreGraphics CoreImage CoreMedia QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += LockGuardPrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
