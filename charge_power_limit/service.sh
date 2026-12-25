#!/system/bin/sh
##########################################################################
# 充电功耗限制模块 v1.4 — KernelSU (通用适配版, 首发机型: 小米13Pro nuwa)
#
# 原理:
#   系统快充目标电流位于
#   /sys/class/power_supply/battery/constant_charge_current (单位 µA)
#   写入一个较小的值即可压低恒流充电电流, 从而降低充电功率与发热,
#   减缓电池老化。仅在充电状态(Charging)下干预。
#
# v1.3 变更: 安培诚实刻度 WebUI, limit.conf 持久化。
# v1.4 变更:
#   1) 学习模式 (MODE=learn): 首次安装(limit.conf 不存在)默认只记录不干预,
#      5 秒采样充电曲线(电流/电压/温度/FCC), 库仑积分估算真实电池容量,
#      结果写 learn.conf —— 换设备无需改代码, 自动适配。
#      已存在 limit.conf 但无 MODE 键的老安装 -> 维持 enforce, 不打扰。
#   2) 低电快充分层 (SOC_TIER / LIMIT_HI_UA): 低电量段(电池最凉、充电最快)
#      放宽到更高电流, 高电量段维持保守值 —— 提速不牺牲高温区保护。
#   3) 预热降档 (WARM_TEMP / WARM_PCT): 未到硬阈值前先按比例收一点电流,
#      避免直上 42°C, 温度曲线更平。
#   优先级: 高温硬保护 > 预热降档 > 分层选择 > 基础限制。
##########################################################################

# ======================== 默认参数 (limit.conf 的兜底值) ========================
# 基础充电电流上限 (µA) —— 高电量段/不分层时生效。
DEF_LIMIT_UA=3350000

# 低电快充分层: 电量 < SOC_TIER% 时放宽到 LIMIT_HI_UA (0=关闭分层)
DEF_SOC_TIER=0
DEF_LIMIT_HI_UA=0

# 高温保护: 电池温度 >= THERMAL_TEMP 时压到 THERMAL_LIMIT_UA
DEF_THERMAL_ON=1
DEF_THERMAL_TEMP=420          # 阈值(0.1°C为单位), 420 = 42.0°C
DEF_THERMAL_LIMIT_UA=1000000  # 高温时电流上限 (µA) = 1A

# 预热降档: 温度 >= WARM_TEMP 且未到硬阈值时, 电流先收至 基础值*WARM_PCT% (0=关闭)
DEF_WARM_TEMP=370             # 37.0°C
DEF_WARM_PCT=0                # 默认关

# 轮询间隔(秒): 强制模式 10s (与充电HAL抢写FCC, 间隔太长会被系统改回), 学习模式 5s
INTERVAL=10
INTERVAL_LEARN=5
# =====================================================================

MODDIR=${0%/*}
CONF=$MODDIR/limit.conf
LEARN_CONF=$MODDIR/learn.conf
LEARN_LOG=$MODDIR/learn.log
BATT=/sys/class/power_supply/battery
USBP=/sys/class/power_supply/usb
FCC=$BATT/constant_charge_current
TMPN=$BATT/temp
STAN=$BATT/status
CAPN=$BATT/capacity
LOG=$MODDIR/limit.log

log() { echo "$(date '+%m-%d %H:%M:%S') $*" >>"$LOG" 2>/dev/null; }

# 日志轮转: 超过 64KB 时只保留最近 300 行
if [ -f "$LOG" ] && [ "$(wc -c <"$LOG" 2>/dev/null)" -gt 65536 ]; then
  tail -n 300 "$LOG" >"$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
fi
# 学习日志轮转: 超过 256KB 只留最近 2000 行
if [ -f "$LEARN_LOG" ] && [ "$(wc -c <"$LEARN_LOG" 2>/dev/null)" -gt 262144 ]; then
  tail -n 2000 "$LEARN_LOG" >"$LEARN_LOG.tmp" 2>/dev/null && mv "$LEARN_LOG.tmp" "$LEARN_LOG"
fi

# 从 limit.conf 读取键值; 不存在/缺失则返回空
confval() {
  [ -f "$CONF" ] || return 0
  grep "^$1=" "$CONF" 2>/dev/null | tail -n 1 | cut -d= -f2 | tr -d ' \r'
}

# 数值校验: 必须是纯数字, 否则回退默认值
numval() {
  case "$2" in
    '' | *[!0-9]*) echo "$1" ;;
    *) echo "$2" ;;
  esac
}

# 等待开机完成
until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 2; done

if [ ! -e "$FCC" ]; then
  log "ERROR: $FCC 不存在, 模块不生效(可能非本机型)"
  exit 1
fi

# 首次安装(无 limit.conf) -> 学习模式; 老安装无 MODE 键 -> 强制模式(兼容)
if [ ! -f "$CONF" ]; then
  log "首次安装: 进入学习模式(只记录不干预), 打开 WebUI 可查看/结束学习"
fi

log "=== 充电功耗限制模块 v1.4 启动 (conf=$CONF) ==="

(
  last=""
  last_mode=""
  # 学习模式累计器
  seg_cap="" seg_ah=0 ah_acc=0 last_t=0
  ibat_sum=0 ibat_n=0 uv_sum=0 uv_n=0 samples=0

  while true; do
    mode=$(confval MODE)
    if [ -z "$mode" ]; then
      if [ -f "$CONF" ]; then mode=enforce; else mode=learn; fi
    fi

    # ---------------- 学习模式: 只读采样, 绝不写 FCC ----------------
    if [ "$mode" = "learn" ]; then
      if [ "$last_mode" != "learn" ]; then
        log "切换到学习模式(只记录不干预)"
        last_mode=learn
        last_t=$(date +%s)
      fi
      sleep "$INTERVAL_LEARN"
      st=$(cat "$STAN" 2>/dev/null)
      now=$(date +%s); dt=$((now - last_t)); last_t=$now
      [ "$st" = "Charging" ] || { seg_cap=""; ah_acc=0; continue; }

      cap=$(cat "$CAPN" 2>/dev/null)
      ibat=$(cat "$BATT/current_now" 2>/dev/null)
      vbat=$(cat "$BATT/voltage_now" 2>/dev/null)
      tmp=$(cat "$TMPN" 2>/dev/null)
      uv=$(cat "$USBP/voltage_now" 2>/dev/null)
      iusb=$(cat "$USBP/current_now" 2>/dev/null)
      fcc=$(cat "$FCC" 2>/dev/null)
      case "$cap$ibat$vbat$tmp$uv$iusb$fcc" in
        '' | *[!0-9-]*) continue ;;
      esac

      echo "$(date '+%m-%d %H:%M:%S') cap=$cap ibat=$ibat vbat=$vbat tmp=$tmp uvbus=$uv iusb=$iusb fcc=$fcc sta=$st" >>"$LEARN_LOG" 2>/dev/null
      samples=$((samples + 1))
      aibat=$ibat; [ "$aibat" -lt 0 ] && aibat=$(( -aibat ))
      ibat_sum=$((ibat_sum + aibat)); ibat_n=$((ibat_n + 1))
      # uvbus 零值/无效值不进均值(节点瞬时读0会污染统计)
      if [ "$uv" -gt 1000000 ]; then
        uv_sum=$((uv_sum + uv)); uv_n=$((uv_n + 1))
      fi

      # 库仑积分: ah_acc 累计 µA·s (充电段内)
      ah_acc=$((ah_acc + ibat * dt))
      if [ -z "$seg_cap" ]; then seg_cap=$cap; seg_ah=$ah_acc; fi

      # 每积累 >=5% 电量估算一次真实容量: mAh = |ΔµA·s| / (36000 * Δ%)
      dcap=$((10#$cap - 10#$seg_cap))
      if [ "$dcap" -ge 5 ]; then
        dah=$((ah_acc - seg_ah))
        [ "$dah" -lt 0 ] && dah=$(( -dah ))
        est_mah=$((dah / (36000 * dcap)))
        if [ "$est_mah" -gt 500 ] && [ "$est_mah" -lt 20000 ]; then
          avg_ibat_ma=$((ibat_sum / ibat_n / 1000))
          avg_uv_mv=$((uv_sum / uv_n / 1000000))
          printf 'SAMPLES=%d\nAVG_IBAT_MA=%d\nAVG_UV_MV=%d\nCAP_EST_MAH=%d\nUPDATED=%s\n' \
            "$samples" "$avg_ibat_ma" "$avg_uv_mv" "$est_mah" "$(date +%s)" >"$LEARN_CONF.tmp" 2>/dev/null \
            && mv "$LEARN_CONF.tmp" "$LEARN_CONF"
          log "学习: 估算容量 ${est_mah}mAh (窗口 ${dcap}%), 样本 $samples"
        fi
        seg_cap=$cap; seg_ah=$ah_acc
      fi
      continue
    fi

    # ---------------- 强制模式 ----------------
    if [ "$last_mode" != "enforce" ]; then
      log "切换到强制模式"
      last_mode=enforce
    fi
    st=$(cat "$STAN" 2>/dev/null)
    if [ "$st" != "Charging" ]; then sleep "$INTERVAL"; continue; fi

    # 每轮读取最新配置 (WebUI 可随时改限)
    limit=$(numval "$DEF_LIMIT_UA" "$(confval LIMIT_UA)")
    soc_tier=$(numval "$DEF_SOC_TIER" "$(confval SOC_TIER)")
    lim_hi=$(numval "$DEF_LIMIT_HI_UA" "$(confval LIMIT_HI_UA)")
    th_on=$(numval "$DEF_THERMAL_ON" "$(confval THERMAL_ON)")
    th_tp=$(numval "$DEF_THERMAL_TEMP" "$(confval THERMAL_TEMP)")
    th_lu=$(numval "$DEF_THERMAL_LIMIT_UA" "$(confval THERMAL_LIMIT_UA)")
    warm_tp=$(numval "$DEF_WARM_TEMP" "$(confval WARM_TEMP)")
    warm_pct=$(numval "$DEF_WARM_PCT" "$(confval WARM_PCT)")

    cap=$(cat "$CAPN" 2>/dev/null)
    case "$cap" in '' | *[!0-9]*) cap=100 ;; esac

    # 分层: 低电量段放宽
    base=$limit
    if [ "$soc_tier" -gt 0 ] && [ "$lim_hi" -gt 0 ] && [ "$((10#$cap))" -lt "$soc_tier" ]; then
      base=$lim_hi
    fi

    tp=$(cat "$TMPN" 2>/dev/null)
    case "$tp" in
      '' | *[!0-9]*) want=$base ;;
      *)
        if [ "$th_on" = "1" ] && [ "$tp" -ge "$th_tp" ]; then
          want=$th_lu
        elif [ "$th_on" = "1" ] && [ "$warm_pct" -gt 0 ] && [ "$tp" -ge "$warm_tp" ]; then
          want=$((base * warm_pct / 100))
        else
          want=$base
        fi
        ;;
    esac
    # 每次都写入, 防止充电IC复位; 仅在变化时记日志
    echo "$want" >"$FCC" 2>/dev/null
    if [ "$want" != "$last" ]; then
      log "FCC 设为 $want UA (temp=$tp cap=$cap% status=$st)"
      last=$want
    fi
    sleep "$INTERVAL"
  done
) &
