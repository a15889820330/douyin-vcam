TARGET := iphone:clang:latest:15.0
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = DouyinSwitch
DouyinSwitch_FILES = main.m
DouyinSwitch_FRAMEWORKS = UIKit Foundation CoreFoundation
DouyinSwitch_CFLAGS = -fobjc-arc -fblocks -O2 -Wno-deprecated-declarations -Wno-unused-function -Wno-unused-variable
DouyinSwitch_LDFLAGS = -Wl,-dead_strip

include $(THEOS_MAKE_PATH)/application.mk
