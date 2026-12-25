# Opt-in Touchpad-ONLY Input Device Configuration for TB710FU Pogo Keyboard Pack Touchpad.
# Target: /system/usr/idc/Lenovo_Keyboard_Pack_For_Yoga_Tab_Touchpad.idc
#
# IMPORTANT PRECEDENCE RULE (AOSP libs/input/InputDevice.cpp):
#   VID/PID lookup (Vendor_17ef_Product_6271.idc) takes precedence over device-name lookup!
#   Because lenovo_keyboard.ko registers BOTH Keyboard and Touchpad as 17ef:6271 (BUS_HOST 0019),
#   this touchpad-only file is ONLY loaded when Vendor_17ef_Product_6271.idc is NOT installed.
#   Omit device.internal = 0 here to preserve built-in lid/wake/IME policy on the keyboard node.
#
# Why touchpad tuning may be needed:
# - lenovo_kb_touchpad_init() sets ABS_MT_POSITION_X (0..3199) and ABS_MT_POSITION_Y (0..1999)
#   with resolution = 0 (it erroneously wrote 3199/1999 to ABS_X/ABS_Y resolution instead).
# - R2 libinputflinger.so createHardwareProperties() reads resolution from ABS_MT_POSITION_X/Y,
#   so ChromeOS libgestures receives res_x = 0, res_y = 0 and falls back to generic default DPI.
# - Use Settings (touchpad_pointer_speed -7..7, touchpad_tap_to_click, touchpad_natural_scrolling)
#   first; enable this IDC if cursor wiggle on rest or jitter on finger lift is observed.

# Stationary wiggle filter (matches AOSP R2 Magic Trackpad 2 IDC keys verified in libinputflinger.so)
gestureProp.Stationary_Wiggle_Filter_Enabled = 1
gestureProp.Finger_Moving_Energy = 0.0008
gestureProp.Finger_Moving_Hysteresis = 0.0004

# Suppress micro-jumps when lifting a finger off the pad
gestureProp.Max_Stationary_Move_Speed = 47
gestureProp.Max_Stationary_Move_Speed_Hysteresis = 1
gestureProp.Max_Stationary_Move_Suppress_Distance = 0.2

# Optional palm & sensitivity overrides (uncomment after checking `dumpsys input` HardwareProperties):
# gestureProp.Palm_Width = 25.0
# gestureProp.Multiple_Palm_Width = 25.0
# gestureProp.Pointer_Sensitivity = 3
# gestureProp.Scroll_Sensitivity = 3
