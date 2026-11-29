# 静态画面误切 Rescue 与 Sender 睡眠后不熄屏（2026-11-29）

## 静态画面被当作断流

桌面不变时 Sender 只以约 2 fps 重发上一帧，而 iMac 两端都用“最近一帧的时间”判断网络画面是否还在：

- Receiver 每秒最多向 Rescue 外壳通报一次帧时间。外壳拿到的帧时间可能已接近 1 秒，再等下一次通报就超过 2 秒，于是盖上 HDMI／无信号页。现在每出现新帧就通报（间隔不小于 250 ms）。
- Sender 的重发定时器与重发间隔同为 500 ms，一次定时器抖动就让间隔翻倍。现在每 250 ms 检查一次。
- 重发原先依赖 ScreenCaptureKit 的 idle 事件；CGDisplayStream 路径没有重发。现在只要 500 ms 没有新画面就重发最近一帧，两条采集路径一致。blank／suspended／stopped 事件和睡眠仍会丢弃缓存。

## Sender 自动睡眠后 iMac 不熄屏

- 屏幕睡眠与系统睡眠通知几乎同时到达时，第二个通知会重发“已睡眠”并立即放行系统睡眠，iMac 的熄屏可能来不及确认。现在同一状态的请求在途时不再重发，系统睡眠等待原请求的回执（仍最多 2 秒）。
- 后台唤醒的判断原先只看 `CGDisplayIsAsleep`。只有虚拟显示器的 Sender 上这个判断不可靠，后台唤醒会点亮 iMac。现在系统唤醒还要求键鼠输入晚于入睡时刻；`screensDidWakeNotification` 仍直接恢复。没有该通知时每秒复查，直到恢复或再次睡眠。

## 验证情况

- 已在 Linux 上通过：`RescueReceiver/tests/run_tests.sh`。
- 需要 macOS：Sender XCTest（`TBCaptureContinuityTests` 新增 3 项）、Receiver 编译。
- 需要真机：静态桌面长时间停留、Sender 空闲自动睡眠、后台唤醒、键鼠与电源键唤醒。
