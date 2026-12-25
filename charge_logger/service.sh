#!/system/bin/sh
##########################################################################
# 充电日志记录器 v1.1 — 小米13Pro (nuwa) / KernelSU
#
# v1.1 变更:
#   1. 新增电量告警: alert.conf 设 BELOW/ABOVE 阈值(空=关闭), 越限一次性
#      触发(锁存文件), 告警通道三级兜底: tinyplay 声音 -> 系统通知 -> 振动;
#      WebUI 可设阈值/重置锁存/通道自测(--test-alert)。
#   2. 恢复记录改 setsid 拉起; 采样循环加守护: 子循环意外死亡自动重启。
# v1.0: 只读采样充电相关 sysfs 节点, 周期追加到 /data/adb/charge_logger.log。
##########################################################################

MODDIR=${0%/*}
LOG=/data/adb/charge_logger.log
STOP=$MODDIR/stop
CONF=$MODDIR/alert.conf
LB=$MODDIR/.latched_below
LA=$MODDIR/.latched_above
WAV=$MODDIR/alert.wav
INTERVAL=5
MAXBYTES=1048576

B=/sys/class/power_supply/battery
U=/sys/class/power_supply/usb
Q=/sys/class/qcom-battery

getval() {
  [ -f "$CONF" ] || return 0
  grep "^$1=" "$CONF" 2>/dev/null | tail -n 1 | cut -d= -f2 | tr -d ' \r'
}

# 告警通道配置 (calib 校准结果): SOUND_D=n / WAKE=0|1
CH=$MODDIR/alert_chan.conf
getchan() {
  [ -f "$CH" ] || return 0
  grep "^$1=" "$CH" 2>/dev/null | tail -n 1 | cut -d= -f2 | tr -d ' \r'
}

# 告警: $1=标题 $2=正文; 按 MODE 选通道, 结果记日志
#   MODE=gentle(默认): 亮屏+通知尝试 | MODE=full: +播放器声音(实验) | MODE=silent: 仅亮屏
#   本机现实: shell 级声音/振动通道均被 HyperOS 封锁(扬声器GPIO/UID通道/HAL无入口),
#   亮屏是唯一 100% 可靠通道; 通知为碰运气尝试; 声音靠 miui.player 代播(实验性)。
send_alert() {
  r=""
  mode=$(getval MODE)
  case "$mode" in
    full) use_sound=1 ;;
    silent) use_sound=0; use_notify=0 ;;
    *) use_sound=0; use_notify=1 ;;
  esac
  if [ "$use_sound" = "1" ]; then
    if am start -p com.miui.player -a android.intent.action.VIEW \
      -d "file:///sdcard/Download/charge_alert.wav" -t "audio/wav" >/dev/null 2>&1; then
      r="${r}player+ "
    fi
  fi
  if [ "$use_notify" = "1" ]; then
    if cmd notification post -t "$1" -T "$2" 9001 "charge_logger" >/dev/null 2>&1 \
      || cmd notification post 9001 "charge_logger" "$1" "$2" >/dev/null 2>&1; then
      r="${r}notify+ "
    fi
  fi
  if [ "$(getchan WAKE)" != "0" ]; then
    input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 && r="${r}wake+ "
  fi
  [ -z "$r" ] && r="no-channel"
  echo "=== ALERT fired($mode): $1 / $2 | $r" >>"$LOG" 2>/dev/null
}

# WebUI 自测: 输出各通道状态到 stdout
alert_test() {
  out=""
  [ -e /sys/power/wake_lock ] && out="${out}wake_lock:yes " || out="${out}wake_lock:no "
  if am start -p com.miui.player -a android.intent.action.VIEW \
    -d "file:///sdcard/Download/charge_alert.wav" -t "audio/wav" >/dev/null 2>&1; then
    out="${out}player:launched "
  else
    out="${out}player:fail "
  fi
  if cmd notification post -t "告警通道自测" -T "看到此通知说明通道可用" 9002 "charge_logger" >/dev/null 2>&1; then
    out="${out}notify:posted "
  else
    out="${out}notify:fail "
  fi
  input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 && out="${out}wake:ok " || out="${out}wake:fail "
  echo "$out"
}

if [ "$1" = "--test-alert" ]; then
  alert_test
  exit 0
fi

# 声音通道校准: 逐个 PCM 设备放音, 由人耳确认可闻设备
if [ "$1" = "--calib" ]; then
  echo "=== PCM playback devices ==="
  grep -i playback /proc/asound/pcm 2>/dev/null
  for d in 0 1 2 3; do
    echo "--- now trying tinyplay d$d (listen!) ---"
    if command -v tinyplay >/dev/null 2>&1 && [ -f "$WAV" ]; then
      tinyplay "$WAV" -D 0 -d $d >/dev/null 2>&1 && echo "d$d: exit0" || echo "d$d: exit-fail"
    else
      echo "d$d: no tinyplay/wav"
    fi
    sleep 2
  done
  echo "=== calib done; save with: sh service.sh --set-chan SOUND_D=<n> ==="
  exit 0
fi

# 写告警通道配置: --set-chan KEY=VALUE
if [ "$1" = "--set-chan" ] && [ -n "$2" ]; then
  k=$(echo "$2" | cut -d= -f1)
  if [ -f "$CH" ]; then
    grep -v "^$k=" "$CH" >"$CH.tmp" 2>/dev/null && mv "$CH.tmp" "$CH"
  fi
  echo "$2" >>"$CH"
  echo "chan saved: $2"
  exit 0
fi

# 等待开机完成
until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 2; done
echo "=== LOGGER v1.3 start $(date '+%m-%d %H:%M:%S') ===" >>"$LOG" 2>/dev/null

# 防 doze: 申请 wake lock (内核支持时), 避免采样被系统冻结出空窗
WL=/sys/power/wake_lock
WLU=/sys/power/wake_unlock
if [ -e "$WL" ]; then
  echo charge_logger >"$WL" 2>/dev/null && echo "=== wake_lock acquired" >>"$LOG" 2>/dev/null
else
  echo "=== no wake_lock node, doze gaps possible" >>"$LOG" 2>/dev/null
fi

inner_loop() {
  while true; do
    sleep "$INTERVAL"
    [ -e "$STOP" ] && return 0
    sz=$(wc -c <"$LOG" 2>/dev/null)
    [ -z "$sz" ] && sz=0
    if [ "$sz" -gt "$MAXBYTES" ]; then
      tail -n 4000 "$LOG" >"$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
      echo "=== LOGGER rotated $(date '+%m-%d %H:%M:%S') ===" >>"$LOG" 2>/dev/null
    fi
    cap=$(cat $B/capacity 2>/dev/null)
    {
      echo "T=$(date '+%m-%d %H:%M:%S')"
      echo " sta=$(cat $B/status 2>/dev/null) cap=$cap tmp=$(cat $B/temp 2>/dev/null)"
      echo " ibat=$(cat $B/current_now 2>/dev/null) vbat=$(cat $B/voltage_now 2>/dev/null) ctype=$(cat $B/charge_type 2>/dev/null) fcc=$(cat $B/constant_charge_current 2>/dev/null)"
      echo " ccl=$(cat $B/charge_control_limit 2>/dev/null)/$(cat $B/charge_control_limit_max 2>/dev/null) pw=$(cat $B/power_now 2>/dev/null)"
      echo " uvbus=$(cat $U/voltage_now 2>/dev/null) iusb=$(cat $U/current_now 2>/dev/null) utype=$(cat $U/type 2>/dev/null)"
      echo " rt=$(cat $Q/real_type 2>/dev/null) fcm=$(cat $Q/fastchg_mode 2>/dev/null) fgfc=$(cat $Q/fg1_fastcharge 2>/dev/null) qct=$(cat $Q/quick_charge_type 2>/dev/null)"
      echo " bbv=$(cat $Q/bq2597x_bus_voltage 2>/dev/null) bbc=$(cat $Q/bq2597x_bus_current 2>/dev/null) rcur=$(cat $Q/restrict_cur 2>/dev/null) auth=$(cat $Q/authentic 2>/dev/null)"
    } >>"$LOG" 2>/dev/null

    # ---- 电量告警 (一次性锁存) ----
    case "$cap" in
      '' | *[!0-9]*) continue ;;
    esac
    bl=$(getval BELOW)
    ab=$(getval ABOVE)
    if [ -n "$bl" ] && [ "$cap" -le "$bl" ] && [ ! -e "$LB" ]; then
      touch "$LB" 2>/dev/null
      send_alert "电量 ${cap}% (≤${bl}%)" "放电阈值已到: 可以开始充电测试"
    fi
    if [ -n "$ab" ] && [ "$cap" -ge "$ab" ] && [ ! -e "$LA" ]; then
      touch "$LA" 2>/dev/null
      send_alert "电量 ${cap}% (≥${ab}%)" "充电阈值已到: 本段测试结束"
    fi
  done
}

(
  # 守护: 子循环意外死亡则 5 秒后重启; stop 文件存在则整体退出
  while true; do
    [ -e "$STOP" ] && break
    inner_loop &
    CHILD=$!
    wait "$CHILD"
    [ -e "$STOP" ] && break
    sleep 5
  done
  [ -e "$WLU" ] && echo charge_logger >"$WLU" 2>/dev/null
  echo "=== LOGGER stop-by-file $(date '+%m-%d %H:%M:%S') ===" >>"$LOG" 2>/dev/null
) &
