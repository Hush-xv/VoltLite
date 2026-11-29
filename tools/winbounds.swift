// winbounds.swift — 查询 VoltLite 在屏窗口的真实 bounds、图层与窗口号
import CoreGraphics
import Foundation

let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
for info in infos {
    guard let owner = info[kCGWindowOwnerName as String] as? String, owner == "VoltLite" else { continue }
    let num = info[kCGWindowNumber as String] as? Int ?? -1
    let bounds = info[kCGWindowBounds as String] as? NSDictionary ?? [:]
    let layer = info[kCGWindowLayer as String] as? Int ?? -1
    print("num=\(num) layer=\(layer) bounds=\(bounds)")
}
if infos.isEmpty { print("no windows") }
