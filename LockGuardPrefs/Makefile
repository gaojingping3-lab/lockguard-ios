TARGET := iphone:clang:16.5:15.0
ARCHS := arm64 arm64e
THEOS_PACKAGE_SCHEME ?= rootless
export THEOS_PACKAGE_SCHEME

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME := LockGuardPrefs

LockGuardPrefs_FILES := LockGuardRootListController.m LockGuardVaultController.m LockGuardAppPickerController.m
LOCKGUARD_PREFS_PAC_CFLAGS := $(shell clang -fno-ptrauth-objc-class-ro -fsyntax-only -x objective-c /dev/null >/dev/null 2>&1 && echo -fno-ptrauth-objc-class-ro)
LockGuardPrefs_CFLAGS := -fobjc-arc -Wno-error=deprecated-declarations $(LOCKGUARD_PREFS_PAC_CFLAGS)
LockGuardPrefs_INSTALL_PATH := /Library/PreferenceBundles
LockGuardPrefs_FRAMEWORKS := UIKit Foundation UniformTypeIdentifiers LocalAuthentication AVFoundation AVKit
LockGuardPrefs_PRIVATE_FRAMEWORKS := Preferences

include $(THEOS_MAKE_PATH)/bundle.mk
