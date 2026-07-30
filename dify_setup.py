#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""自动配置 Dify 的模型供应商 —— 换模型 / 换 IP 时用，不用手点网页。

做的事：
  1. 登录 Dify
  2. 在 OpenAI-API-compatible 供应商下注册/更新模型（endpoint + 模型名）
  3. 设为默认系统模型
  4. 把已有应用绑定的模型名一起改掉
  5. 清掉旧模型（模型名变了的话）

用法:
  python3 dify_setup.py --model deepseek-7b --host 192.168.1.10
  python3 dify_setup.py --model qwen-14b --host 192.168.1.10 --context 8192
  python3 dify_setup.py --model qwen-14b --host 192.168.1.10 --keep-old

参数都有默认值，最少只要 --model 和 --host。
"""
import argparse
import base64
import json
import subprocess
import sys
import urllib.error
import urllib.request

PROVIDER = "langgenius/openai_api_compatible/openai_api_compatible"


def color(s, c):
    return "\033[1;%dm%s\033[0m" % (c, s)


def ok(s):
    print(color("  OK: " + s, 32))


def warn(s):
    print(color("  WARN: " + s, 33))


def die(s):
    print(color("ERROR: " + s, 31), file=sys.stderr)
    sys.exit(1)


class Dify(object):
    def __init__(self, base, email, password):
        self.base = base.rstrip("/")
        self.cookies = {}
        self.csrf = ""
        self._login(email, password)

    def _req(self, method, path, body=None):
        url = self.base + path
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method)
        req.add_header("Content-Type", "application/json")
        if self.cookies:
            req.add_header("Cookie", "; ".join(
                "%s=%s" % (k, v) for k, v in self.cookies.items()))
        if self.csrf:
            req.add_header("X-CSRF-Token", self.csrf)
        try:
            resp = urllib.request.urlopen(req, timeout=30)
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode("utf-8", "replace"), e.headers
        raw = resp.read().decode("utf-8", "replace")
        return resp.getcode(), raw, resp.headers

    def _login(self, email, password):
        pw = base64.b64encode(password.encode()).decode()
        code, raw, headers = self._req("POST", "/console/api/login", {
            "email": email, "password": pw,
            "language": "zh-Hans", "remember_me": True})
        if code != 200:
            die("Dify 登录失败 (HTTP %s): %s\n  确认账号密码，或 Dify 是否起来了" % (code, raw[:200]))
        for h in headers.get_all("Set-Cookie") or []:
            kv = h.split(";")[0]
            if "=" in kv:
                k, v = kv.split("=", 1)
                self.cookies[k.strip()] = v.strip()
        self.csrf = self.cookies.get("csrf_token", "")
        if "access_token" not in self.cookies:
            die("登录成功但没拿到 token，Dify 版本可能不兼容")
        ok("已登录 Dify")

    def list_models(self):
        code, raw, _ = self._req(
            "GET", "/console/api/workspaces/current/model-providers/%s/models" % PROVIDER)
        if code != 200:
            return []
        try:
            return [m["model"] for m in json.loads(raw).get("data", [])]
        except Exception:
            return []

    def save_model(self, model, endpoint, api_key, context, max_tokens, mode):
        body = {
            "model": model,
            "model_type": "llm",
            "credentials": {
                "endpoint_url": endpoint,
                "api_key": api_key,
                "mode": mode,
                "context_size": str(context),
                "max_tokens_to_sample": str(max_tokens),
                "endpoint_model_name": model,
                "function_calling_type": "no_call",
                "vision_support": "no_support",
                "stream_function_calling": "not_supported",
                "agent_thought_support": "not_supported",
                "structured_output_support": "not_supported",
            },
        }
        # 注意：必须用 /models/credentials 这个端点。
        # POST /models 虽然返回 200，但不会更新已存在模型的凭证（endpoint 改不掉）。
        # 网页 UI 用的就是 /models/credentials（返回 201）。
        code, raw, _ = self._req(
            "POST",
            "/console/api/workspaces/current/model-providers/%s/models/credentials" % PROVIDER,
            body)
        if code in (200, 201):
            pass
        else:
            code2, raw2, _ = self._req(
                "POST",
                "/console/api/workspaces/current/model-providers/%s/models" % PROVIDER,
                body)
            code, raw = code2, raw2
        if code not in (200, 201):
            die("注册模型失败 (HTTP %s): %s\n"
                "  最常见原因: MindIE 没起来，或 endpoint 填错。\n"
                "  先手工验证: curl %s/chat/completions -H 'Content-Type: application/json' "
                "-d '{\"model\":\"%s\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}'"
                % (code, raw[:300], endpoint, model))
        ok("模型已注册: %s -> %s" % (model, endpoint))

    def delete_model(self, model):
        code, raw, _ = self._req(
            "DELETE",
            "/console/api/workspaces/current/model-providers/%s/models" % PROVIDER,
            {"model": model, "model_type": "llm"})
        if code == 200:
            ok("已删除旧模型: %s" % model)
        else:
            warn("删除旧模型 %s 失败(HTTP %s)，可忽略" % (model, code))

    def set_default(self, model):
        code, raw, _ = self._req(
            "POST", "/console/api/workspaces/current/default-model",
            {"model_settings": [{"model_type": "llm",
                                 "provider": PROVIDER, "model": model}]})
        if code == 200:
            ok("已设为默认系统模型")
        else:
            warn("设默认模型失败(HTTP %s): %s" % (code, raw[:150]))


def psql(sql):
    """在 Dify 的 postgres 容器里执行 SQL。"""
    cmd = ["docker", "exec", "docker-db_postgres-1",
           "psql", "-U", "postgres", "-d", "dify", "-tAc", sql]
    try:
        out = subprocess.check_output(cmd, stderr=subprocess.STDOUT, timeout=30)
        return out.decode("utf-8", "replace").strip()
    except Exception as e:
        return "ERR: %s" % e


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True, help="模型名，必须与 MindIE config.json 的 modelName 一致")
    ap.add_argument("--host", required=True, help="宿主机 IP（不能填 127.0.0.1）")
    ap.add_argument("--port", default="1025")
    ap.add_argument("--context", default="4096", help="上下文长度，与 maxSeqLen 一致")
    ap.add_argument("--max-tokens", default="1024")
    ap.add_argument("--mode", default="chat")
    ap.add_argument("--api-key", default="sk-local")
    ap.add_argument("--dify-url", default="http://127.0.0.1")
    ap.add_argument("--email", default="572643244@qq.com")
    ap.add_argument("--password", default="qwe123!@#")
    ap.add_argument("--keep-old", action="store_true", help="不删除旧模型")
    a = ap.parse_args()

    if a.host in ("127.0.0.1", "localhost"):
        die("--host 不能是 127.0.0.1。Dify 跑在容器里，127.0.0.1 指向它自己，必须填宿主机真实 IP")

    model = a.model.strip()
    endpoint = "http://%s:%s/v1" % (a.host, a.port)

    print(color("=== Dify 模型配置 ===", 36))
    print("  模型名   : %s" % model)
    print("  endpoint : %s" % endpoint)
    print("  上下文   : %s" % a.context)

    d = Dify(a.dify_url, a.email, a.password)

    old = d.list_models()
    if old:
        print("  已有模型 : %s" % ", ".join(old))

    d.save_model(model, endpoint, a.api_key, a.context, a.max_tokens, a.mode)
    d.set_default(model)

    # 旧模型清理（模型名变了才删）
    if not a.keep_old:
        for m in old:
            if m != model:
                d.delete_model(m)

    # 把已有应用绑定的模型名改成新的，否则老应用会指向已删除的模型
    r = psql("update app_model_configs set model = "
             "regexp_replace(model, '\"name\": *\"[^\"]*\"', '\"name\": \"%s\"') "
             "where model like '%%openai_api_compatible%%';" % model)
    if r.startswith("UPDATE"):
        n = r.split()[-1]
        ok("已更新 %s 个应用的模型绑定" % n)
    elif r.startswith("ERR"):
        warn("更新应用绑定失败(可在网页里手工改): %s" % r[:120])

    # 顺手清掉可能混进来的空白字符（粘贴表格时最常见的坑）
    psql("update provider_models set model_name = btrim(model_name, E' \\t\\n\\r');")
    psql("update tenant_default_models set model_name = btrim(model_name, E' \\t\\n\\r');")

    print()
    print(color("=== 完成 ===", 32))
    print("  打开 %s/ 即可对话" % a.dify_url.replace("127.0.0.1", a.host))
    print("  如果页面还显示旧模型，Ctrl+F5 强制刷新")


if __name__ == "__main__":
    main()
