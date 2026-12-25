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
  local expected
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

case "$ACTION" in
  status)
    show_status
    ;;
  start)
    start_runners
    ;;
  *)
    echo "用法: $0 {status|start}" >&2
    exit 64
    ;;
esac