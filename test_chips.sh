#!/bin/bash
# ============================================================
#  逐颗芯片验证 —— 到现场第一次跑模型前先跑这个
#
#  为什么需要：我们实验板上芯片0能用、芯片1一跑推理就挂死整张卡。
#  客户那块卡是另一块硬件，必须逐颗验证清楚哪颗能用，
#  否则后面所有问题都会被误判成"软件配置不对"。
#
#  用法: sudo bash test_chips.sh [权重路径]
#
#  每轮测试之间需要人工确认，因为一旦某颗芯片挂了，
#  必须【断电冷启动】才能继续测下一颗。
# ============================================================
set -uo pipefail

PKG="$(cd "$(dirname "$0")/.." && pwd)"
[ -d "$PKG/06_mindie" ] || PKG=/data/ascend-offline/huawei_offline_310p
WEIGHTS="${1:-/data/weights/DeepSeek-R1-7B}"
RESULT=/data/chip_test_result.txt

C='\033[1;36m'; G='\033[1;32m'; Y='\033[1;33m'; R='\033[1;31m'; N='\033[0m'
say(){ printf "${C}[%s] %s${N}\n" "$(date +%H:%M:%S)" "$*"; }
ok(){  printf "${G}%s${N}\n" "$*"; }
bad(){ printf "${R}%s${N}\n" "$*"; }

[ "$(id -u)" -eq 0 ] || { echo "要用 sudo 跑"; exit 1; }
command -v npu-smi >/dev/null 2>&1 || . /etc/profile.d/ascend-env.sh 2>/dev/null || true

card_ok() {
    timeout 25 npu-smi info 2>&1 | grep -q "310P" && \
    [ "$(dmesg -T 2>/dev/null | grep -icE 'heartbeat lost|ts status')" -eq 0 ]
}

run_one() {
    local label="$1" ids="$2" world="$3"
    printf "\n${C}=========== 测试: %s ===========${N}\n" "$label"

    if ! card_ok; then
        bad ">>> 卡当前不健康，无法测试。请【断电冷启动】后重跑本脚本 <<<"
        return 2
    fi

    rm -rf /data/mindie-logs/plog /data/mindie-logs/atb /data/mindie-logs/*.log 2>/dev/null
    mkdir -p /data/mindie-logs/plog /data/mindie-logs/atb; chmod -R 777 /data/mindie-logs

    python3 - "$world" > /data/rank_table.json <<'PY'
import json, sys
n=int(sys.argv[1])
print(json.dumps({"status":"completed","version":"1.0","server_count":"1",
 "server_list":[{"server_id":"127.0.0.1",
 "device":[{"device_id":str(i),"rank_id":str(i)} for i in range(n)]}]}, indent=2))
PY
    chmod 644 /data/rank_table.json

    docker rm -f mindie >/dev/null 2>&1
    docker run -d -it --name mindie --net=host --ipc=host --shm-size=100g --privileged --restart=no \
      --device=/dev/davinci_manager --device=/dev/hisi_hdc --device=/dev/devmm_svm \
      --device=/dev/davinci0 --device=/dev/davinci1 \
      -v /usr/local/Ascend/driver:/usr/local/Ascend/driver:ro \
      -v /usr/local/sbin:/usr/local/sbin:ro -v /usr/local/dcmi:/usr/local/dcmi:ro \
      -v /etc/ascend_install.info:/etc/ascend_install.info:ro \
      -v /usr/local/Ascend/toolbox:/usr/local/Ascend/toolbox:ro \
      -v "$WEIGHTS":/model -v /data/rank_table.json:/rank_table.json:ro \
      -v /data/mindie-logs:/logs mindie:1.0.0-300I-Duo bash >/dev/null
    sleep 5

    docker cp "$PKG/06_mindie/render_config.py" mindie:/tmp/render_config.py
    docker exec -e MINDIE_PORT=1025 -e NPU_IDS="$ids" -e WORLD_SIZE=$world \
      -e MODEL_NAME=testmodel -e MAX_SEQ_LEN=4096 -e MAX_INPUT_TOKEN_LEN=2048 \
      -e MAX_ITER_TIMES=1024 -e MAX_BATCH_SIZE=8 -e MAX_PREFILL_BATCH_SIZE=4 \
      -e CPU_MEM_SIZE=5 -e NPU_MEM_SIZE=-1 -e TRUST_REMOTE_CODE=false \
      mindie python3 /tmp/render_config.py >/dev/null 2>&1

    docker exec mindie bash -c 'cat > /run_t.sh <<EOS
#!/bin/bash
export HCCL_RANK_TABLE_FILE=/rank_table.json
export ASCEND_GLOBAL_LOG_LEVEL=1
export ASCEND_SLOG_PRINT_TO_STDOUT=0
export ASCEND_PROCESS_LOG_PATH=/logs/plog
export ASDOPS_LOG_LEVEL=INFO
export ASDOPS_LOG_TO_FILE=1
export ASDOPS_LOG_PATH=/logs/atb
cd /usr/local/Ascend/mindie/latest/mindie-service/bin
./mindieservice_daemon 2>&1 | tee /logs/daemon.log
EOS
chmod +x /run_t.sh'
    nohup docker exec mindie /run_t.sh > /data/mindie-logs/stdout.log 2>&1 &

    say "启动中，最多等 8 分钟 ..."
    local rc=1
    for i in $(seq 1 48); do
        if ss -lnt 2>/dev/null | grep -q "127.0.0.1:1025"; then rc=0; break; fi
        if [ "$(dmesg -T 2>/dev/null | grep -icE 'heartbeat lost|ts status')" -gt 0 ]; then rc=2; break; fi
        if grep -q "Killed\|RuntimeError\|Execute fail" /data/mindie-logs/daemon.log 2>/dev/null; then rc=1; break; fi
        sleep 10
    done

    case $rc in
      0) ok "【$label】通过 —— 服务已监听"
         RESP=$(curl -s -m 60 http://127.0.0.1:1025/v1/chat/completions -H 'Content-Type: application/json' \
                -d '{"model":"testmodel","messages":[{"role":"user","content":"你好"}],"max_tokens":16,"stream":false}')
         echo "$RESP" | grep -q '"choices"' && ok "  推理也正常" || printf "${Y}  但推理无应答${N}\n"
         echo "$label = 通过" >> $RESULT
         docker exec mindie bash -c "pkill -9 -f mindieservice_daemon" 2>/dev/null; sleep 3; docker restart mindie >/dev/null
         ;;
      1) bad "【$label】失败 —— 服务没起来，但卡还活着"
         grep -iE "RuntimeError|Execute fail|error code" /data/mindie-logs/daemon.log 2>/dev/null | tail -3
         echo "$label = 失败(卡存活)" >> $RESULT
         docker restart mindie >/dev/null 2>&1
         ;;
      2) bad "【$label】失败 —— 卡已挂死 (heartbeat lost)"
         bad ">>> 必须【断电冷启动】后才能继续测试 <<<"
         echo "$label = 失败(卡挂死)" >> $RESULT
         cp -r /data/mindie-logs "/data/chiptest-${label// /_}-$(date +%H%M)" 2>/dev/null
         ;;
    esac
    return $rc
}

: > $RESULT
printf "${C}#################################################${N}\n"
printf "${C}#  逐颗芯片验证  权重: %s${N}\n" "$WEIGHTS"
printf "${C}#################################################${N}\n"

run_one "单芯-芯片0" "[[0]]" 1;  R0=$?
if [ $R0 -eq 2 ]; then
    printf "\n${R}芯片0 就把卡搞挂了。断电冷启动后重跑本脚本，它会从头再来。${N}\n"
    exit 1
fi

run_one "单芯-芯片1" "[[1]]" 1;  R1=$?
if [ $R1 -eq 2 ]; then
    printf "\n${R}芯片1 挂死。这跟我们实验板上的现象一致。${N}\n"
    printf "${Y}结论：芯片1 不可用，双芯没戏，只能用芯片0 单芯。${N}\n"
    printf "${Y}请断电冷启动，然后用: sudo bash %s/bin/quick_start.sh 0${N}\n" "$PKG"
    cat $RESULT
    exit 1
fi

if [ $R0 -eq 0 ] && [ $R1 -eq 0 ]; then
    printf "\n${G}两颗芯片单独都能用，测双芯${N}\n"
    run_one "双芯-0+1" "[[0, 1]]" 2
fi

printf "\n${C}=========== 结论 ===========${N}\n"
cat $RESULT
printf "\n${Y}日志在 /data/mindie-logs/，出问题跑 collect_logs.sh 打包发出来${N}\n"
