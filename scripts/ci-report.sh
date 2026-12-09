#!/usr/bin/env bash
# Build an HTML CI report for the current run and email it.
#
# env:
#   GITHUB_RUN_ID   REPO_SLUG        run identity
#   RVOCS_ROOT      ART_ROOT         tree + artifacts roots
#   MAIL_ENV        /home/ubuntu/.config/rvocs/mail.env (SMTP_* / MAIL_FROM / MAIL_TO)
#   TRIGGER_ACTOR   github.actor     who triggered the run
#   TRIGGER_REF     github.ref_name  tag / branch
#   REPORT_TO       comma separated override recipients
#   MAIL_MAP        default $RVOCS_ROOT/config/mail-map.tsv  ("login<TAB>email")
#
# Recipient resolution: REPORT_TO > mail-map[TRIGGER_ACTOR] > MAIL_TO
#
# 2026-11-28 fixes:
#   * stage summaries are looked up in BOTH $ART_ROOT/<run>-1 and
#     $RVOCS_ROOT/artifacts/<run>-1 (they used to be missed -> "(no ci-summary.json)");
#   * the source-sync evidence (sync.json, written by ci/ci-sync.sh) is rendered,
#     so the report always states which commit was actually built.
set -uo pipefail

ROOT="${RVOCS_ROOT:-/home/ubuntu/RVOCs-CICD/rvocs-hcs-amd}"
ART="${ART_ROOT:-/home/ubuntu/RVOCs-CICD/artifacts}"
OUTD="$ROOT/artifacts/reports"; mkdir -p "$OUTD"
RID="${GITHUB_RUN_ID:-$(date +%s)}"; REPO="${REPO_SLUG:-RVOCs-org/rvocs-hcs-amd}"
OUT="$OUTD/ci-report-$RID.html"

python3 - "$RID" "$REPO" "$ROOT" "$ART" "$OUT" <<'PY'
import json, sys, urllib.request, html, os, glob, datetime
rid, repo, root, art, out = sys.argv[1:6]

def api(p):
    r = urllib.request.Request(f"https://api.github.com/repos/{repo}{p}",
                               headers={"User-Agent": "ci-report"})
    return json.loads(urllib.request.urlopen(r, timeout=30).read())

def no_run():
    return ({"name": "CI run", "conclusion": "unknown", "html_url": "", "head_sha": "",
             "event": "", "head_branch": "", "created_at": ""}, [])

if os.environ.get("GITHUB_RUN_ID", "").strip():
    try:
        run = api(f"/actions/runs/{rid}")
        jobs = api(f"/actions/runs/{rid}/jobs")["jobs"]
    except Exception as e:                  # rate limited / offline / bad id
        run, jobs = no_run()
        print("[report] GitHub API unavailable: %r" % e)
else:
    run, jobs = no_run()
    print("[report] local run: GitHub API skipped (no GITHUB_RUN_ID)")

def dur(j):
    if not (j.get("started_at") and j.get("completed_at")):
        return "-"
    f = lambda s: datetime.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ")
    return "%ds" % int((f(j["completed_at"]) - f(j["started_at"])).total_seconds())

rows = []
for j in jobs:
    steps = "".join(f"<li>{html.escape(s['name'])}: <b>{s['conclusion'] or s['status']}</b></li>"
                    for s in j.get("steps", []))
    rows.append(f"<tr><td>{html.escape(j['name'])}</td><td>{j['status']}</td>"
                f"<td><b>{j.get('conclusion') or '-'}</b></td><td>{dur(j)}</td>"
                f"<td><details><summary>steps</summary><ul>{steps}</ul></details></td></tr>")

# stage summaries: both artifact roots (ART_ROOT/<run>-1, repo artifacts/<run>-1)
# ci/stage.sh writes PRETTY-PRINTED json, so a line-by-line json.loads() silently
# dropped every row (2026-11-30: a fully green run still showed
# "(no ci-summary.json)"). Parse the whole file, fall back to JSONL.
stage_rows, seen = [], set()
def _docs(f):
    try:
        yield json.load(open(f, encoding="utf-8"))
        return
    except Exception:
        pass
    for line in open(f, encoding="utf-8"):
        line = line.strip()
        if not line:
            continue
        try:
            yield json.loads(line)
        except Exception:
            continue
for base in (f"{art}/{rid}-*", f"{root}/artifacts/{rid}-*"):
    for f in sorted(glob.glob(f"{base}/**/ci-summary.json", recursive=True)):
        for d in _docs(f):
            k = (d.get("stage"), d.get("key"))
            if k in seen:
                continue
            seen.add(k)
            rc_color = "#1a7f37" if d.get("rc") == 0 else "#cf222e"
            stage_rows.append(f"<tr><td>{d.get('stage')}</td><td>{d.get('key')}</td>"
                              f"<td>{d.get('duration_s')}s</td>"
                              f"<td style=\"color:{rc_color}\"><b>rc={d.get('rc')}</b></td>"
                              f"<td>{html.escape(str(d.get('tag','')))}</td></tr>")
stages = "".join(stage_rows)

# source-sync evidence
sync_html = '<p style="color:#cf222e">(no sync.json — ci-sync did not run)</p>'
for cand in (f"{art}/{rid}-1/sync.json", f"{root}/artifacts/{rid}-1/sync.json"):
    if os.path.exists(cand):
        s = json.load(open(cand, encoding="utf-8"))
        sm = s.get("submodule", {})
        ok = s.get("head_after") == s.get("target")
        col = "#1a7f37" if ok else "#cf222e"
        sync_html = (
            '<table border="1" cellpadding="6" cellspacing="0" '
            'style="border-collapse:collapse;font-size:13px">'
            f'<tr><th>field</th><th>value</th></tr>'
            f'<tr><td>target (triggering commit)</td><td><code>{html.escape(str(s.get("target")))}</code></td></tr>'
            f'<tr><td>HEAD actually built</td><td style="color:{col}"><code>{html.escape(str(s.get("head_after")))}</code>'
            f' {"✔ match" if ok else "✘ MISMATCH"}</td></tr>'
            f'<tr><td>result</td><td><b>{html.escape(str(s.get("result")))}</b>'
            f' (strict={s.get("strict")}, fresh={html.escape(str(s.get("fresh")))})</td></tr>'
            f'<tr><td>submodule {html.escape(str(sm.get("path")))}</td>'
            f'<td>head <code>{html.escape(str(sm.get("head")))}</code> · pin '
            f'<code>{html.escape(str(sm.get("recorded_pin")))}</code> · dirty '
            f'{sm.get("dirty_paths")}</td></tr>'
            f'<tr><td>trigger</td><td>{html.escape(str(s.get("trigger_actor")))} · '
            f'{html.escape(str(s.get("trigger_event")))} · {html.escape(str(s.get("trigger_ref")))}</td></tr>'
            '</table>')
        break

mv = ""
# Only trust model-verify json produced BY THIS RUN. Previously the newest file
# on disk was used, so a failed model step silently reported last run's numbers
# (2026-11-30: report showed the 11-28 numbers while the step had just failed).
run_dirs = sorted(glob.glob(f"{art}/{rid}-*")) + sorted(glob.glob(f"{root}/artifacts/{rid}-*"))

def _oldest(base):
    ts = []
    for dp, _dn, fn in os.walk(base):
        for f in fn:
            try:
                ts.append(os.path.getmtime(os.path.join(dp, f)))
            except OSError:
                pass
    if not ts:
        try:
            ts.append(os.path.getmtime(base))
        except OSError:
            pass
    return min(ts) if ts else None

# Run start: prefer GitHub's run_started_at (authoritative). A run directory's
# own mtime keeps moving as files land - on 2026-11-30 that made this run's
# 14:51 model json look stale (dir was touched at 15:07), so it was rejected.
run_start = 0
try:
    import datetime as _dt
    run_start = _dt.datetime.strptime(run["run_started_at"], "%Y-%m-%dT%H:%M:%SZ")         .replace(tzinfo=_dt.timezone.utc).timestamp()
except Exception:
    starts = [t for t in (_oldest(d) for d in run_dirs) if t]
    run_start = min(starts) if starts else 0
cands = sorted(glob.glob(f"{root}/artifacts/model-verify/*.json"), key=os.path.getmtime)
fresh = [f for f in cands if run_start and os.path.getmtime(f) >= run_start - 300]
if fresh:
    f = fresh[-1]
    d = json.load(open(f, encoding="utf-8")); p = d.get("perf", {})
    rc_txt = "" if d.get("rc") is None else (" (rc=%s)" % d.get("rc"))
    mv = (f"<p>model={html.escape(str(d.get('model')))} startup={d.get('startup_s')}s "
          f"seq_avg={p.get('sequential_latency_s')} tps_stream={p.get('sequential_tps')} "
          f"c4_throughput={p.get('c4_throughput_tps')} tok/s{rc_txt}<br>"
          f"<small>source: {html.escape(os.path.basename(f))}</small></p>")
elif cands:
    mv = (f'<p style="color:#cf222e">(no model-verify data produced by this run; '
          f'newest on disk is {html.escape(os.path.basename(cands[-1]))} and was NOT used)</p>')

bench = ""
bench_sum = os.environ.get("BENCH_SUMMARY", "/home/ubuntu/bench-results/ci-bench-summary.json")
try:
    if run_start and os.path.getmtime(bench_sum) >= run_start - 300:
        b = json.load(open(bench_sum, encoding="utf-8"))
        bc = "#1a7f37" if b.get("verdict") == "OK" else "#cf222e"
        bench = (f'<p style="color:{bc}">c={b.get("concurrency")} '
                 f'throughput={b.get("output_throughput"):.2f} tok/s '
                 f'TTFT={b.get("mean_ttft_ms"):.0f} / p99 {b.get("p99_ttft_ms"):.0f} ms '
                 f'TPOT={b.get("mean_tpot_ms"):.2f} ms vs baseline {b.get("baseline_tpot_ms"):.2f} ms '
                 f'({b.get("regression_pct"):+.1f}%) =&gt; <b>{b.get("verdict")}</b><br>'
                 f'<small>source: {html.escape(str(b.get("raw")))}</small></p>')
except Exception:
    bench = ""

color = "#1a7f37" if run.get("conclusion") == "success" else "#cf222e"
actor = os.environ.get("TRIGGER_ACTOR", "")
ref = os.environ.get("TRIGGER_REF", run.get("head_branch") or "")
html_doc = f"""<html><body style="font-family:system-ui,Segoe UI,Arial">
<h2 style="color:{color}">CI {html.escape(run.get('name',''))} — {run.get('conclusion') or run.get('status')}</h2>
<p>run <a href="{run.get('html_url')}">{rid}</a> · ref <b>{html.escape(str(ref))}</b> ·
commit {html.escape(str(run.get('head_sha',''))[:12])} · event {run.get('event')} ·
trigger <b>{html.escape(actor or '-')}</b> · {run.get('created_at')}</p>
<h3>Source sync (was the triggering commit actually built?)</h3>{sync_html}
<h3>Jobs</h3><table border="1" cellpadding="6" cellspacing="0" style="border-collapse:collapse;font-size:13px">
<tr><th>job</th><th>status</th><th>result</th><th>duration</th><th>steps</th></tr>{''.join(rows)}</table>
<h3>Stages</h3><table border="1" cellpadding="6" cellspacing="0" style="border-collapse:collapse;font-size:13px">
<tr><th>stage</th><th>key</th><th>duration</th><th>rc</th><th>image tag</th></tr>{stages or '<tr><td colspan=5>(no ci-summary.json)</td></tr>'}</table>
<h3>Model verify</h3>{mv or '<p>(no model-verify json)</p>'}
<h3>GPU bench</h3>{bench or '<p>(no bench summary for this run)</p>'}
<p style="color:#666;font-size:12px">generated by scripts/ci-report.sh</p></body></html>"""
open(out, "w", encoding="utf-8").write(html_doc)
print("report:", out)
PY

MAIL_ENV="${MAIL_ENV:-/home/ubuntu/.config/rvocs/mail.env}"
[ -f "$MAIL_ENV" ] || { echo "[report] no $MAIL_ENV -> report written only: $OUT"; exit 0; }
set -a; . "$MAIL_ENV"; set +a

REQUESTED_RID="$RID" python3 - "$OUT" "$ROOT" <<'PY'
import os, smtplib, sys, email.message, email.utils
out, root = sys.argv[1], sys.argv[2]
rid = os.environ.get("REQUESTED_RID", "")

def resolve_to():
    direct = os.environ.get("REPORT_TO", "").strip()
    if direct:
        return direct, "REPORT_TO"
    actor = os.environ.get("TRIGGER_ACTOR", "").strip()
    mp = os.environ.get("MAIL_MAP") or os.path.join(root, "config/mail-map.tsv")
    if actor and os.path.exists(mp):
        for line in open(mp, encoding="utf-8"):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t") if "\t" in line else line.split()
            if len(parts) >= 2 and parts[0].lower() == actor.lower():
                return parts[1].strip(), "mail-map:%s" % actor
    return os.environ["MAIL_TO"], "MAIL_TO (default)"

to, why = resolve_to()
subject = os.environ.get("MAIL_SUBJECT", "RVOCs CI report")
actor = os.environ.get("TRIGGER_ACTOR", "").strip()
if actor and ("@" + actor) not in subject:
    subject = "%s · @%s" % (subject, actor)

h = email.message.EmailMessage()
h["Subject"] = subject
h["From"] = os.environ["MAIL_FROM"]
h["To"] = to
h["Date"] = email.utils.formatdate(localtime=True)
h["Message-ID"] = email.utils.make_msgid(domain="metastonecorp.com")
h["Reply-To"] = os.environ.get("MAIL_REPLY_TO", os.environ.get("SMTP_USER", os.environ["MAIL_FROM"]))
h["X-Mailer"] = "rvocs-ci"
body = [
    "RVOCs CI report (HTML attached).",
    "run      : %s" % rid,
    "trigger  : actor=%s ref=%s event=%s" % (actor or "-", os.environ.get("TRIGGER_REF", "-"),
                                             os.environ.get("TRIGGER_EVENT", "-")),
    "recipient: %s  [%s]" % (to, why),
    "report   : %s" % out,
]
h.set_content("\n".join(body) + "\n")
h.add_attachment(open(out, "rb").read(), maintype="text", subtype="html",
                 filename=os.path.basename(out))
if os.environ.get("MAIL_DRY", "") == "1":
    print("[report] DRY RUN -> would mail to:", to, "via", why, "| subject:", subject)
    raise SystemExit(0)
cls = smtplib.SMTP_SSL if os.environ.get("SMTP_SSL", "1") == "1" else smtplib.SMTP
with cls(os.environ["SMTP_HOST"], int(os.environ.get("SMTP_PORT", "465"))) as s:
    s.login(os.environ["SMTP_USER"], os.environ["SMTP_PASS"])
    s.send_message(h)
print("[report] mailed to", to, "via", why)
PY
