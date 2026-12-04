# VoltLite

Voltide 的 macOS 移植版:菜单栏显示 2.4G 无线外设电量的轻量工具,无需厂商软件。

> 状态:**早期版本(0.1.0),自用为主**。目前只有雷柏 VT9 和罗技 HID++ 两条链路在真机上验证过,其余厂商是按上游协议移植、未经实机确认。开发与测试环境为 macOS 27 / Apple Silicon。

## 界面演示

以下截图为**模拟数据**,由演示模式(见下文)生成;型号取自上游支持的设备列表,不代表已在 VoltLite 中验证。

三档状态:89% 放电(绿)/ 47% 中等电量(黄)/ 95% 设备休眠(保留最后读数并变暗)。

![三台设备:89% 放电、47% 中等电量、95% 休眠](docs/demo-3-devices.png)

充电中 / 12% 低电量(红)/ 未连接(从未上报,显示 `--`)。

![充电中、低电量、未连接三种状态](docs/demo-states.png)

超过 3 台时同屏 3 张,卡片下方的分页点表示总页数与当前位置,可点击跳转;每 9 秒自动轮播一页。

![四台设备,第 1 页](docs/demo-4-devices.png)

![四台设备,第 2 页](docs/demo-4-devices-page2.png)

## 与 Voltide 的关系

本项目移植自 [sdparklab/Voltide](https://github.com/sdparklab/Voltide)(Windows,MIT © 2026 Joko)。卡片的几何、配色、闪电路径和各厂商协议规格均取自上游源码;UI、设备访问层为 macOS 原生实现(AppKit + SwiftUI + IOKit),与上游代码库没有共用代码。本项目与上游作者无关,未获其背书。

## 功能

- 左键菜单栏图标打开面板,点面板外关闭;右键弹出设备菜单
- 卡片:品牌 / 型号 / 电量 / 状态 / 协议 / 时间;液面随电量注满并缓慢波动;三档配色(≥50% 绿、20~49% 黄、<20% 红);满电显示 `Full`
- 休眠时保留最后读数并变暗;从未上报的设备显示 `--`
- 超过 3 台:同屏 3 张,横向滚动、每 9 秒自动轮播、分页点可点击跳转
- 刷新间隔 15s / 30s / 90s 可选并记忆;开机自启开关;设备插拔自动跟随
- 非独占方式打开设备,可与 Logi Options+ 等官方软件共存;只发送查询类报告,不修改设备配置

## 设备支持

| 设备 | 状态 | 说明 |
| --- | --- | --- |
| 雷柏 VT9(2.4G 接收器 `24AE:1414`、有线 `24AE:4614`) | ✅ 真机验证 | 接收器约 3 秒被动上报一帧 0x07 / 19 字节,无需查询 |
| 罗技 HID++ 2.0(`046D:C548` 等)——MX Keys Mini for Business、MX Anywhere 3S for Business | ✅ 真机验证 | 同一接收器多设备(按槽位区分);槽位扫描到 6;设备名通过 feature 0x0005 读取 |
| 罗技 LIGHTSPEED / Unifying 接收器、G304 / GPW3 等 | ⚠️ 协议同上,未实机验证 | 上游已验证的型号,协议相同 |
| 迈丛 MCHOSE 键盘(`258A`,20 字节帧) | ⚠️ 按上游协议移植,未验证 | |
| 前行者 EWEADN A5 Pro(`258A:0138`) | ⚠️ 按上游协议移植,未验证 | |
| 上游其余厂商(Vxe、达尔优、雷蛇、ROG、手柄等) | ❌ 未移植 | 规格骨架已提取,待逐家补充 |

如果你有对应设备并愿意帮忙验证,欢迎提 Issue 附上现象。

## 使用

```bash
./build.sh                 # 产物在 build/VoltLite.app
cp -R build/VoltLite.app ~/Applications/
```

需要 Xcode Command Line Tools(Swift)。把 `VoltLite.app` 放进 `~/Applications` 后直接运行即可;要开机启动,在右键菜单里勾选"开机自启"(登记的是当前路径,移动 App 后需重新勾选一次)。

本地构建默认使用临时签名，每次构建签名都会变，macOS 会把新构建当成另一个 App。更新 App 后如果雷柏鼠标仍可用、但 VT9 卡片消失，请在“系统设置 → 隐私与安全 → 输入监控”中移除旧的 VoltLite 条目，重新添加当前 `~/Applications/VoltLite.app`，再退出并重开 App（右键菜单里的提示行可以直接打开这个面板）。授权可能随签名变化而失效；直接从终端运行时，终端本身也可能需要输入监控权限。

一劳永逸的办法是运行一次 `tools/make-signing-identity.sh`，在本机创建自签签名身份。之后 `build.sh` 会改用它签名，重新构建不再丢失授权；切换后的第一个构建仍需重新授权一次。

排查问题时用诊断构建:`./build.sh --debug`,运行时把 stderr 重定向到文件即可看到每轮轮询的记录。
诊断构建还可运行 `build/VoltLite.app/Contents/MacOS/VoltLite --self-test` 检查固定协议帧；真机检查步骤见 [回归清单](docs/hardware-regression.md)。

演示模式不读取真实设备,只显示模拟卡片:

```bash
open build/VoltLite.app --args --demo          # 三台设备
open build/VoltLite.app --args --demo=4        # 四台设备:同屏 3 张 + 分页点
open build/VoltLite.app --args --demo=states   # 充电中 / 低电量 / 未连接
```

演示模式下面板不会因点击外部而关闭(左键托盘图标可开关),可以和正在运行的正式实例并存。上面的演示截图就是用这三种模式生成的。

## 行为说明

- **被动型设备**(雷柏):设备自己上报,面板实时更新。
- **查询型设备**(罗技等):按所选间隔发送查询。设备空闲约 1 秒就进入无线休眠,之后任何请求都要 0.6~1.5 秒才应答,所以每轮对每个槽位先 ping 唤醒(时限 2.5 秒)、应答后立刻读取;真正无应答的才显示为休眠。
- 接收器重新插拔后,设备卡片会立即以占位形式出现;键盘需要几秒到半分钟才会重新关联到接收器,这取决于设备本身。

## 已知限制

- 状态行的中文字体使用系统 PingFang(上游用的汉仪旗黑为商业字体,未嵌入)
- 面板固定同屏 3 张卡片;设备很多时靠滚动和分页点浏览
- 型号名过长时截断显示(如 `MX Keys Mini for Busine…`),以保证不压到闪电
- 部署目标为 macOS 15.0（下限由 SwiftUI 的滚动几何 API 决定），但只在 macOS 27 / Apple Silicon 上测试过；15 到 26 上的行为未经验证
- 多数厂商未经实机验证(见上表)

## 目录

```
Sources/main.swift       应用入口:菜单栏、面板、卡片渲染、雷柏监听
Sources/Providers.swift  多厂商引擎(规格表)与罗技 HID++ 2.0 会话
Resources/fonts/         Montserrat(上游使用的拉丁字体)
build.sh                 构建脚本
docs/                    演示截图(模拟数据)
tools/                   开发期用的探测与诊断脚本,以及创建自签签名身份的脚本
docs/upstream-contributions/  已提交给 Voltide 上游的资料存档
```

## 许可证

MIT,见 [LICENSE](LICENSE)。第三方声明见 [NOTICE.md](NOTICE.md):Voltide(MIT,原文见 `LICENSES/Voltide-LICENSE.txt`)、Montserrat(SIL OFL 1.1,见 `LICENSES/Montserrat-OFL.txt`)。
