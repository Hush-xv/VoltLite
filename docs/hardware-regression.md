# 真机回归清单

记录系统版本、App 构建提交、接收器 VID:PID、设备型号、刷新间隔及是否运行厂商软件。每次修改 HID 绑定、轮询或休眠逻辑后，至少跑完已验证设备对应的条目。未连接相应硬件的条目标记为“未测试”。

先运行固定帧自检，再启动诊断构建：

```bash
./build.sh --debug
build/VoltLite.app/Contents/MacOS/VoltLite --self-test
build/VoltLite.app/Contents/MacOS/VoltLite 2> /tmp/voltlite-hid.log
```

| 设备 | 操作 | 预期结果 | 结果 / 日志时间 |
| --- | --- | --- | --- |
| 雷柏 VT9 `24AE:1414` | 接入 2.4G 接收器，等待首帧 | 约 3 秒内出现卡片，电量在 0–100%，无重复卡片 | 通过：100%，首帧约 2 秒 |
| 雷柏 VT9 | 停止上报超过 30 秒，再唤醒 | 最后读数保留且卡片变暗；新帧到达后恢复 | 复测通过：约 30 秒变灰，唤醒后恢复 |
| 雷柏 VT9 | 连续拔插 5 次，并在每次插入后点“重新扫描设备” | 拔出后卡片消失，插入后恢复；无重复卡片或崩溃 | 部分通过：单次拔插、两次手动重扫 |
| Logi Bolt `046D:C548` + MX Keys Mini | 接入接收器，等待键盘重新关联 | 先出现占位卡片，随后显示设备名及有效电量 | 部分通过：读到 90%，占位阶段未观察 |
| Logi Bolt + MX Keys Mini | 键盘空闲 1 分钟以上不触碰，等待查询 | 每轮先 ping 唤醒再读取，卡片保持在线并更新时间，日志为 `成功 N 槽`；设备关机等真正无应答时保留读数并变暗 | 通过（空闲查询，2026-12-05）；关机变暗未测试 |
| Logi Bolt + MX Keys Mini | 连续拔插接收器 5 次，期间执行手动重扫 | 每台设备只保留一张卡片，重新关联后读数更新 | 手动重扫通过（2026-12-05，卡片不消失）；连续拔插未测试 |
| Logi Bolt + MX Anywhere 3S + MX Keys Mini（同一接收器，槽位 4 / 5） | 两台均空闲，等待 2 个以上刷新周期 | 两张卡各自显示型号与电量，均在线；日志每轮 `成功 2 槽` | 通过（2026-12-05） |
| 雷柏及罗技 | 分别选择 15 / 30 / 90 秒，退出并重启 | 选择被记住；查询间隔随选择变化，被动帧仍实时更新 | 未测试 |
| 罗技设备 | 与 Logi Options+ 同时运行并查询电量 | 双方均可使用设备，VoltLite 不改变设备配置 | 未测试 |
| 安装到 `~/Applications` 的 App | 开关“开机自启”，注销并重新登录 | 开启后自动运行，关闭后不自动运行 | 登记与注销通过（2026-12-05，核对 BTM 记录）；注销后重新登录未测试 |
| 同 bundle ID 的非安装副本（`/tmp` 下的裸二进制、`build/VoltLite.app`） | 以 `--demo` 运行并打开右键菜单 | 不查询 SMAppService：“开机自启”置灰，登录项记录前后不变 | 通过（2026-12-05，BTM 守护进程无查询） |
| 无“输入监控”授权的正式构建 | 经 `open` 启动，打开右键菜单 | 出现提示行，雷柏卡片缺失的原因可见；点击提示行打开“输入监控”设置面板 | 通过（2026-12-05） |
| 构建产物 | `./build.sh` 后查看 `vtool -show-build` 与 Info.plist | `minos 15.0`，`LSMinimumSystemVersion 15.0` | 通过（2026-12-05，只在 macOS 27 上运行过） |
| 构建签名 | 运行 `tools/make-signing-identity.sh` 后连续构建正式 / 诊断 / 正式三次，`codesign -d -r-` 对比 | 三次的指定要求一致（`identifier … and certificate leaf`），签名过程无钥匙串弹窗 | 通过（2026-12-05） |
| 安装位置的 App 被换成另一种签名的构建 | 等待约 5 分钟后 `sfltool dumpbtm` | 登录项记录可能被系统垃圾回收清除，需重新勾选“开机自启” | 复现并恢复（2026-12-05，01:19:42 `[gc] removing`） |

发现失败时记录对应行、实际现象、日志时间与复现次数。迈丛和前行者目前未经真机验证；有设备后再为其补充查询、校验和休眠条目。

## 2026-11-29 本机实测记录

- USB 枚举确认雷柏 `24AE:1414` 与 Logi Bolt `046D:C548` 均已连接。
- 工作副本的诊断构建启动后，Logitech HID++ 轮询成功：`MX Keys Mini for Business` 显示 90%，状态为放电。
- 初次从未获输入监控权限的进程启动时，雷柏链路未取得读数：`IOHIDManagerOpen` 返回 `0xe00002e2`（`kIOReturnNotPermitted`）；独立诊断程序直接打开雷柏 HID 接口也返回相同错误。此项为权限阻断，不能记为协议失败。
- 用户在已获输入监控权限的 Ghostty 运行独立诊断程序后，雷柏键盘接口 `open=0`，并收到 `07 10 03 AA 05 AA 05 01 64 00` 开头的 19 字节报告；供电状态 `01` 为放电，电量 `64` 为 100%。
- 随后从 Ghostty 启动工作副本诊断构建：雷柏 manager `open=0x00000000`，VT9 首帧解析为 100%；Logitech HID++ 轮询读到 MX Keys Mini for Business 90%，放电中。首帧与双设备同时识别通过；手动重扫、拔插和休眠仍待测。
- 19:21 连续执行两次菜单“重新扫描设备”：VendorEngine 两次完成扫描，雷柏 manager 两次重新打开均为 `0x00000000`，进程未崩溃；用户确认面板仍各显示一张 VT9 和 MX Keys Mini 卡片。手动重扫通过，物理拔插结果待确认。
- 随后的雷柏接收器单次拔插使 USB Registry 设备实例 ID 发生变化，诊断版 VoltLite 进程仍在运行；用户确认 VT9 卡片在拔出时消失、插回后恢复。单次拔插的 UI 行为通过，详细回调日志未取得；清单中“连续 5 次”的完整压力项仍未执行。
- 雷柏休眠初测曾报告“关鼠标后卡片未变灰”；当时未取得同一运行实例的完整时间线，故未判为通过。复测时 19:30:44 收到最后一帧，UI 每 10 秒心跳正常且随后约 30 秒变灰；19:31:23 再次收到有效帧后，用户确认卡片恢复绿色与“放电中”。受控复测通过，初测现象未复现。
- 将通过实测的正式构建替换进 `~/Applications` 后，雷柏鼠标仍可用但安装版只显示罗技卡片；用户在“输入监控”中移除旧 VoltLite 条目、重新添加当前 App 并重启后，VT9 卡片恢复。新旧 App 均为临时签名且签名哈希不同；授权与签名变化有关是由这些现象推断，未读取系统权限数据库确认。

## 2026-12-05 本机实测记录

环境：macOS 27 / Apple Silicon，Logi Bolt `046D:C548`，MX Anywhere 3S for Business（槽位 4）与 MX Keys Mini for Business（槽位 5），雷柏 VT9 接收器 `24AE:1414`，刷新间隔 15 秒；是否运行 Logi Options+ 未确认。

- 独立探针实测空闲设备的行为：静置 2 / 4 / 8 / 16 / 32 秒后各发一个请求，鼠标 877–976 ms、键盘 612–1260 ms 才应答（ping 为 804 / 1273 ms）；ping 应答后立即继续请求，每步约 15 ms；应答后间隔约 1.3 秒再请求，又要等约 0.8 秒。
- 修复前的诊断构建：23:46:02–23:46:26 连续 10 轮 `成功 0 槽`，面板两张罗技卡均为“设备休眠中”。原因是已知槽位跳过 ping、直接用 350 / 500 ms 短窗口读取：休眠设备应答迟到导致重发，两份重复应答被下一项 GetFeature 当成自己的结果。
- 修复后（每轮逐槽先 ping 再读取）：00:07:20–00:08:21 连续 11 轮 `成功 2 槽 s4:90% s5:90%`，每轮 1.0–2.3 秒，空槽 5–25 ms 回错误帧；面板两张卡在线。
- 00:13:30 通过右键菜单执行“重新扫描设备”，日志依次出现“重新扫描设备 / 重新扫描完成 / 重扫收尾”，没有生成占位卡片；重扫后 3 秒与 20 秒的面板均为三张卡在线。
- 雷柏：诊断构建 00:13:17 记录 `首帧解析成功: VT9 … 100%`。正式构建经 `open` 启动时面板没有 VT9 卡（00:15，同一时刻探针 8 秒收到 3 帧）；同一个二进制从终端直接运行则有 VT9 卡（00:16）。tccd 日志同时记录 `Failed to match existing code requirement for subject local.voltlite and service kTCCServiceListenEvent`，即“输入监控”的授权记录与新签名不匹配。00:20 在“输入监控”中移除并重新添加后，正式构建经 `open` 启动的面板出现 VT9 卡（00:34，启动后 tccd 无不匹配记录）。
- 登录项事故：`sfltool dumpbtm` 显示原本指向 `~/Applications/VoltLite.app` 的“开机自启”登记（enabled）被改写成了 `/private/tmp/voltlite-selftest/VoltLite`。`backgroundtaskmanagementd` 日志在 23:45:58.331 记有 `_bundleURLForAuditToken: updating item … url=file:///Users/hush/Applications/VoltLite.app/ URL to: file:///private/tmp/voltlite-selftest/VoltLite`，时刻与从 `/tmp` 直接运行裸二进制诊断构建的启动一致：启动时 `rebuildMenu()` 查询 `SMAppService.mainApp.status`，系统据进程名把已有登录项改指到该裸二进制，此后正式版的查询均为 `record not found`。00:39 经正式版菜单重新登记（新记录 `2.local.voltlite` → `~/Applications/VoltLite.app`，enabled），00:41 用该裸二进制注销旧记录（现为 disabled），期间正式版的新记录未被改写。结论：非 `.app` 形态运行的构建不得调用 SMAppService；调试时运行 `.app` 形态的产物。
- 接收器重插后的占位卡片、连续拔插、设备关机后的变暗：未测试（需要物理插拔或关机）。
- 登录项护栏的隔离实验（独立 bundle ID `local.voltlite.btmtest`，不涉及真实记录）：副本 A 勾选“开机自启”后记录指向 A；同 bundle ID 的副本 B 仅启动并查询状态，记录即改指 B。结论：任何同 bundle ID 的副本只要查询 `SMAppService.mainApp.status` 都会改写已有登记，护栏因此按安装位置判断（仅 `/Applications`、`~/Applications` 下的 App 调用 SMAppService）。实验记录已注销（disabled）。
- 护栏验证：裸二进制与 `build/VoltLite.app` 以 `--demo` 运行并打开右键菜单，“开机自启(需先把 App 放进 Applications 文件夹)”为 `enabled=false`，期间 BTM 守护进程无任何查询，登录项前后一致。期间发现 `NSMenu` 默认 `autoenablesItems` 会覆盖 `isEnabled = false`，改为不挂 action。
- 审核修复后的诊断构建真机回归（01:00）：`manager open=0x00000000`，VT9 首帧 100%，连续 9 轮 `成功 2 槽`，手动“重新扫描设备”完整走完，重扫后面板三张卡在线。
- 部署目标改为 macOS 15.0 后，`--demo=4`、`--demo=states` 与真机面板的渲染和此前一致（字体、型号截断、分页指示点）。
- 审核修复后的正式构建经 `open` 启动：新签名与 00:20 的授权不匹配，右键菜单出现“未获得输入监控权限”提示行；“开机自启”为勾选状态，登录项记录未变。
- 稳定签名：临时签名的指定要求是 `cdhash H"…"`，随构建变化，所以每次部署都要重新授权。运行 `tools/make-signing-identity.sh` 在专用钥匙串创建自签身份 `VoltLite Dev` 后，正式 / 诊断 / 正式三次构建的指定要求均为 `identifier "local.voltlite" and certificate leaf = H"f35374d3…"`，`codesign --verify --strict` 通过，签名过程没有钥匙串弹窗，脚本可重复运行。部署后登录项记录不变且仍能被找到；tccd 记录新签名与旧授权不匹配（切换后的首个构建需重新授权一次）。
- 在正式版右键菜单点击提示行，系统设置打开到“输入监控”面板（窗口标题为“输入监控”）。
- 01:19:42 `backgroundtaskmanagementd` 的垃圾回收（`[gc] … removing`）删除了两条 VoltLite 登录项记录，包括正式版那条 enabled 记录；时间在 01:14 把安装版换成自签证书签名的构建之后。01:25:35 从安装版菜单重新勾选“开机自启”，记录恢复为 `2.local.voltlite` → `~/Applications/VoltLite.app`（enabled）。结论：部署签名不同的构建后，除了“输入监控”，还要核对登录项。
- 稳定签名的切换成本：新签名与现有的“输入监控”授权不匹配，必须重新授权一次。为避免当晚再次要求用户授权，安装版回退为 00:20 已授权的那一版（`4655577`）：同机、同路径、同参数重建后构建哈希一致，经 `open` 启动后 tccd 无不匹配记录，VT9 卡恢复（01:23）。审核修复与稳定签名留在仓库里，待下次更新安装版时切换。
