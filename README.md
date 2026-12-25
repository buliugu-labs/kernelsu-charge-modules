# KernelSU 充电模块 (Xiaomi 13 Pro / nuwa 首发, 通用适配设计)

## charge_power_limit v1.4 — 充电电流限制
- 阀门: `/sys/class/power_supply/battery/constant_charge_current` (电池侧恒流上限, µA)
- 学习模式: 首次安装只读采样不干预, 库仑积分估算真实容量, 换机自动适配
- 强制模式: 安培刻度 0.5~8A + 低电快充分层 + 预热降档 + 高温硬保护
- WebUI: KernelSU 管理器内打开, 双主题

## charge_logger v1.3 — 充电行为采样器
- 5 秒只读采样 → /data/adb/charge_logger.log (1MB 轮转), wake_lock 防打盹
- 电量越限一次性告警 (亮屏/通知/播放器声音), 阈值可配
- WebUI: 状态快照 + 日志尾部 + 告警配置

## 部署
`/data/adb/modules/<id>/` 手动投放 + `chcon u:object_r:system_file:s0`, 或 ksud 安装 zip。
脚本须 LF 无 BOM。救砖模块自保, 与本模块无冲突。

## 许可
AGPL-3.0 —— 随便玩、随便改；改了再分发（或联网提供改进服务）请同样以 AGPL-3.0 开源，福报共享。
