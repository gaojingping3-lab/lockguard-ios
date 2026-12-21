TARGET := iphone:clang:16.5:15.0
ARCHS := arm64 arm64e
THEOS_PACKAGE_SCHEME ?= rootless
export THEOS_PACKAGE_SCHEME

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME := LockGuardPrefs

LockGuardPrefs_FILES := LockGuardRootListController.m
LockGuardPrefs_CFLAGS := -fobjc-arc -Wno-error=deprecated-declarations
LockGuardPrefs_INSTALL_PATH := /Library/PreferenceBundles
LockGuardPrefs_FRAMEWORKS := UIKit Foundation UniformTypeIdentifiers
LockGuardPrefs_PRIVATE_FRAMEWORKS := Preferences

include $(THEOS_MAKE_PATH)/bundle.mk
