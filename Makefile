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
	LockGuardIncidentStore.m \
	LockGuardAppAudit.m \
	LockGuardAppShield.m \
	LockGuardCapture.m \
	LockGuardAlarm.m \
	LockGuardMonitor.m
LOCKGUARD_PAC_CFLAGS := $(shell clang -fno-ptrauth-objc-class-ro -fsyntax-only -x objective-c /dev/null >/dev/null 2>&1 && echo -fno-ptrauth-objc-class-ro)
LockGuard_CFLAGS := -fobjc-arc -Wno-error=deprecated-declarations $(LOCKGUARD_PAC_CFLAGS)
LockGuard_FRAMEWORKS := UIKit Foundation AVFoundation AVFAudio AudioToolbox CoreMotion Photos CoreGraphics CoreImage CoreMedia CoreVideo QuartzCore LocalAuthentication

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += LockGuardPrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
