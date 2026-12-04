// Providers.swift — 多厂商电量协议引擎(规格移植自 Voltide src/Providers/*.cs)
//
// 架构:全量枚举 HID → 按 VendorSpec 匹配 → 打开并注册 input 回调。
//   被动型(.passive):帧到达即解析(雷柏同款模式)
//   查询型(.outputQuery / .featureQuery):间隔 timer 发查询帧,响应帧经 input 回调解析
// 已移植(协议逐行确认):MCHOSE 键盘(0x258A)、前行者 A5 Pro(0x258A:0x0138)、罗技 HID++ 2.0(见 LogitechHIDPP)。
// 其余厂商(Vxe/达尔优/雷蛇/DualSense 等)骨架规格已提取,spec 待逐家补全。
// 除雷柏与罗技外均无对应硬件,按官方 Windows 版行为移植、未经真机验证。

import AppKit
import IOKit
import IOKit.hid

/// 查询应答 → 应写入的 asleepOverride(官方语义:应答=在线 false;无应答=休眠 true)
func asleepTarget(current: Bool?, answered: Bool) -> Bool { !answered }

/// 审查 P1 自检:赋值必须等于目标值,两种转换都断言
func asleepTargetSelfCheck() -> Bool {
    let cases: [(current: Bool?, answered: Bool, expect: Bool)] = [
        (nil,          true,  false), (nil,          false, true),
        (false,        true,  false), (false,        false, true),
        (true,         true,  false), (true,         false, true),
    ]
    return cases.allSatisfy { asleepTarget(current: $0.current, answered: $0.answered) == $0.expect }
}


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

    /// 只按报告长度等形状匹配(任意 PID、任意 usage):排在有明确规格的条目之后
    var isShapeOnly: Bool { productIDs.isEmpty && usagePage == 0 }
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
    // 罗技 LIGHTSPEED / Logi Bolt / Unifying 接收器(官方 LogitechProvider,HID++ 2.0)。按接口形状匹配:
    // 含 vendor collection(0xFF00 / 2)且输入输出报告都是 20 字节。型号名不按接收器 PID 推断——
    // 上游把 0xC548 固定映射成 M750M,但 Bolt 接收器上可以接任何设备(实测是 MX Keys Mini 等),
    // VoltLite 一律从设备自报的 feature 0x0005 读取
    VendorSpec(brand: "Logitech",
        model: "HID++ 2.0",
        modelByPID: [:],
        kind: "Mouse",
        vendorID: 0x046D, productIDs: [], productNameContains: "",
        usagePage: 0xFF00, usage: 0x0002, featureLen: 0, inputLen: 20, outputLen: 20,
        transport: .passive, protocolKind: .logitechHIDPP, frameLen: 20,
        queryFrame: nil, checksumIndex: -1, echoFilter: false, percentIndex: 4,
        charging: .byteEquals(index: 5, value: 0x01), detail: "HID++ 2.0", pollRetry: 0),
]

/// 匹配顺序:有明确 PID 或 usage 的规格在前,纯形状匹配在后——否则 MCHOSE 的"任意 0x258A + 20/20"
/// 会抢先认领同 VID 的前行者。组内保持原顺序
let vendorSpecsInMatchOrder: [VendorSpec] = vendorSpecs.enumerated()
    .sorted { lhs, rhs in
        if lhs.element.isShapeOnly != rhs.element.isShapeOnly { return !lhs.element.isShapeOnly }
        return lhs.offset < rhs.offset
    }
    .map(\.element)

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
//
// 同一个接收器可配对多台设备(Logi Bolt 到 6 个槽位),按槽位区分:状态键 = "<接收器键>-slot<槽位>"。

final class LogitechHIDPP {
    static let shared = LogitechHIDPP()

    final class FrameQueue {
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
        /// 接收器短报告错误帧 10 <dev> 8F …:该槽位没有在线设备(实测空槽 ~1ms 即回,无需等满唤醒时限)
        func popReceiverError(dev: UInt8) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard let idx = frames.firstIndex(where: {
                $0.count >= 5 && $0[0] == 0x10 && $0[1] == dev && $0[2] == 0x8F
            }) else { return false }
            frames.remove(at: idx)
            return true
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
        // 重发后的重复应答:第一份被取走后,drain 应把第二份清掉,免得被下一项 GetFeature 误认
        q.push([0x11, 5, 0, 0x0E, 0, 0, 0])
        q.push([0x11, 5, 0, 0x0E, 0, 0, 0])
        precondition(q.popMatching(dev: 5, feat: 0, funcByte: 0x0E) != nil)
        drainReplies(q, dev: 5, funcByte: 0x0E)
        precondition(q.popMatching(dev: 5, feat: 0, funcByte: 0x0E) == nil)
        // 占位卡片用的槽位名表:只认 "<接收器键>-s<槽位>",前缀相近的其它接收器不能混进来
        let savedNames = nameCache
        nameCache = ["r-s4": "A", "r-s5": "B", "r2-s4": "C"]
        precondition(cachedSlotNames(forKey: "r") == [4: "A", 5: "B"])
        nameCache = savedNames
        log("Logitech HID++ 队列自检通过")
    }
    #endif

    private var queues: [String: FrameQueue] = [:]
    private var devices: [String: IOHIDDevice] = [:]
    private var nameCache: [String: String] = [:]           // "<接收器键>-s<槽位>" → 设备名(不变,只读一次)
    private let lock = NSLock()
    private let swId: UInt8 = 0x0E                                // G HUB 用 0x0D,错开
    // 官方 WakeDeadline=1100 是为鼠标调校的。MX Keys Mini 经 Logi Bolt 实测:ping 确能唤醒,
    // 但应答约需 1~1.5s(多数在 1.1s 以上)——用 1100 会形成"每次都唤醒、每次都超时,应答迟到后被
    // flush 丢弃"的循环。2500 是留了余量的取值。
    private let wakeDeadlineMs = 2500
    private let maxScanIndex: UInt8 = 6                           // Logi Bolt 槽位到 6(实测键盘在 5、鼠标在 4)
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
    /// 某个接收器消失(重扫时发现它已不在,或换成了别的设备对象):丢弃其句柄。
    /// 设备名 / 帧队列保留:帧队列若清掉,正在进行的那轮轮询会因等不到回复而被误判为休眠(实测),
    /// 队列每轮开头都会 flush,陈旧帧不会累积。
    func unbind(key: String) {
        lock.lock()
        devices[key] = nil
        lock.unlock()
    }
    func device(forKey key: String) -> IOHIDDevice? {
        lock.lock(); defer { lock.unlock() }
        return devices[key]
    }
    func cachedName(forKey cacheKey: String, slot: UInt8) -> String? {
        lock.lock(); defer { lock.unlock() }
        return nameCache["\(cacheKey)-s\(slot)"]
    }
    /// 该接收器上读到过设备名的槽位 → 设备名。供 UI 层创建占位卡片:接收器重插后配对槽位通常不变,
    /// 读数要到之前先按这些槽位出卡
    func cachedSlotNames(forKey cacheKey: String) -> [UInt8: String] {
        lock.lock(); defer { lock.unlock() }
        let prefix = "\(cacheKey)-s"
        var out: [UInt8: String] = [:]
        for (k, name) in nameCache where k.hasPrefix(prefix) {
            if let slot = UInt8(k.dropFirst(prefix.count)) { out[slot] = name }
        }
        return out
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
        if r != kIOReturnSuccess { NSLog("[VoltLite] SetReport 失败: 0x%08x", r) }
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

    /// 单槽 ping(FuncRootPing):唤醒休眠设备。true = 设备应答;false = 槽位无设备(接收器即时回错误帧)或超时
    private func ping(device: IOHIDDevice, q: FrameQueue, dev: UInt8, deadlineMs: Int) -> Bool {
        var req = newRequest(dev: dev, featureIndex: 0x00, function: 0x01)
        guard write(device, &req) else { return false }
        let until = Date().addingTimeInterval(Double(deadlineMs) / 1000)
        while Date() < until {
            if q.popMatching(dev: dev, feat: 0x00, funcByte: req[3]) != nil { return true }
            if q.popReceiverError(dev: dev) { return false }   // 槽位无设备:立即跳过,不占预算
            usleep(5_000)
        }
        return false
    }

    /// 官方 GetFeature:多次尝试;index 0 = 无此 feature(事实而非休眠)。
    /// deadlines:设备刚应答过 ping、处于唤醒状态,用官方流程的 [350, 500]
    private func getFeature(device: IOHIDDevice, q: FrameQueue, dev: UInt8, feature: UInt16,
                            deadlines: [Int]) -> (index: UInt8, responded: Bool) {
        for (attempt, deadline) in deadlines.enumerated() {
            var req = newRequest(dev: dev, featureIndex: 0x00, function: 0x00)   // FuncRootGetFeature
            req[4] = UInt8((feature >> 8) & 0xFF)
            req[5] = UInt8(feature & 0xFF)
            guard write(device, &req) else { usleep(120_000); continue }
            if let resp = waitFor(q, dev: dev, feat: 0x00, funcByte: req[3], deadlineMs: deadline) {
                if attempt > 0 { drainReplies(q, dev: dev, funcByte: req[3]) }
                return (resp[4], true)
            }
            if attempt < deadlines.count - 1 { usleep(250_000) }
        }
        return (0, false)
    }

    /// 重发后两份应答都会到,而应答帧不带所查的 feature:再多等一小会儿把重复帧清掉,免得被下一项 GetFeature 误认
    private func drainReplies(_ q: FrameQueue, dev: UInt8, funcByte: UInt8) {
        usleep(30_000)
        while q.popMatching(dev: dev, feat: 0x00, funcByte: funcByte) != nil {}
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

    /// 单槽完整轮询。nil = 该槽位无应答(设备休眠)
    /// - 0x1000 BATTERY_LEVEL_STATUS(function 0 = level%)优先;回退 0x1004(function 1 = level%;
    ///   function 0 是恒定电压帧,官方永不请求)
    /// - 0x0005 DeviceTypeAndName 读真名(MX Keys Mini → "MX Keys Mini for Business")。每轮都读(设备醒着时
    ///   每步约 15ms);某轮没读到时调用方回退用 nameCache
    func pollSlot(device: IOHIDDevice, q: FrameQueue, dev: UInt8) -> (percent: Int, charging: Bool, deviceName: String?)? {
        let r1000 = getFeature(device: device, q: q, dev: dev, feature: 0x1000, deadlines: [350, 500])
        guard r1000.responded else { return nil }

        var feat = r1000.index
        var batFunc: UInt8 = 0x00
        if feat == 0 {
            let r1004 = getFeature(device: device, q: q, dev: dev, feature: 0x1004, deadlines: [350, 500])
            guard r1004.responded, r1004.index != 0 else { return nil }   // 或"该设备不上报电量"
            feat = r1004.index
            batFunc = 0x01
        }

        guard let bat = call(device: device, q: q, dev: dev, featureIndex: feat, function: batFunc) else { return nil }
        guard bat[3] != 0xFF else { return nil }   // HID++ 错误码
        let level = Int(bat[4])
        guard level <= 100 else { return nil }     // 官方:不把电压高字节钳成百分比
        // 充电位(官方 LogitechProvider):bit0 对 0x1000(bit0 充电)与 0x1004(enum 1=充电)均正确,
        // 且不会把电池供电的 G304(bit1 置位)误判为充电。OpenLogi 同义:bit7 清零即放电
        // (MX Keys Mini 实测 byte5=0x08 → 放电)。
        let charging = (bat[5] & 0x01) != 0

        // 0x0005 设备名(func 0 = 长度;func 1(index)= 名字块,每块至多 16 字节)
        var deviceName: String?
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
            if !chars.isEmpty { deviceName = chars }
        }
        return (level, charging, deviceName)
    }

    struct MultiSlotResult {
        var readings: [UInt8: (percent: Int, charging: Bool, deviceName: String?)]
        var answered: Set<UInt8>      // 本轮成功读到读数的槽位
        var knownSlots: Set<UInt8>    // 本轮实际查询过的槽位(含未应答的);预算耗尽时其后的槽位不在其中,不参与休眠判定
    }

    /// 多槽轮询:对槽位 1...maxScanIndex 逐个"ping 唤醒 → 应答后立刻读取电量与名字"。
    ///
    /// 每轮都 ping,不按缓存跳过。实测(Logi Bolt + MX Keys Mini / MX Anywhere 3S):设备空闲约 1 秒即进入休眠,
    /// 之后任何请求都要 0.6~1.3 秒才应答,应答后约 1 秒内没有后续请求又会睡回去;保持连续对话则每步约 15ms。
    /// 若跳过 ping、直接用 GetFeature 的短窗口 [350, 500] 读休眠设备:多半等不到而重发,两份重复应答先后到达
    /// (应答帧不带所查的 feature),下一项 GetFeature 把旧应答当成自己的结果 → 读错索引 → 整槽被判休眠。
    /// 先 ping 给足 wakeDeadline 再紧接对话即可稳定读到;空槽接收器约 1ms 回错误帧,全扫不占预算。
    func pollAllSlots(device: IOHIDDevice, key: String) -> MultiSlotResult {
        let q = queue(for: key)
        let t0 = Date()
        // 上一轮超时后才到的 ping 应答:本轮每个槽位都会重新 ping,丢弃即可(只留诊断记录)
        while let dev = q.popPingReply() { log("回收到迟到的 ping 应答:槽位 %d", dev) }
        q.flush()

        var readings: [UInt8: (percent: Int, charging: Bool, deviceName: String?)] = [:]
        var answered = Set<UInt8>()
        var asked = Set<UInt8>()
        let budget = Date().addingTimeInterval(Double(scanBudgetMs) / 1000)
        for dev: UInt8 in 1...maxScanIndex {
            let remainMs = Int(budget.timeIntervalSinceNow * 1000) - 150
            if remainMs <= 0 {
                log("槽位扫描预算用尽:槽位 %d 及之后本轮未查", dev)
                break
            }
            asked.insert(dev)
            let pingAt = Date()
            let awake = ping(device: device, q: q, dev: dev, deadlineMs: min(wakeDeadlineMs, remainMs))
            log("槽位 %d:ping %@(%dms)", dev, awake ? "应答" : "无应答", Int(Date().timeIntervalSince(pingAt) * 1000))
            guard awake else { continue }
            if let r = pollSlot(device: device, q: q, dev: dev) {
                readings[dev] = r
                answered.insert(dev)
                lock.lock()
                if let n = r.deviceName { nameCache["\(key)-s\(dev)"] = n }
                lock.unlock()
            } else {
                log("槽位 %d:已应答 ping 但读取失败", dev)
            }
        }
        diag("成功 \(answered.count) 槽 \(answered.sorted().map { "s\($0):\(readings[$0]?.percent ?? -1)%" }.joined(separator: " "))", t0)
        return MultiSlotResult(readings: readings, answered: answered, knownSlots: asked)
    }

    private func diag(_ what: String, _ t0: Date) {   // TODO: remove
        NSLog("[VoltLite] poll 结果: %@  用时 %dms", what, Int(Date().timeIntervalSince(t0) * 1000))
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
    private var generation = 0
    /// 当前绑定代次(重扫即递增)
    func currentGeneration() -> Int { lock.lock(); defer { lock.unlock() }; return generation }
    /// 键是否仍属于当前绑定集合(槽位键以 "<接收器键>-" 开头)
    func isBound(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return boundKeys.contains { key == $0 || key.hasPrefix($0 + "-") }
    }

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
            for spec in vendorSpecsInMatchOrder {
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

        // 官方 DeviceManager 语义:枚举里已不存在的设备,卡片随之消失(重插/拔出)。
        // 罗技接收器按槽位出卡(状态键 = "<接收器键>-slot<N>"):接收器仍在,其槽位卡片就保留。
        // 新绑定的接收器先给读到过设备名的槽位出占位卡片(-- / 未连接),读到电量后原位填充
        lock.lock()
        let live = Set(openedDevices.keys)
        let logiKeys = live.filter { $0.hasPrefix("vendor-Logitech-") }
        let changed = live != boundKeys || bindingsChanged
        boundKeys = live
        lock.unlock()

        // 绑定代次:轮询的延迟写入前必须核对设备仍在绑定集合中,否则拔出瞬间
        // "删除卡片(重扫派发)"可能晚于"在途轮询的状态写入",已删除的卡片会被重新加入(审查 #4)
        lock.lock()
        generation += 1
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            log("重扫收尾:绑定 %d 个,其中罗技接收器 %d 个", live.count, logiKeys.count)
            var kept = self.states.filter { st in
                live.contains(st.key) || logiKeys.contains { st.key.hasPrefix($0 + "-slot") }
            }
            var added = false
            for key in logiKeys {
                for (slot, name) in logitechHIDPP.cachedSlotNames(forKey: key) {
                    let slotKey = "\(key)-slot\(slot)"
                    guard kept[slotKey] == nil else { continue }
                    kept[slotKey] = DeviceState(key: slotKey, brand: "LOGITECH", name: name, percent: nil,
                                                charging: false, lastUpdate: nil, detail: "HID++ 2.0")
                    log("罗技占位卡片:槽位 %d %@", slot, name)
                    added = true
                }
            }
            if kept.count != self.states.count || added {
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
            guard let self, isBound(key) else { return }   // 设备已重扫移除:丢弃在途写入(审查 #4)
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
        // 匹配顺序:纯形状匹配的 MCHOSE 必须排在有明确 PID / usage 的规格之后
        precondition(vendorSpecsInMatchOrder.count == vendorSpecs.count
                     && vendorSpecsInMatchOrder.last?.brand == "MCHOSE")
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
                            let slotResults = logitechHIDPP.pollAllSlots(device: device, key: key)
                            let boundGeneration = currentGeneration()
                            DispatchQueue.main.async { [weak self] in
                                guard let self else { return }
                                guard boundGeneration == currentGeneration() else { return }   // 设备已重扫:丢弃在途写入(审查 #4)
                                for (slot, r) in slotResults.readings {
                                    let slotKey = "\(key)-slot\(slot)"
                                    let model = r.deviceName ?? logitechHIDPP.cachedName(forKey: key, slot: slot)
                                        ?? "槽位 \(slot)"
                                    let wasLive = self.states[slotKey]?.asleepOverride == false
                                    self.states[slotKey] = DeviceState(
                                        key: slotKey, brand: "LOGITECH", name: model, percent: r.percent,
                                        charging: r.charging, lastUpdate: Date(),
                                        detail: "HID++ 2.0", asleepOverride: false)
                                    if !wasLive {   // 仅在"上线"时记日志,避免每轮刷屏
                                        log("Logitech 上线: %@ %d%% %@", model, r.percent, r.charging ? "充电中" : "放电")
                                    }
                                }
                                // 本轮无应答的已查询槽位:休眠(官方语义,保留最后读数)。
                                // 从未上报的占位卡片保持"未连接",不标休眠
                                for slot in slotResults.knownSlots.subtracting(slotResults.answered) {
                                    let slotKey = "\(key)-slot\(slot)"
                                    if var st = self.states[slotKey], st.lastUpdate != nil, st.asleepOverride != true {
                                        st.asleepOverride = true
                                        self.states[slotKey] = st
                                        log("Logitech 槽位 %d 无应答 → 休眠(保留最后读数)", slot)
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
                            // 目标值 = !answered(应答→在线;无应答→休眠)。审查 P1:此前赋值误用 answered,
                            // 无应答时会写回 false(在线)——跳过与赋值必须使用同一个目标值
                            let target = asleepTarget(current: st.asleepOverride, answered: answered)
                            if st.asleepOverride == target { continue }
                            st.asleepOverride = target
                            self.states[key] = st
                            if target { log("通用设备无应答 → 休眠(保留最后读数): %@", key) }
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
