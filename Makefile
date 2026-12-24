export ARCHS = arm64
export TARGET = iphone:clang:latest:14.0

include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = NetToolbox
NetToolbox_FILES = Tweak.m
NetToolbox_CFLAGS = -fobjc-arc -Wno-error
NetToolbox_FRAMEWORKS = UIKit Foundation Network QuartzCore
NetToolbox_LDFLAGS = -Wl,-install_name,@rpath/NetToolbox.dylib

include $(THEOS_MAKE_PATH)/library.mk
