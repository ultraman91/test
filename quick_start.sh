#!/bin/bash
# ============================================================
#  一键起服务 —— 用已在实验板验证通过的配置
#
#  用法:
#    sudo bash quick_start.sh                     单芯(芯片0) + 7B   ← 默认，最稳
#    sudo bash quick_start.sh 1                   单芯，指定用芯片1
#    sudo bash quick_start.sh 0 /data/weights/X   单芯芯片0 + 指定权重
#    sudo bash quick_start.sh dual                双芯(实验板上未通过)
#
#  做的事: 重建容器 -> 修权重 -> 渲染config -> 起daemon -> 自检
# ============================================================
set -uo pipefail

PKG="$(cd "$(dirname "$0")/.." && pwd)"
[ -d "$PKG/06_mindie" ] || PKG=/data/ascend-offline/huawei_offline_310p

MODE="${1:-0}"
WEIGHTS="${2:-/data/weights/DeepSeek-R1-7B}"
MODEL_NAME="${3:-deepseek-7b}"
IMAGE="mindie:1.0.0-300I-Duo"

C='\033[1;36m'; G='\033[1;32m'; Y='\033[1;33m'; R='\033[1;31m'; N='\033[0m'
say(){ printf "${C}[%s] %s${N}\n" "$(date +%H:%M:%S)" "$*"; }
ok(){  printf "${G}[%s] OK: %s${N}\n" "$(date +%H:%M:%S)" "$*"; }
warn(){ printf "${Y}[%s] WARN: %s${N}\n" "$(date +%H:%M:%S)" "$*"; }
die(){ printf "${R}[%s] ERROR: %s${N}\n" "$(date +%H:%M:%S)" "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "要用 sudo 跑"

case "$MODE" in
  dual|2) NPU_IDS="[[0, 1]]"; WORLD=2; DEVS="--device=/dev/davinci0 --device=/dev/davinci1" ;;
  1)      NPU_IDS="[[1]]";    WORLD=1; DEVS="--device=/dev/davinci0 --device=/dev/davinci1" ;;
  0|*)    NPU_IDS="[[0]]";    WORLD=1; DEVS="--device=/dev/davinci0 --device=/dev/davinci1" ;;
esac

printf "${C}================ 一键启动 ================${N}\n"
say "模式     : $MODE  (npuDeviceIds=$NPU_IDS  worldSize=$WORLD)"
say "权重     : $WEIGHTS"
say "模型名   : $MODEL_NAME"

# ---------- 0. 卡健康检查 ----------
say "[0/6] 检查 NPU"
command -v npu-smi >/dev/null 2>&1 || . /etc/profile.d/ascend-env.sh 2>/dev/null || true
NPU_OUT=$(timeout 25 npu-smi info 2>&1)
if echo "$NPU_OUT" | grep -q "dcmi module initialize failed"; then
    die "NPU 已挂死 (dcmi -8005)。必须【断电冷启动】，软重启无效。"
fi
CHIPS=$(echo "$NPU_OUT" | grep -c '310P')
[ "$CHIPS" -ge "$WORLD" ] || die "只检测到 $CHIPS 颗芯片，但需要 $WORLD 颗"
DM=$(dmesg -T 2>/dev/null | grep -icE "heartbeat lost|ts status")
[ "$DM" -eq 0 ] || warn "dmesg 里有 $DM 条心跳/TS 错误，卡可能不稳定，建议先断电冷启动"
ok "检测到 $CHIPS 颗芯片"
echo "$NPU_OUT" | grep "/ 2"

# ---------- 1. 权重 ----------
say "[1/6] 检查并修正权重"
[ -d "$WEIGHTS" ] || die "权重目录不存在: $WEIGHTS"
[ -f "$WEIGHTS/config.json" ] || die "$WEIGHTS 下没有 config.json"
for f in "$WEIGHTS"/*.safetensors "$WEIGHTS"/*.bin; do
    [ -e "$f" ] || continue
    SZ=$(stat -c %s "$f")
    [ "$SZ" -gt 1048576 ] || die "分片过小($SZ 字节)，是未下载完的 git-lfs 指针: $f"
done
python3 "$PKG/06_mindie/fix_dtype.py" "$WEIGHTS/config.json" 2>/dev/null || \
  warn "fix_dtype.py 没跑成，手工确认 torch_dtype 是 float16"
chown -R root:root "$WEIGHTS"; chmod -R 750 "$WEIGHTS"
ok "权重就绪"

# ---------- 2. rank_table ----------
say "[2/6] 生成 rank_table (worldSize=$WORLD)"
python3 - "$WORLD" > /data/rank_table.json <<'PY'
import json, sys
n = int(sys.argv[1])
print(json.dumps({"status":"completed","version":"1.0","server_count":"1",
 "server_list":[{"server_id":"127.0.0.1",
  "device":[{"device_id":str(i),"rank_id":str(i)} for i in range(n)]}]}, indent=2))
PY
chmod 644 /data/rank_table.json

# ---------- 3. 容器 ----------
say "[3/6] 重建容器"
mkdir -p /data/mindie-logs/plog /data/mindie-logs/atb && chmod -R 777 /data/mindie-logs
docker rm -f mindie >/dev/null 2>&1
docker run -d -it --name mindie \
  --net=host --ipc=host --shm-size=100g --privileged --restart=no \
  --device=/dev/davinci_manager --device=/dev/hisi_hdc --device=/dev/devmm_svm $DEVS \
  -v /usr/local/Ascend/driver:/usr/local/Ascend/driver:ro \
  -v /usr/local/sbin:/usr/local/sbin:ro \
  -v /usr/local/dcmi:/usr/local/dcmi:ro \
  -v /etc/ascend_install.info:/etc/ascend_install.info:ro \
  -v /usr/local/Ascend/toolbox:/usr/local/Ascend/toolbox:ro \
  -v "$WEIGHTS":/model \
  -v /data/rank_table.json:/rank_table.json:ro \
  -v /data/mindie-logs:/logs \
  "$IMAGE" bash >/dev/null || die "容器创建失败"
sleep 5
ok "容器已就绪 (权重挂在 /model, 日志挂在 /logs)"

# ---------- 4. 渲染 config ----------
say "[4/6] 渲染 config.json  ← 重建容器后必做，否则是镜像默认的 llama_65b"
docker cp "$PKG/06_mindie/render_config.py" mindie:/tmp/render_config.py
docker exec \
  -e MINDIE_PORT=1025 -e NPU_IDS="$NPU_IDS" -e WORLD_SIZE=$WORLD \
  -e MODEL_NAME="$MODEL_NAME" -e MAX_SEQ_LEN=4096 -e MAX_INPUT_TOKEN_LEN=2048 \
  -e MAX_ITER_TIMES=1024 -e MAX_BATCH_SIZE=8 -e MAX_PREFILL_BATCH_SIZE=4 \
  -e CPU_MEM_SIZE=5 -e NPU_MEM_SIZE=-1 -e TRUST_REMOTE_CODE=false \
  mindie python3 /tmp/render_config.py | grep -E "modelName|worldSize|npuDeviceIds|OK:"

# ---------- 5. 起 daemon ----------
say "[5/6] 启动 daemon (日志 -> /data/mindie-logs/daemon.log)"
# 必须先清掉上次运行的日志，否则下面的失败检测会读到旧报错，误判为启动失败
rm -f /data/mindie-logs/daemon.log /data/mindie-logs/stdout.log
rm -rf /data/mindie-logs/plog/* /data/mindie-logs/atb/* 2>/dev/null
docker exec mindie bash -c 'cat > /run_mindie.sh <<EOS
#!/bin/bash
export HCCL_RANK_TABLE_FILE=/rank_table.json
export ASCEND_GLOBAL_LOG_LEVEL=1
export ASCEND_SLOG_PRINT_TO_STDOUT=0
export ASCEND_PROCESS_LOG_PATH=/logs/plog
export ASDOPS_LOG_LEVEL=INFO
export ASDOPS_LOG_TO_FILE=1
export ASDOPS_LOG_PATH=/logs/atb
export ATB_LOG_LEVEL=INFO
export ATB_LOG_TO_FILE=1
cd /usr/local/Ascend/mindie/latest/mindie-service/bin
./mindieservice_daemon 2>&1 | tee /logs/daemon.log
EOS
chmod +x /run_mindie.sh'
nohup docker exec mindie /run_mindie.sh > /data/mindie-logs/stdout.log 2>&1 &

# ---------- 6. 等待就绪 ----------
say "[6/6] 等待服务就绪 (7B 约 2-4 分钟，14B 约 5-10 分钟)"
for i in $(seq 1 90); do
    if ss -lnt 2>/dev/null | grep -q "127.0.0.1:1025"; then
        ok "服务已监听 127.0.0.1:1025"
        break
    fi
    if grep -q "Killed\|RuntimeError\|Execute fail" /data/mindie-logs/daemon.log 2>/dev/null; then
        printf "${R}启动失败。最后的错误:${N}\n"
        grep -iE "RuntimeError|Execute fail|error code" /data/mindie-logs/daemon.log | tail -5
        DM=$(dmesg -T 2>/dev/null | grep -icE "heartbeat lost|ts status")
        [ "$DM" -gt 0 ] && printf "${R}>>> 卡已挂死，需要断电冷启动 <<<${N}\n"
        printf "${Y}收集日志:  sudo bash %s/bin/collect_logs.sh${N}\n" "$PKG"
        exit 1
    fi
    sleep 10
    [ $((i % 6)) -eq 0 ] && say "  ...已等 $((i/6)) 分钟"
done

# ---------- 自检 ----------
printf "${C}================ 自检 ================${N}\n"
RESP=$(curl -s -m 60 http://127.0.0.1:1025/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d "{\"model\":\"$MODEL_NAME\",\"messages\":[{\"role\":\"user\",\"content\":\"你好\"}],\"max_tokens\":32,\"stream\":false}")
if echo "$RESP" | grep -q '"choices"'; then
    ok "推理正常"
    echo "$RESP" | python3 -c 'import json,sys;print("  回复:",json.load(sys.stdin)["choices"][0]["message"]["content"][:80])' 2>/dev/null
else
    warn "接口无正常应答: ${RESP:0:200}"
fi
npu-smi info 2>/dev/null | grep "/ 2"

# socat 转发（Dify 要用）
HOST_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1);exit}}')
if [ -n "$HOST_IP" ]; then
    pkill -f "TCP-LISTEN:1025" 2>/dev/null
    nohup socat TCP-LISTEN:1025,bind=$HOST_IP,fork,reuseaddr TCP:127.0.0.1:1025 >/dev/null 2>&1 &
    sleep 1
    ok "socat 转发已起: $HOST_IP:1025 -> 127.0.0.1:1025"
    printf "\n${G}Dify 里填这个 endpoint:  http://%s:1025/v1${N}\n" "$HOST_IP"
    printf "${G}模型名填:               %s${N}\n\n" "$MODEL_NAME"
fi

printf "${G}================ 完成 ================${N}\n"
