#!/bin/bash
# ============================================================
#  一键收集所有日志 —— 出问题求助前先跑这个
#
#  用法: sudo bash collect_logs.sh
#  产出: /data/ascend-logs-<时间戳>.tar.gz
#
#  ⚠️ 重要：不要在没收集日志的情况下重启或重装。
#     一重启日志就没了，问题就查不下去了。
# ============================================================
set -uo pipefail
[ "$(id -u)" -eq 0 ] || { echo "要用 sudo 跑"; exit 1; }

TS=$(date +%Y%m%d_%H%M%S)
OUT=/tmp/ascend-logs-$TS
mkdir -p "$OUT"/{system,npu,mindie,dify,install}

echo "收集中 ..."

# ---------- 系统 ----------
{
  echo "===== 时间 ====="; date
  echo "===== OS ====="; cat /etc/os-release
  echo "===== 内核 ====="; uname -a
  echo "===== 内存 ====="; free -h
  echo "===== 磁盘 ====="; df -hT
  echo "===== CPU ====="; lscpu | head -20
  echo "===== 网络 ====="; ip -4 addr | grep inet
  echo "===== 监听端口 ====="; ss -lntp 2>/dev/null | head -30
} > "$OUT/system/summary.txt" 2>&1

dmesg -T > "$OUT/system/dmesg.txt" 2>&1
dmesg -T | grep -iE "ascend|davinci|heartbeat|ts status|devmm" > "$OUT/system/dmesg_ascend.txt" 2>&1

# ---------- NPU ----------
{
  echo "===== lspci ====="; lspci | grep -i d500
  echo; echo "===== npu-smi info ====="; timeout 25 npu-smi info 2>&1
  echo; echo "===== npu-smi -l ====="; timeout 25 npu-smi info -l 2>&1
  echo; echo "===== ascend-dmi -i ====="; timeout 25 ascend-dmi -i 2>&1
  echo; echo "===== 驱动版本 ====="; cat /usr/local/Ascend/driver/version.info 2>/dev/null
  echo; echo "===== 已装组件 ====="; ls -1 /usr/local/Ascend/ 2>/dev/null
  echo; echo "===== 固件 ====="; ls -1 /usr/local/Ascend/firmware 2>/dev/null || echo "固件目录不存在（从未安装固件包）"
  echo; echo "===== 内核模块 ====="; lsmod | grep -iE "davinci|ascend|drv"
  echo; echo "===== 设备节点 ====="; ls -l /dev/davinci* /dev/hisi_hdc /dev/devmm_svm 2>&1
} > "$OUT/npu/npu.txt" 2>&1

cp -r /var/log/ascend_seclog "$OUT/npu/" 2>/dev/null

# ---------- MindIE ----------
cp -r /data/mindie-logs "$OUT/mindie/" 2>/dev/null
cp /data/rank_table.json "$OUT/mindie/" 2>/dev/null
{
  echo "===== 容器列表 ====="; docker ps -a 2>&1
  echo; echo "===== mindie 容器详情 ====="; docker inspect mindie 2>/dev/null | head -120
  echo; echo "===== 容器内 config.json ====="
  docker exec mindie cat /usr/local/Ascend/mindie/latest/mindie-service/conf/config.json 2>&1
  echo; echo "===== 容器内 HCCL 库 ====="
  docker exec mindie bash -c 'ls -l /usr/local/Ascend/ascend-toolkit/8.0.0/aarch64-linux/lib64/ | grep libhccl' 2>&1
  echo; echo "===== 容器内进程 ====="; docker exec mindie ps -ef 2>&1 | head -20
  echo; echo "===== mindservice.log 尾部 ====="
  docker exec mindie tail -100 /usr/local/Ascend/mindie/latest/mindie-service/logs/mindservice.log 2>&1
} > "$OUT/mindie/container.txt" 2>&1

journalctl -u mindie --no-pager -n 500 > "$OUT/mindie/systemd_mindie.log" 2>&1
journalctl -u mindie-proxy --no-pager -n 100 > "$OUT/mindie/systemd_proxy.log" 2>&1

# 权重信息（只记元数据不拷权重）
{
  for d in /data/weights/*/; do
    echo "===== $d ====="
    ls -lh "$d" 2>/dev/null | head -20
    echo "--- config.json ---"
    cat "$d/config.json" 2>/dev/null
    echo
  done
} > "$OUT/mindie/weights_info.txt" 2>&1

# ---------- Dify ----------
{
  echo "===== Dify 容器 ====="; docker ps -a --filter name=docker- 2>&1
  echo; echo "===== .env (脱敏) ====="
  sed -E 's/(SECRET_KEY|PASSWORD|_KEY)=.*/\1=<已脱敏>/I' /opt/dify/docker/.env 2>/dev/null
  echo; echo "===== compose 里的 privileged ====="
  grep -n -B1 "privileged" /opt/dify/docker/docker-compose.yaml 2>/dev/null
  echo; echo "===== volumes 大小 ====="; du -sh /opt/dify/docker/volumes/* 2>/dev/null
} > "$OUT/dify/dify.txt" 2>&1

for c in docker-api-1 docker-nginx-1 docker-plugin_daemon-1 docker-web-1 docker-worker-1; do
    docker logs --tail 200 "$c" > "$OUT/dify/$c.log" 2>&1
done

# ---------- 安装日志 ----------
cp -r /data/ascend-offline/huawei_offline_310p/logs "$OUT/install/" 2>/dev/null
cp /data/ascend-build/*.log "$OUT/install/" 2>/dev/null

# ---------- 自动诊断 ----------
{
  echo "############ 自动诊断 ############"
  echo
  if timeout 20 npu-smi info 2>&1 | grep -q "dcmi module initialize failed"; then
      echo "🔴 NPU 已挂死 (dcmi -8005) —— 必须断电冷启动，软重启无效"
  elif timeout 20 npu-smi info 2>&1 | grep -q 310P; then
      echo "🟢 NPU 正常"
  else
      echo "🔴 npu-smi 不可用（环境变量没加载？先 source /etc/profile.d/ascend-env.sh）"
  fi

  DM=$(dmesg -T 2>/dev/null | grep -icE "heartbeat lost|ts status")
  [ "$DM" -eq 0 ] && echo "🟢 dmesg 无心跳/TS 错误" || echo "🔴 dmesg 有 $DM 条心跳/TS 错误 —— 卡挂过"

  [ -d /usr/local/Ascend/firmware ] && echo "🟢 固件已安装" || echo "🟡 固件从未安装（用的是卡上出厂固件）"

  docker ps 2>/dev/null | grep -q mindie && echo "🟢 mindie 容器在跑" || echo "🔴 mindie 容器没跑"
  ss -lnt 2>/dev/null | grep -q "127.0.0.1:1025" && echo "🟢 MindIE 端口在听" || echo "🔴 MindIE 1025 端口没监听"
  ss -lnt 2>/dev/null | grep -qE "[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:1025" && echo "🟢 socat 转发在跑" || echo "🟡 socat 转发没起（Dify 会连不上）"

  N=$(docker ps --filter name=docker- --format '{{.Names}}' 2>/dev/null | wc -l)
  [ "$N" -ge 10 ] && echo "🟢 Dify 容器 $N 个在跑" || echo "🟡 Dify 只有 $N 个容器在跑（正常应 15 个）"

  echo
  echo "############ plog 里最早的错误（真正的死因）############"
  grep -rhiE "\[ERROR\]" /data/mindie-logs/plog/ 2>/dev/null \
    | grep -viE "GetDevErrMsg|no valid device|error msg handler|rtGetDevMsg" | head -8

  echo
  echo "############ daemon.log 里的错误 ############"
  grep -iE "RuntimeError|Execute fail|error code|Killed" /data/mindie-logs/daemon.log 2>/dev/null | tail -8
} > "$OUT/诊断结论.txt" 2>&1

# ---------- 打包 ----------
TAR=/data/ascend-logs-$TS.tar.gz
tar czf "$TAR" -C /tmp "ascend-logs-$TS" 2>/dev/null
rm -rf "$OUT"
chmod 644 "$TAR"

echo
echo "================================================"
echo " 日志已打包: $TAR"
ls -lh "$TAR"
echo "================================================"
echo
echo "把这个文件发出来。同时最好附上："
echo "  1. 你执行的完整命令"
echo "  2. 屏幕上的完整报错"
echo
echo "包里的【诊断结论.txt】是自动分析，可以先自己看一眼。"
