// Providers.swift — 多厂商电量协议引擎(规格移植自 Voltide src/Providers/*.cs)
//
// 架构:全量枚举 HID → 按 VendorSpec 匹配 → 打开并注册 input 回调。
//   被动型(.passive):帧到达即解析(雷柏同款模式)
//   查询型(.outputQuery / .featureQuery):间隔 timer 发查询帧,响应帧经 input 回调解析
// 已移植(协议逐行确认):MCHOSE 键盘(0x258A)、前行者 A5 Pro(0x258A:0x0138)。
// 其余厂商(Vxe/达优/罗技/雷蛇/DualSense 等 20 家)骨架规格已提取,spec 待逐家补全。
// 无对应硬件,以下设备均为"按官方 Windows 版行为移植、未经真机验证"。

import AppKit
import IOKit
import IOKit.hid

/// 有序列号时保持原有状态键;无序列号时用本次连接的设备对象区分同型号设备。
func hidStateKey(_ device: IOHIDDevice, prefix: String) -> String {
    let pid = IOHIDDeviceGetProperty(device, "ProductID" as CFString) as? Int ?? 0
    let serial = IOHIDDeviceGetProperty(device, "SerialNumber" as CFString) as? String ?? ""
    if !serial.isEmpty { return "\(prefix)\(pid)-\(serial)" }
    return "\(prefix)\(pid)-object\(Unmanaged.passUnretained(device).toOpaque())"
}

/// 诊断日志:仅 `build.sh --debug` 构建输出;正式构建为空操作
#if DEBUG
func log(_ format: String, _ args: CVarArg...) { NSLog("[VoltLite] %@", String(format: format, arguments: args)) }
#else
@inline(__always) func log(_ format: String, _ args: CVarArg...) {}
#endif

// MARK: - 规格

enum Transport {
    case passive                      // 设备主动上报帧
    case outputQuery                  // 中断 OUT 写查询帧(WriteFile)
    case featureQuery                 // Feature report 查询(HidD_Set/GetFeature)
}

enum ProtocolKind {
    case generic                      // 规格表驱动(generic 帧查询/解析)
    case logitechHIDPP                // 罗技 HID++ 2.0 多步状态机(专用会话)
}

enum ChargingParse {
    case none                         // 不含充电位
    case byteEquals(index: Int, value: UInt8)   // 字节 == value → 充电
    case highNibbleEqualsOne(index: Int)        // 字节高 nibble == 1 → 充电(MCHOSE)
    case usbAssumed(UsbDetect)        // USB 直连接口共存 → 推定充电(EWEADN,官方 IsCharging)
}

struct UsbDetect {
    let productID: Int
    let usagePage: Int
    let usage: Int
    let featureLen: Int
    let productNameContains: String
}

struct VendorSpec {
    let brand: String
    let model: String
    let modelByPID: [Int: String]     // PID → 型号(空 = 恒用 model)
    let kind: String                  // Mouse / Keyboard / Headset
    let vendorID: Int
    let productIDs: [Int]             // 空数组 = 只按形状匹配(官方 Discover 行为)
    let productNameContains: String   // 空串 = 不校验产品名
    let usagePage: Int                // 0 = 任意
    let usage: Int                    // 0 = 任意
    let featureLen: Int               // FeatureReportLength,0 = 任意
    let inputLen: Int                 // InputReportLength,0 = 任意
    let outputLen: Int                // OutputReportLength,0 = 任意
    let transport: Transport
    let protocolKind: ProtocolKind
    let frameLen: Int
    let queryFrame: [UInt8]?          // 查询帧(checksum 位由引擎补)
    let checksumIndex: Int            // -1 = 无校验;≥0 = 该字节为 sum(bytes 0..index-1) & 0xFF
    let echoFilter: Bool              // 过滤查询帧回显(MCHOSE 接收器先回显查询帧)
    let percentIndex: Int
    let charging: ChargingParse
    let detail: String
    let pollRetry: Int                // 查询重试次数
}

// MARK: - 已确认规格

let vendorSpecs: [VendorSpec] = [
    // MCHOSE 键盘(Z75S 直连 0x01BB / K99 v2 接收器 0xFA09 等共用 0x258A 协议,官方 MchoseProvider)
    VendorSpec(brand: "MCHOSE",
        model: "MCHOSE 键盘",
        modelByPID: [0x01BB: "Z75S", 0xFA09: "K99 v2"],
        kind: "Keyboard",
        vendorID: 0x258A, productIDs: [], productNameContains: "",
        usagePage: 0, usage: 0, featureLen: 0, inputLen: 20, outputLen: 20,
        transport: .outputQuery, protocolKind: .generic, frameLen: 20,
        queryFrame: [0x13, 0x4A, 0x01, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
        checksumIndex: 19, echoFilter: true, percentIndex: 5,
        charging: .highNibbleEqualsOne(index: 6), detail: "2.4G", pollRetry: 3),
    // 前行者 A5 Pro 无线(官方 EweadnA5ProProvider;520B feature 查询,byte8 电量;
    // USB 直连接口 0x0136 共存 → 推定充电,官方 IsCharging)
    VendorSpec(brand: "EWEADN",
        model: "A5 Pro",
        modelByPID: [:],
        kind: "Mouse",
        vendorID: 0x258A, productIDs: [0x0138], productNameContains: "",
        usagePage: 0xFF02, usage: 2, featureLen: 520, inputLen: 0, outputLen: 0,
        transport: .featureQuery, protocolKind: .generic, frameLen: 520,
        queryFrame: nil,   // 520B feature 帧由 buildFeatureQuery 构造(report 9 + 序列号 + sum)
        checksumIndex: -1, echoFilter: false, percentIndex: 8,
        charging: .usbAssumed(UsbDetect(productID: 0x0136, usagePage: 0xFF02, usage: 2,
                                        featureLen: 520, productNameContains: "A5PRO")),
        detail: "2.4G", pollRetry: 1),
    // 罗技 LIGHTSPEED / Logi Bolt / Unifying 接收器(官方 LogitechProvider,HID++ 2.0;
    // 用户接收器 0xC548 = M750M Logi Bolt;0xC53F G304 / 0xC547+0xC54D GPW3 / 0xC09B GPW3 有线)
    VendorSpec(brand: "Logitech",
        model: "HID++ 2.0",
        modelByPID: [0xC548: "M750M", 0xC53F: "G304", 0xC547: "GPW3", 0xC54D: "GPW3",
                     0xC09B: "GPW3 有线", 0xC539: "G102", 0xC52B: "Unifying"],
        kind: "Mouse",
        vendorID: 0x046D, productIDs: [], productNameContains: "",
        usagePage: 0xFF00, usage: 0x0002, featureLen: 0, inputLen: 20, outputLen: 20,
        transport: .passive, protocolKind: .logitechHIDPP, frameLen: 20,
        queryFrame: nil, checksumIndex: -1, echoFilter: false, percentIndex: 4,
        charging: .byteEquals(index: 5, value: 0x01), detail: "HID++ 2.0", pollRetry: 0),
]

/// EWEADN A5 Pro 的 520B feature 查询帧(官方 OemDrv GetPower 逆向:report 9,序列号,byte1 = (12+seq)&255)
func buildFeatureQuery(sequence: UInt8) -> [UInt8] {
    var q = [UInt8](repeating: 0, count: 520)
    q[0] = 9
    q[2] = 9
    q[3] = 1
    q[4] = 1
    q[5] = sequence
    q[6] = 1
    // 校验和:sum(bytes 2..519) 写入 byte 1
    var sum: UInt32 = 0
    for i in 2..<520 { sum &+= UInt32(q[i]) }
    q[1] = UInt8(truncatingIfNeeded: sum)
    return q
}

// MARK: - 罗技 HID++ 2.0 会话(纯 IOKit 非独占打开:与 Options+ 等共存;官方 LogitechProvider 时序)

final class LogitechHIDPP {
    static let shared = LogitechHIDPP()

    private final class FrameQueue {
        var frames: [[UInt8]] = []
        let lock = NSLock()
        func push(_ f: [UInt8]) {
            lock.lock(); frames.append(f)
            if frames.count > 64 { frames.removeFirst() }   // 丢弃陈旧帧,防无界增长
            lock.unlock()
        }
        /// 官方 WaitFor 全匹配:0x11 长报告 + 设备 + feature + 完整 function/swId 字节;错误帧(0xFF)不匹配
        func popMatching(dev: UInt8, feat: UInt8, funcByte: UInt8) -> [UInt8]? {
            lock.lock(); defer { lock.unlock() }
            guard let idx = frames.firstIndex(where: {
                $0.count >= 7 && $0[0] == 0x11 && $0[1] == dev && $0[2] == feat
                && $0[3] == funcByte && $0[3] != 0xFF
            }) else { return nil }
            return frames.remove(at: idx)
        }
        /// ping 应答 11 <dev> 00 1E(任意槽位):用于接收超时后才到的"迟到应答"
        func popPingReply() -> UInt8? {
            lock.lock(); defer { lock.unlock() }
            guard let idx = frames.firstIndex(where: {
                $0.count >= 4 && $0[0] == 0x11 && $0[2] == 0x00 && $0[3] == 0x1E
            }) else { return nil }
            let dev = frames[idx][1]
            frames.remove(at: idx)
            return dev
        }
        /// 接收器短报告错误帧 10 <dev> 8F …:该槽位没有在线设备(实测空槽 ~1ms 即回,无需等满唤醒时限)
        func popReceiverError(dev: UInt8) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard let idx = frames.firstIndex(where: {
                $0.count >= 5 && $0[0] == 0x10 && $0[1] == dev && $0[2] == 0x8F
            }) else { return false }
            frames.remove(at: idx)
            return true
        }
        func flush() { lock.lock(); frames.removeAll(); lock.unlock() }
    }

    #if DEBUG
    func runProtocolSelfCheck() {
        let q = FrameQueue()
        let ping = newRequest(dev: 5, featureIndex: 0, function: 1)
        precondition(ping.count == 20 && ping[0] == 0x11 && ping[1] == 5 && ping[3] == 0x1E)
        q.push([0x11, 5, 0, 0x1D, 0, 0, 0])
        precondition(q.popMatching(dev: 5, feat: 0, funcByte: 0x1E) == nil)
        q.push([0x11, 5, 0, 0x1E, 0, 0, 0])
        precondition(q.popMatching(dev: 5, feat: 0, funcByte: 0x1E) != nil)
        q.push([0x10, 2, 0x8F, 0, 0])
        precondition(q.popReceiverError(dev: 2))
        q.push([0x11, 6, 0, 0x1E, 0, 0, 0])
        precondition(q.popPingReply() == 6)
        log("Logitech HID++ 队列自检通过")
    }
    #endif

    private var queues: [String: FrameQueue] = [:]
    private var devices: [String: IOHIDDevice] = [:]
    private var indexCache: [String: UInt8] = [:]   // 官方:已知槽位免 ping(接收器被轮询太频会停答)
    private var nameCache: [String: String] = [:]   // 设备名不变:只读一次(每轮省 3 个请求)
    private var misses: [String: Int] = [:]        // 已知槽位上连续完全无应答的轮数
    private let lock = NSLock()
    private let swId: UInt8 = 0x0E                                // G HUB 用 0x0D,错开
    // 官方 WakeDeadline=1100 是为鼠标调校的。MX Keys Mini 经 Logi Bolt 实测:ping 确能唤醒,
    // 但应答约需 1~1.5s(多数在 1.1s 以上)——用 1100 会形成"每次都唤醒、每次都超时,应答迟到后被
    // flush 丢弃"的循环。2500 是留了余量的取值。
    private let wakeDeadlineMs = 2500                             // 唤醒应答时限
    private let lateGraceMs = 1200                                // 扫描超时后,留给迟到应答的宽限
    private let maxScanIndex: UInt8 = 6                           // Logi Bolt 槽位到 6(实测 MX Keys Mini 在 5)
    private let scanBudgetMs = 9000                               // 扫描总预算(空槽即时回错误帧,实际只等在线设备)

    private func queue(for key: String) -> FrameQueue {
        lock.lock(); defer { lock.unlock() }
        if let q = queues[key] { return q }
        let q = FrameQueue(); queues[key] = q; return q
    }
    /// input 回调线程 → 队列(HID++ 短/长报告)
    func pushFrame(key: String, frame: [UInt8]) {
        guard frame.count >= 5, frame[0] == 0x10 || frame[0] == 0x11 else { return }
        queue(for: key).push(frame)
    }
    func bind(device: IOHIDDevice, key: String) { lock.lock(); devices[key] = device; lock.unlock() }
    /// 某个设备消失(重扫时发现它已不在,或换成了别的设备对象):丢弃其句柄与 miss 计数。
    /// 槽位 / 设备名 / 帧队列都保留:接收器重插后配对槽位通常不变,可省去全量扫描(失效时由 noteMiss 兜底清除);
    /// 帧队列若清掉,正在进行的那轮轮询会因等不到回复而被误判为休眠(实测),队列每轮开头都会 flush,陈旧帧不会累积。
    func unbind(key: String) {
        lock.lock()
        devices[key] = nil
        misses[key] = nil
        lock.unlock()
    }
    func cachedName(forKey key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return nameCache[key]
    }
    func device(forKey key: String) -> IOHIDDevice? {
        lock.lock(); defer { lock.unlock() }
        return devices[key]
    }
    private func hasCachedSlot(cacheKey: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return indexCache[cacheKey] != nil
    }
    private func rememberSlot(_ dev: UInt8, cacheKey: String) {
        lock.lock(); indexCache[cacheKey] = dev; lock.unlock()
    }

    private func newRequest(dev: UInt8, featureIndex: UInt8, function: UInt8) -> [UInt8] {
        var req = [UInt8](repeating: 0, count: 20)
        req[0] = 0x11
        req[1] = dev
        req[2] = featureIndex
        req[3] = ((function & 0x0F) << 4) | (swId & 0x0F)   // function 高 nibble,swId 低 nibble
        return req
    }

    /// macOS IOHIDDeviceSetReport,与 hidapi set_report 逐字一致:report ID 非 0 时整帧(含首字节 ID)原样传入
    private func write(_ device: IOHIDDevice, _ req: inout [UInt8]) -> Bool {
        let r = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(req[0]), &req, req.count)
        if r != kIOReturnSuccess { log("SetReport 失败: 0x%08x", r) }
        return r == kIOReturnSuccess
    }

    private func waitFor(_ q: FrameQueue, dev: UInt8, feat: UInt8, funcByte: UInt8, deadlineMs: Int) -> [UInt8]? {
        let until = Date().addingTimeInterval(Double(deadlineMs) / 1000)
        while Date() < until {
            if let f = q.popMatching(dev: dev, feat: feat, funcByte: funcByte) { return f }
            usleep(5_000)   // 官方 60ms 切片读;队列轮询 5ms 等价
        }
        return nil
    }

    /// 官方 ResolveDeviceIndex:ping 槽位 1..6(已知槽位免 ping);每槽等待受剩余预算约束
    private func resolveIndex(device: IOHIDDevice, q: FrameQueue, cacheKey: String) -> UInt8 {
        lock.lock()
        let cachedSlot = indexCache[cacheKey]
        lock.unlock()
        if let c = cachedSlot { return c }
        let budget = Date().addingTimeInterval(Double(scanBudgetMs) / 1000)
        for i: UInt8 in 1...maxScanIndex {
            let remainMs = Int(budget.timeIntervalSinceNow * 1000) - 150
            if remainMs <= 0 { break }
            var req = newRequest(dev: i, featureIndex: 0x00, function: 0x01)   // FuncRootPing
            guard write(device, &req) else { continue }
            let until = Date().addingTimeInterval(Double(min(wakeDeadlineMs, remainMs)) / 1000)
            var answered = false
            while Date() < until {
                if q.popMatching(dev: i, feat: 0x00, funcByte: req[3]) != nil { answered = true; break }
                if q.popReceiverError(dev: i) { break }   // 槽位无设备:立即跳过
                usleep(5_000)
            }
            if answered {
                rememberSlot(i, cacheKey: cacheKey)
                return i
            }
        }
        // 迟到应答:深睡设备被 ping 唤醒后,应答常在时限刚过时到达(实测)。不接住它,
        // 这条应答会滞留队列、被下一次 flush 丢弃,下一轮又从头唤醒——永远读不到电量。
        let graceUntil = Date().addingTimeInterval(Double(lateGraceMs) / 1000)
        while Date() < graceUntil {
            if let dev = q.popPingReply() {
                rememberSlot(dev, cacheKey: cacheKey)
                return dev
            }
            usleep(5_000)
        }
        return 0
    }

    /// 官方 GetFeature:多次尝试;index 0 = 无此 feature(事实而非休眠)。
    /// deadlines:官方流程(设备刚应答过 ping,醒着)用 [350, 500];已知槽位但状态未知时用 [wakeDeadline]
    private func getFeature(device: IOHIDDevice, q: FrameQueue, dev: UInt8, feature: UInt16,
                            deadlines: [Int]) -> (index: UInt8, responded: Bool) {
        for (attempt, deadline) in deadlines.enumerated() {
            var req = newRequest(dev: dev, featureIndex: 0x00, function: 0x00)   // FuncRootGetFeature
            req[4] = UInt8((feature >> 8) & 0xFF)
            req[5] = UInt8(feature & 0xFF)
            guard write(device, &req) else { usleep(120_000); continue }
            if let resp = waitFor(q, dev: dev, feat: 0x00, funcByte: req[3], deadlineMs: deadline) {
                return (resp[4], true)
            }
            if attempt < deadlines.count - 1 { usleep(250_000) }
        }
        return (0, false)
    }

    /// 官方 Call:无重试(getFeature 已证明设备醒着;重试会让接收器停答)
    private func call(device: IOHIDDevice, q: FrameQueue, dev: UInt8, featureIndex: UInt8, function: UInt8,
                      payload: [UInt8]? = nil) -> [UInt8]? {
        var req = newRequest(dev: dev, featureIndex: featureIndex, function: function)
        if let payload {
            for (i, b) in payload.enumerated() where i < 16 { req[4 + i] = b }
        }
        guard write(device, &req) else { return nil }
        return waitFor(q, dev: dev, feat: featureIndex, funcByte: req[3], deadlineMs: 600)
    }

    /// 完整轮询(后台线程执行)。nil = 休眠/无数据
    /// - 0x1000 BATTERY_LEVEL_STATUS(function 0 = level%)优先;回退 0x1004(function 1 = level%;
    ///   function 0 是恒定电压帧,官方永不请求)
    /// - 0x0005 DeviceTypeAndName 读真名(MX Keys Mini → "MX Keys Mini for Business"),读一次后缓存
    /// 连续多轮在已知槽位上完全无应答:槽位缓存很可能已失效(换了接收器/设备重新配对)→ 清缓存,下一轮全量扫描
    private func noteMiss(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        let n = (misses[key] ?? 0) + 1
        misses[key] = n
        if n >= 6 {
            indexCache[key] = nil
            nameCache[key] = nil
            misses[key] = 0
            log("Logitech 槽位缓存连续 %d 轮无应答,转为全量扫描", n)
        }
    }

    func poll(device: IOHIDDevice, key: String) -> (percent: Int, charging: Bool, deviceName: String?)? {
        let usedCache = hasCachedSlot(cacheKey: key)
        let r = pollBody(device: device, key: key)
        if r != nil {
            lock.lock(); misses[key] = 0; lock.unlock()
        } else if usedCache {
            noteMiss(key)
        }
        return r
    }

    private func pollBody(device: IOHIDDevice, key: String) -> (percent: Int, charging: Bool, deviceName: String?)? {
        let q = queue(for: key)
        // 上一轮超时后才到的 ping 应答:直接采用其槽位,免得再次唤醒
        if let dev = q.popPingReply() { rememberSlot(dev, cacheKey: key) }
        q.flush()

        let dev = resolveIndex(device: device, q: q, cacheKey: key)
        if dev == 0 { return nil }

        var r1000 = getFeature(device: device, q: q, dev: dev, feature: 0x1000,
                               deadlines: hasCachedSlot(cacheKey: key) ? [wakeDeadlineMs] : [350, 500])
        if !r1000.responded {
            // 已知槽位但查询无应答:可能第一个请求在设备唤醒途中丢失(官方注释)→ 按唤醒时限补 ping 再查
            var pingReq = newRequest(dev: dev, featureIndex: 0x00, function: 0x01)
            if write(device, &pingReq),
               waitFor(q, dev: dev, feat: 0x00, funcByte: pingReq[3], deadlineMs: wakeDeadlineMs) != nil {
                r1000 = getFeature(device: device, q: q, dev: dev, feature: 0x1000, deadlines: [350, 500])
            }
        }
        if !r1000.responded { return nil }

        var feat = r1000.index
        var batFunc: UInt8 = 0x00
        if feat == 0 {
            let r1004 = getFeature(device: device, q: q, dev: dev, feature: 0x1004, deadlines: [350, 500])
            if !r1004.responded || r1004.index == 0 { return nil }
            feat = r1004.index
            batFunc = 0x01
        }

        guard let bat = call(device: device, q: q, dev: dev, featureIndex: feat, function: batFunc) else { return nil }
        if bat[3] == 0xFF { return nil }
        let level = Int(bat[4])
        if level > 100 { return nil }
        // 充电位(官方 LogitechProvider):bit0 对 0x1000(bit0 充电)与 0x1004(enum 1=充电)均正确,
        // 且不会把电池供电的 G304(bit1 置位)误判为充电。OpenLogi 同义:bit7 清零即放电
        // (MX Keys Mini 实测 byte5=0x08 → 放电)。
        let charging = (bat[5] & 0x01) != 0

        // 0x0005 设备名(func 0 = 长度;func 1(index)= 名字块,每块至多 16 字节)
        lock.lock()
        var deviceName = nameCache[key]
        lock.unlock()
        if deviceName == nil {
            let nameIdx = getFeature(device: device, q: q, dev: dev, feature: 0x0005, deadlines: [350, 500]).index
            if nameIdx != 0, let cnt = call(device: device, q: q, dev: dev, featureIndex: nameIdx, function: 0),
               Int(cnt[4]) > 0 {
                var chars = ""
                var idx: UInt8 = 0
                while chars.count < Int(cnt[4]) && idx < 240 {
                    guard let chunk = call(device: device, q: q, dev: dev, featureIndex: nameIdx, function: 1, payload: [idx]) else { break }
                    var got = 0
                    for b in chunk[4..<min(20, chunk.count)] {
                        guard b != 0 else { break }
                        chars.append(Character(UnicodeScalar(b)))
                        got += 1
                    }
                    if got == 0 { break }
                    idx = UInt8(min(240, Int(idx) + got))
                }
                if !chars.isEmpty {
                    deviceName = chars
                    lock.lock(); nameCache[key] = chars; lock.unlock()
                }
            }
        }

        return (level, charging, deviceName)
    }

}

let logitechHIDPP = LogitechHIDPP.shared

// MARK: - 引擎

final class VendorEngine: NSObject {
    static let shared = VendorEngine()

    /// 合并后的厂商设备状态(仅主线程访问;键 = "vendor-<pid>-<serial>")
    private(set) var states: [String: DeviceState] = [:]
    var onUpdate: (() -> Void)?
    /// 已绑定设备集合发生变化(主线程回调):用于设备接入后立即连查
    var onDevicesChanged: (() -> Void)?
    private var boundKeys: Set<String> = []

    private var mgr: IOHIDManager?
    private var openedDevices: [String: IOHIDDevice] = [:]      // key → 已打开设备(查询用)
    private var catalogDevices: Set<IOHIDDevice> = []           // 全量目录(USB 推定充电检测用)
    private var querySequence: UInt8 = 0
    private let lock = NSLock()
    private let queryLock = NSLock()
    private var lastQueryAt = Date.distantPast
    private var polling = false
    // 重新枚举请求(菜单在主线程写、IOKit 回调在 vendor 线程写,vendor 线程读)。
    // 到达与移除都必须触发:只处理移除的话,接收器插回来时没有任何事件,卡片不会回来(实测踩坑)。
    private var rescanRequested = false
    private var rescanNotBefore = Date.distantPast
    private var ignoreArrivalsUntil = Date.distantPast

    /// - Parameter delay: 到达事件稍等片刻,让同一设备的各 interface 枚举齐
    func requestRescan(after delay: TimeInterval = 0) {
        lock.lock()
        rescanRequested = true
        rescanNotBefore = max(rescanNotBefore, Date().addingTimeInterval(delay))
        lock.unlock()
    }

    /// 只关注已知厂商(0x046D / 0x258A …)的设备,避免无关 HID 设备插拔触发无谓重扫
    private static func isTrackedVendor(_ device: IOHIDDevice) -> Bool {
        let vid = IOHIDDeviceGetProperty(device, "VendorID" as CFString) as? Int ?? -1
        return vid == -1 || vendorSpecs.contains { $0.vendorID == vid }   // 读不到(移除中)时保守重扫
    }

    private let arrivalCallback: IOHIDDeviceCallback = { ctx, _, _, device in
        guard let ctx, VendorEngine.isTrackedVendor(device) else { return }
        let me = Unmanaged<VendorEngine>.fromOpaque(ctx).takeUnretainedValue()
        if Date() < me.ignoreArrivalsUntil { return }   // 启动时 manager 会对所有现存设备补发到达回调
        me.requestRescan(after: 0.5)
    }
    private let removalCallback: IOHIDDeviceCallback = { ctx, _, _, device in
        guard let ctx, VendorEngine.isTrackedVendor(device) else { return }
        Unmanaged<VendorEngine>.fromOpaque(ctx).takeUnretainedValue().requestRescan()
    }

    private func nextSequence() -> UInt8 {
        lock.lock(); defer { lock.unlock() }
        querySequence = querySequence &+ 1
        return querySequence
    }

    private struct Matched {
        let spec: VendorSpec
        let device: IOHIDDevice
        let key: String
    }

    func start() {
        let thread = Thread { [weak self] in
            guard let self else { return }
            let mode = "kCFRunLoopDefaultMode" as CFString
            let m = IOHIDManagerCreate(kCFAllocatorDefault, 0)
            IOHIDManagerSetDeviceMatching(m, nil)          // 全量枚举,按 spec 匹配
            IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetCurrent(), mode)
            IOHIDManagerOpen(m, 0)
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            IOHIDManagerRegisterDeviceRemovalCallback(m, self.removalCallback, ctx)
            IOHIDManagerRegisterDeviceMatchingCallback(m, self.arrivalCallback, ctx)
            self.mgr = m
            self.refreshMatches(manager: m, mode: mode)
            log("VendorEngine 启动,%d 个厂商规格", vendorSpecs.count)
            self.ignoreArrivalsUntil = Date().addingTimeInterval(1.5)
            while true {
                RunLoop.current.run(until: Date().addingTimeInterval(0.25))
                self.lock.lock()
                let due = self.rescanRequested && Date() >= self.rescanNotBefore
                if due { self.rescanRequested = false }
                self.lock.unlock()
                if due {
                    // 在现有 manager 上重新枚举:失效句柄被丢弃,新到达的设备被重新绑定
                    self.refreshMatches(manager: m, mode: mode)
                    log("VendorEngine 重新扫描完成")
                }
            }
        }
        thread.name = "voltlite-vendor"
        thread.start()
    }


    /// 全量枚举 → spec 匹配 → 打开 + 注册 input 回调
    private func refreshMatches(manager: IOHIDManager, mode: CFString) {
        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return }

        // 1) 本轮应当绑定的设备:key → (spec, 设备)。一台设备只归第一个匹配的 spec
        var wanted: [String: (spec: VendorSpec, device: IOHIDDevice)] = [:]
        for dev in devices {
            for spec in vendorSpecs {
                guard matches(spec, device: dev) else { continue }
                wanted[hidStateKey(dev, prefix: "vendor-\(spec.brand)-")] = (spec, dev)
                break
            }
        }

        lock.lock()
        let previous = openedDevices
        catalogDevices = devices
        lock.unlock()

        // 2) 上一次重扫替下来的缓冲区,现在释放:距取消调度已过了整个重扫周期,不会再有回调引用它们
        retired.removeAll()

        // 3) 已消失(或换成了另一个设备对象)的绑定:解绑。
        //    重扫绝不对"仍然在线且是同一个设备对象"的绑定做取消调度 / 关闭 / 再注册——实测对同一个
        //    IOHIDDevice 反复这样做,IOKit 不会替换旧回调,而是每轮多出一条投递路径;旧上下文一直被引用,
        //    等它被释放后就是 use-after-free。未变化的绑定原样保留。
        var bindingsChanged = false
        for (key, dev) in previous where wanted[key]?.device !== dev {
            bindingsChanged = true
            IOHIDDeviceUnscheduleFromRunLoop(dev, CFRunLoopGetCurrent(), mode)
            IOHIDDeviceClose(dev, 0)
            logitechHIDPP.unbind(key: key)
            lock.lock()
            openedDevices.removeValue(forKey: key)
            lock.unlock()
            // 回调只投递到本线程的 run loop;取消调度后仍可能有一次已出队的回调会执行,
            // 所以缓冲区与回调上下文不在这里释放,而是推迟到下一次重扫(见 2)
            if let holder = buffers.removeValue(forKey: key) { retired.append(holder) }
        }

        // 4) 新出现的绑定:打开、调度、注册回调
        for (key, entry) in wanted {
            let (spec, dev) = entry
            lock.lock()
            let alreadyBound = openedDevices[key] != nil
            lock.unlock()
            guard !alreadyBound, IOHIDDeviceOpen(dev, 0) == kIOReturnSuccess else { continue }
            bindingsChanged = true
            IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetCurrent(), mode)
            if spec.protocolKind == .logitechHIDPP {
                // 罗技:纯 IOKit 非独占打开;0x11 长报告入 HID++ 队列,由轮询状态机同步配对
                installLogitechCallback(spec: spec, device: dev, key: key)
                logitechHIDPP.bind(device: dev, key: key)
                log("VendorEngine 命中: %@", spec.brand)
            } else {
                let pid = IOHIDDeviceGetProperty(dev, "ProductID" as CFString) as? Int ?? 0
                installInputCallback(spec: spec, device: dev, key: key, pid: pid)
                log("VendorEngine 命中: %@ %@", spec.brand, spec.model)
            }
            lock.lock()
            openedDevices[key] = dev
            lock.unlock()
        }

        // 官方 DeviceManager 语义:枚举里已不存在的设备,卡片随之消失(重插/拔出);
        // 新绑定的罗技设备先出占位卡片(-- / 未连接),读到电量后填充
        lock.lock()
        let live = Set(openedDevices.keys)
        let changed = live != boundKeys || bindingsChanged
        boundKeys = live
        lock.unlock()
        let logiKeys = live.filter { $0.hasPrefix("vendor-Logitech-") }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for key in logiKeys where self.states[key] == nil {
                self.states[key] = DeviceState(key: key, brand: "LOGITECH",
                                               name: logitechHIDPP.cachedName(forKey: key) ?? "未知型号", percent: nil,
                                               charging: false, lastUpdate: nil, detail: "HID++ 2.0")
            }
            let kept = self.states.filter { live.contains($0.key) }
            if kept.count != self.states.count || !logiKeys.isEmpty {
                self.states = kept
                self.onUpdate?()
            }
            if changed {
                log("VendorEngine 绑定变化,触发设备查询")
                self.onDevicesChanged?()
            }
        }
    }

    /// 罗技 input 回调:仅入队,不解析
    private func installLogitechCallback(spec: VendorSpec, device: IOHIDDevice, key: String) {
        let holder = InputBufferHolder(frameLen: spec.frameLen)
        buffers[key] = holder
        let payload = Unmanaged.passRetained(InputContext(engine: self, spec: spec, device: device, key: key, pid: 0)).toOpaque()
        holder.context = payload
        let cb: IOHIDReportCallback = { ctx, result, _, _, _, report, length in
            guard let ctx, result == kIOReturnSuccess, length >= 7 else { return }
            let payload = Unmanaged<InputContext>.fromOpaque(ctx).takeUnretainedValue()
            let bytes = Array(UnsafeBufferPointer(start: report, count: min(length, 20)))
            logitechHIDPP.pushFrame(key: payload.key, frame: bytes)
        }
        holder.callback = cb
        IOHIDDeviceRegisterInputReportCallback(device, holder.buffer, spec.frameLen, cb, payload)
    }

    /// 设备是否存在指定 usage 的顶层 collection(Windows UsagePage/Usage 语义对应物;
    /// PrimaryUsagePage 只是第一个 collection,复合接口的 vendor collection 会漏)
    private func hasUsageCollection(_ device: IOHIDDevice, page: Int, usage: Int) -> Bool {
        guard let elements = IOHIDDeviceGetProperty(device, "Elements" as CFString) as? [[String: Any]] else {
            return false
        }
        return elements.contains {
            ($0["UsagePage"] as? Int) == page && ($0["Usage"] as? Int) == usage
        }
    }

    private func matches(_ spec: VendorSpec, device: IOHIDDevice) -> Bool {
        let vid = IOHIDDeviceGetProperty(device, "VendorID" as CFString) as? Int ?? -1
        guard vid == spec.vendorID else { return false }
        if !spec.productIDs.isEmpty {
            let pid = IOHIDDeviceGetProperty(device, "ProductID" as CFString) as? Int ?? -1
            guard spec.productIDs.contains(pid) else { return false }
        }
        if spec.usagePage != 0 {
            guard hasUsageCollection(device, page: spec.usagePage, usage: spec.usage) else { return false }
        }
        if spec.inputLen != 0 {
            let len = IOHIDDeviceGetProperty(device, "MaxInputReportSize" as CFString) as? Int ?? -1
            guard len == spec.inputLen else { return false }
        }
        if spec.outputLen != 0 {
            let len = IOHIDDeviceGetProperty(device, "MaxOutputReportSize" as CFString) as? Int ?? -1
            guard len == spec.outputLen else { return false }
        }
        if spec.featureLen != 0 {
            let len = IOHIDDeviceGetProperty(device, "MaxFeatureReportSize" as CFString) as? Int ?? -1
            guard len == spec.featureLen else { return false }
        }
        if !spec.productNameContains.isEmpty {
            let name = IOHIDDeviceGetProperty(device, "Product" as CFString) as? String ?? ""
            guard name.lowercased().contains(spec.productNameContains.lowercased()) else { return false }
        }
        return true
    }

    private func installInputCallback(spec: VendorSpec, device: IOHIDDevice, key: String, pid: Int) {
        let holder = InputBufferHolder(frameLen: spec.frameLen)
        buffers[key] = holder
        let payload = Unmanaged.passRetained(InputContext(engine: self, spec: spec, device: device, key: key, pid: pid)).toOpaque()
        holder.context = payload

        let cb: IOHIDReportCallback = { ctx, result, _, _, _, report, length in
            guard let ctx, result == kIOReturnSuccess, length > 0 else { return }
            let payload = Unmanaged<InputContext>.fromOpaque(ctx).takeUnretainedValue()
            let bytes = Array(UnsafeBufferPointer(start: report, count: min(length, payload.spec.frameLen)))
            payload.engine.handleFrame(spec: payload.spec, device: payload.device, key: payload.key, pid: payload.pid, data: bytes)
        }
        holder.callback = cb
        IOHIDDeviceRegisterInputReportCallback(device, holder.buffer, spec.frameLen, cb, payload)
    }

    private final class InputContext {
        let engine: VendorEngine
        let spec: VendorSpec
        let device: IOHIDDevice
        let key: String
        let pid: Int
        init(engine: VendorEngine, spec: VendorSpec, device: IOHIDDevice, key: String, pid: Int) {
            self.engine = engine
            self.spec = spec
            self.device = device
            self.key = key
            self.pid = pid
        }
    }

    private final class InputBufferHolder {
        let buffer: UnsafeMutablePointer<UInt8>
        let capacity: Int
        var callback: IOHIDReportCallback?
        var context: UnsafeMutableRawPointer?
        init(frameLen: Int) {
            capacity = max(frameLen, 64)
            buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
            buffer.initialize(repeating: 0, count: capacity)
        }
        deinit {
            buffer.deallocate()
            context.flatMap { Unmanaged<InputContext>.fromOpaque($0).release() }
        }
    }

    private var buffers: [String: InputBufferHolder] = [:]
    private var retired: [InputBufferHolder] = []   // 上一次重扫替下来的缓冲区,下次重扫时释放

    /// input/feature 帧 → 校验 → 解析 → states(主线程;sleeping/unknown 由 lastUpdate 派生)
    private func isCurrentBinding(_ device: IOHIDDevice, key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return openedDevices[key] === device
    }

    private func handleFrame(spec: VendorSpec, device: IOHIDDevice, key: String, pid: Int, data: [UInt8]) {
        guard data.count >= max(spec.percentIndex + 1, 9) else { return }
        if spec.echoFilter, isEcho(spec, frame: data) { return }
        guard let pct = parsePercent(spec, frame: data) else { return }
        lock.lock()
        let catalog = catalogDevices
        lock.unlock()
        let charging = parseCharging(spec, frame: data, catalog: catalog)
        let model = spec.modelByPID[pid] ?? spec.model
        let receivedAt = Date()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.isCurrentBinding(device, key: key) else { return }
            self.states[key] = DeviceState(
                key: key, brand: spec.brand.uppercased(), name: model, percent: pct,
                charging: charging, lastUpdate: receivedAt,
                detail: spec.detail == "2.4G" ? "\(spec.brand.uppercased()) HID" : spec.detail,
                asleepOverride: false)
            self.onUpdate?()
        }
    }

    private func isEcho(_ spec: VendorSpec, frame: [UInt8]) -> Bool {
        guard spec.echoFilter, frame.count == spec.frameLen else { return false }
        // MCHOSE:回显帧 frame[4]==0 且校验通过
        return frame[4] == 0 && checksumOK(spec, frame: frame)
    }

    private func parsePercent(_ spec: VendorSpec, frame: [UInt8]) -> Int? {
        guard frame.count > spec.percentIndex else { return nil }
        let pct = Int(frame[spec.percentIndex])
        guard pct <= 100 else { return nil }
        if spec.checksumIndex >= 0, !checksumOK(spec, frame: frame) { return nil }
        return pct
    }

    private func checksumOK(_ spec: VendorSpec, frame: [UInt8]) -> Bool {
        guard spec.checksumIndex >= 0, frame.count > spec.checksumIndex else { return false }
        var sum: UInt8 = 0
        for i in 0..<spec.checksumIndex { sum = sum &+ frame[i] }
        return sum == frame[spec.checksumIndex]
    }

    #if DEBUG
    func runProtocolSelfCheck() {
        log("协议固定帧自检开始")
        var rapoo = [UInt8](repeating: 0, count: 19)
        rapoo[0] = 0x07
        rapoo[7] = 2
        rapoo[8] = 100
        precondition(parseRapooBatteryFrame(rapoo)?.percent == 100)
        precondition(parseRapooBatteryFrame(rapoo)?.charging == true)
        rapoo[8] = 101
        precondition(parseRapooBatteryFrame(rapoo) == nil)
        rapoo[8] = 0
        rapoo[0] = 0x06
        precondition(parseRapooBatteryFrame(rapoo) == nil)
        precondition(parseRapooBatteryFrame(Array(rapoo.prefix(18))) == nil)
        log("Rapoo 固定帧自检通过")
        logitechHIDPP.runProtocolSelfCheck()
        let mchose = vendorSpecs[0]
        var frame = [UInt8](repeating: 0, count: 20)
        frame[0] = 0x13
        frame[4] = 1
        frame[5] = 100
        frame[6] = 0x10
        frame[19] = frame[..<19].reduce(0, &+)
        precondition(parsePercent(mchose, frame: frame) == 100)
        precondition(!isEcho(mchose, frame: frame))
        precondition(parseCharging(mchose, frame: frame, catalog: []) == true)
        log("MCHOSE 正常帧通过")
        frame[5] = 101
        frame[19] = frame[..<19].reduce(0, &+)
        precondition(parsePercent(mchose, frame: frame) == nil)
        frame[5] = 0
        frame[19] = frame[..<19].reduce(0, &+)
        precondition(parsePercent(mchose, frame: frame) == 0)
        frame[19] = frame[19] &+ 1
        precondition(parsePercent(mchose, frame: frame) == nil)
        precondition(parsePercent(mchose, frame: Array(frame.prefix(5))) == nil)
        log("MCHOSE 边界与校验通过")
        frame[4] = 0
        frame[19] = frame[..<19].reduce(0, &+)
        precondition(isEcho(mchose, frame: frame))
        log("MCHOSE 回显过滤通过")

        let eweadn = vendorSpecs[1]
        for (sequence, checksum): (UInt8, UInt8) in [(0, 12), (243, 255), (244, 0), (255, 11)] {
            let query = buildFeatureQuery(sequence: sequence)
            precondition(query.count == 520 && query[0] == 9 && query[1] == checksum && query[5] == sequence)
        }
        var feature = buildFeatureQuery(sequence: 255)
        feature[8] = 100
        precondition(parsePercent(eweadn, frame: Array(feature.prefix(9))) == 100)
        feature[8] = 101
        precondition(parsePercent(eweadn, frame: Array(feature.prefix(9))) == nil)
        log("协议固定帧自检通过")
    }
    #endif

    private func parseCharging(_ spec: VendorSpec, frame: [UInt8], catalog: Set<IOHIDDevice>) -> Bool {
        switch spec.charging {
        case .none: return false
        case .byteEquals(let index, let value):
            return frame.count > index && frame[index] == value
        case .highNibbleEqualsOne(let index):
            return frame.count > index && (frame[index] >> 4) == 1
        case .usbAssumed(let d):
            // USB 直连接口共存 → 推定充电(官方 IsCharging:OemDrv 的 USB 连接检测)
            for dev in catalog {
                let pid = IOHIDDeviceGetProperty(dev, "ProductID" as CFString) as? Int ?? -1
                guard pid == d.productID else { continue }
                let up = IOHIDDeviceGetProperty(dev, "PrimaryUsagePage" as CFString) as? Int ?? -1
                guard up == d.usagePage else { continue }
                let u = IOHIDDeviceGetProperty(dev, "PrimaryUsage" as CFString) as? Int ?? -1
                guard u == d.usage else { continue }
                let fl = IOHIDDeviceGetProperty(dev, "MaxFeatureReportSize" as CFString) as? Int ?? -1
                guard fl == d.featureLen else { continue }
                let name = IOHIDDeviceGetProperty(dev, "Product" as CFString) as? String ?? ""
                if name.lowercased().contains(d.productNameContains.lowercased()) { return true }
            }
            return false
        }
    }

    /// 间隔 timer(15/30/90s)触发:对查询型设备发查询帧;feature 型同步读回
    /// 注意:不经 IOHIDManagerCopyDevices(scheduled 在别的 runloop,跨线程调用会死锁)——用已匹配设备表;
    /// 官方 RefreshCooldown 语义:查询过频会让接收器停答,10s 冷却强制隔离帧驱动路径
    /// - Parameter force: 跳过冷却(设备刚接入时的连查);上一轮未结束时仍不叠加——请求交错会互相干扰
    func pollQueryDevices(force: Bool = false) {
        queryLock.lock()
        if polling || (!force && Date().timeIntervalSince(lastQueryAt) < 10) {
            queryLock.unlock()
            return
        }
        polling = true
        lastQueryAt = Date()
        queryLock.unlock()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            defer {
                self.queryLock.lock(); self.polling = false; self.queryLock.unlock()
            }
            self.lock.lock()
            let matched = openedDevices.map { ($0.key, $0.value) }
            self.lock.unlock()
            // 通用查询型设备的休眠判定:记下本轮发出过查询的设备与起始时间,应答窗口结束后,
            // 没有产生新读数的按官方语义标记休眠(此前只有罗技分支这样做,其它厂商一旦上报过就永不休眠)
            var queried: [(key: String, device: IOHIDDevice)] = []
            let pollStarted = Date()
            for (key, dev) in matched {
                // key 形如 "vendor-<Brand>-<pid>-<identity>",按 brand 找回 spec
                guard let spec = vendorSpecs.first(where: { key.contains("vendor-\($0.brand)-") }) else { continue }
                let pid = IOHIDDeviceGetProperty(dev, "ProductID" as CFString) as? Int ?? 0
                switch spec.transport {
                case .outputQuery:
                    var query = spec.queryFrame ?? []
                    guard !query.isEmpty, spec.checksumIndex >= 0, spec.checksumIndex < query.count else { continue }
                    var sum: UInt8 = 0
                    for i in 0..<spec.checksumIndex { sum = sum &+ query[i] }
                    query[spec.checksumIndex] = sum
                    var out = query
                    _ = IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, CFIndex(query[0]), &out, out.count)
                    queried.append((key, dev))   // 响应经 input 回调异步返回(官方 ≤450ms)
                case .featureQuery:
                    self.runFeatureQuery(spec: spec, device: dev, key: key, pid: pid)
                    queried.append((key, dev))
                    case .passive:
                        if spec.protocolKind == .logitechHIDPP {
                            guard let device = logitechHIDPP.device(forKey: key) else { continue }
                            let r = logitechHIDPP.poll(device: device, key: key)
                            let model = r?.deviceName ?? (spec.modelByPID[pid] ?? spec.model)
                            let receivedAt = Date()
                            DispatchQueue.main.async { [weak self] in
                                guard let self else { return }
                                guard self.isCurrentBinding(dev, key: key) else { return }
                                if let r {
                                    let wasLive = self.states[key]?.asleepOverride == false
                                    self.states[key] = DeviceState(
                                        key: key, brand: "LOGITECH", name: model, percent: r.percent,
                                        charging: r.charging, lastUpdate: receivedAt,
                                        detail: "HID++ 2.0", asleepOverride: false)
                                    if !wasLive {   // 仅在"上线"时记日志,避免每轮刷屏
                                        log("Logitech 上线: %@ %d%% %@", model, r.percent, r.charging ? "充电中" : "放电")
                                    }
                                } else if var st = self.states[key], st.asleepOverride != true {
                                    st.asleepOverride = true   // 官方:查询不应答 = 休眠,保留最后读数
                                    self.states[key] = st
                                    if st.lastUpdate != nil {
                                        log("Logitech 无应答 → 休眠(保留最后读数)")
                                    }
                                }
                                self.onUpdate?()
                            }
                        }
                    }
            }

            if !queried.isEmpty {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        for (key, device) in queried {
                            guard self.isCurrentBinding(device, key: key) else { continue }
                            guard var st = self.states[key] else { continue }   // 从未上报过:不标休眠
                            let answered = (st.lastUpdate ?? .distantPast) >= pollStarted
                            if st.asleepOverride == !answered { continue }
                            st.asleepOverride = !answered
                            self.states[key] = st
                            #if DEBUG
                            precondition(st.sleeping == !answered)
                            #endif
                            if !answered { log("通用设备无应答 → 休眠(保留最后读数): %@", key) }
                        }
                        self.onUpdate?()
                    }
                }
            }
        }
    }

    /// EWEADN 官方时序:SetFeature → Sleep(100) → GetFeature → 校验 → byte8 电量
    private func runFeatureQuery(spec: VendorSpec, device: IOHIDDevice, key: String, pid: Int) {
        let seq = nextSequence()
        var q = buildFeatureQuery(sequence: seq)
        let setOK = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, CFIndex(q[0]), &q, q.count)
        guard setOK == kIOReturnSuccess else { return }
        usleep(100_000)   // 官方 Sleep(100)
        var reply = q
        var len = q.count
        let getOK = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, CFIndex(reply[0]), &reply, &len)
        guard getOK == kIOReturnSuccess, len >= 9 else { return }
        // 官方校验:reply[0]==9 reply[2]==9 reply[3]==1 reply[4]==1 reply[5]==seq reply[6]==1 reply[7]==0 reply[8]<=100
        guard reply[0] == 9, reply[2] == 9, reply[3] == 1, reply[4] == 1,
              reply[5] == seq, reply[6] == 1, reply[7] == 0, reply[8] <= 100 else { return }
        handleFrame(spec: spec, device: device, key: key, pid: pid, data: Array(reply[0..<9]))
    }
}
