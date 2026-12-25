# Opt-in Input Device Configuration for TB710FU Novatek NT36532 touchscreen.
# Target: /system/usr/idc/NVTCapacitiveTouchScreen.idc
# (SPI bus 0x001c has VID 0000 / PID 0000, so libinput matches by sanitized device name.)
#
# Why this exists:
# - nt36532_ts.ko reports ABS_MT_POSITION_X (0..20000) and ABS_MT_POSITION_Y (0..32000)
#   at 10x display resolution (2000x3200), while ABS_MT_TOUCH_MAJOR is 0..255 in
#   firmware area units and ABS_MT_PRESSURE is binary 0..1 (hardcoded 1 on contact).
# - Without an IDC, TouchInputMapper defaults to touch.size.calibration = geometric
#   with GeometricScale = 0.100, shrinking finger/palm ABS_MT_TOUCH_MAJOR 10x
#   (e.g., raw 10 -> 1.0 px; raw 255 -> 25.5 px), starving Android's native
#   UnwantedInteractionBlocker palm detector and pinch scaling.
# - Verify raw ABS_MT_TOUCH_MAJOR values with `adb shell getevent -lt` before adopting;
#   adjust touch.size.scale if your fingertip/palm raw values require a different ratio.

device.internal = 1
touch.deviceType = touchScreen
touch.orientationAware = 1

# Kernel ABS_MT_PRESSURE range is 0..1 and reports 1 on touch down (scale = 1.0).
touch.pressure.calibration = physical

# Avoid 0.100x GeometricScale shrinkage on ABS_MT_TOUCH_MAJOR (0..255).
# With diameter + scale=1.0, touchMajor_px = raw_major * 1.0 (10x larger than geometric).
touch.size.calibration = diameter
touch.size.scale = 1.0
touch.size.bias = 0.0
touch.size.isSummed = 0
