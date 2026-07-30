#!/bin/bash
# ============================================================
#  重建 MindIE 容器 + 渲染配置 + 校验（不启动服务）
#
#  什么时候用：
#    - config.json 被改乱了
#    - 要换权重/换芯片数
#    - 容器状态异常
#
#  用法:
#    sudo bash rebuild_mindie.sh                              单芯芯片0 + 7B
#    sudo bash rebuild_mindie.sh 2                            双芯
#    sudo bash rebuild_mindie.sh 1 /data/weights/X my-model    指定芯片数/权重/模型名
#    sudo bash rebuild_mindie.sh 1 /data/weights/X my-model hccl   额外替换 HCCL 库
#
#  注意：本脚本只准备环境，不起服务。起服务用 quick_start.sh 或手动。
# ============================================================
set -uo pipefail

PKG="$(cd "$(dirname "$0")/.." && pwd)"
[ -d "$PKG/06_mindie" ] || PKG=/data/ascend-offline/huawei_offline_310p

WORLD="${1:-1}"
WEIGHTS="${2:-/data/weights/DeepSeek-R1-7B}"
MODEL_NAME="${3:-deepseek-7b}"
DO_HCCL="${4:-}"
LIB=/usr/local/Ascend/ascend-toolkit/8.0.0/aarch64-linux/lib64

C='\033[1;36m'; G='\033[1;32m'; Y='\033[1;33m'; R='\033[1;31m'; N='\033[0m'
say(){ printf "${C}[%s] %s${N}\n" "$(date +%H:%M:%S)" "$*"; }
ok(){  printf "${G}  OK: %s${N}\n" "$*"; }
die(){ printf "${R}ERROR: %s${N}\n" "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "要用 sudo 跑"
case "$WORLD" in
  1) IDS="[[0]]" ;;
  2) IDS="[[0, 1]]" ;;
  *) die "芯片数只能是 1 或 2" ;;
esac
[ -d "$WEIGHTS" ] || die "权重目录不存在: $WEIGHTS"

printf "${C}=========== 重建 MindIE ===========${N}\n"
say "芯片数=$WORLD  npuDeviceIds=$IDS  权重=$WEIGHTS  模型名=$MODEL_NAME"

# ---------- 1. 权重 ----------
say "[1/6] 权重处理"
python3 "$PKG/06_mindie/fix_dtype.py" "$WEIGHTS/config.json"
chown -R root:root "$WEIGHTS"; chmod -R 750 "$WEIGHTS"
ok "dtype=float16, 属主=root, 权限=750"

# ---------- 2. rank_table ----------
say "[2/6] rank_table"
python3 - "$WORLD" > /data/rank_table.json <<'PY'
import json, sys
n=int(sys.argv[1])
print(json.dumps({"status":"completed","version":"1.0","server_count":"1",
 "server_list":[{"server_id":"127.0.0.1",
 "device":[{"device_id":str(i),"rank_id":str(i)} for i in range(n)]}]}, indent=2))
PY
chmod 644 /data/rank_table.json
ok "$(python3 -c "import json;print('device 条数 =', len(json.load(open('/data/rank_table.json'))['server_list'][0]['device']))")"

# ---------- 3. 日志目录 ----------
say "[3/6] 日志目录"
mkdir -p /data/mindie-logs/plog /data/mindie-logs/atb && chmod -R 777 /data/mindie-logs
ok "/data/mindie-logs (会挂载为容器内 /logs)"

# ---------- 4. 重建容器 ----------
say "[4/6] 重建容器"
docker rm -f mindie >/dev/null 2>&1
docker run -d -it --name mindie \
  --net=host --ipc=host --shm-size=100g --privileged --restart=no \
  --device=/dev/davinci_manager --device=/dev/hisi_hdc --device=/dev/devmm_svm \
  --device=/dev/davinci0 --device=/dev/davinci1 \
  -v /usr/local/Ascend/driver:/usr/local/Ascend/driver:ro \
  -v /usr/local/sbin:/usr/local/sbin:ro \
  -v /usr/local/dcmi:/usr/local/dcmi:ro \
  -v /etc/ascend_install.info:/etc/ascend_install.info:ro \
  -v /usr/local/Ascend/toolbox:/usr/local/Ascend/toolbox:ro \
  -v "$WEIGHTS":/model \
  -v /data/rank_table.json:/rank_table.json:ro \
  -v /data/mindie-logs:/logs \
  mindie:1.0.0-300I-Duo bash >/dev/null || die "容器创建失败"
sleep 5
ok "容器已创建（注意：没有挂载宿主机 ascend-toolkit，这是故意的）"
docker exec mindie ls -d /model /logs

# ---------- 5. HCCL 库（可选）----------
if [ "$DO_HCCL" = "hccl" ]; then
    say "[5/6] 替换 HCCL 库"
    printf "${Y}  替换前（镜像原装）:${N}\n"
    docker exec mindie bash -c "ls -l $LIB | grep libhccl | awk '{print \"    \"\$5, \$NF}'"
    for f in "$PKG"/06_mindie/hccl/*.so; do
        docker cp "$f" "mindie:$LIB/$(basename "$f")"
    done
    docker exec mindie bash -c "chown root:root $LIB/libhccl*.so && chmod 0444 $LIB/libhccl*.so"
    printf "${Y}  替换后:${N}\n"
    docker exec mindie bash -c "ls -l $LIB | grep libhccl | awk '{print \"    \"\$5, \$NF}'"
    printf "${R}  ⚠️ 实验板上：替换库 + 双芯 会导致卡挂死，需断电冷启动${N}\n"
else
    say "[5/6] 不替换 HCCL 库（用镜像原装）"
    docker exec mindie bash -c "stat -c '  libhccl.so = %s 字节 (4069408=原装 / 4732616=替换版)' $LIB/libhccl.so"
fi

# ---------- 6. 渲染 config ----------
say "[6/6] 渲染 config.json"
docker cp "$PKG/06_mindie/render_config.py" mindie:/tmp/render_config.py
docker exec \
  -e MINDIE_PORT=1025 -e NPU_IDS="$IDS" -e WORLD_SIZE=$WORLD \
  -e MODEL_NAME="$MODEL_NAME" -e MAX_SEQ_LEN=4096 -e MAX_INPUT_TOKEN_LEN=2048 \
  -e MAX_ITER_TIMES=1024 -e MAX_BATCH_SIZE=8 -e MAX_PREFILL_BATCH_SIZE=4 \
  -e CPU_MEM_SIZE=5 -e NPU_MEM_SIZE=-1 -e TRUST_REMOTE_CODE=false \
  mindie python3 /tmp/render_config.py

printf "\n${C}=========== 配置校验 ===========${N}\n"
docker exec mindie python3 -c "
import json
c=json.load(open('/usr/local/Ascend/mindie/latest/mindie-service/conf/config.json'))
def f(n,k):
    if isinstance(n,dict):
        for a,b in n.items():
            if a==k: return b
            r=f(b,k)
            if r is not None: return r
    elif isinstance(n,list):
        for v in n:
            r=f(v,k)
            if r is not None: return r
for k in ['ipAddress','port','npuDeviceIds','worldSize','tokenizerProcessNumber',
          'modelName','modelWeightPath','maxSeqLen','maxInputTokenLen','maxBatchSize','npuMemSize']:
    print('  %-24s = %s' % (k, f(c,k)))
"

printf "\n${C}=========== 显存基线 ===========${N}\n"
npu-smi info 2>/dev/null | grep "/ 2" || echo "  npu-smi 不可用"

cat <<TIP

$(printf "${G}准备完成。起服务:${N}")

  前台（能看到全部日志，崩了 Ctrl+C）：
    sudo docker exec -it mindie bash -c 'export HCCL_RANK_TABLE_FILE=/rank_table.json; cd /usr/local/Ascend/mindie/latest/mindie-service/bin && ./mindieservice_daemon'

  或者一键（推荐）：
    sudo bash $PKG/bin/quick_start.sh $WORLD "$WEIGHTS" "$MODEL_NAME"

$(printf "${Y}成功标志: npuBlockNum 不为 0 + 'Daemon start success!'${N}")
TIP
