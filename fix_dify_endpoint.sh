#!/bin/bash
# ============================================================
#  修正 Dify 里的模型 endpoint IP
#
#  为什么需要：Dify 快照是在我们的实验板上做的，数据库里存的
#  endpoint 是实验板的 IP。换到客户机器上 IP 不同，模型连不上。
#
#  用法:
#    sudo bash fix_dify_endpoint.sh                    自动探测本机 IP
#    sudo bash fix_dify_endpoint.sh 192.168.1.100      指定 IP
#
#  ⚠️ 这个脚本只能改 endpoint 里的 IP。如果模型名也要改，
#     去网页里改更保险：设置 -> 模型供应商 -> 编辑
# ============================================================
set -uo pipefail
[ "$(id -u)" -eq 0 ] || { echo "要用 sudo 跑"; exit 1; }

C='\033[1;36m'; G='\033[1;32m'; Y='\033[1;33m'; N='\033[0m'

NEW_IP="${1:-}"
if [ -z "$NEW_IP" ]; then
    NEW_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1);exit}}')
    [ -n "$NEW_IP" ] || { echo "自动探测 IP 失败，请手工指定: sudo bash $0 <IP>"; exit 1; }
fi
printf "${C}目标 IP: %s${N}\n" "$NEW_IP"

PG=$(docker ps --format '{{.Names}}' | grep -E 'db_postgres|postgres' | head -1)
[ -n "$PG" ] || { echo "找不到 Dify 的 postgres 容器，Dify 起来了吗？"; exit 1; }

echo
printf "${C}=== 当前数据库里的模型供应商配置 ===${N}\n"
docker exec "$PG" psql -U postgres -d dify -tAc \
  "select id, provider_name, left(encrypted_config, 200) from provider_models;" 2>/dev/null || \
docker exec "$PG" psql -U postgres -d dify -tAc \
  "select id, provider_name from providers;" 2>/dev/null || \
  echo "  （查不到，可能表结构不同，直接去网页改）"

cat <<TIP

$(printf "${Y}Dify 把 endpoint 加密存在数据库里（用 .env 的 SECRET_KEY 加密），${N}")
$(printf "${Y}命令行改不安全也不可靠。推荐用网页改，30 秒就好：${N}")

  1. 浏览器打开  http://$NEW_IP/
  2. 右上角头像 → 设置 → 模型供应商
  3. 找到 OpenAI-API-compatible → 对应模型 → 编辑
  4. 把 "API endpoint URL" 改成:   http://$NEW_IP:1025/v1
  5. 保存

$(printf "${C}保存前先确认这条命令能通（通了 Dify 就一定能连上）:${N}")

  curl http://$NEW_IP:1025/v1/chat/completions -H 'Content-Type: application/json' \\
    -d '{"model":"deepseek-7b","messages":[{"role":"user","content":"hi"}],"max_tokens":8,"stream":false}'

TIP

# 确保 socat 转发起着（Dify 连 MindIE 的必要条件）
printf "${C}=== 检查 socat 转发 ===${N}\n"
if ss -lnt 2>/dev/null | grep -q "$NEW_IP:1025"; then
    printf "${G}  socat 已在监听 %s:1025${N}\n" "$NEW_IP"
else
    printf "${Y}  socat 没起，现在启动${N}\n"
    pkill -f "TCP-LISTEN:1025" 2>/dev/null
    nohup socat TCP-LISTEN:1025,bind=$NEW_IP,fork,reuseaddr TCP:127.0.0.1:1025 >/dev/null 2>&1 &
    sleep 2
    ss -lnt 2>/dev/null | grep "1025" && printf "${G}  已启动${N}\n" || printf "${Y}  启动失败，检查 MindIE 是否在跑${N}\n"
fi

# 顺便更新 systemd 单元里的 IP，保证重启后还对
if [ -f /etc/systemd/system/mindie-proxy.service ]; then
    printf "${C}=== 更新 mindie-proxy.service 里的 IP ===${N}\n"
    sed -i -E "s/bind=[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/bind=$NEW_IP/" /etc/systemd/system/mindie-proxy.service
    systemctl daemon-reload
    systemctl restart mindie-proxy 2>/dev/null
    grep -o "bind=[0-9.]*" /etc/systemd/system/mindie-proxy.service
    printf "${G}  已更新并重启${N}\n"
fi
