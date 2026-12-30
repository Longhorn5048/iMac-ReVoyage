# Sender 唤醒后 iMac 黑屏：Receiver 电源恢复修复

## 更新

本次更新 iMac 上的 **Rescue 0.1.2（build 3）**，它负责执行 Receiver 请求的屏幕电源操作。解压 `iMac-ReVoyage-Wake-Fix-20261010.zip`，在 iMac 执行 `Receiver/install_receiver.command`，或通过已有 Sender 的 Receiver 远程更新入口选择完整 ZIP。

安装包以 2026-10-09 Alpha 为基础，仅重新编译 Rescue；Sender、Receiver 主程序、扬声器驱动 1.2、媒体与存储组件沿用该 Alpha 的版本。本次唤醒修复无需在 Mac mini 重装 Sender 或扬声器驱动。源码快照保留基础包，覆盖本轮 Rescue 文件及说明；清单记录基础包校验值与重新编译的组件。

## 已确认的代码缺口

- 原控制器忽略 `IOPMAssertionDeclareUserActivity` 的返回值，只根据防息屏断言是否存在回报唤醒成功。防息屏断言不能点亮已经熄灭的屏幕。系统拒绝亮屏时，这可能让 Sender 提前结束恢复。
- 原控制器仅记录自身 `pmset` 的完成结果，没有处理 macOS 的屏幕睡眠／唤醒通知；物理息屏晚于亮屏请求时，缓存可能仍认为屏幕已唤醒。
- 整机防空闲睡眠断言只在启动时创建一次，失败后不重试。

## 修复行为

- 亮屏与防息屏调用成功后才回报操作接受；失败回报拒绝，并在下一次一秒轮询继续尝试。日志按错误变化记录 `Display wake result`，便于区分亮屏调用与防息屏断言失败。
- 监听 macOS 屏幕息屏、亮屏及系统唤醒通知，按当前电源意图重新执行亮屏；手动息屏及 Sender 睡眠意图继续优先。
- 复用并更新用户活动断言 ID，息屏时释放它；整机保活创建失败时自动重试，不修改系统节能设置。

API 行为依据 Apple 的 [用户活动声明](https://developer.apple.com/documentation/iokit/1557127-iopmassertiondeclareuseractivity) 与 [防显示器空闲睡眠断言](https://developer.apple.com/documentation/iokit/kiopmassertiontypepreventuseridledisplaysleep) 文档。成功回执表示系统接受调用，不等同于实测背光已亮。

## 验证与边界

亮屏失败替身测试在修复前失败、修复后通过；测试不调用真实电源操作。覆盖亮屏失败及自动重试、防息屏创建失败、迟到息屏通知、手动息屏不被通知覆盖、用户活动 ID 复用及释放、整机保活失败重试。原有异步息屏、过期与迟到回执、重启恢复用例继续通过。Rescue 的 75 项状态检查及采集设备选择测试通过；Intel/macOS 10.15 编译与本地签名校验通过。

尚未执行目标双机睡眠测试，不能确认上述缺口就是该设备偶发故障的唯一原因。如果故障发生时 Sender 显示断开／重连、iMac 整机已经睡眠，则还需核对 iMac 端服务与保活日志；本次未新增 Wake-on-LAN，不能通过网络唤醒已完全停机的 Receiver。

复测时让 Sender 分别睡眠 5 秒、超过 10 秒及较长时间，观察 iMac 是否自动亮屏和恢复串流；另测快速睡眠／唤醒及手动息屏后唤醒。失败时记录 Sender 的连接状态、时间及 Rescue 日志中的 `Display wake result`。
