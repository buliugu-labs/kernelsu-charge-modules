#!/system/bin/sh
##########################################################################
# 流氓杀手 v1.0 — KernelSU 模块
# 开机后两轮扫荡: pm disable-user 真ban名单内应用 + force-stop + kill 残留进程。
# 名单: banlist.conf (一行一个包名)。日志: killer.log。
##########################################################################

MODDIR=${0%/*}
LIST=$MODDIR/banlist.conf
LOG=$MODDIR/killer.log

log() { echo "$(date '+%m-%d %H:%M:%S') $*" >>"$LOG" 2>/dev/null; }

# 日志轮转: 超 32KB 留最近 100 行
if [ -f "$LOG" ] && [ "$(wc -c <"$LOG" 2>/dev/null)" -gt 32768 ]; then
  tail -n 100 "$LOG" >"$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
fi

until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 2; done

sweep() {
  [ -f "$LIST" ] || { log "ERROR: 名单不存在 $LIST"; return; }
  while IFS= read -r line; do
    p=$(echo "$line" | tr -d '\r' | tr -d ' ')
    case "$p" in ''|'#'*) continue ;; esac
    out=$(pm disable-user --user 0 "$p" 2>&1)
    case "$out" in
      *disabled*) log "BAN $p" ;;
      *) log "skip $p ($out)" ;;
    esac
    am force-stop "$p" >/dev/null 2>&1
    for pid in $(pgrep -f "$p" 2>/dev/null); do
      kill -9 "$pid" 2>/dev/null && log "kill $p pid=$pid"
    done
  done <"$LIST"
}

sleep 20
log "=== 流氓杀手 第一轮扫荡 ==="
sweep

sleep 70
log "=== 流氓杀手 第二轮扫荡 ==="
sweep
log "=== 完成 ==="
