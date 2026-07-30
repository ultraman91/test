#!/bin/bash
# ============================================================================
#  一键部署 —— 换模型 / 换卡数 / 换 IP，全部一条命令搞定
#
#  最常用（双卡 + 指定模型）:
#     sudo bash deploy.sh -m qwen-14b -w /data/ascend-offline/weights/Qwen1.5-14B-Chat -c 2
#
#  单卡:
#     sudo bash deploy.sh -m deepseek-7b -w /data/ascend-offline/weights/DeepSeek-R1-7B -c 1
#
#  只换 IP（模型不变，比如客户换了网段）:
#     sudo bash deploy.sh --dify-only
#
#  MindIE 起不来时，先用占位服务把 Dify 演示跑通:
#     sudo bash deploy.sh -m deepseek-7b --mock
#
#  参数:
#     -m, --model    模型名（Dify 和 curl 里用的名字，自定义）
#     -w, --weights  权重目录
#     -c, --cards    用几颗芯片: 1 或 2 (默认 2)
#     -H, --host     宿主机 IP (默认自动探测)
#     -x, --ctx      上下文长度 (默认 4096)
#     -b, --batch    最大并发 (默认 8)
#         --no-hccl  不替换 HCCL 库（默认替换）
#         --no-dify  只起推理，不动 Dify
#         --dify-only 只重配 Dify，不动 MindIE
#         --mock     用占位服务替代 MindIE（应急演示用）
# ============================================================================
set -uo pipefail

PKG="$(cd "$(dirname "$0")/.." && pwd)"
[ -d "$PKG/06_mindie" ] || PKG=/data/ascend-offline/huawei_offline_310p
[ -d "$PKG/06_mindie" ] || PKG=/home/wf/桌面/huawei_offline_310p

MODEL=""; WEIGHTS=""; CARDS=2; HOST_IP=""; CTX=4096; BATCH=8
DO_HCCL=1; DO_DIFY=1; DIFY_ONLY=0; USE_MOCK=0
PORT=1025
IMAGE="mindie:1.0.0-300I-Duo"
LIB=/usr/local/Ascend/ascend-toolkit/8.0.0/aarch64-linux/lib64
LOGDIR=/data/mindie-logs

C='\033[1;36m'; G='\033[1;32m'; Y='\033[1;33m'; R='\033[1;31m'; N='\033[0m'
say(){  printf "${C}[%s] %s${N}\n" "$(date +%H:%M:%S)" "$*"; }
ok(){   printf "${G}  OK: %s${N}\n" "$*"; }
warn(){ printf "${Y}  WARN: %s${N}\n" "$*"; }
die(){  printf "${R}\nERROR: %s${N}\n" "$*" >&2; exit 1; }
hr(){   printf "${C}%s${N}\n" "------------------------------------------------------------"; }

while [ $# -gt 0 ]; do
  case "$1" in
    -m|--model)   MODEL="$2"; shift 2 ;;
    -w|--weights) WEIGHTS="$2"; shift 2 ;;
    -c|--cards)   CARDS="$2"; shift 2 ;;
    -H|--host)    HOST_IP="$2"; shift 2 ;;
    -x|--ctx)     CTX="$2"; shift 2 ;;
    -b|--batch)   BATCH="$2"; shift 2 ;;
    --no-hccl)    DO_HCCL=0; shift ;;
    --no-dify)    DO_DIFY=0; shift ;;
    --dify-only)  DIFY_ONLY=1; shift ;;
    --mock)       USE_MOCK=1; shift ;;
    -h|--help)    sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "未知参数: $1  （用 -h 看帮助）" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "要用 sudo 运行"

# ---------- 自动探测 IP ----------
if [ -z "$HOST_IP" ]; then
    HOST_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1);exit}}')
    [ -n "$HOST_IP" ] || HOST_IP=$(ip -4 addr | awk '/inet 192|inet 10\.|inet 172\./{split($2,a,"/");print a[1];exit}')
    [ -n "$HOST_IP" ] || die "自动探测 IP 失败，请用 -H 指定"
fi

# ---------- 卡数 ----------
case "$CARDS" in
  1) NPU_IDS="[[0]]";    DEVS="--device=/dev/davinci0" ;;
  2) NPU_IDS="[[0, 1]]"; DEVS="--device=/dev/davinci0 --device=/dev/davinci1" ;;
  *) die "--cards 只能是 1 或 2（这张卡是双芯 310P）" ;;
esac

hr
printf "${C}  一键部署${N}\n"
printf "  模型名   : %s\n" "${MODEL:-<不变>}"
printf "  权重     : %s\n" "${WEIGHTS:-<不变>}"
printf "  芯片数   : %s  (npuDeviceIds=%s)\n" "$CARDS" "$NPU_IDS"
printf "  宿主机IP : %s\n" "$HOST_IP"
printf "  上下文   : %s   并发: %s\n" "$CTX" "$BATCH"
printf "  HCCL替换 : %s\n" "$([ $DO_HCCL = 1 ] && echo 是 || echo 否)"
hr

# ============================================================================
#  A. 推理服务（--dify-only 时跳过）
# ============================================================================
if [ "$DIFY_ONLY" = "0" ]; then
  [ -n "$MODEL" ] || die "缺少 -m 模型名"

  # ---------- A1. 占位服务模式 ----------
  if [ "$USE_MOCK" = "1" ]; then
      say "[应急] 启动占位服务替代 MindIE"
      systemctl stop mock-openai 2>/dev/null
      docker rm -f mindie >/dev/null 2>&1
      sed -i "s/^MODEL = .*/MODEL = \"$MODEL\"/" "$PKG/bin/mock_openai.py" 2>/dev/null
      systemd-run --unit=mock-openai --collect /usr/bin/python3 "$PKG/bin/mock_openai.py" >/dev/null 2>&1
      sleep 3
      ss -lnt 2>/dev/null | grep -q ":$PORT" || die "占位服务起不来"
      ok "占位服务已监听 $PORT （注意：这不是真模型，仅供打通 Dify 演示）"
  else
    # ---------- A2. NPU 健康检查 ----------
    say "[1/8] 检查 NPU"
    command -v npu-smi >/dev/null 2>&1 || . /etc/profile.d/ascend-env.sh 2>/dev/null || true
    NPU_OUT=$(timeout 30 npu-smi info 2>&1)
    if echo "$NPU_OUT" | grep -q "dcmi module initialize failed"; then
        die "NPU 已挂死 (dcmi -8005)
  必须【关机 → 拔电源等15秒 → 开机】，reboot 救不回来。
  恢复后重跑本命令。急着演示可以先加 --mock 用占位服务。"
    fi
    CHIPS=$(echo "$NPU_OUT" | grep -c '310P')
    [ "$CHIPS" -ge "$CARDS" ] || die "只检测到 $CHIPS 颗芯片，但要求 $CARDS 颗"
    DM=$(dmesg -T 2>/dev/null | grep -icE "heartbeat lost|ts status")
    [ "$DM" -eq 0 ] || warn "dmesg 有 $DM 条心跳错误，卡可能不稳定，失败的话先断电冷启动"
    ok "$CHIPS 颗芯片在线"
    echo "$NPU_OUT" | grep "/ 2" | sed 's/^/    /'

    # ---------- A3. 权重 ----------
    say "[2/8] 处理权重"
    [ -n "$WEIGHTS" ] || die "缺少 -w 权重目录"
    [ -d "$WEIGHTS" ] || die "权重目录不存在: $WEIGHTS"
    [ -f "$WEIGHTS/config.json" ] || die "$WEIGHTS 里没有 config.json，不像模型目录"
    for f in "$WEIGHTS"/*.safetensors "$WEIGHTS"/*.bin; do
        [ -e "$f" ] || continue
        SZ=$(stat -c %s "$f")
        [ "$SZ" -gt 1048576 ] || die "分片只有 $SZ 字节，是没下完的 git-lfs 指针: $(basename "$f")"
    done
    # 310P 不支持 BF16
    python3 "$PKG/06_mindie/fix_dtype.py" "$WEIGHTS/config.json" 2>&1 | sed 's/^/    /'
    # MindIE 校验权重属主必须与运行用户(root)一致
    chown -R root:root "$WEIGHTS"; chmod -R 750 "$WEIGHTS"
    # TP 维度整除性检查
    python3 - "$WEIGHTS/config.json" "$CARDS" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1])); tp = int(sys.argv[2])
bad = []
for k in ("num_attention_heads", "num_key_value_heads", "intermediate_size", "vocab_size"):
    v = cfg.get(k)
    if isinstance(v, int) and v % tp:
        bad.append("%s=%d 不能被 %d 整除" % (k, v, tp))
if bad:
    print("    \033[1;31m张量并行维度不匹配: %s\033[0m" % "; ".join(bad))
    print("    \033[1;31m这个模型无法用 %d 卡切分，改用单卡 (-c 1)\033[0m" % tp)
    sys.exit(1)
print("    TP=%d 维度检查通过" % tp)
PY
    [ $? -eq 0 ] || die "模型无法按 $CARDS 卡切分"
    ok "权重就绪 ($(du -sh "$WEIGHTS" | cut -f1))"

    # ---------- A4. rank_table ----------
    say "[3/8] 生成 rank_table"
    python3 - "$CARDS" > /data/rank_table.json <<'PY'
import json, sys
n = int(sys.argv[1])
print(json.dumps({"status":"completed","version":"1.0","server_count":"1",
 "server_list":[{"server_id":"127.0.0.1",
  "device":[{"device_id":str(i),"rank_id":str(i)} for i in range(n)]}]}, indent=2))
PY
    chmod 644 /data/rank_table.json
    ok "$CARDS 个 device"

    # ---------- A5. 镜像 ----------
    say "[4/8] 确认 MindIE 镜像"
    if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
        TAR=$(ls "$PKG"/05_images/mindie*.tar 2>/dev/null | head -1)
        [ -n "$TAR" ] || die "没有 $IMAGE，也找不到 05_images/mindie*.tar"
        say "  首次导入镜像（13.9G，5-10 分钟）..."
        docker load -i "$TAR" >/dev/null || die "镜像导入失败"
        LOADED=$(docker images --format '{{.Repository}}:{{.Tag}}' | grep -i mindie | head -1)
        [ "$LOADED" = "$IMAGE" ] || docker tag "$LOADED" "$IMAGE"
    fi
    ok "$IMAGE"

    # ---------- A6. 容器 ----------
    say "[5/8] 重建容器"
    mkdir -p $LOGDIR/plog $LOGDIR/atb && chmod -R 777 $LOGDIR
    rm -f $LOGDIR/daemon.log $LOGDIR/stdout.log
    rm -rf $LOGDIR/plog/* $LOGDIR/atb/* 2>/dev/null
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
      -v $LOGDIR:/logs \
      "$IMAGE" bash >/dev/null || die "容器创建失败"
    sleep 5
    ok "容器已建（不挂宿主机 ascend-toolkit，那样会破坏算子库）"

    # ---------- A7. HCCL ----------
    if [ "$DO_HCCL" = "1" ]; then
        say "[6/8] 替换 HCCL 库（双芯通信必需）"
        ls "$PKG"/06_mindie/hccl/*.so >/dev/null 2>&1 || die "找不到 $PKG/06_mindie/hccl/*.so"
        for f in "$PKG"/06_mindie/hccl/*.so; do
            docker cp "$f" "mindie:$LIB/$(basename "$f")" || die "拷贝 $(basename "$f") 失败"
        done
        # 通配符必须在容器内展开，宿主机上没有这个路径
        docker exec mindie bash -c "chown root:root $LIB/libhccl*.so && chmod 0444 $LIB/libhccl*.so"
        docker exec mindie bash -c "ls -l $LIB | grep libhccl | awk '{printf \"    %s  %s\\n\", \$5, \$NF}'"
        ok "已替换"
    else
        say "[6/8] 跳过 HCCL 替换（用镜像自带）"
    fi

    # ---------- A8. config.json ----------
    say "[7/8] 渲染 config.json（重建容器后必做，否则是镜像默认的 llama_65b）"
    docker cp "$PKG/06_mindie/render_config.py" mindie:/tmp/render_config.py
    IN_LEN=$(( CTX / 2 ))
    docker exec \
      -e MINDIE_PORT=$PORT -e NPU_IDS="$NPU_IDS" -e WORLD_SIZE=$CARDS \
      -e MODEL_NAME="$MODEL" -e MAX_SEQ_LEN=$CTX -e MAX_INPUT_TOKEN_LEN=$IN_LEN \
      -e MAX_ITER_TIMES=$(( CTX / 4 )) -e MAX_BATCH_SIZE=$BATCH \
      -e MAX_PREFILL_BATCH_SIZE=$(( BATCH / 2 )) \
      -e CPU_MEM_SIZE=5 -e NPU_MEM_SIZE=-1 -e TRUST_REMOTE_CODE=false \
      mindie python3 /tmp/render_config.py | grep -E "modelName|worldSize|npuDeviceIds|maxSeqLen|OK:" | sed 's/^/  /'

    # ---------- A9. 启动 ----------
    say "[8/8] 启动 daemon（${CARDS}卡，日志 -> $LOGDIR/daemon.log）"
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
    nohup docker exec mindie /run_mindie.sh > $LOGDIR/stdout.log 2>&1 &

    say "  等待加载（7B 约 2-4 分钟，14B 约 5-10 分钟，32B 更久）"
    STARTED=0
    for i in $(seq 1 120); do
        if ss -lnt 2>/dev/null | grep -q "127.0.0.1:$PORT"; then STARTED=1; break; fi
        if grep -qE "Killed|RuntimeError|Execute fail" $LOGDIR/daemon.log 2>/dev/null; then break; fi
        sleep 10
        [ $((i % 6)) -eq 0 ] && say "    ...已等 $((i/6)) 分钟"
    done

    if [ "$STARTED" != "1" ]; then
        printf "${R}\n  MindIE 启动失败。最后的错误:${N}\n"
        grep -iE "RuntimeError|Execute fail|error code|npuBlockNum" $LOGDIR/daemon.log 2>/dev/null | tail -4 | sed 's/^/    /'
        DM=$(dmesg -T 2>/dev/null | grep -icE "heartbeat lost|ts status")
        if [ "$DM" -gt 0 ]; then
            printf "${R}  >>> 卡已挂死，必须断电冷启动 <<<${N}\n"
        fi
        printf "${Y}\n  可以试:${N}\n"
        [ "$CARDS" = "2" ] && printf "    改单卡:   sudo bash %s -m %s -w %s -c 1\n" "$0" "$MODEL" "$WEIGHTS"
        [ "$DO_HCCL" = "1" ] && printf "    不换HCCL: sudo bash %s -m %s -w %s -c %s --no-hccl\n" "$0" "$MODEL" "$WEIGHTS" "$CARDS"
        printf "    降上下文: sudo bash %s -m %s -w %s -c %s -x 2048 -b 4\n" "$0" "$MODEL" "$WEIGHTS" "$CARDS"
        printf "    应急演示: sudo bash %s -m %s --mock\n" "$0" "$MODEL"
        printf "    收集日志: sudo bash %s/bin/collect_logs.sh\n" "$PKG"
        exit 1
    fi
    ok "MindIE 已监听 127.0.0.1:$PORT"
    npu-smi info 2>/dev/null | grep "/ 2" | sed 's/^/    /'
  fi

  # ---------- A10. socat 转发 ----------
  # 占位服务本身就监听 0.0.0.0，不需要转发；只有 MindIE 才需要（它只能绑 127.0.0.1）
  if [ "$USE_MOCK" = "1" ]; then
    say "占位服务已监听 0.0.0.0，无需 socat 转发"
  else
  say "配置对外转发（MindIE 只能监听 127.0.0.1，Dify 在容器里够不着）"
  pkill -f "TCP-LISTEN:$PORT" 2>/dev/null
  cat > /etc/systemd/system/mindie-proxy.service <<UNIT
[Unit]
Description=socat forward ${HOST_IP}:${PORT} -> 127.0.0.1:${PORT}
After=network-online.target
[Service]
ExecStart=/usr/bin/socat TCP-LISTEN:${PORT},bind=${HOST_IP},fork,reuseaddr TCP:127.0.0.1:${PORT}
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable mindie-proxy >/dev/null 2>&1
  systemctl restart mindie-proxy
  sleep 2
  ss -lnt 2>/dev/null | grep -qE "($HOST_IP|0\.0\.0\.0):$PORT" && ok "转发已起 $HOST_IP:$PORT" || warn "转发没起来，Dify 会连不上"
  fi

  # ---------- A11. 防火墙 ----------
  if systemctl is-active --quiet firewalld; then
      firewall-cmd --permanent --add-port=$PORT/tcp >/dev/null 2>&1
      firewall-cmd --permanent --add-port=80/tcp >/dev/null 2>&1
      firewall-cmd --permanent --zone=trusted --add-source=172.17.0.0/16 >/dev/null 2>&1
      firewall-cmd --permanent --zone=trusted --add-source=172.18.0.0/16 >/dev/null 2>&1
      firewall-cmd --reload >/dev/null 2>&1
      ok "防火墙已放行 $PORT/80，并信任 docker 网段（不放行 Dify 会报 No route to host）"
  fi

  # ---------- A12. 自检 ----------
  hr
  say "接口自检"
  RESP=$(curl -s -m 90 "http://$HOST_IP:$PORT/v1/chat/completions" \
    -H 'Content-Type: application/json' \
    -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"你好\"}],\"max_tokens\":32,\"stream\":false}")
  if echo "$RESP" | grep -q '"choices"'; then
      ok "推理正常"
      echo "$RESP" | python3 -c 'import json,sys;print("    回复:",json.load(sys.stdin)["choices"][0]["message"]["content"][:70])' 2>/dev/null
  else
      warn "接口无正常应答: ${RESP:0:180}"
      warn "Dify 那边大概率也连不上，先解决这个"
  fi
fi

# ============================================================================
#  B. Dify
# ============================================================================
if [ "$DO_DIFY" = "1" ]; then
  hr
  say "配置 Dify"

  if [ ! -d /opt/dify/docker ]; then
      TAR=$(ls "$PKG"/07_dify/dify-configured.tar.gz 2>/dev/null | head -1)
      if [ -n "$TAR" ]; then
          say "  首次部署，还原 Dify 快照"
          tar xzf "$TAR" -C /opt && chown -R 1001:1001 /opt/dify/docker/volumes/app/storage 2>/dev/null
          IMGTAR=$(ls "$PKG"/05_images/dify-images.tar 2>/dev/null | head -1)
          [ -n "$IMGTAR" ] && { say "  导入 Dify 镜像（8G）"; docker load -i "$IMGTAR" >/dev/null; }
      else
          warn "没有 Dify 快照，跳过"; DO_DIFY=0
      fi
  fi
fi

if [ "$DO_DIFY" = "1" ]; then
  RUNNING=$(docker ps --filter name=docker- --format '{{.Names}}' 2>/dev/null | wc -l)
  if [ "$RUNNING" -lt 10 ]; then
      say "  拉起 Dify"
      # docker 重启过之后容器会记着已删除的网络ID，必须 down 再 up
      (cd /opt/dify/docker && /usr/local/bin/docker-compose down --remove-orphans >/dev/null 2>&1)
      docker network prune -f >/dev/null 2>&1
      (cd /opt/dify/docker && /usr/local/bin/docker-compose up -d >/dev/null 2>&1)
      for i in $(seq 1 30); do
          CODE=$(curl -s -o /dev/null -w '%{http_code}' -m 5 http://127.0.0.1/ 2>/dev/null)
          [ "$CODE" = "200" ] || [ "$CODE" = "307" ] && break
          sleep 5
      done
  fi
  NCT=$(docker ps --filter name=docker- --format '{{.Names}}' | wc -l)
  CODE=$(curl -s -o /dev/null -w '%{http_code}' -m 8 http://127.0.0.1/ 2>/dev/null)
  ok "Dify $NCT 个容器，网页 HTTP $CODE"

  if [ -n "$MODEL" ]; then
      python3 "$PKG/bin/dify_setup.py" --model "$MODEL" --host "$HOST_IP" \
              --port "$PORT" --context "$CTX" 2>&1 | sed 's/^/  /'
  fi
fi

# ============================================================================
hr
printf "${G}  部署完成${N}\n\n"
printf "    对话页面   http://%s/\n" "$HOST_IP"
printf "    账号       572643244@qq.com  /  qwe123!@#\n"
printf "    模型接口   http://%s:%s/v1\n" "$HOST_IP" "$PORT"
printf "    模型名     %s\n" "${MODEL:-<不变>}"
[ "$USE_MOCK" = "1" ] && printf "${Y}    注意：当前是占位服务，不是真模型${N}\n"
printf "\n"
printf "    换模型     sudo bash %s -m 新名字 -w /新/权重路径 -c %s\n" "$0" "$CARDS"
printf "    只换IP     sudo bash %s --dify-only\n" "$0"
printf "    体检       sudo bash %s/bin/healthcheck.sh\n" "$PKG"
printf "    收日志     sudo bash %s/bin/collect_logs.sh\n" "$PKG"
hr
