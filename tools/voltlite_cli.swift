// voltlite_cli.swift — 二分实验:纯 CLI Swift 版(对照 Python 已验证路径)
import Foundation
import IOKit
import IOKit.hid

let mgr = IOHIDManagerCreate(kCFAllocatorDefault, 0)
let match = [kIOHIDVendorIDKey: 0x24AE, kIOHIDProductIDKey: 0x1414] as CFDictionary
IOHIDManagerSetDeviceMatching(mgr, match)
let mode = "kCFRunLoopDefaultMode" as CFString
IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), mode)
guard let devices = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice> else { exit(1) }

var keep: [Any] = []
for dev in devices {
    let page = IOHIDDeviceGetProperty(dev, "PrimaryUsagePage" as CFString) as? Int ?? -1
    let usage = IOHIDDeviceGetProperty(dev, "PrimaryUsage" as CFString) as? Int ?? -1
    print("dev (\(String(page, radix: 16)),\(String(usage, radix: 16)))")
    guard (page, usage) == (0x0001, 0x0006) else { continue }
    let r = IOHIDDeviceOpen(dev, 0)
    print("open=\(r)")
    fflush(stdout)
    IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetMain(), mode)
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    buf.initialize(repeating: 0, count: 64)
    keep.append(buf)
    let cb: IOHIDReportCallback = { _, result, _, _, _, report, length in
        if result == kIOReturnSuccess, length > 0 {
            let bytes = Array(UnsafeBufferPointer(start: report, count: length))
            let hex = bytes.prefix(10).map { String(format: "%02X", $0) }.joined(separator: " ")
            print("frame \(length)B: \(hex)")
            fflush(stdout)
        }
    }
    keep.append(cb)
    IOHIDDeviceRegisterInputReportCallback(dev, buf, 64, cb, nil)
}
print("listening 10s…")
fflush(stdout)
RunLoop.main.run(until: Date().addingTimeInterval(10))
print("done")
