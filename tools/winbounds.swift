import CoreGraphics
import Foundation
let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
for i in infos where (i[kCGWindowOwnerName as String] as? String) == "VoltLite" {
    let b = i[kCGWindowBounds as String] as! NSDictionary
    print("num=\(i[kCGWindowNumber as String]!) W=\(b["Width"]!) H=\(b["Height"]!)")
}
