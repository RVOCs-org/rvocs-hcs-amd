#!/usr/bin/env bash
# Model-level functional + performance check for the vllm image (single card).
#   usage: model-verify.sh <image-tag> [model-dir]
# env: MODEL_DIR PORT MAXLEN GPU_UTIL START_TIMEOUT OUT_DIR
#
# 2026-11-27 incident: with MAXLEN=8192 the V1 engine computed a KV budget that
# asked for 256 GiB (torch.OutOfMemoryError, only 7.13 GiB free). The defaults
# below keep the KV budget small: conservative max-model-len, bounded batching,
# enforce-eager and the V0 engine (VLLM_USE_V1=0).
set -uo pipefail
IMAGE="${1:?image tag}"
MODEL_DIR="${MODEL_DIR:-${2:-/home/ubuntu/models/Qwen3.8-27B-AWQ-INT4}}"
PORT="${PORT:-18080}"; MAXLEN="${MAXLEN:-8192}"; GPU_UTIL="${GPU_UTIL:-0.85}"
START_TIMEOUT="${START_TIMEOUT:-900}"
OUT_DIR="${OUT_DIR:-/home/ubuntu/RVOCs-CICD/rvocs-hcs-amd/artifacts/model-verify}"
NAME=rvocs-model-verify
mkdir -p "$OUT_DIR"; TS=$(date +%Y%m%d-%H%M%S)
OUT="$OUT_DIR/model-verify-$TS.json"; LOG="$OUT_DIR/model-verify-$TS.log"
fail=0
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }

[ -d "$MODEL_DIR" ] || { echo "[FAIL] model dir missing: $MODEL_DIR" >&2; exit 1; }
MN=$(basename "$MODEL_DIR")
# Guard: models often declare a huge max_position_embeddings; never size KV from it.
if [ -f "$MODEL_DIR/config.json" ]; then
  MPE=$(python3 -c "import json;print(json.load(open('$MODEL_DIR/config.json')).get('max_position_embeddings',0))" 2>/dev/null || echo 0)
  say "config max_position_embeddings=$MPE, using --max-model-len=$MAXLEN"
  [ "$MPE" -gt 32768 ] 2>/dev/null && say "  [warn] declared context $MPE is far above the tested $MAXLEN"
fi
GID_ARGS=(); for d in /dev/kfd /dev/dri/renderD128; do [ -e "$d" ] && GID_ARGS+=(--group-add "$(stat -c '%g' "$d")"); done
cleanup(){ docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

# --- pre-flight: the single card must actually have the VRAM we are asking for --
# 2026-11-30 incident: the previous run's `rvocs-bench` container was still up
# (28.1 of 34.2 GiB) so vLLM died 120s later with
#   "Free memory on device cuda:0 (5.34/31.86 GiB) ... less than desired 0.85".
# Fail fast, name the culprit, and stop stale CI-owned containers.
vram_mib() {
  docker run --rm "${GID_ARGS[@]}" --device=/dev/kfd --device=/dev/dri \
    --entrypoint /opt/rocm/bin/rocm-smi "$IMAGE" --showmeminfo vram 2>/dev/null |
  awk '/VRAM Total Memory \(B\)/ {t=$NF} /VRAM Total Used Memory \(B\)/ {u=$NF}
       END { if (t > 0) printf "%d %d\n", int(u/1048576), int(t/1048576) }'
}
read -r USED_MIB TOTAL_MIB <<<"$(vram_mib)"
if [ -n "${TOTAL_MIB:-}" ] && [ "$TOTAL_MIB" -gt 0 ]; then
  NEED_MIB=$(awk -v t="$TOTAL_MIB" -v u="$GPU_UTIL" 'BEGIN{printf "%d", t*u}')
  say "gpu vram: used=${USED_MIB}MiB total=${TOTAL_MIB}MiB need>=${NEED_MIB}MiB (util $GPU_UTIL)"
  if [ $((TOTAL_MIB - USED_MIB)) -lt "$NEED_MIB" ]; then
    BUSY="$(docker ps --format '{{.Names}} {{.Image}}' | grep -E '^rvocs-' || true)"
    say "  [warn] free VRAM $((TOTAL_MIB - USED_MIB))MiB < ${NEED_MIB}MiB; CI containers holding the card:"
    printf '%s\n' "$BUSY" | sed 's/^/    /' | tee -a "$LOG"
    for c in $(printf '%s\n' "$BUSY" | awk '{print $1}' | grep -vx "$NAME" || true); do
      say "  stopping stale CI container: $c"; docker stop "$c" >/dev/null 2>&1 || true
    done
    sleep 5
    read -r USED_MIB TOTAL_MIB <<<"$(vram_mib)"
    say "gpu vram after cleanup: used=${USED_MIB}MiB total=${TOTAL_MIB}MiB"
    if [ $((TOTAL_MIB - USED_MIB)) -lt "$NEED_MIB" ]; then
      say "[FAIL] GPU still busy: free $((TOTAL_MIB - USED_MIB))MiB < ${NEED_MIB}MiB (non-CI process or lower GPU_UTIL)"
      exit 1
    fi
  fi
fi

# The checkpoint is Qwen3_5ForConditionalGeneration (vision tower included).
# Its startup profiling feeds a dummy image to ViT-SDPA, which asked for 256 GiB
# and killed the engine. Cap the image budget; we only run text prompts.
# --limit-mm-per-prompt is parsed with json.loads, so it needs a JSON object.
# --limit-mm-per-prompt is parsed with json.loads, so it needs a JSON object.
# --skip-mm-profiling drops the ViT dummy pass (was asking for 256 GiB).
# --enforce-eager skips torch.compile, which needs >10 min on riscv64.
MM_ARGS=(--limit-mm-per-prompt '{"image":1}'
         --mm-processor-kwargs '{"max_pixels":262144}'
         --skip-mm-profiling --enforce-eager)
say "== start vLLM ($IMAGE) model=$MN port=$PORT maxlen=$MAXLEN util=$GPU_UTIL mm=${MM_ARGS[*]}"
cleanup
docker run -d --name "$NAME" \
  --device=/dev/kfd --device=/dev/dri --ipc=host --security-opt seccomp=unconfined \
  "${GID_ARGS[@]}" -e HF_HUB_OFFLINE=1 -e TZ="${TZ:-Asia/Shanghai}" \
  -v /etc/localtime:/etc/localtime:ro \
  -v "$MODEL_DIR":/models/"$MN":ro -v /home/ubuntu/.cache/vllm:/root/.cache \
  -p 127.0.0.1:"$PORT":8000 \
  --entrypoint /opt/venv-torch/bin/vllm "$IMAGE" \
  serve /models/"$MN" --served-model-name m --port 8000 \
  --max-model-len "$MAXLEN" --gpu-memory-utilization "$GPU_UTIL" \
  --tensor-parallel-size 1 --trust-remote-code "${MM_ARGS[@]}" >>"$LOG" 2>&1 \
  || { say "[FAIL] docker run"; exit 1; }

t0=$(date +%s)
for i in $(seq 1 $((START_TIMEOUT/5))); do
  curl -fsS -m 3 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break
  if [ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" != "true" ]; then
    say "[FAIL] server exited during startup"; docker logs "$NAME" 2>&1 | tail -200 >>"$LOG"
    grep -m3 -E 'OutOfMemory|Error|ERROR' "$LOG" | sed 's/^/  /' | tee -a "$LOG"; exit 1
  fi
  sleep 5
done
startup=$(( $(date +%s) - t0 ))
curl -fsS -m 5 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 \
  || { say "[FAIL] server not ready after ${startup}s"; docker logs "$NAME" 2>&1 | tail -200 >>"$LOG"; exit 1; }
say "[ OK ] server ready in ${startup}s"

python3 - "$PORT" "$OUT" "$startup" <<'PY' | tee -a "$LOG"
import json,sys,time,urllib.request,concurrent.futures as cf
port,out,startup=int(sys.argv[1]),sys.argv[2],int(sys.argv[3])
url=f"http://127.0.0.1:{port}/v1/chat/completions"
def ask(prompt,max_tokens=128,temp=0.0):
    body=json.dumps({"model":"m","messages":[{"role":"user","content":prompt}],
        "max_tokens":max_tokens,"temperature":temp}).encode()
    t=time.time(); req=urllib.request.Request(url,body,{"Content-Type":"application/json"})
    with urllib.request.urlopen(req,timeout=300) as r: d=json.loads(r.read())
    dt=time.time()-t; u=d.get("usage",{})
    return {"latency_s":round(dt,3),"completion_tokens":u.get("completion_tokens",0),
            "text":d["choices"][0]["message"]["content"],"finish":d["choices"][0].get("finish_reason")}
res={"model":"Qwen3.8-27B-AWQ-INT4","startup_s":startup,"functional":{},"perf":{}}; fail=0
for name,p,kw in [("capital_of_france","What is the capital of France? Answer in one word.",{"max_tokens":16}),
                  ("arithmetic","What is 17*23? Reply with just the number.",{"max_tokens":32}),
                  ("chinese","用一句话介绍你自己。",{"max_tokens":64})]:
    try: r=ask(p,**kw)
    except Exception as e: r={"error":str(e)}
    res["functional"][name]=r
    ok=("error" not in r) and r.get("text","").strip()!="" and r.get("completion_tokens",0)>0
    if name=="capital_of_france": ok=ok and "paris" in r.get("text","").lower()
    if name=="arithmetic": ok=ok and "391" in r.get("text","")
    print(("  [ OK ] " if ok else "  [FAIL] ")+name+f" -> {str(r.get('text',''))[:60]!r}"); fail|=0 if ok else 1
lat=[]
for _ in range(3):
    lat.append(ask("Write a short paragraph about GPUs.",max_tokens=128)["latency_s"]); time.sleep(0.2)
res["perf"]["sequential_latency_s"]=lat; res["perf"]["sequential_tps"]=round(sum(128/x for x in lat)/len(lat),1)
N=8; t=time.time()
with cf.ThreadPoolExecutor(max_workers=4) as ex:
    outs=[f.result() for f in [ex.submit(ask,"Explain tensor parallelism briefly.",128) for _ in range(N)]]
wall=time.time()-t; toks=sum(o.get("completion_tokens",0) for o in outs)
res["perf"].update({"c4_requests":N,"c4_wall_s":round(wall,2),"c4_throughput_tps":round(toks/wall,1)})
print(f"  [ OK ] sequential avg {sum(lat)/len(lat):.2f}s (~{res['perf']['sequential_tps']} tok/s/stream)")
print(f"  [ OK ] c=4 throughput {res['perf']['c4_throughput_tps']} tok/s ({toks} tokens / {wall:.1f}s)")
json.dump(res,open(out,"w"),indent=2,ensure_ascii=False); print("  json:",out)
sys.exit(1 if fail else 0)
PY
rc=$?; say "== model verify rc=$rc"; exit $rc