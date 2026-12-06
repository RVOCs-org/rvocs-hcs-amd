#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# nightly-notify.sh - 夜间 CI 失败告警（由 rvocs-nightly.service 的 OnFailure= 调用）
#   读取 ~/.config/rvocs/mail.env（SMTP_* / MAIL_FROM / MAIL_TO），把单元状态与
#   最近 40 行 journal 直接发信。
#   分工：普通 stage 失败已由 nightly-ci.sh 自己的 status=failure 报告覆盖；
#         本脚本兜住硬崩溃（set -u/unbound、OOM、被 kill）这类来不及发报告的情况。
#   去重：nightly-ci.sh 已写完收尾（含"结束 status="）时不重复发信；NOTIFY_FORCE=1 可强制
#   调试：NOTIFY_DRY=1 ./nightly-notify.sh   只打印不发信
#         NOTIFY_TEST=1 ./nightly-notify.sh  主题加 TEST 前缀后真发
# ---------------------------------------------------------------------------
set -uo pipefail

BASE="${RVOCS_BASE:-/home/ubuntu/RVOCs-CICD}"
MAIL_ENV="${MAIL_ENV:-/home/ubuntu/.config/rvocs/mail.env}"
UNIT="${NOTIFY_UNIT:-rvocs-nightly.service}"

[ -r "$MAIL_ENV" ] && { set -a; . "$MAIL_ENV"; set +a; }
: "${SMTP_HOST:?SMTP_HOST missing (mail.env)}"
: "${SMTP_USER:?SMTP_USER missing (mail.env)}"
: "${SMTP_PASS:?SMTP_PASS missing (mail.env)}"
TO="${MAIL_TO:-rvocs-ci@metastonecorp.com}"
FROM="${MAIL_FROM:-$TO}"
PORT="${SMTP_PORT:-465}"
USE_SSL="${SMTP_SSL:-1}"

RESULT="$(systemctl show -p Result --value "$UNIT" 2>/dev/null || true)"
CODE="$(systemctl show -p ExecMainStatus --value "$UNIT" 2>/dev/null || true)"
LOG="$(ls -t "$BASE"/logs/nightly-*.log 2>/dev/null | head -1 || true)"

# 去重：普通 stage 失败时 nightly-ci.sh 自己会发 failure 报告（日志末行有"结束 status="），
# 此时 OnFailure 再发就是重复；只有脚本没走到收尾（硬崩溃/OOM/被 kill）才告警。
# 判定依据：该日志属于"上一次启动"（日志 mtime >= journal 里最后一次 Starting），
# 且日志里已有"结束 status="收尾行 -> 报告已发，跳过。硬崩溃的日志没有收尾行，照发。
if [ "${NOTIFY_FORCE:-0}" != "1" ] && [ -n "$LOG" ] && grep -q '结束 status=' "$LOG" 2>/dev/null; then
  LAST_START="$(journalctl -u "$UNIT" --since "-24 hours" -o short-unix --no-pager 2>/dev/null                 | awk '/Starting/{t=$1} END{print int(t)}')"
  LOG_EPOCH="$(stat -c %Y "$LOG" 2>/dev/null || echo 0)"
  if [ "${LAST_START:-0}" -gt 0 ] && [ "${LOG_EPOCH:-0}" -ge $((LAST_START - 5)) ]; then
    echo "skip: $LOG 已有收尾记录（failure 报告已由 nightly-ci.sh 发出），不重复告警"
    exit 0
  fi
fi
PRE=""; [ "${NOTIFY_TEST:-0}" = "1" ] && PRE="TEST "
SUBJ="[RVOCs nightly] ${PRE}FAILED ${RESULT:-unknown} on $(hostname) $(date +%F)"

BODY="$(mktemp)"
{
  echo "unit      : $UNIT"
  echo "result    : ${RESULT:-unknown}   ExecMainStatus=${CODE:-?}"
  echo "host      : $(hostname)   $(date '+%F %T %Z')"
  echo "log       : ${LOG:-<none>}"
  echo
  echo "== systemctl status (last 25) =="
  systemctl status "$UNIT" --no-pager -n 25 2>&1 || true
  echo
  echo "== journal (last 40) =="
  journalctl -u "$UNIT" -n 40 --no-pager 2>&1 || echo "(journalctl unavailable)"
} > "$BODY"

if [ "${NOTIFY_DRY:-0}" = "1" ] || [ "${MAIL_DRY:-0}" = "1" ]; then
  echo "NOTIFY DRY: to=$TO  subject=$SUBJ"
  cat "$BODY"
  rm -f "$BODY"
  exit 0
fi

python3 - "$TO" "$FROM" "$SMTP_HOST" "$PORT" "$USE_SSL" "$SMTP_USER" "$SMTP_PASS" "$SUBJ" "$BODY" <<'PY'
import email.utils, smtplib, ssl, sys
from email.message import EmailMessage
to, frm, host, port, use_ssl, user, pw, subj, body = sys.argv[1:10]
m = EmailMessage()
m["From"] = frm
m["To"] = to
m["Subject"] = subj
m["Date"] = email.utils.formatdate(localtime=True)
m.set_content(open(body, encoding="utf-8", errors="replace").read())
if str(use_ssl) in ("1", "true", "yes"):
    srv = smtplib.SMTP_SSL(host, int(port), timeout=30, context=ssl.create_default_context())
else:
    srv = smtplib.SMTP(host, int(port), timeout=30)
    srv.starttls()
srv.login(user, pw)
srv.send_message(m)
srv.quit()
print("mailed to", to)
PY
rc=$?
rm -f "$BODY"
exit $rc
