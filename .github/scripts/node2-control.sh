#!/usr/bin/env bash
set -u

ACTION="${1:-status}"
BASE="/home/user"
KEEP="$BASE/keep_runners.sh"
RUNNER_GLOB="$BASE/actions-runner*"

say() { echo "[$(date '+%F %T')] $*"; }

expected_runners() {
  ls -d $RUNNER_GLOB 2>/dev/null | wc -l | tr -d ' '
}

count_runners() {
  pgrep -xc Runner.Listener 2>/dev/null || true
}

count_all_workers() {
  ps -eo args= | grep -c '[R]unner.Worker' || true
}

keeper_pids() {
  pgrep -f '^(/bin/)?bash /home/user/keep_runners\.sh$' || true
}

ancestors_of_self() {
  local ancestors=" $$ " p="$PPID" next
  while [ "${p:-0}" -gt 1 ] 2>/dev/null; do
    ancestors="${ancestors}${p} "
    next="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"
    [ -n "$next" ] && [ "$next" != "$p" ] || break
    p="$next"
  done
  printf '%s' "$ancestors"
}

count_other_workers() {
  local ancestors
  ancestors="$(ancestors_of_self)"
  ps -eo pid=,args= | awk -v a="$ancestors" '
    BEGIN { n=split(a, arr, " "); for (i=1; i<=n; i++) if (arr[i] != "") skip[arr[i]]=1 }
    /Runner\.Worker/ && !/awk/ && !($1 in skip) { c++ }
    END { print c+0 }'
}

show_status() {
  local expected actual keeper workers cron_entries
  expected="$(expected_runners)"
  actual="$(count_runners)"
  keeper="$(keeper_pids | tr '\n' ' ' | sed 's/ $//')"
  workers="$(count_other_workers)"
  cron_entries="$(crontab -l 2>/dev/null | grep -c 'runner_patrol' || true)"
  say "host=$(hostname)"
  say "listeners=$actual/$expected"
  say "keeper=${keeper:-stopped}"
  say "other_workers=$workers"
  say "patrol_cron_entries=$cron_entries"
}

wait_runners() {
  local timeout="${1:-45}" i c expected
  expected="$(expected_runners)"
  for ((i=0; i<timeout; i++)); do
    c="$(count_runners)"
    [ "${c:-0}" -ge "$expected" ] && return 0
    sleep 1
  done
  return 1
}

start_runners() {
  local expected actual
  expected="$(expected_runners)"
  [ "$expected" -gt 0 ] || { say "未找到 Runner 目录"; return 1; }
  [ -f "$KEEP" ] || { say "缺少 $KEEP"; return 1; }

  if [ -z "$(keeper_pids)" ]; then
    env -u RUNNER_TRACKING_ID setsid nohup bash "$KEEP" >> "$BASE/keep_runners.out" 2>&1 < /dev/null 9>&- &
    say "保活脚本不存在，已拉起"
  else
    say "保活脚本已在运行"
  fi

  if wait_runners 30; then
    say "拉起完成：$(count_runners)/$expected"
    return 0
  fi

  say "仍有缺口：$(count_runners)/$expected，执行一次补齐"
  bash "$KEEP" --once || true
  if wait_runners 20; then
    say "补齐完成：$(count_runners)/$expected"
    return 0
  fi

  say "拉起未完成：$(count_runners)/$expected"
  return 1
}

schedule_restart() {
  local expected other
  expected="$(expected_runners)"
  other="$(count_other_workers)"
  if [ "$other" -gt 0 ]; then
    say "检测到其他任务仍在执行（other_workers=$other），已拒绝重启"
    return 2
  fi

  local restart_script="$BASE/.node2_runner_restart.sh"
  cat > "$restart_script" <<'EOS'
#!/usr/bin/env bash
set -u
BASE=/home/user
KEEP="$BASE/keep_runners.sh"
LOG="$BASE/node2_restart.log"
exec >> "$LOG" 2>&1

say() { echo "[$(date '+%F %T')] $*"; }
expected="$(ls -d "$BASE"/actions-runner* 2>/dev/null | wc -l | tr -d ' ')"
count_runners() { pgrep -xc Runner.Listener 2>/dev/null || true; }

say "已安排重启：等待 15 秒后执行"
sleep 15

if ps -eo args= | grep -q '[R]unner.Worker'; then
  say "检测到任务正在执行，取消重启"
  exit 0
fi

say "停止保活脚本"
pkill -f '^(/bin/)?bash /home/user/keep_runners\.sh$' 2>/dev/null || true
sleep 1
say "停止旧 Runner.Listener"
pkill -x Runner.Listener 2>/dev/null || true
sleep 3
if pgrep -x Runner.Listener >/dev/null 2>&1; then
  pkill -9 -x Runner.Listener 2>/dev/null || true
  sleep 1
fi

say "重新拉起保活脚本"
env -u RUNNER_TRACKING_ID setsid nohup bash "$KEEP" >> "$BASE/keep_runners.out" 2>&1 < /dev/null 9>&- &

for ((i=0; i<50; i++)); do
  c="$(count_runners)"
  if [ "${c:-0}" -ge "$expected" ]; then
    say "重启完成：$c/$expected 个 Runner.Listener 在线"
    exit 0
  fi
  sleep 1
done

say "重启未完成：$(count_runners)/$expected 个 Runner.Listener 在线"
exit 1
EOS
  chmod 700 "$restart_script"

  env -u RUNNER_TRACKING_ID setsid nohup bash "$restart_script" > /dev/null 2>&1 < /dev/null &
  say "已安排后台重启（15 秒后执行）；当前 job 先正常结束，重启期间请勿派发新任务"
  say "结果查看：$BASE/node2_restart.log"
}

case "$ACTION" in
  status)
    show_status
    ;;
  start)
    start_runners
    ;;
  restart)
    schedule_restart
    ;;
  *)
    echo "用法: $0 {status|start|restart}" >&2
    exit 64
    ;;
esac