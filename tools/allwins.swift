import CoreGraphics
import Foundation
let infos = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as! [[String: Any]]
var found = 0
for i in infos where (i[kCGWindowOwnerName as String] as? String) == "VoltLite" {
    found += 1
    print("num=\(i[kCGWindowNumber as String]!) bounds=\(i[kCGWindowBounds as String]!) onscreen=\(i[kCGWindowIsOnscreen as String] ?? false)")
}
print("count=\(found)")
