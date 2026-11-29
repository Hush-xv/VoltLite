#!/usr/bin/env python3
"""hid_diag.py — 用 ctypes 直接调 IOKit,打开雷柏 dongle 各 USB interface,取精确 IOReturn。

hidapi 只给 'open failed',这里直接 IOHIDDeviceOpen 拿 IOReturn:
    0x00000000  成功
    0xE00002C1  kIOReturnNotPrivileged(权限/TCC 拦截 → 输入监控授权可解)
    0xE00002C7  kIOReturnExclusiveAccess(被系统独占 → 授权无效)
"""
import ctypes
from ctypes import c_void_p, c_int, c_uint32, c_char_p, c_ubyte, byref, POINTER

cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
iokit = ctypes.CDLL("/System/Library/Frameworks/IOKit.framework/IOKit")

KERN_UTF8 = 0x08000100  # kCFStringEncodingUTF8

cf.CFStringCreateWithCString.restype = c_void_p
cf.CFStringCreateWithCString.argtypes = [c_void_p, c_char_p, c_uint32]
cf.CFStringGetCString.restype = ctypes.c_bool
cf.CFStringGetCString.argtypes = [c_void_p, c_char_p, ctypes.c_long, c_uint32]
cf.CFNumberCreate.restype = c_void_p
cf.CFNumberCreate.argtypes = [c_void_p, ctypes.c_long, c_void_p]
cf.CFDictionaryCreate.restype = c_void_p
cf.CFDictionaryCreate.argtypes = [c_void_p, POINTER(c_void_p), POINTER(c_void_p), ctypes.c_long, c_void_p, c_void_p]
cf.CFNumberGetValue.restype = ctypes.c_bool
cf.CFNumberGetValue.argtypes = [c_void_p, ctypes.c_long, c_void_p]
cf.CFSetGetCount.restype = ctypes.c_long
cf.CFSetGetCount.argtypes = [c_void_p]
cf.CFSetGetValues.argtypes = [c_void_p, POINTER(c_void_p)]
cf.CFRunLoopGetCurrent.restype = c_void_p
cf.CFGetTypeID.restype = ctypes.c_ulong
cf.CFGetTypeID.argtypes = [c_void_p]
cf.CFStringGetTypeID.restype = ctypes.c_ulong
cf.CFNumberGetTypeID.restype = ctypes.c_ulong

iokit.IOHIDManagerCreate.restype = c_void_p
iokit.IOHIDManagerCreate.argtypes = [c_void_p, ctypes.c_int]
iokit.IOHIDManagerSetDeviceMatching.argtypes = [c_void_p, c_void_p]
iokit.IOHIDManagerScheduleWithRunLoop.argtypes = [c_void_p, c_void_p, c_void_p]
iokit.IOHIDManagerCopyDevices.restype = c_void_p
iokit.IOHIDManagerCopyDevices.argtypes = [c_void_p]
iokit.IOHIDDeviceOpen.restype = ctypes.c_int  # IOReturn
iokit.IOHIDDeviceOpen.argtypes = [c_void_p, ctypes.c_int]
iokit.IOHIDDeviceGetProperty.restype = c_void_p
iokit.IOHIDDeviceGetProperty.argtypes = [c_void_p, c_void_p]

# kIOReturn 常量(IOReturn.h)
IOReturn_NAMES = {
    0x00000000: "kIOReturnSuccess",
    0xE00002BC: "kIOReturnError",
    0xE00002C1: "kIOReturnNotPrivileged",
    0xE00002C2: "kIOReturnNotReady",
    0xE00002C5: "kIOReturnNotOpen",
    0xE00002C6: "kIOReturnNotResponsive",
    0xE00002C7: "kIOReturnExclusiveAccess",
    0xE00002D5: "kIOReturnNoDevice",
    0xE00002DB: "kIOReturnUnsupported",
}


def cfstr(s):
    return cf.CFStringCreateWithCString(None, s.encode(), KERN_UTF8)


def cf2py(ref):
    """CFString/CFNumber → Python 值;其它类型返回 None。"""
    if not ref:
        return None
    tid = cf.CFGetTypeID(ref)
    if tid == cf.CFStringGetTypeID():
        buf = ctypes.create_string_buffer(256)
        if cf.CFStringGetCString(ref, buf, 256, KERN_UTF8):
            return buf.value.decode()
    if tid == cf.CFNumberGetTypeID():
        v = ctypes.c_long()
        cf.CFNumberGetValue(ref, 9, byref(v))  # kCFNumberIntType=9
        return v.value
    return f"<CF {tid}>"


def main():
    manager = iokit.IOHIDManagerCreate(None, 0)
    num_k = (c_void_p * 2)(cfstr("VendorID"), cfstr("ProductID"))
    v, p = c_uint32(0x24AE), c_uint32(0x1414)
    num_v = (c_void_p * 2)(cf.CFNumberCreate(None, 9, byref(v)), cf.CFNumberCreate(None, 9, byref(p)))
    iokit.IOHIDManagerSetDeviceMatching(manager, cf.CFDictionaryCreate(None, num_k, num_v, 2, None, None))
    iokit.IOHIDManagerScheduleWithRunLoop(manager, cf.CFRunLoopGetCurrent(), cfstr("kCFRunLoopDefaultMode"))

    devices = iokit.IOHIDManagerCopyDevices(manager)
    if not devices:
        print("未枚举到设备")
        return 1
    count = cf.CFSetGetCount(devices)
    print(f"IOHIDDevice 数:{count}(每个 USB interface 一个)")
    array = (c_void_p * count)()
    cf.CFSetGetValues(devices, array)

    for i in range(count):
        dev = array[i]
        props = {k: cf2py(iokit.IOHIDDeviceGetProperty(dev, cfstr(k)))
                 for k in ("Product", "Transport", "LocationID", "PrimaryUsagePage", "PrimaryUsage")}
        result = iokit.IOHIDDeviceOpen(dev, 0)  # kIOHIDOptionsTypeNone 共享打开
        name = IOReturn_NAMES.get(result & 0xFFFFFFFF, "未知错误码")
        print(f"  LocID=0x{props['LocationID'] or 0:X} Primary=({props['PrimaryUsagePage']:#06x},{props['PrimaryUsage']:#06x}) "
              f"Transport={props['Transport']!r} → open={result:#010x} {name}")
    return 0


if __name__ == "__main__":
    import sys
    sys.exit(main())
