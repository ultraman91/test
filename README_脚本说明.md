# 脚本说明

> 所有脚本在 `huawei_offline_310p/` 下（客户机: `/data/ascend-offline/huawei_offline_310p/`）。
> 笔记本上这份是备份，U 盘万一坏了可以照着重建。

---

# ⭐ 只需要记住一条命令：`deploy.sh`

**位置**：`huawei_offline_310p/deploy.sh`（在根目录，不在 `bin/` 里）

换模型、换卡数、换 IP 全靠它。跑完直接开浏览器对话，中间不用点任何东西。

```bash
sudo bash /data/ascend-offline/huawei_offline_310p/deploy.sh -m qwen-14b -w /data/ascend-offline/weights/Qwen1.5-14B-Chat -c 2
```

| 参数 | 含义 | 默认 |
|---|---|---|
| `-m` | 模型名 | 必填 |
| `-w` | 权重目录 | 必填 |
| `-c` | 芯片数 1 或 2 | 2 |
| `-H` | 宿主机 IP | 自动探测 |
| `-x` | 上下文长度 | 4096 |
| `-b` | 并发 | 8 |
| `--no-hccl` | 不替换 HCCL 库 | 默认替换 |
| `--no-dify` | 只起推理 | — |
| `--dify-only` | 只重配 Dify（换 IP 用） | — |
| `--mock` | 占位服务应急演示 | — |

**它自动做完这些**：NPU 健康检查 → 权重 dtype/属主/TP维度校验 → rank_table → 镜像导入 → 重建容器 → **替换 HCCL 库** → 渲染 config.json → 起 daemon 并等待 → socat 转发 + systemd → 防火墙放行 → curl 自检 → Dify 注册模型 + 设默认 + 更新应用绑定 → 打印访问地址。

**失败时会直接打印下一步该试哪条命令**，照抄即可。

完整说明见《04_一键部署使用说明.md》。

---

## 1. `quick_start.sh` —— 一键起服务 ⭐最常用

用**已在实验板验证通过的配置**把服务拉起来。做的事：重建容器 → 修权重（dtype/属主）→ 生成 rank_table → 渲染 config → 起 daemon → 自检 → 起 socat 转发。

```bash
sudo bash bin/quick_start.sh
```
默认：单芯（芯片0）+ DeepSeek-R1-7B。**这是最稳的组合。**

```bash
sudo bash bin/quick_start.sh 1
```
用芯片 1（如果芯片 0 有问题）

```bash
sudo bash bin/quick_start.sh dual
```
双芯（实验板上没通过，客户机器上可以试）

```bash
sudo bash bin/quick_start.sh 0 /data/weights/Qwen1.5-14B-Chat qwen-14b
```
指定权重和模型名

**跑完会直接告诉你 Dify 里该填什么 endpoint 和模型名。**

失败时会自动判断卡有没有挂，并提示要不要断电。

---

### 2. `test_chips.sh` —— 逐颗芯片验证 ⭐到现场先跑这个

依次测试：芯片0单芯 → 芯片1单芯 → 双芯。判断哪颗芯片能用。

```bash
sudo bash bin/test_chips.sh
```

**为什么必须先跑**：我们实验板上芯片0能用、芯片1一跑推理就挂死整张卡。客户那块是另一块硬件，必须先摸清楚，否则后面所有问题都会被误判成"软件配置不对"，白白浪费时间。

如果某颗芯片把卡搞挂了，脚本会明确提示需要断电冷启动，然后你重跑它就行。

结果记在 `/data/chip_test_result.txt`。

---

### 3. `collect_logs.sh` —— 一键收集日志 ⭐出问题先跑这个

```bash
sudo bash bin/collect_logs.sh
```

产出 `/data/ascend-logs-<时间戳>.tar.gz`，微信发出来就行。

收集内容：系统信息、dmesg、npu-smi、驱动版本、MindIE 全部日志（daemon/plog/atb/mindservice）、容器配置、Dify 日志、安装日志、权重元数据。

**包里有个 `诊断结论.txt`**，是自动分析的结果，会直接告诉你：卡挂没挂、固件装没装、服务起没起、以及 plog 里**最早的那条错误**（真正的死因）。可以先自己看一眼。

⚠️ **不要在没收集日志的情况下重启或重装。** 一重启日志就没了。

---

### 4. `healthcheck.sh` —— 全链路体检

```bash
sudo bash bin/healthcheck.sh
```

检查：NPU 芯片数和健康 → docker → mindie 容器 → mindie/mindie-proxy 服务 → MindIE 接口能不能对话 → Dify 网页 → Dify 容器状态。

```bash
sudo bash bin/healthcheck.sh --wait
```
等服务起来（最多 20 分钟），适合刚重启后跑。

---

## 装机时用的

### `install_all.sh` —— 装驱动 + CANN

```bash
sudo bash install_all.sh --slim
```

`--slim`（默认，推荐）= 驱动 + CANN nnrt + toolbox（有 npu-smi 和 ascend-dmi）
`--runtime` = 驱动 + nnrt（最小）
`--full` = 再加 CANN toolkit ← **部署不需要，别装**

幂等，中断了可以重跑。**装完必须重启。**

### `install_service.sh` —— 装 docker + MindIE + Dify

```bash
sudo bash install_service.sh
```
```bash
sudo bash install_service.sh --no-dify
```

### `uninstall_all.sh` —— 卸载驱动和 CANN

```bash
sudo bash uninstall_all.sh
```

---

## 运维时用的

### `rebuild_mindie.sh` —— 重建容器 + 渲染配置（不启动）

config.json 被改乱了、要换权重、容器状态异常时用。

```bash
sudo bash bin/rebuild_mindie.sh 1 /data/weights/DeepSeek-R1-7B deepseek-7b
```

参数：芯片数(1/2)、权重路径、模型名。加第四个参数 `hccl` 会额外替换 HCCL 库。

跑完会打印完整的配置校验结果，确认无误再手动起服务。

### `switch_model.sh` —— 换模型

```bash
sudo bash bin/switch_model.sh /data/weights/新模型 新模型名 2
```

改 deploy.conf → 停服务 → 修权重 → 重建容器 → 重渲染 config → 起服务 → 自检。

**别忘了 Dify 侧也要改模型名。**

### `fix_dify_endpoint.sh` —— 修 Dify 的 endpoint IP

Dify 快照里存的是实验板的 IP，换机器后要改。

```bash
sudo bash bin/fix_dify_endpoint.sh
```

会自动探测本机 IP，起 socat 转发，更新 systemd 单元里的 IP，并告诉你网页里该怎么改。

---

## 打包/清理（回来后用）

### `make_package.sh` —— 把当前环境打包成离线包

```bash
sudo bash bin/make_package.sh
```

### `cleanup_build.sh` —— 清理构建痕迹

```bash
sudo bash bin/cleanup_build.sh
```

交付板子前跑，删掉 `/data/ascend-build`、yum 缓存、docker 悬空镜像、history。

---

## 底层脚本（一般不直接调用）

| 脚本 | 作用 |
|---|---|
| `bin/common.sh` | 公共函数库（日志、配置加载、IP 探测），被其他脚本 source |
| `06_mindie/render_config.py` | 渲染 MindIE config.json。**解析 JSON 后改写**，比文档里的 sed 稳得多，字段顺序/缩进变了都不影响 |
| `06_mindie/fix_dtype.py` | 把权重 config.json 的 `torch_dtype` 强制改成 `float16`（310P 不支持 BF16） |
| `06_mindie/wait_npu_ready.sh` | 循环等 `npu-smi` 可用。解决开机时 systemd 比驱动快、抢设备把状态搞坏的问题 |
| `04_docker/install_docker.sh` | 装 docker + compose + socat + 防火墙 |
| `06_mindie/install_mindie.sh` | MindIE 容器 + 配置 + systemd 单元 |
| `07_dify/install_dify.sh` | 还原 Dify 快照并启动 |

---

## systemd 服务

| 单元 | 作用 |
|---|---|
| `mindie.service` | MindIE 推理服务。带 NPU 就绪门禁 + 重启限流（10分钟最多2次，防止重启风暴拖挂卡） |
| `mindie-proxy.service` | socat 转发，取代文档里的 `nohup socat &`，重启后自动恢复 |

```bash
sudo systemctl start mindie mindie-proxy
sudo systemctl status mindie
sudo journalctl -u mindie -f
```

---

## 一句话决策树

```
到现场
  └→ 先跑 test_chips.sh          搞清楚哪颗芯片能用
       ├→ 芯片0 能用  → quick_start.sh 0     ← 大概率走这条
       ├→ 芯片1 能用  → quick_start.sh 1
       ├→ 双芯都能用  → quick_start.sh dual  ← 最理想
       └→ 都不能用    → collect_logs.sh，发我

服务起来后
  └→ healthcheck.sh 确认全链路
       └→ fix_dify_endpoint.sh 修 Dify 的 IP
            └→ 网页里配模型，跑通对话

出任何问题
  └→ collect_logs.sh  →  发我
```


---

# 新增脚本（2026-07-30 晚）

## `bin/dify_setup.py` —— 自动配置 Dify 模型

`deploy.sh` 内部调的就是它，也能单独用（只改 IP、不动 MindIE 时）：

```bash
sudo python3 bin/dify_setup.py --model deepseek-7b --host 192.168.1.50
```

做的事：登录 Dify → 在 OpenAI-API-compatible 下注册模型 → 设为默认系统模型 → 把所有已有应用的模型绑定改过来 → 删掉旧模型 → 清理模型名里的空白字符（防制表符坑）。

加 `--keep-old` 可保留旧模型。

## `bin/mock_openai.py` —— 占位模型服务（应急）

MindIE 起不来但又必须演示时用。它在 1025 端口提供标准 OpenAI 兼容接口，Dify 能正常注册、正常对话，回复是固定的占位文本。

```bash
sudo bash deploy.sh -m deepseek-7b --mock
```

单独起 / 停：

```bash
sudo systemd-run --unit=mock-openai --collect /usr/bin/python3 bin/mock_openai.py
sudo systemctl stop mock-openai
```

**它只是验证/演示工具。** Dify 数据库存的是 endpoint + 模型名，跟后端谁在监听无关，真 MindIE 起来后无缝切换，Dify 一行不用改。
