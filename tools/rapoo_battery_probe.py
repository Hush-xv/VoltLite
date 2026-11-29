#!/usr/bin/env python3
"""rapoo_battery_probe.py — 雷柏 dongle 电量探测(macOS, ctypes IOKit 实现)

背景:hidapi 的 macOS 后端打不开雷柏复合接口 if=1(承载 0xBB 电量帧),
但 IOKit 原生 API 可以共享打开全部接口(实测 kIOReturnSuccess),
因此本脚本绕过 hidapi,直接 IOHIDDeviceOpen + 注册 input report 回调。

协议(已知的两种雷柏电量帧,收到未知帧会打印原文供分析):
  0xBB,7 字节: byte5=充电状态(1=放电 2=充电) byte6=电量%(Linux rapoo-battery.py)
  0x07,19 字节: byte7=供电状态(1=电池 2/3=充电) byte8=电量%(Voltide RapooProvider)

用法:
    python3 rapoo_battery_probe.py                # 默认监听 60 秒
    python3 rapoo_battery_probe.py --seconds 30   # 自定义时长
    python3 rapoo_battery_probe.py --debug        # 打印设备属性
dongle 纯被动上报(约 3 秒/帧);无输出时动一下鼠标。
"""
import argparse
import ctypes
import datetime
import sys
import time
from ctypes import CFUNCTYPE, POINTER, byref, c_int, c_long, c_ubyte, c_uint32, c_void_p

cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
iokit = ctypes.CDLL("/System/Library/Frameworks/IOKit.framework/IOKit")

KERN_UTF8 = 0x08000100  # kCFStringEncodingUTF8

cf.CFStringCreateWithCString.restype = c_void_p
cf.CFStringCreateWithCString.argtypes = [c_void_p, ctypes.c_char_p, c_uint32]
cf.CFStringGetCString.restype = ctypes.c_bool
cf.CFStringGetCString.argtypes = [c_void_p, ctypes.c_char_p, ctypes.c_long, c_uint32]
cf.CFNumberCreate.restype = c_void_p
cf.CFNumberCreate.argtypes = [c_void_p, ctypes.c_long, c_void_p]
cf.CFNumberGetValue.restype = ctypes.c_bool
cf.CFNumberGetValue.argtypes = [c_void_p, ctypes.c_long, c_void_p]
cf.CFDictionaryCreate.restype = c_void_p
cf.CFDictionaryCreate.argtypes = [c_void_p, POINTER(c_void_p), POINTER(c_void_p), ctypes.c_long, c_void_p, c_void_p]
cf.CFSetGetCount.restype = ctypes.c_long
cf.CFSetGetCount.argtypes = [c_void_p]
cf.CFSetGetValues.argtypes = [c_void_p, POINTER(c_void_p)]
cf.CFRunLoopGetCurrent.restype = c_void_p
cf.CFRunLoopRunInMode.restype = c_int
cf.CFRunLoopRunInMode.argtypes = [c_void_p, ctypes.c_double, ctypes.c_byte]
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
iokit.IOHIDDeviceOpen.restype = ctypes.c_int
iokit.IOHIDDeviceOpen.argtypes = [c_void_p, ctypes.c_int]
iokit.IOHIDDeviceScheduleWithRunLoop.argtypes = [c_void_p, c_void_p, c_void_p]
iokit.IOHIDDeviceUnscheduleFromRunLoop.argtypes = [c_void_p, c_void_p, c_void_p]
iokit.IOHIDDeviceGetProperty.restype = c_void_p
iokit.IOHIDDeviceGetProperty.argtypes = [c_void_p, c_void_p]
iokit.IOHIDDeviceRegisterInputReportCallback.argtypes = [
    c_void_p, POINTER(c_ubyte), ctypes.c_long, c_void_p, c_void_p]

# void IOHIDReportCallback(void *ctx, IOReturn, void *sender, IOHIDReportType,
#                          uint32_t reportID, uint8_t *report, CFIndex length)
REPORT_CB = CFUNCTYPE(None, c_void_p, c_int, c_void_p, c_int, c_uint32, POINTER(c_ubyte), c_long)

BUF_SIZE = 64


def cfstr(s):
    return cf.CFStringCreateWithCString(None, s.encode(), KERN_UTF8)


def cf2py(ref):
    if not ref:
        return None
    tid = cf.CFGetTypeID(ref)
    if tid == cf.CFStringGetTypeID():
        buf = ctypes.create_string_buffer(256)
        if cf.CFStringGetCString(ref, buf, 256, KERN_UTF8):
            return buf.value.decode()
    if tid == cf.CFNumberGetTypeID():
        v = ctypes.c_long()
        cf.CFNumberGetValue(ref, 9, byref(v))  # kCFNumberIntType
        return v.value
    return None


def parse_frame(data):
    """按已知格式解析;返回可读结果字符串或 None。"""
    if len(data) >= 7 and data[0] == 0xBB:  # VT9 系 dongle(Linux rapoo-battery.py)
        pct, st = data[6], data[5]
        if pct <= 100 and st in (0x01, 0x02):
            return f"0xBB 格式 → 电量 {pct}% · {'充电中' if st == 0x02 else '放电'} ✓"
    if len(data) >= 19 and data[0] == 0x07:  # VT3S 系 dongle(Voltide RapooProvider)
        pct, st = data[8], data[7]
        status = {0x01: "电池放电", 0x02: "充电中", 0x03: "充电中"}.get(st, f"状态0x{st:02X}")
        if pct <= 100:
            return f"0x07 格式 → 电量 {pct}% · {status} ✓"
    return None


def main():
    ap = argparse.ArgumentParser(description="雷柏 dongle 电量探测(IOKit 版)")
    ap.add_argument("--seconds", type=int, default=60, help="采集时长(默认 60 秒)")
    ap.add_argument("--debug", action="store_true", help="打印设备属性")
    args = ap.parse_args()

    manager = iokit.IOHIDManagerCreate(None, 0)
    num_k = (c_void_p * 2)(cfstr("VendorID"), cfstr("ProductID"))
    v, p = c_uint32(0x24AE), c_uint32(0x1414)
    num_v = (c_void_p * 2)(cf.CFNumberCreate(None, 9, byref(v)), cf.CFNumberCreate(None, 9, byref(p)))
    iokit.IOHIDManagerSetDeviceMatching(manager, cf.CFDictionaryCreate(None, num_k, num_v, 2, None, None))
    runloop, mode = cf.CFRunLoopGetCurrent(), cfstr("kCFRunLoopDefaultMode")
    iokit.IOHIDManagerScheduleWithRunLoop(manager, runloop, mode)

    devices = iokit.IOHIDManagerCopyDevices(manager)
    if not devices:
        print("未找到雷柏 USB 设备(VID 0x24AE PID 0x1414)。", flush=True)
        return 1
    count = cf.CFSetGetCount(devices)
    array = (c_void_p * count)()
    cf.CFSetGetValues(devices, array)

    targets = []  # (dev, 标签)
    for i in range(count):
        dev = array[i]
        page = cf2py(iokit.IOHIDDeviceGetProperty(dev, cfstr("PrimaryUsagePage")))
        usage = cf2py(iokit.IOHIDDeviceGetProperty(dev, cfstr("PrimaryUsage")))
        if args.debug:
            prod = cf2py(iokit.IOHIDDeviceGetProperty(dev, cfstr("Product")))
            loc = cf2py(iokit.IOHIDDeviceGetProperty(dev, cfstr("LocationID")))
            print(f"设备: Product={prod!r} LocID=0x{loc or 0:X} Primary=({page:#06x},{usage:#06x})", flush=True)
        # if=1: 复合接口(键盘 + vendor, 0xBB 帧预期);if=2: 纯 vendor 备用通道
        if (page, usage) == (0x0001, 0x0006):
            targets.append((dev, "if=1"))
        elif (page, usage) == (0xFF00, 0x0001):
            targets.append((dev, "if=2"))

    if not targets:
        print("未找到 if=1/if=2 目标接口。加 --debug 查看枚举结果。", flush=True)
        return 1

    opened = []
    keep = []  # 防止回调与缓冲被 GC
    frame_count = 0

    def on_report(tag):
        def handler(_ctx, result, _sender, _rtype, _rid, report, length):
            nonlocal frame_count
            if result != 0 or length <= 0:
                return
            data = ctypes.string_at(report, length)
            frame_count += 1
            raw = " ".join(f"{b:02X}" for b in data)
            ts = datetime.datetime.now().strftime("%H:%M:%S")
            verdict = parse_frame(data) or "未知格式,请把此行贴回用于分析"
            print(f"[{ts}] [{tag}] 帧({len(data)}B): {raw} → {verdict}", flush=True)
        return REPORT_CB(handler)

    for dev, tag in targets:
        result = iokit.IOHIDDeviceOpen(dev, 0)
        if result != 0:
            print(f"[{tag}] 打开失败: 0x{result & 0xFFFFFFFF:010X}", flush=True)
            continue
        iokit.IOHIDDeviceScheduleWithRunLoop(dev, runloop, mode)
        buf = (c_ubyte * BUF_SIZE)()
        cb = on_report(tag)
        keep.extend((buf, cb))
        iokit.IOHIDDeviceRegisterInputReportCallback(dev, buf, BUF_SIZE, cb, None)
        opened.append(tag)
        print(f"[{tag}] 已打开并注册监听。", flush=True)

    if not opened:
        print("所有目标接口均打开失败。", flush=True)
        return 1

    print(f"监听中 {args.seconds} 秒(约 3 秒/帧)。若无输出,动一下鼠标。Ctrl+C 退出。", flush=True)
    deadline = time.time() + args.seconds
    try:
        while time.time() < deadline:
            cf.CFRunLoopRunInMode(mode, 0.5, 0)
    except KeyboardInterrupt:
        pass
    print(f"采集结束,共 {frame_count} 帧。", flush=True)
    return 0 if frame_count else 2


if __name__ == "__main__":
    sys.exit(main())
