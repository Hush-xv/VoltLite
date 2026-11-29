# 给 Voltide 上游的资料

> 以下两份内容已于 2026-11-29 以 Hush-xv 的身份提交给 [sdparklab/Voltide](https://github.com/sdparklab/Voltide),此处保留原文存档。
>
> - **已提交 · PR #63 评论**(雷柏 VT9 两个 PID + 原始帧):https://github.com/sdparklab/Voltide/pull/63#issuecomment-7253920721
> - **已提交 · Issue #65**(罗技三个问题):https://github.com/sdparklab/Voltide/issues/65
> - **已提交 · Issue #66**(提议由 Voltide 项目维护 macOS 版):https://github.com/sdparklab/Voltide/issues/66
> 所有数据都是 2026-11-29 在 macOS 上用 IOKit 直接读 HID 报告得到的(未在 Windows 上验证),帧格式与上游 `LogitechProvider.cs` / `RapooProvider.cs` 的描述一致。

---

## 一、PR #63 的评论:补充雷柏 VT9 两个 PID 的实测报文

对应 PR:[#63 feat: 适配迈从 G87 V3、雷柏 24AE 接收器、飞智 Vader 5 Pro(附原始报文)](https://github.com/sdparklab/Voltide/pull/63)

已作为该 PR 的评论发布(它与本数据是同款 0x07 / 19 字节帧)。若 PR 作者未采纳,可待其合并后另提小 PR 把两个 PID 加进 `RapooProvider.cs` 的型号表。

### 已发布的评论文本

> 补充两个雷柏 PID 的实测数据,与该 PR 是同款 0x07 / 19 字节帧:
>
> **设备**:雷柏 VT9
> - 2.4G 接收器:`VID 0x24AE / PID 0x1414`
> - 有线直连(鼠标本体):`VID 0x24AE / PID 0x4614`
>
> **原始报文**(来自接收器 `0x1414`,被动上报,约 3 秒一帧):
>
> ```
> 07 10 03 AA 05 AA 05 01 64 00 03 01 00 14 46 11 00 01 B6
> 07 10 03 AA 05 AA 05 01 64 00 03 01 00 14 46 11 00 01 B4
> 07 10 03 AA 05 AA 05 01 64 00 03 01 00 14 46 11 00 01 B5
> ```
>
> - `byte[7] = 0x01`(电池放电),`byte[8] = 0x64`(100%),与 PR 描述一致
> - 末字节在其余字节完全相同的连续帧之间会变化(B4 / B5 / B6 / B8 / B1 都见过),看起来不是固定校验和,建议不要校验它
> - 与 PR 里的示例帧 `07 20 03 4C …` 相比,`byte[1]` 是 `0x10` 而不是 `0x20`,`byte[15..16]` 是 `11 00` 而不是 `01 02`,含义未知,仅供参考
> - 帧出现在接收器的接口 1(`mi_01`)上
>
> 有线 `0x4614`:同样是 0x07 开头的 19 字节帧,`byte[8]` 解析正确(读到 100%),但当时的原始字节没有留存,建议实机复核后再收录。
>
> 说明:以上是在 macOS 上直接读取 input report 得到的,没有在 Windows 上验证。

---

## 二、新 Issue:LogitechProvider 在 Logi Bolt 接收器 + 键盘上的三个问题

已作为新 Issue 提交;第 3 点与 [#25 鼠标型号识别错误](https://github.com/sdparklab/Voltide/issues/25)是同一类问题,可在该 Issue 下补一条链接。

### 已发布的 Issue 文本

**标题**:`LogitechProvider:Logi Bolt 接收器(046D:C548)+ MX Keys Mini 实测发现的三个问题`

> **环境**:Logi Bolt 接收器 `046D:C548` + MX Keys Mini for Business。在 macOS 上用与 `LogitechProvider.cs` 相同的 HID++ 2.0 帧格式直接通信(swId 同样取 0x0E),未在 Windows 上验证,供参考。
>
> ### 1. `MaxScanIndex = 4` 会漏掉 Bolt 接收器上的设备
>
> 这把键盘配对在**槽位 5**。槽位 1~4 扫描时不会超时——接收器约 1ms 就回一个短报告错误帧:
>
> ```
> TX 11 01 00 1E 00 00        RX 10 01 8F 00 1E 04 00
> TX 11 02 00 1E 00 00        RX 10 02 8F 00 1E 04 00
> …
> TX 11 05 00 1E 00 00        RX 11 05 00 1E 04 05 00 …   ← 键盘在这里
> ```
>
> 建议:扫到 6;并且把 `0x8F` 错误帧当作"该槽位无设备"立即跳过——否则 `ScanBudget = 3600` 只够 4 个槽位各等满 `WakeDeadline`。
>
> ### 2. `WakeDeadline = 1100` 对键盘不够,应答会在超时后才到
>
> ```
> TX 11 05 00 1E 00 00        (等满 1100ms,无应答 → 判定无设备)
> RX 11 05 00 1E 04 05 00 …   (刚超时就到了)
> ```
>
> 实测这把键盘空闲后进入无线休眠,唤醒应答需要 **约 1~1.5 秒(多数在 1.1 秒以上)**。我按相同流程实现时(已知槽位免 ping → `GetFeature` 350/500ms 两次),设备明明在用却一直被判定为"设备休眠";而迟到的应答滞留在读取缓冲里被丢弃,下一轮又从头唤醒。
>
> 建议:对键盘类或 Bolt 设备把 `WakeDeadline` 提高到 2500ms 左右;超时后给迟到的应答留一小段宽限,或者在下一轮读取开头先把它取出来用。
>
> ### 3. `ResolveLogitechModel` 把 `0xC548` 固定映射成 M750M,不可靠
>
> `0xC548` 是通用 Logi Bolt 接收器,上面可以是任何设备(这里是 MX Keys Mini)。HID++ 2.0 的 feature `0x0005`(DeviceTypeAndName)可以直接读到真名:
>
> ```
> GetFeature(0x0005)      → RX 11 05 00 0E 03 00 …            feature 索引 = 3
> func 0                  → RX 11 05 03 0E 19 00 …            名字长度 = 25
> func 1, index 0x00      → RX 11 05 03 1E 4D 58 20 4B 65 79 73 20 4D 69 6E 69 20 66 6F 72   "MX Keys Mini for"
> func 1, index 0x10      → RX 11 05 03 1E 20 42 75 73 69 6E 65 73 73 00 …                     " Business"
> ```
>
> 每块最多 16 字节,按长度字段循环读到头即可。建议先读 `0x0005`,失败再回退到 PID 映射表。
>
> ### 附:其余帧,供核对
>
> ```
> GetFeature(0x1000)      → RX 11 05 00 0E 00 00 …   索引 0(无此 feature)
> GetFeature(0x1004)      → RX 11 05 00 0E 07 00 …   索引 7
> 电量(feat 7, func 1)    → RX 11 05 07 1E 5A 08 …   0x5A = 90%,flags = 0x08
> ```
>
> `flags = 0x08` 按现有 `bat[5] & 0x01` 的判定为"放电";OpenLogi 对同一字节的解释是 bit7 表示外接电源、清零即放电,结论一致,这一点不需要改。

---

## 三、Issue #66:提议由 Voltide 项目维护 macOS 版

**建议做法**:已作为新 Issue 提交。

**标题**:`[提议] macOS 移植版已可用:是否有兴趣由 Voltide 项目来维护?`

### 已发布的 Issue 文本

> 先说清楚：**完全看你的意愿，不感兴趣也完全没关系**。发这个 Issue 只是告知一下现状，并听听你的想法。
>
> Voltide 目前只有 Windows 版。我照着它的卡片设计和协议规格做了一个 macOS 移植版，已经可以日常使用：
>
> - 仓库：https://github.com/Hush-xv/VoltLite（Swift + AppKit + IOKit，MIT；README 和 NOTICE 里注明了源自 Voltide）
> - 已真机验证：雷柏 VT9（2.4G / 有线）、罗技 HID++ 2.0（Logi Bolt + MX Keys Mini）；其余厂商按上游协议移植，未实机验证
> - 移植过程中发现的几个协议问题已另外提交：#65、PR #63 的评论
>
> macOS 版和上游没有共用代码（平台、语言、UI 栈都不同），没法作为 PR 合进来，所以目前是独立仓库。
>
> **想请教的是**：你有没有兴趣让 macOS 版成为 Voltide 的一部分、由你来维护？如果愿意，我可以：
>
> 1. 把仓库 `Hush-xv/VoltLite` 转到你的名下（或你的组织）；或者
> 2. 给你协作者权限，共同维护
>
> 两种方式都由你定。无论哪种，卡片设计、闪电路径和协议规格都来自你的工作，这些署名会一直保留。
