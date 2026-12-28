#!/bin/bash
# Mac 本地编译(无 Theos 依赖, 只需要 Xcode Command Line Tools)
# 产物: AMapNoBanner.dylib (arm64, 未签名 —— TrollFools 注入时会自动重签)
set -e
xcrun --sdk iphoneos clang \
    -arch arm64 \
    -dynamiclib \
    -fobjc-arc \
    -miphoneos-version-min=13.0 \
    -framework UIKit -framework Foundation \
    -install_name "@rpath/AMapNoBanner.dylib" \
    AMapNoBanner.m -o AMapNoBanner.dylib
file AMapNoBanner.dylib
ls -l AMapNoBanner.dylib
