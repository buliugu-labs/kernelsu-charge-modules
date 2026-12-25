#!/system/bin/sh
##########################################################################
# sys_logger 系统黑匣子 v2.0 — 小米13Pro (nuwa) / KernelSU
#
# v2.0 变更 (基于 v1.4 charge_logger 原地升级, 旧电池日志/告警原样保留):
#   1. 新增黑匣子 JSONL 遥测: /data/adb/blackbox.jsonl (+.1/.2/.3 轮转)
#   2. 双层采样: 快档(BB_FAST 秒, 纯 sysfs/proc, 不碰 dumpsys):
#      cpu/mem+zram/gpu/therm/batt; 中档(BB_MED 秒, dumpsys 系):
#      wake/rot/focus/wifi/cell/light
#   3. 事件档: boot / 前台应用切换 / dropbox 新崩溃·ANR·WTF (滤噪音 tag)
#   4. blackbox.conf 可选模块: BB_MODS/BB_EVENTS 逗号列表, 删谁停谁
#   5. 每字段缺失写 null, 双机兼容 (13P 无卡 cell=null, 15U 有真值)
# v1.4: WebUI 全新造型; 告警阈值可配; wake_lock 防打盹; 守护循环
##########################################################################

MODDIR=${0%/*}
LOG=/data/adb/charge_logger.log
BB=/data/adb/blackbox.jsonl
STOP=$MODDIR/stop
CONF=$MODDIR/alert.conf
BBCONF=$MODDIR/blackbox.conf
LB=$MODDIR/.latched_below
LA=$MODDIR/.latched_above
WAV=$MODDIR/alert.wav
INTERVAL=5
MAXBYTES=1048576

B=/sys/class/power_supply/battery
U=/sys/class/power_supply/usb
Q=/sys/class/qcom-battery
K=/sys/class/kgsl/kgsl-3d0
Z=/sys/block/zram0
TH=/sys/class/thermal

getval() {
  [ -f "$1" ] || return 0
  grep "^$2=" "$1" 2>/dev/null | tail -n 1 | cut -d= -f2 | tr -d ' \r'
}

# ---- 黑匣子配置 (每 tick 一次 builtin 读入缓存, 避免 fork 风暴) ----
bb() { getval "$BBCONF" "$1"; }
BB_ON=1; BB_FASTD=5; BB_MEDD=30; BB_MODSD=""; BB_EVENTSD=""; BBMBD=8; BBKEPD=3; BBLIGHTD=0
conf_load() {
  BB_ON=1; BB_FASTD=$INTERVAL; BB_MEDD=30; BB_MODSD=""; BB_EVENTSD=""; BBMBD=8; BBKEPD=3; BBLIGHTD=0
  [ -f "$BBCONF" ] || return 0
  while IFS='=' read -r k v; do
    v=${v%$'\r'}
    case "$k" in
      '' | \#*) continue ;;
    esac
    case "$k" in
      BB) BB_ON=$v ;;
      BB_FAST) BB_FASTD=$v ;;
      BB_MED) BB_MEDD=$v ;;
      BB_MODS) BB_MODSD=$v ;;
      BB_EVENTS) BB_EVENTSD=$v ;;
      BB_MB) BBMBD=$v ;;
      BB_KEEP) BBKEPD=$v ;;
      BB_LIGHT) BBLIGHTD=$v ;;
    esac
  done <"$BBCONF"
}
has_mod() { case ",$BB_MODSD," in *",$1,"*) return 0 ;; esac; return 1; }
has_ev() { case ",$BB_EVENTSD," in *",$1,"*) return 0 ;; esac; return 1; }

# ---- JSON 小工具 ----
jesc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n\r'; }
jnum() { case "$1" in ''|*[!0-9.-]*) printf 'null' ;; *) printf '%s' "$1" ;; esac; }
J=""
jput() {
  [ -n "$J" ] && J="$J,"
  J="$J\"$1\":$2"
}
ts() { date +%s; }
dt() { date '+%Y-%m-%d %H:%M:%S'; }
emit() { printf '%s\n' "$1" >>"$BB" 2>/dev/null; }

# ---- 快档采样器 ----
CPU_PT=-1; CPU_PI=-1
cpu_now() {
  read -r _cu u n s i w q sq st gn rest < /proc/stat
  tot=$((u + n + s + i + w + q + sq + st))
  idle=$((i + w))
  if [ "$CPU_PT" -ge 0 ]; then
    dt2=$((tot - CPU_PT)); di=$((idle - CPU_PI))
    if [ "$dt2" -gt 0 ] && [ "$di" -ge 0 ]; then
      CPU_PCT=$(awk -v d="$di" -v t="$dt2" 'BEGIN{printf "%.1f", 100*(1-d/t)}')
    else
      CPU_PCT=""
    fi
  else
    CPU_PCT=""
  fi
  CPU_PT=$tot; CPU_PI=$idle
  read -r L1 L2 L3 rest < /proc/loadavg
}

mem_now() {
  mt=""; ma=""; mf=""
  while read -r k v u rest; do
    case "$k" in
      MemTotal:) mt=$((v / 1024)) ;;
      MemAvailable:) ma=$((v / 1024)) ;;
      MemFree:) mf=$((v / 1024)) ;;
    esac
  done </proc/meminfo
  zo=""; zc=""
  if [ -r "$Z/mm_stat" ]; then
    read -r zo2 zc2 zm2 rest <"$Z/mm_stat"
    zo=$((zo2 / 1048576)); zc=$((zc2 / 1048576))
  fi
}

gpu_now() {
  read -r gb gbrest <"$K/gpu_busy_percentage" 2>/dev/null
  read -r gc gcrest <"$K/gpuclk" 2>/dev/null
  gcmhz=""
  [ -n "$gc" ] && gcmhz=$((gc / 1000000))
}

therm_json() {
  tc=""; tg=""; tsk=""
  for z in "$TH"/thermal_zone*/type; do
    [ -f "$z" ] || continue
    read -r n <"$z"
    read -r tv <"${z%type}temp" 2>/dev/null
    [ -n "$tv" ] || continue
    case "$tv" in ''|*[!0-9-]*) continue ;; esac
    [ "$tv" -gt 0 ] || continue
    d=$(awk -v t="$tv" 'BEGIN{printf "%.1f", t/1000}')
    case "$n" in
      *cpu*|*CPU*) [ -z "$tc" ] && tc=$d ;;
      *gpu*|*GPU*) [ -z "$tg" ] && tg=$d ;;
      *skin*|*Skin*) [ -z "$tsk" ] && tsk=$d ;;
    esac
  done
  p=""
  [ -n "$tc" ] && p="$p\"cpu\":$tc,"
  [ -n "$tg" ] && p="$p\"gpu\":$tg,"
  [ -n "$tsk" ] && p="$p\"skin\":$tsk,"
  printf '{%s}' "${p%,}"
}

batt_read() {
  read -r b_cap <"$B/capacity" 2>/dev/null
  read -r b_sta <"$B/status" 2>/dev/null
  read -r b_tmp <"$B/temp" 2>/dev/null
  read -r b_ibat <"$B/current_now" 2>/dev/null
  read -r b_vbat <"$B/voltage_now" 2>/dev/null
  read -r b_ctype <"$B/charge_type" 2>/dev/null
  read -r b_fcc <"$B/constant_charge_current" 2>/dev/null
  read -r b_ccl <"$B/charge_control_limit" 2>/dev/null
  read -r b_cclmax <"$B/charge_control_limit_max" 2>/dev/null
  read -r b_pw <"$B/power_now" 2>/dev/null
  read -r b_uvb <"$U/voltage_now" 2>/dev/null
  read -r b_iusb <"$U/current_now" 2>/dev/null
  read -r b_utype <"$U/type" 2>/dev/null
  read -r b_rt <"$Q/real_type" 2>/dev/null
  read -r b_fcm <"$Q/fastchg_mode" 2>/dev/null
  read -r b_fgfc <"$Q/fg1_fastcharge" 2>/dev/null
  read -r b_qct <"$Q/quick_charge_type" 2>/dev/null
  read -r b_bbv <"$Q/bq2597x_bus_voltage" 2>/dev/null
  read -r b_bbc <"$Q/bq2597x_bus_current" 2>/dev/null
  read -r b_rcur <"$Q/restrict_cur" 2>/dev/null
  read -r b_auth <"$Q/authentic" 2>/dev/null
}

# ---- 中档采样器 ----
med_now() {
  wk=$(timeout 5 dumpsys power 2>/dev/null | grep -m1 -oE 'mWakefulness=[A-Za-z]+' | cut -d= -f2)
  rot=$(timeout 5 dumpsys display 2>/dev/null | grep -m1 -oE 'mCurrentOrientation=[0-9]+' | cut -d= -f2)
  foc=$(timeout 5 dumpsys window 2>/dev/null | grep -m1 'mCurrentFocus=' | grep -oE 'u0 [^} ]+' | cut -d' ' -f2 | cut -d/ -f1)
  wrssi=""; wmb=""; wfr=""; wssid=""; wtx=""; wretr=""; wlost=""
  ws=$(timeout 5 cmd wifi status 2>/dev/null)
  case "$ws" in
    *"Wifi is connected"*)
      wrssi=$(printf '%s' "$ws" | grep -m1 'RSSI:' | sed -E 's/.*RSSI: (-?[0-9]+).*/\1/')
      wmb=$(printf '%s' "$ws" | grep -m1 'Link speed:' | sed -E 's/.*Link speed: ([0-9]+).*/\1/')
      wfr=$(printf '%s' "$ws" | grep -m1 'Frequency:' | sed -E 's/.*Frequency: ([0-9]+).*/\1/')
      wssid=$(printf '%s' "$ws" | grep -m1 -oE 'SSID: "[^"]*"' | sed 's/^SSID: "//; s/"$//')
      wtx=$(printf '%s' "$ws" | grep -m1 'successfulTxPackets:' | sed -E 's/.*successfulTxPackets: ([0-9]+).*/\1/')
      wretr=$(printf '%s' "$ws" | grep -m1 'retriedTxPackets:' | sed -E 's/.*retriedTxPackets: ([0-9]+).*/\1/')
      wlost=$(printf '%s' "$ws" | grep -m1 'lostTxPackets:' | sed -E 's/.*lostTxPackets: ([0-9]+).*/\1/')
      ;;
  esac
  cellraw=$(timeout 5 dumpsys telephony.registry 2>/dev/null | grep -m1 'mSignalStrength=' | cut -c1-160)
  lux=""
  if [ "$BBLIGHTD" = "1" ]; then
    lux=$(timeout 5 dumpsys sensorservice 2>/dev/null | awk '/Ambient Light Sensor Raw Data/{f=1} f&&/ts=/{last=$0} END{print last}' | sed -E 's/.*ts=[0-9.]+, wall=[0-9:.]+\) ([0-9.]+),.*/\1/')
  fi
}

db_count() { timeout 5 dumpsys dropbox 2>/dev/null | grep -cE '^20[0-9][0-9]-[0-9][0-9]-[0-9][0-9] '; }

# ---- 轮转 ----
bb_rotate() {
  bbmax=$BBMBD; case "$bbmax" in ''|*[!0-9]*) bbmax=8 ;; esac
  bbkeep=$BBKEPD; case "$bbkeep" in ''|*[!0-9]*) bbkeep=3 ;; esac
  bbmax=$((bbmax * 1048576))
  sz=$(wc -c <"$BB" 2>/dev/null); [ -z "$sz" ] && sz=0
  [ "$sz" -le "$bbmax" ] && return 0
  i=$bbkeep
  rm -f "$BB.$i" 2>/dev/null
  while [ "$i" -gt 1 ]; do
    j=$((i - 1))
    [ -f "$BB.$j" ] && mv "$BB.$j" "$BB.$i"
    i=$j
  done
  mv "$BB" "$BB.1"
  : >"$BB"
  emit "{\"ts\":$(ts),\"dt\":\"$(dt)\",\"ev\":\"rotate\",\"mb\":$((bbmax / 1048576))}"
}

# ---- v1.4 告警系统 (原样保留) ----
CH=$MODDIR/alert_chan.conf
getchan() {
  [ -f "$CH" ] || return 0
  grep "^$1=" "$CH" 2>/dev/null | tail -n 1 | cut -d= -f2 | tr -d ' \r'
}

send_alert() {
  r=""
  mode=$(getval "$CONF" MODE)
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

if [ "$1" = "--set-chan" ] && [ -n "$2" ]; then
  k=$(echo "$2" | cut -d= -f1)
  if [ -f "$CH" ]; then
    grep -v "^$k=" "$CH" >"$CH.tmp" 2>/dev/null && mv "$CH.tmp" "$CH"
  fi
  echo "$2" >>"$CH"
  echo "chan saved: $2"
  exit 0
fi

# 黑匣子自述: 当前配置快照 (排障用)
if [ "$1" = "--bb-info" ]; then
  conf_load
  echo "BB=$BB_ON FAST=$BB_FASTD MED=$BB_MEDD"
  echo "MODS=$BB_MODSD"
  echo "EVENTS=$BB_EVENTSD"
  echo "MB=$BBMBD KEEP=$BBKEPD LIGHT=$BBLIGHTD"
  wc -c <"$BB" 2>/dev/null
  exit 0
fi

# 等待开机完成
until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 2; done
echo "=== LOGGER v2.0 start $(date '+%m-%d %H:%M:%S') ===" >>"$LOG" 2>/dev/null

# 防 doze: 申请 wake lock
WL=/sys/power/wake_lock
WLU=/sys/power/wake_unlock
if [ -e "$WL" ]; then
  echo sys_logger >"$WL" 2>/dev/null && echo "=== wake_lock acquired" >>"$LOG" 2>/dev/null
else
  echo "=== no wake_lock node, doze gaps possible" >>"$LOG" 2>/dev/null
fi

emit "{\"ts\":$(ts),\"dt\":\"$(dt)\",\"ev\":\"boot\",\"ver\":\"2.0\",\"up\":$(cut -d. -f1 /proc/uptime)}"

PREV_FOCUS=""
DBC=-1
SEC=0

inner_loop() {
  while true; do
    conf_load
    bbi=$BB_FASTD; case "$bbi" in ''|*[!0-9]*) bbi=$INTERVAL ;; esac
    [ "$bbi" -lt 1 ] && bbi=$INTERVAL
    sleep "$bbi"
    [ -e "$STOP" ] && return 0
    bbon=$BB_ON

    # ---- v1.4 电池日志 + 轮转 + 告警 (原样) ----
    sz=$(wc -c <"$LOG" 2>/dev/null)
    [ -z "$sz" ] && sz=0
    if [ "$sz" -gt "$MAXBYTES" ]; then
      tail -n 4000 "$LOG" >"$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
      echo "=== LOGGER rotated $(date '+%m-%d %H:%M:%S') ===" >>"$LOG" 2>/dev/null
    fi
    batt_read
    {
      echo "T=$(date '+%m-%d %H:%M:%S')"
      echo " sta=$b_sta cap=$b_cap tmp=$b_tmp"
      echo " ibat=$b_ibat vbat=$b_vbat ctype=$b_ctype fcc=$b_fcc"
      echo " ccl=$b_ccl/$b_cclmax pw=$b_pw"
      echo " uvbus=$b_uvb iusb=$b_iusb utype=$b_utype"
      echo " rt=$b_rt fcm=$b_fcm fgfc=$b_fgfc qct=$b_qct"
      echo " bbv=$b_bbv bbc=$b_bbc rcur=$b_rcur auth=$b_auth"
    } >>"$LOG" 2>/dev/null

    case "$b_cap" in
      '' | *[!0-9]*) : ;;
      *)
        bl=$(getval "$CONF" BELOW)
        ab=$(getval "$CONF" ABOVE)
        if [ -n "$bl" ] && [ "$b_cap" -le "$bl" ] && [ ! -e "$LB" ]; then
          touch "$LB" 2>/dev/null
          send_alert "电量 ${b_cap}% (≤${bl}%)" "放电阈值已到: 可以开始充电测试"
        fi
        if [ -n "$ab" ] && [ "$b_cap" -ge "$ab" ] && [ ! -e "$LA" ]; then
          touch "$LA" 2>/dev/null
          send_alert "电量 ${b_cap}% (≥${ab}%)" "充电阈值已到: 本段测试结束"
        fi
        ;;
    esac

    # ---- v2.0 黑匣子 ----
    [ "$bbon" != "1" ] && continue
    NOWTS=$(ts); NOWDT=$(dt)
    J=""
    if has_mod cpu; then
      cpu_now
      jput cpu "{\"pct\":$(jnum "$CPU_PCT"),\"l1\":$(jnum "$L1"),\"l2\":$(jnum "$L2"),\"l3\":$(jnum "$L3")}"
    fi
    if has_mod mem; then
      mem_now
      jput mem "{\"total_mb\":$(jnum "$mt"),\"avail_mb\":$(jnum "$ma"),\"free_mb\":$(jnum "$mf"),\"zram_orig_mb\":$(jnum "$zo"),\"zram_compr_mb\":$(jnum "$zc")}"
    fi
    if has_mod gpu; then
      gpu_now
      jput gpu "{\"busy\":$(jnum "$gb"),\"mhz\":$(jnum "$gcmhz")}"
    fi
    if has_mod therm; then
      jput therm "$(therm_json)"
    fi
    if has_mod batt; then
      bj=""
      bput() {
        k=$1; v=$2
        [ -n "$bj" ] && bj="$bj,"
        bj="$bj\"$k\":$v"
      }
      bput cap "$(jnum "$b_cap")"
      bput tmp "$(jnum "$b_tmp")"
      bput ibat "$(jnum "$b_ibat")"
      bput vbat "$(jnum "$b_vbat")"
      bput fcc "$(jnum "$b_fcc")"
      bput sta "\"$(jesc "$b_sta")\""
      bput ctype "\"$(jesc "$b_ctype")\""
      bput uvbus "$(jnum "$b_uvb")"
      bput iusb "$(jnum "$b_iusb")"
      bput rt "\"$(jesc "$b_rt")\""
      bput fcm "$(jnum "$b_fcm")"
      jput batt "{$bj}"
    fi
    emit "{\"ts\":$NOWTS,\"dt\":\"$NOWDT\",\"tier\":\"fast\",$J}"

    SEC=$((SEC + bbi))
    bbmed=$BB_MEDD; case "$bbmed" in ''|*[!0-9]*) bbmed=30 ;; esac
    [ "$bbmed" -lt 5 ] && bbmed=30
    if [ "$SEC" -ge "$bbmed" ]; then
      SEC=0
      med_now
      J=""
      has_mod wake && jput wake "\"$(jesc "$wk")\""
      has_mod rot && jput rot "$(jnum "$rot")"
      has_mod focus && jput focus "\"$(jesc "$foc")\""
      if has_mod wifi; then
        if [ -n "$wrssi" ]; then
          jput wifi "{\"rssi\":$(jnum "$wrssi"),\"mbps\":$(jnum "$wmb"),\"freq\":$(jnum "$wfr"),\"ssid\":\"$(jesc "$wssid")\",\"tx\":$(jnum "$wtx"),\"retr\":$(jnum "$wretr"),\"lost\":$(jnum "$wlost")}"
        else
          jput wifi null
        fi
      fi
      if has_mod cell; then
        if [ -n "$cellraw" ]; then
          jput cell "\"$(jesc "$cellraw")\""
        else
          jput cell null
        fi
      fi
      has_mod light && jput light "$(jnum "$lux")"
      emit "{\"ts\":$NOWTS,\"dt\":\"$NOWDT\",\"tier\":\"med\",$J}"

      # 事件: 前台切换
      if has_ev focus && [ -n "$foc" ] && [ "$foc" != "$PREV_FOCUS" ]; then
        emit "{\"ts\":$NOWTS,\"dt\":\"$NOWDT\",\"ev\":\"focus\",\"pkg\":\"$(jesc "$foc")\",\"prev\":\"$(jesc "$PREV_FOCUS")\"}"
        PREV_FOCUS=$foc
      fi
      # 事件: dropbox 新崩溃/ANR/WTF
      if has_ev dropbox; then
        dbc=$(db_count)
        case "$dbc" in ''|*[!0-9]*) dbc="" ;; esac
        if [ -n "$dbc" ] && [ "$DBC" -ge 0 ] && [ "$dbc" -gt "$DBC" ]; then
          timeout 5 dumpsys dropbox 2>/dev/null | grep -E '^20[0-9][0-9]-' | tail -n "$((dbc - DBC))" | while read -r l; do
            tag=$(printf '%s' "$l" | awk '{print $3}')
            case "$tag" in
              VirusScanHistory|netstats|"") continue ;;
            esac
            typ=$(printf '%s' "$l" | sed -E 's/.*\(([A-Za-z_]+),.*/\1/')
            dsz=$(printf '%s' "$l" | sed -E 's/.* ([0-9]+) bytes\).*/\1/')
            emit "{\"ts\":$NOWTS,\"dt\":\"$NOWDT\",\"ev\":\"db\",\"tag\":\"$(jesc "$tag")\",\"type\":\"$(jesc "$typ")\",\"size\":$(jnum "$dsz")}"
          done
        fi
        [ -n "$dbc" ] && DBC=$dbc
      fi
    fi
    bb_rotate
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
  [ -e "$WLU" ] && echo sys_logger >"$WLU" 2>/dev/null
  echo "=== LOGGER stop-by-file $(date '+%m-%d %H:%M:%S') ===" >>"$LOG" 2>/dev/null
) &