// voltlite.swift — Voltide 的 macOS 移植版:雷柏无线外设电量菜单栏工具
//
// 协议(本机实测):雷柏 2.4G dongle 家族(VID 0x24AE),if=1 复合接口,
// 0x07 开头 19 字节帧,约 3 秒/帧:byte7=供电状态(1 放电/2-3 充电),byte8=电量%。
// 已知 PID:1414=VT9, 1411=VT3S, 1417=VT9 Pro, 1215=VT3 Pro, 1244=VT3 Pro Max,
// 3102=VT3 Max Gen-2, 3103=VT9 Pro Mini, 1464/4664=24AE 接收器(Voltide PR #63)。
// 工程要点:hidapi 打不开复合接口 → 直用 IOKit;HID 监听须独立线程(主 runloop
// 不派发 report,实测);UI 用 NSStatusItem(MenuBarExtra label 不随状态刷新,实测)。
// 形态对齐 Voltide:左键悬浮面板(卡片+液面闪电波动动画+三档配色+休眠变暗)、
// 右键菜单(设备列表/开机自启/退出)、首启面板打开一次、>3 台卡片横向滚动。

import AppKit
import ServiceManagement
import IOKit
import IOKit.hid
import SwiftUI

let SLEEP_TIMEOUT: TimeInterval = 30   // 无帧超过此值视为休眠(变暗)

/// 演示模式:`--demo`(三台)/ `--demo=4`(四台,分页)/ `--demo=states`(各种状态);nil = 正常模式
let demoScenario: String? = {
    for arg in CommandLine.arguments {
        if arg == "--demo" { return "3" }
        if arg.hasPrefix("--demo=") { return String(arg.dropFirst("--demo=".count)) }
    }
    return nil
}()

func friendlyName(pid: Int) -> String {
    switch pid {
    case 0x1414: return "VT9"
    case 0x4614: return "VT9 有线"   // 本体直连(实测:同款 0x07 帧协议)
    case 0x1411: return "VT3S"
    case 0x1417: return "VT9 Pro"
    case 0x1215: return "VT3 Pro"
    case 0x1244: return "VT3 Pro Max"
    case 0x3102: return "VT3 Max Gen-2"
    case 0x3103: return "VT9 Pro Mini"
    case 0x1464, 0x4664: return "Rapoo 接收器"
    default: return String(format: "Rapoo (0x%04X)", pid)
    }
}

func parseRapooBatteryFrame(_ bytes: [UInt8]) -> (percent: Int, charging: Bool)? {
    guard bytes.count >= 19, bytes[0] == 0x07, bytes[8] <= 100 else { return nil }
    return (Int(bytes[8]), (2...3).contains(Int(bytes[7])))
}

// MARK: - 数据

struct DeviceState {
    var key: String
    var brand: String     // LOGITECH / RAPOO / MCHOSE …(卡片品牌行,大写)
    var name: String      // 型号
    var percent: Int?
    var charging = false
    var lastUpdate: Date?
    var detail: String = "RAPOO HID"   // 协议行(官方 Detail:HID++ 2.0 / 2.4G …)
    var asleepOverride: Bool? = nil    // 查询型设备:本次查询是否应答(nil = 被动型,按时间判定)

    var sleeping: Bool {
        if let asleepOverride { return asleepOverride }   // 官方语义:查询不应答 = 休眠
        return lastUpdate != nil && Date().timeIntervalSince(lastUpdate!) > SLEEP_TIMEOUT
    }
    var unknown: Bool { lastUpdate == nil }   // 从未上报 → "--"
}

final class BatteryMonitor: NSObject {
    private(set) var states: [String: DeviceState] = [:]   // 仅主线程访问
    var onUpdate: (() -> Void)?
    /// 没有"输入监控"授权(仅主线程访问)。临时签名每次重新构建,旧的授权记录就不再匹配
    private(set) var permissionDenied = false

    private var managerCallback: IOHIDReportCallback?
    private var loggedKeys: Set<String> = []
    private var restartRequested = false   // 主线程写、hid 线程读并清零 → 由 restartLock 保护
    private let restartLock = NSLock()
    // 设备移除(dongle 拔出):官方 DeviceManager 行为——卡片随之消失
    private let removalCallback: IOHIDDeviceCallback = { ctx, _, _, device in
        guard let ctx else { return }
        let me = Unmanaged<BatteryMonitor>.fromOpaque(ctx).takeUnretainedValue()
        let key = hidStateKey(device, prefix: "pid")
        DispatchQueue.main.async {
            me.states.removeValue(forKey: key)
            me.onUpdate?()
            log("设备移除: %@", key)
        }
    }

    /// 重新扫描:重建 HID 管理器(dongle 重插后使用)
    func requestRestart() {
        restartLock.lock(); restartRequested = true; restartLock.unlock()
    }
    /// 取走重扫请求(读并清零),与 requestRestart 互斥
    private func takeRestartRequest() -> Bool {
        restartLock.lock(); defer { restartLock.unlock() }
        let requested = restartRequested
        restartRequested = false
        return requested
    }

    func start() {
        // 独立线程跑 IOKit 监听:主 runloop 不派发 HID report(实测)
        let thread = Thread { [self] in
            let mode = "kCFRunLoopDefaultMode" as CFString

            func buildManager() -> IOHIDManager {
                let mgr = IOHIDManagerCreate(kCFAllocatorDefault, 0)
                let match = [kIOHIDVendorIDKey: 0x24AE] as CFDictionary   // VID 级匹配,支持多 dongle
                IOHIDManagerSetDeviceMatching(mgr, match)
                IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetCurrent(), mode)
                let openResult = IOHIDManagerOpen(mgr, 0)
                log("manager open=0x%08x (hid thread)", openResult)
                // 雷柏接口属于键盘类 collection,没有"输入监控"授权时读不到帧——表现为 VT9 卡悄悄不出现,要把原因亮出来
                let denied = openResult == kIOReturnNotPermitted
                DispatchQueue.main.async { self.permissionDenied = denied; self.onUpdate?() }
                return mgr
            }

            let ctx = Unmanaged.passUnretained(self).toOpaque()
            var mgr = buildManager()
            let cb: IOHIDReportCallback = { ctx, result, sender, _, _, report, length in
                guard let ctx, let sender, result == kIOReturnSuccess, length >= 19 else { return }
                let bytes = Array(UnsafeBufferPointer(start: report, count: length))
                guard let battery = parseRapooBatteryFrame(bytes) else { return }
                let me = Unmanaged<BatteryMonitor>.fromOpaque(ctx).takeUnretainedValue()
                let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
                let pid = IOHIDDeviceGetProperty(device, "ProductID" as CFString) as? Int ?? 0
                let key = hidStateKey(device, prefix: "pid")
                let name = friendlyName(pid: pid)
                let receivedAt = Date()
                DispatchQueue.main.async {
                    let state = DeviceState(key: key, brand: "RAPOO", name: name, percent: battery.percent, charging: battery.charging, lastUpdate: receivedAt)
                    me.states[key] = state
                    if me.loggedKeys.insert(key).inserted {
                        log("首帧解析成功: %@ (%@) %d%%", name, key, battery.percent)
                    }
                    me.onUpdate?()
                }
            }
            self.managerCallback = cb
            IOHIDManagerRegisterInputReportCallback(mgr, cb, ctx)
            IOHIDManagerRegisterDeviceRemovalCallback(mgr, removalCallback, ctx)
            log("回调已注册,监听线程运行中")
            while true {
                if takeRestartRequest() {
                    log("雷柏 HID manager 开始重扫")
                    IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetCurrent(), mode)
                    IOHIDManagerClose(mgr, 0)
                    mgr = buildManager()
                    IOHIDManagerRegisterInputReportCallback(mgr, cb, ctx)
                    IOHIDManagerRegisterDeviceRemovalCallback(mgr, removalCallback, ctx)
                    log("重新扫描完成")
                }
                RunLoop.current.run(until: Date().addingTimeInterval(1))
            }
        }
        thread.name = "voltlite-hid"
        thread.start()
    }
}

// MARK: - 面板模型(桥接命令式 monitor 与声明式 SwiftUI)

struct CardItem: Identifiable {
    let id: String
    let brand: String          // 卡片品牌行(LOGITECH / RAPOO …)
    let name: String
    let percent: Int?
    let charging: Bool
    let sleeping: Bool
    let unknown: Bool
    let statusText: String     // 电池放电中 / 电池充电中 / 设备休眠中 / 未连接
    let timeText: String       // 最后读数时间 HH:mm
    let detail: String         // 协议行(RAPOO HID / HID++ 2.0 / 2.4G …)
    let appearedAt: Date       // Refill/Fade 动画时间锚(首次出现或从休眠回归)
}

final class PanelModel: ObservableObject {
    @Published var items: [CardItem] = []
    @Published var carouselTarget: Int = 0     // >3 台自动轮播窗口(官方 CarouselMs 9000)
    @Published var currentPage = 0            // 当前滚动位置(首张可见卡片的下标),驱动分页点
    @Published var tappedPage: Int?           // 点击分页点 → 跳转请求
    @Published var refreshInterval: Int        // 官方刷新间隔选择器 15/30/90(默认 90)
    var onIntervalChanged: ((Int) -> Void)?

    init() {
        let saved = UserDefaults.standard.integer(forKey: "refreshInterval")
        refreshInterval = [15, 30, 90].contains(saved) ? saved : 90
        if saved != 0 && ![15, 30, 90].contains(saved) { log("无效刷新间隔 %d,恢复为 90s", saved) }
    }
}

// MARK: - 液面闪电(SwiftUI,对齐 Voltide 视觉:巨型斜闪电、渐变液面、弧形波动)

// MARK: - 官方几何(220×300 设计单位,逐点取自 Voltide CardRenderer.cs)

/// Illustrator 导出的闪电路径,verbatim
struct BoltShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let sx = rect.width / 220
        let sy = rect.height / 300
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        p.move(to: pt(109.22, 300))
        p.addLine(to: pt(220, 170.49))
        p.addLine(to: pt(220, 106.09))
        p.addLine(to: pt(197.31, 106.09))
        p.addLine(to: pt(220, 70.25))
        p.addLine(to: pt(220, 30))
        p.addCurve(to: pt(190, 0), control1: pt(220, 13.43), control2: pt(206.57, 0))
        p.addLine(to: pt(166.45, 0))
        p.addLine(to: pt(85.32, 161.97))
        p.addCurve(to: pt(90.58, 170.48), control1: pt(83.36, 165.88), control2: pt(86.20, 170.48))
        p.addLine(to: pt(144.87, 170.48))
        p.addLine(to: pt(90.43, 300))
        p.addLine(to: pt(109.24, 300))
        p.closeSubpath()
        return p
    }
}

/// Illustrator 网格 hairline(#1e1e1e,0.75 宽):x=22.01 竖线 + 6 条横线
struct GridHairlines: View {
    var body: some View {
        Canvas { ctx, size in
            var path = Path()
            path.move(to: CGPoint(x: 22.01, y: 0))
            path.addLine(to: CGPoint(x: 22.01, y: size.height))
            for y in [21.91, 49.8, 60.82, 97.44, 225.35, 250.61] {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
            ctx.stroke(path, with: .color(Color(red: 0.12, green: 0.12, blue: 0.12)), lineWidth: 0.75)
        }
        .allowsHitTesting(false)
    }
}

// 官方三档 ramp:主色(百分比文字)= ramp[0];液面渐变 0/0.5/1 三停,顶亮底深
func rampTop(percent: Int) -> Color {
    switch percent {
    case 50...: return Color(red: 0x74/255, green: 0xdd/255, blue: 0x7c/255)   // #74dd7c
    case 20..<50: return Color(red: 0xfb/255, green: 0xd5/255, blue: 0x84/255) // #fbd584
    default: return Color(red: 0xfc/255, green: 0x86/255, blue: 0x84/255)      // #fc8684
    }
}

func rampDeep(percent: Int) -> Color {
    switch percent {
    case 50...: return Color(red: 0x00/255, green: 0x89/255, blue: 0x52/255)   // #008952
    case 20..<50: return Color(red: 0xb1/255, green: 0x84/255, blue: 0x1d/255) // #b1841d
    default: return Color(red: 0x89/255, green: 0x27/255, blue: 0x00/255)      // #892700
    }
}

let MutedGray = Color(red: 0x87/255, green: 0x87/255, blue: 0x87/255)          // #878787

// MARK: - 托盘闪电 logo(官方 IconFactory 路径 verbatim,紫色渐变)

struct TrayLogoShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let sx = rect.width / 193.36
        let sy = rect.height / 343.8
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + (x - 33.7) * sx, y: rect.minY + (y + 13.1) * sy)
        }
        p.move(to: pt(104.13, 163.15))
        p.addLine(to: pt(51.48, 163.15))
        p.addCurve(to: pt(46.38, 154.9), control1: pt(47.24, 163.15), control2: pt(44.48, 158.69))
        p.addLine(to: pt(130.53, -13.1))
        p.addLine(to: pt(227.06, -13.1))
        p.addLine(to: pt(154.99, 100.7))
        p.addLine(to: pt(218.05, 100.7))
        p.addCurve(to: pt(222.38, 110.11), control1: pt(222.92, 100.7), control2: pt(225.55, 106.41))
        p.addLine(to: pt(33.7, 330.7))
        p.addLine(to: pt(104.13, 163.15))
        p.closeSubpath()
        return p
    }
}

@MainActor
func trayLogoImage(height: CGFloat = 16) -> NSImage {
    let aspect = 193.36 / 343.8
    let size = NSSize(width: floor(height * aspect) + 2, height: height + 2)
    let logo = TrayLogoShape()
        .fill(LinearGradient(colors: [
            Color(red: 0x11/255, green: 0x0f/255, blue: 0x24/255),
            Color(red: 0x40/255, green: 0x3a/255, blue: 0x84/255),
            Color(red: 0x11/255, green: 0x0f/255, blue: 0x24/255),
        ], startPoint: .top, endPoint: .bottom))
        .frame(width: size.width, height: size.height)
    let renderer = ImageRenderer(content: logo)
    renderer.scale = 3
    if let cg = renderer.cgImage {
        return NSImage(cgImage: cg, size: size)
    }
    return NSImage()
}

/// 官方液面:sin 波形,静置振幅 = 卡高 × 0.024 × IdleAmp(0.42);≥99.5% 液面强制上移出顶
struct WaveShape: Shape {
    var level: CGFloat
    var phase: CGFloat

    // level 变化(Refill 充填)可动画插值
    var animatableData: CGFloat {
        get { level }
        set { level = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let amp = rect.height * 0.024 * 0.42          // IdleAmp = 0.42(官方静置振幅)
        var waterTop = rect.height * (1 - level)
        if level >= 0.995 {
            waterTop = min(waterTop - amp * 3, -1)
        }
        p.move(to: CGPoint(x: 0, y: waterTop + sin(phase) * amp))
        var x: CGFloat = 0
        while x <= rect.width {
            let rel = x / max(rect.width, 1) * 2 * .pi
            p.addLine(to: CGPoint(x: x, y: waterTop + sin(rel + phase) * amp))
            x += 3
        }
        p.addLine(to: CGPoint(x: rect.width, y: rect.height))
        p.addLine(to: CGPoint(x: 0, y: rect.height))
        p.closeSubpath()
        return p
    }
}

struct DeviceCard: View {
    let item: CardItem

    var body: some View {
        // 官方动画(时间驱动,纯函数无状态):FadeSeconds 0.26 淡入 + RefillSeconds 1.05 液面升起
        TimelineView(.animation(minimumInterval: 0.1)) { timeline in   // 官方 IdleInterval 100ms
            let now = timeline.date
            let elapsed = max(0, now.timeIntervalSince(item.appearedAt))
            let fade = min(max(elapsed / 0.26, 0), 1)
            let refillT = min(max(elapsed / 1.05, 0), 1)
            let refill = 1 - pow(1 - refillT, 3)   // easeOutCubic
            let targetLevel = CGFloat(item.percent ?? 0) / 100
            let level = targetLevel * refill
            ZStack(alignment: .topLeading) {
                // 卡体 #0f0f0f + 网格 hairline + 空闪电 #4f4f4f(官方层级)
                RoundedRectangle(cornerRadius: 30)
                    .fill(Color(red: 0x0f/255, green: 0x0f/255, blue: 0x0f/255))
                GridHairlines()
                BoltShape()
                    .fill(Color(red: 0x4f/255, green: 0x4f/255, blue: 0x4f/255))
                // 液面(仅在线且有读数):clip 到闪电路径(官方 clip = 卡圆角 ∩ bolt)
                if !item.unknown && !item.sleeping {
                    WaveShape(level: level, phase: CGFloat(now.timeIntervalSinceReferenceDate * 0.85))   // IdleWaveSpeed 0.85 rad/s
                        .fill(LinearGradient(stops: [
                            .init(color: rampTop(percent: item.percent ?? 0), location: 0),
                            .init(color: rampTop(percent: item.percent ?? 0), location: 0.5),
                            .init(color: rampDeep(percent: item.percent ?? 0), location: 1),
                        ], startPoint: .top, endPoint: .bottom))
                        .mask(BoltShape())
                }
                textLayer(dotsProgress: (now.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.35)) / 1.35)   // 官方空态追逐点 DotsSeconds 1.35
            }
            .frame(width: 220, height: 300)
            .clipShape(RoundedRectangle(cornerRadius: 30))
            .overlay(
                // 官方 Rim:卡片内侧白色 10% hairline
                RoundedRectangle(cornerRadius: 30)
                    .stroke(Color.white.opacity(0.10), lineWidth: 1)
                    .padding(0.5)
            )
            .opacity(item.sleeping ? 0.78 : fade)     // 官方 OfflineDim = 0.78;新卡 FadeSeconds 淡入
            .animation(.easeInOut(duration: 1.05), value: item.percent)   // 官方 RefillSeconds:液位 sweep
        }
    }

    /// 官方空态追逐点(6 点,DotsCount 6)
    private struct ChaseDots: View {
        let progress: CGFloat
        var body: some View {
            HStack(spacing: 5) {
                ForEach(0..<6, id: \.self) { i in
                    let d = abs(sin((progress - CGFloat(i) / 6) * 2 * .pi))
                    Circle()
                        .frame(width: 4, height: 4)
                        .foregroundColor(Color(red: 210/255, green: 210/255, blue: 222/255).opacity(0.15 + 0.55 * d))   // 官方 DotsColor #d2d2de
                }
            }
        }
    }

    // 官方 baseline 坐标 → top offset(Montserrat hhea ascent ≈ 0.968em)
    private func textLayer(dotsProgress: CGFloat) -> some View {
        let pctText = item.unknown ? "--" : (item.percent! >= 100 ? "Full" : "\(item.percent!)%")
        let pctColor = (item.unknown || item.sleeping) ? MutedGray : rampTop(percent: item.percent ?? 0)
        return ZStack(alignment: .topLeading) {
            Text(item.brand).font(.custom("Montserrat-Medium", size: 13)).tracking(1)
                .foregroundColor(Color(red: 0xe5/255, green: 0xcb/255, blue: 0xb3/255))
                .offset(x: 23.86, y: 21.6)
            Text(item.name).font(.custom("Montserrat-Medium", size: 13))
                .lineLimit(1).minimumScaleFactor(0.69)   // 官方 DrawModel:过宽则等比缩小,下限 9px
                .frame(width: 118, alignment: .leading)   // 官方 ModelMaxWidth:再宽就会压到闪电
                .foregroundColor(Color(red: 0xb2/255, green: 0x9e/255, blue: 0x8c/255))
                .offset(x: 23.86, y: 34.1)
            Text(pctText).font(.custom("Montserrat-SemiBold", size: 42.5))
                .foregroundColor(pctColor)
                .offset(x: 23.86, y: 52.8)
            if item.unknown {
                ChaseDots(progress: dotsProgress)
                    .offset(x: 23.86, y: 99.0)          // 官方空态:追逐点提示
            } else {
                Text(item.statusText).font(.system(size: 10))
                    .foregroundColor(MutedGray)
                    .offset(x: 23.86, y: 100.0)
            }
            Text(item.detail).font(.custom("Montserrat-Medium", size: 11))
                .foregroundColor(.white)
                .offset(x: 23.86, y: 225.5)
            Text(item.timeText).font(.custom("Montserrat-Medium", size: 10))
                .foregroundColor(MutedGray)
                .offset(x: 23.86, y: 238.0)
        }
    }
}

struct PanelView: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        VStack(spacing: 0) {
            // >3 台:横向滚动 + 9 秒自动轮播(官方 CarouselMs)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: PANEL_GAP) {
                        ForEach(model.items) { DeviceCard(item: $0) }
                    }
                    .padding(.horizontal, PANEL_PAD)
                    .padding(.top, 12)
                }
                // 当前页 = 滚动偏移 / 槽位间距(首张可见卡片的下标)。
                // 直接读 ScrollGeometry:早先用 GeometryReader + Preference 读偏移,在滚动动画期间不一定上报,分页点会卡在第一页。
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, x in
                    let page = Int((x / (PANEL_CARD_W + PANEL_GAP)).rounded())
                    if model.currentPage != page { model.currentPage = page }
                }
                .onChange(of: model.carouselTarget) { _, target in scrollToPage(target, proxy) }
                .onChange(of: model.tappedPage) { _, page in
                    guard let page else { return }
                    model.tappedPage = nil
                    scrollToPage(page, proxy)
                }
            }

            Spacer(minLength: 4)

            // 分页指示点(>3 台才显示):面板固定同屏 3 张,第 4 张起完全在视野外,
            // 没有提示的话看不出后面还有设备。一个点 = 一个滚动位置;当前页高亮,点击可跳转。
            if model.items.count > 3 {
                let pages = model.items.count - 2
                let current = min(max(model.currentPage, 0), pages - 1)
                HStack(spacing: 6) {
                    ForEach(0..<pages, id: \.self) { p in
                        Circle()
                            .fill(p == current ? rampTop(percent: 87) : Color.white.opacity(0.35))
                            .frame(width: p == current ? 7 : 5, height: p == current ? 7 : 5)
                            .padding(5)
                            .contentShape(Circle())
                            .onTapGesture { model.tappedPage = p }
                    }
                }
                .frame(height: PANEL_DOTS_H)
            }

            // 官方刷新间隔选择器(15s/30s/90s,默认 90s;被动推送架构下等效为面板采样周期)
            HStack(spacing: 30) {
                ForEach([15, 30, 90], id: \.self) { s in
                    let selected = model.refreshInterval == s
                    Button {
                        model.refreshInterval = s
                        UserDefaults.standard.set(s, forKey: "refreshInterval")
                        model.onIntervalChanged?(s)
                    } label: {
                        HStack(spacing: 7) {
                            ZStack {
                                Circle()
                                    .stroke(selected ? rampTop(percent: 87) : Color.white.opacity(0.35), lineWidth: 1.5)
                                    .frame(width: 15, height: 15)
                                Circle()
                                    .fill(rampTop(percent: 87))
                                    .frame(width: 7, height: 7)
                                    .opacity(selected ? 1 : 0)
                            }
                            Text("\(s)s")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(selected ? .white : .white.opacity(0.55))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())   // 整块矩形为命中区(修复边缘/间隙点击无效)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(height: 36)
            .padding(.bottom, 14)
        }
        .frame(width: panelWidth)
        .frame(height: PANEL_CARD_H + 24 + PANEL_SELECTOR_H + (model.items.count > 3 ? PANEL_DOTS_H : 0))
        .background(
            // 深紫黑 + 顶部紫色光晕(官方 GradCenter #403a84)
            ZStack {
                RoundedRectangle(cornerRadius: 20)
                    .fill(LinearGradient(colors: [Color(red: 0.10, green: 0.08, blue: 0.20),
                                                  Color(red: 0.03, green: 0.025, blue: 0.07)],
                                         startPoint: .top, endPoint: .bottom))
                RadialGradient(colors: [Color(red: 0x40/255, green: 0x3a/255, blue: 0x84/255).opacity(0.6), .clear],
                               center: UnitPoint(x: 0.5, y: 0.0), startRadius: 10, endRadius: 480)
            }
            .clipShape(RoundedRectangle(cornerRadius: 20))
        )
        .environment(\.colorScheme, .dark)
    }

    private var panelWidth: CGFloat {
        let n = CGFloat(max(model.items.count, 1))
        return min(n, 3) * PANEL_CARD_W + max(0, min(n, 3) - 1) * PANEL_GAP + PANEL_PAD * 2
    }

    /// 滚动到第 page 页(page = 首张可见卡片的下标);末页为第 n-3 张,最后一张正好贴右缘
    private func scrollToPage(_ page: Int, _ proxy: ScrollViewProxy) {
        guard model.items.count > 3 else { return }
        let idx = min(max(page, 0), model.items.count - 3)
        withAnimation(.easeInOut(duration: 0.6)) {
            proxy.scrollTo(model.items[idx].id, anchor: .leading)
        }
    }
}


// MARK: - 面板窗口(NSPanel:非激活悬浮、点外部关闭)

// 面板几何常量(官方 design 单位:卡 220×300,间距 29 = BackgroundRenderer.CardGap)
let PANEL_CARD_W: CGFloat = 220
let PANEL_CARD_H: CGFloat = 300
let PANEL_GAP: CGFloat = 29
let PANEL_PAD: CGFloat = 26
let PANEL_SELECTOR_H: CGFloat = 50   // 底部刷新间隔选择器区
let PANEL_DOTS_H: CGFloat = 20       // 分页指示点行(仅 >3 台时显示)

/// 演示模式的模拟卡片。型号取自上游支持的设备列表,仅用于展示界面,不代表在 VoltLite 里验证过
func demoCards(_ scenario: String) -> [CardItem] {
    struct D {
        let brand: String, name: String
        let percent: Int?
        let detail: String, time: String
        var charging = false, sleeping = false, unknown = false
    }
    let cards: [D]
    switch scenario {
    case "4":
        cards = [D(brand: "RAPOO", name: "VT9", percent: 100, detail: "RAPOO HID", time: "14:02"),
                 D(brand: "LOGITECH", name: "MX Keys Mini for Business", percent: 90, detail: "HID++ 2.0", time: "14:02"),
                 D(brand: "LOGITECH", name: "G304", percent: 15, detail: "HID++ 2.0", time: "14:01"),
                 D(brand: "MCHOSE", name: "K99 v2", percent: 98, detail: "MCHOSE HID", time: "14:02")]
    case "states":
        cards = [D(brand: "LOGITECH", name: "GPW3", percent: 76, detail: "HID++ 2.0", time: "09:15", charging: true),
                 D(brand: "RAPOO", name: "VT3S", percent: 12, detail: "RAPOO HID", time: "09:15"),
                 D(brand: "EWEADN", name: "A5 Pro", percent: nil, detail: "EWEADN HID", time: "--:--", unknown: true)]
    default:
        cards = [D(brand: "LOGITECH", name: "GPW3", percent: 89, detail: "HID++ 2.0", time: "23:39"),
                 D(brand: "MCHOSE", name: "K99 v2", percent: 47, detail: "MCHOSE HID", time: "23:39"),
                 D(brand: "LOGITECH", name: "MX Keys Mini for Business", percent: 95, detail: "HID++ 2.0", time: "00:49", sleeping: true)]
    }
    return cards.enumerated().map { i, c in
        let status = c.unknown ? "未连接" : c.sleeping ? "设备休眠中" : c.charging ? "电池充电中" : "电池放电中"
        return CardItem(id: "demo\(i)", brand: c.brand, name: c.name,
                        percent: c.percent, charging: c.charging, sleeping: c.sleeping, unknown: c.unknown,
                        statusText: status, timeText: c.time, detail: c.detail, appearedAt: Date())
    }
}

/// 注册嵌入的 Montserrat(官方 Latin 字体;中文走系统 PingFang 近似旗黑)
func loadEmbeddedFonts() {
    for name in ["Montserrat-Medium", "Montserrat-SemiBold"] {
        guard let url = Bundle.main.url(forResource: name, withExtension: "ttf") else {
            log("字体缺失: \(name)")
            continue
        }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }
}

func panelSize(forCards n: Int) -> NSSize {
    let visible = CGFloat(min(max(n, 1), 3))
    return NSSize(width: visible * PANEL_CARD_W + max(0, visible - 1) * PANEL_GAP + PANEL_PAD * 2,
                  height: PANEL_CARD_H + 24 + PANEL_SELECTOR_H + (n > 3 ? PANEL_DOTS_H : 0))
}

/// 可成为 key window 的非激活面板:borderless 面板默认 canBecomeKey=false,
/// 会导致 SwiftUI 按钮(选择器)点击不可靠
final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class PanelController {
    private var panel: NSPanel?
    let model = PanelModel()
    private var monitors: [Any] = []
    private var appearedAt: [String: Date] = [:]   // Refill/Fade 动画锚
    private var asleepKeys: Set<String> = []
    private var carouselTimer: Timer?

    var isVisible: Bool { panel?.isVisible ?? false }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    func update(_ states: [DeviceState]) {
        let formatter = Self.timeFormatter
        let now = Date()
        // 移除设备的动画锚同步清理(卡片消失后不留残留)
        let liveKeys = Set(states.map { $0.key })
        appearedAt = appearedAt.filter { liveKeys.contains($0.key) }
        asleepKeys = asleepKeys.filter { liveKeys.contains($0) }
        var appeared = appearedAt
        for s in states {
            let isLive = !s.unknown && !s.sleeping
            // 首次出现,或从休眠/离线回归 → Refill+Fade 重新开始(官方 Drains 行为)
            if appeared[s.key] == nil || (asleepKeys.contains(s.key) && isLive) {
                appeared[s.key] = now
            }
            if isLive { asleepKeys.remove(s.key) } else { asleepKeys.insert(s.key) }
        }
        appearedAt = appeared

        model.items = states.map { state in
            let status: String
            if state.unknown { status = "未连接" }
            else if state.sleeping { status = "设备休眠中" }
            else if state.charging { status = "电池充电中" }
            else { status = "电池放电中" }
            return CardItem(id: state.key, brand: state.brand, name: state.name,
                            percent: state.percent,
                            charging: state.charging, sleeping: state.sleeping, unknown: state.unknown,
                            statusText: status, timeText: state.lastUpdate.map { formatter.string(from: $0) } ?? "--:--",
                            detail: state.detail, appearedAt: appeared[state.key] ?? now)
        }
        if isVisible {   // 隐藏时不必每秒触发布局,显示前由 show() 设定尺寸
            panel?.setContentSize(panelSize(forCards: model.items.count))
        }
    }

    /// 官方 CarouselMs 9000:>3 台时每 9 秒自动轮播一格(面板可见时)
    func startCarouselIfNeeded() {
        carouselTimer?.invalidate()
        carouselTimer = Timer.scheduledTimer(withTimeInterval: 9.0, repeats: true) { [weak self] _ in
            guard let self, isVisible else { return }
            let m = model
            guard m.items.count > 3 else { return }
            m.carouselTarget = (m.carouselTarget + 1) % max(m.items.count - 2, 1)
        }
    }

    /// 官方 ReplayFill:手动刷新后液面全部从底重播(重扫描完成 → 动画锚重置)
    func replayFills() {
        let now = Date()
        appearedAt = appearedAt.mapValues { _ in now }
    }

    func toggle(under button: NSStatusBarButton?) {
        if isVisible { hide() } else { show(under: button) }
    }

    func show(under button: NSStatusBarButton?) {
        if panel == nil {
            let p = KeyablePanel(contentRect: .zero,
                            styleMask: [.borderless, .nonactivatingPanel, .utilityWindow],
                            backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.level = .statusBar
            p.isMovableByWindowBackground = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.hasShadow = true
            p.appearance = NSAppearance(named: .darkAqua)   // 强制深色主题(对齐官方)
            p.contentView = NSHostingView(rootView: PanelView(model: model))
            panel = p
            installMonitors()
        }
        panel?.setContentSize(panelSize(forCards: model.items.count))
        // 定位:图标正下方(button.bounds 转屏幕坐标),并 clamp 进屏幕
        // (状态项在菜单栏最右时,面板宽 272 会探出屏幕右缘 → onscreen=false 不可见)
        let size = panelSize(forCards: model.items.count)
        if let btn = button, let win = btn.window, let screen = win.screen ?? NSScreen.main {
            let rect = win.convertToScreen(btn.bounds)
            var pt = NSPoint(x: rect.minX - 6, y: rect.minY - 8)
            pt.x = min(max(pt.x, screen.frame.minX + 8), screen.frame.maxX - size.width - 8)
            pt.y = min(max(pt.y, screen.visibleFrame.minY + size.height + 8), screen.visibleFrame.maxY - 6)
            panel?.setFrameTopLeftPoint(pt)
        } else if let screen = NSScreen.main {
            panel?.setFrameTopLeftPoint(NSPoint(x: screen.frame.maxX - size.width - 12,
                                                y: screen.visibleFrame.maxY - 6))
        }
        panel?.orderFront(nil)
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func installMonitors() {
        guard demoScenario == nil else { return }   // 演示模式:面板保持打开,便于展示(托盘图标仍可开关)
        // 点击面板外任意处关闭(全局=其它应用;本应用面板区域点击不触发全局监听)
        guard let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            self?.hide()
        }) else {
            log("全局点击监听安装失败")
            return
        }
        monitors.append(monitor)
    }
}

// MARK: - 菜单栏 + 面板编排

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let monitor = BatteryMonitor()
    private let panelController = PanelController()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var deviceRows: [String: NSMenuItem] = [:]
    private var loginToggle: NSMenuItem?
    /// 只有安装在 /Applications 或 ~/Applications 里的 App 才碰 SMAppService。实测(macOS 27):同 bundle ID 的
    /// 任何副本——/tmp 下的裸二进制、开发目录里的 build/VoltLite.app——只要查询 mainApp.status,系统就把已有的
    /// "开机自启"登记改指到该副本;开发副本一运行就顶掉正式版的登录项
    private let mayUseLoginItem: Bool = {
        let path = Bundle.main.bundleURL.path
        guard path.hasSuffix(".app") else { return false }
        let lower = path.lowercased()
        return ["/applications/", (NSHomeDirectory() + "/applications").lowercased() + "/"]
            .contains { lower.hasPrefix($0) }
    }()
    private var permissionHintShown = false   // 菜单里是否已有"输入监控"提示行(变化时才重建菜单)

    func applicationDidFinishLaunching(_ notification: Notification) {
        loadEmbeddedFonts()
        monitor.onUpdate = { [weak self] in self?.refresh() }
        if let scenario = demoScenario {
            panelController.model.items = demoCards(scenario)   // 演示模式:不访问真实设备
        } else {
            monitor.start()
            VendorEngine.shared.start()      // 多厂商引擎(全量枚举 + spec 匹配)
            VendorEngine.shared.onUpdate = { [weak self] in self?.refresh() }
        }

        let button = statusItem.button
        button?.image = trayLogoImage()          // 官方托盘:闪电 logo(无数字,电量在菜单/面板)
        button?.toolTip = "VoltLite"
        button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button?.target = self
        button?.action = #selector(statusClicked)

        rebuildMenu()
        // 刷新周期 = 面板所选间隔(15/30/90s,官方默认 90s);数据帧仍由 dongle 实时推送驱动
        panelController.model.onIntervalChanged = { [weak self] _ in self?.scheduleRefreshTimer() }
        scheduleRefreshTimer()
        panelController.startCarouselIfNeeded()
        // 界面 tick:每秒只重算休眠状态并刷新卡片/菜单,不发任何查询。
        // 被动设备停报后恰好没有新帧可触发刷新,30 秒休眠阈值若只靠轮询定时器来算,变暗会晚将近一个刷新周期
        if demoScenario == nil {
            uiTickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.refresh()
            }
        }
        // 设备(重新)接入后立即连查几次(后续由间隔 timer 驱动):接收器刚插回时与键盘重新关联需数秒,
        // 只等 15s 定时器的话,卡片要 20s 以上才回来(实测)
        VendorEngine.shared.onDevicesChanged = {
            for i in 0..<10 {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 3) {
                    VendorEngine.shared.pollQueryDevices(force: true)
                }
            }
        }
        // 首启自动开面板:等状态项布局就绪再定位——button 尚未布局时 bounds 为 0,面板会跑到屏幕外
        func showPanelWhenReady(_ attempts: Int) {
            if let button = self.statusItem.button, button.bounds.height > 0, button.window != nil {
                self.panelController.show(under: button)
            } else if attempts > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { showPanelWhenReady(attempts - 1) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { showPanelWhenReady(10) }
    }

    private var refreshTimer: Timer?
    private var uiTickTimer: Timer?
    private func scheduleRefreshTimer() {
        refreshTimer?.invalidate()
        guard demoScenario == nil else { return }   // 演示模式无设备可查,定时刷新会清掉模拟卡片
        refreshTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(panelController.model.refreshInterval),
                                            repeats: true) { [weak self] _ in
            self?.refresh()
            VendorEngine.shared.pollQueryDevices()   // 官方语义:查询周期 = 所选间隔(15/30/90s)
        }
    }

    private var showingMenu = false

    // 左键面板,右键菜单
    @objc private func statusClicked() {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showMenu()
        } else {
            panelController.toggle(under: statusItem.button)
        }
    }

    /// 右键菜单:借系统原生跟踪弹出。手动 NSMenu.popUp 在未激活的 accessory app 中不可靠(实测)。
    private func showMenu() {
        guard !showingMenu else { return }   // performClick 的合成事件会再次进入本函数,防递归
        showingMenu = true
        defer { showingMenu = false }
        log("右键菜单弹出")
        statusItem.menu = menu               // 临时挂载:系统原生跟踪,自动定位在图标下方
        statusItem.button?.performClick(nil) // 同步阻塞:菜单显示至用户操作完毕
        statusItem.menu = nil
    }

    // MARK: 菜单(右键)

    private func rebuildMenu() {
        menu.removeAllItems()
        deviceRows = [:]
        let states = sortedStates()
        for (key, state) in states {
            let item = NSMenuItem(title: rowTitle(state), action: nil, keyEquivalent: "")
            menu.addItem(item)
            deviceRows[key] = item
        }
        if states.isEmpty {
            if demoScenario == nil {
                menu.addItem(NSMenuItem(title: "未检测到设备", action: nil, keyEquivalent: ""))
            }
        }
        permissionHintShown = monitor.permissionDenied
        if permissionHintShown {
            // App 重新构建后签名变化,旧授权记录不再匹配:需在系统设置里移除旧条目、重新添加本 App,再重启 App。
            // 点击直接打开"输入监控"面板
            let hint = NSMenuItem(title: "⚠️ 未获得“输入监控”权限,雷柏设备不可用(点击打开设置)",
                                  action: #selector(openInputMonitoringSettings), keyEquivalent: "")
            hint.target = self
            menu.addItem(hint)
        }
        menu.addItem(.separator())
        let rescan = NSMenuItem(title: "重新扫描设备", action: #selector(rescanDevices), keyEquivalent: "r")
        rescan.target = self
        menu.addItem(rescan)
        let login = NSMenuItem(title: mayUseLoginItem ? "开机自启" : "开机自启(需先把 App 放进 Applications 文件夹)",
                               action: nil, keyEquivalent: "")
        if mayUseLoginItem {   // 查询 status 也会改写登记,不在安装位置的一律不碰。不挂 action 菜单项会自动置灰
            login.target = self                 // (NSMenu 默认 autoenablesItems,单独设 isEnabled 会被覆盖)
            login.action = #selector(toggleLoginItem)
            login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        }
        menu.addItem(login)
        loginToggle = login
        menu.addItem(NSMenuItem(title: "退出 VoltLite",
                                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        // 注意:不设置 statusItem.menu——设置后左键也会弹菜单,action 分流失效;
        // menu 仅由 statusClicked 在右键时 popUp
    }

    @objc private func rescanDevices() {
        log("重新扫描设备(dongle 重插后使用)")
        monitor.requestRestart()
        VendorEngine.shared.requestRescan()
        panelController.replayFills()   // 官方 ReplayFill:刷新后液面重播
    }

    @objc private func toggleLoginItem() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() } else { try svc.register() }
            log("开机自启: \(svc.status == .enabled ? "开" : "关")")
        } catch {
            log("开机自启切换失败: \(error.localizedDescription)")
        }
        loginToggle?.state = svc.status == .enabled ? .on : .off
    }

    /// 系统设置的"隐私与安全 → 输入监控"面板
    @objc private func openInputMonitoringSettings() {
        log("打开输入监控设置面板")
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: 状态刷新(每帧 + 每秒)

    private func refresh() {
        let states = sortedStates()

        // 面板数据(休眠/未知的实时判定交给 SwiftUI 视图侧的 opacity;此处转换即可)
        panelController.update(states.map { $0.state })

        // 菜单行:集合变化或"输入监控"提示状态变化时重建,否则仅更新标题
        if Set(states.map { $0.key }) != Set(deviceRows.keys) || permissionHintShown != monitor.permissionDenied {
            rebuildMenu()
            log("菜单重建:设备 %d 个,输入监控提示 %@,开机自启项 %@", states.count,
                permissionHintShown ? "显示" : "不显示", mayUseLoginItem ? "可用" : "置灰")
        }
        for (key, state) in states {
            deviceRows[key]?.title = rowTitle(state)
        }

        // 托盘图标 = 官方闪电 logo(固定,不随电量变化;电量在面板与菜单中展示)
    }

    private func rowTitle(_ state: DeviceState) -> String {
        if state.unknown { return "\(state.name)  -- 未连接" }
        let mark = state.sleeping ? "  ❄️ 休眠" : (state.charging ? "⚡" : "")
        let when = state.sleeping ? " · \(state.lastUpdate!.formatted(date: .omitted, time: .shortened))" : ""
        return "\(state.name)  \(state.percent!)%\(mark)\(when)"
    }

    private func sortedStates() -> [(key: String, state: DeviceState)] {
        let merged = monitor.states.merging(VendorEngine.shared.states) { _, new in new }
        return merged.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }   // 按 key 排序:读到设备名后卡片不跳位
    }
}

// 审查 P1 自检:asleepTarget 真值表任一转换不成立即中止(仅诊断构建)
#if DEBUG
if !asleepTargetSelfCheck() {
    NSLog("[VoltLite] asleepTarget 自检失败,拒绝启动")
    exit(1)
}
#endif

#if DEBUG
if CommandLine.arguments.contains("--self-test") {
    VendorEngine.shared.runProtocolSelfCheck()
    exit(0)
}
#endif

// 官方单实例 Mutex("Voltide-SingleInstance")等价:避免多开双托盘
let myPid = ProcessInfo.processInfo.processIdentifier
let existing = NSRunningApplication.runningApplications(withBundleIdentifier: "local.voltlite")
    .filter { $0.processIdentifier != myPid }
if !existing.isEmpty, demoScenario == nil {   // 演示实例不受单实例限制,可与正式版并存
    log("已有实例运行,本次启动退出")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // 常驻菜单栏,不占 Dock
app.run()
