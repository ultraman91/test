#!/usr/bin/env python3
"""极简 OpenAI 兼容服务，仅用于验证 Dify 配置链路。

Dify 存进数据库的是 endpoint + 模型名 + API Key，与后端实现无关。
真实 MindIE 上线后监听同样的 127.0.0.1:1025，Dify 侧无需任何改动。

用法: sudo nohup python3 mock_openai.py > /tmp/mock.log 2>&1 &
停止: sudo pkill -f mock_openai.py
"""
import json
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

MODEL = "deepseek-7b"
PORT = 1025


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _json(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.rstrip("/").endswith("/models"):
            self._json({
                "object": "list",
                "data": [{"id": MODEL, "object": "model",
                          "created": int(time.time()), "owned_by": "mindie"}],
            })
        else:
            self._json({"status": "ok"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        try:
            req = json.loads(self.rfile.read(length) or b"{}")
        except Exception:
            req = {}
        msgs = req.get("messages", [])
        last = msgs[-1].get("content", "") if msgs else ""
        text = "[占位服务] 已收到: %s。Dify 链路正常，接入真实 MindIE 后此处为模型回复。" % str(last)[:40]

        if req.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            for ch in text:
                chunk = {"id": "chatcmpl-1", "object": "chat.completion.chunk",
                         "created": int(time.time()), "model": MODEL,
                         "choices": [{"index": 0, "delta": {"content": ch},
                                      "finish_reason": None}]}
                self.wfile.write(("data: %s\n\n" % json.dumps(chunk, ensure_ascii=False)).encode())
                self.wfile.flush()
            done = {"id": "chatcmpl-1", "object": "chat.completion.chunk",
                    "created": int(time.time()), "model": MODEL,
                    "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]}
            self.wfile.write(("data: %s\n\n" % json.dumps(done)).encode())
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
        else:
            self._json({
                "id": "chatcmpl-1", "object": "chat.completion",
                "created": int(time.time()), "model": MODEL,
                "choices": [{"index": 0,
                             "message": {"role": "assistant", "content": text},
                             "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 10, "completion_tokens": len(text),
                          "total_tokens": 10 + len(text)},
            })


if __name__ == "__main__":
    HTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
