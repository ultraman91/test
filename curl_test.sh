curl -H "Accept: application/json" -H "Content-type: application/json" -X POST -d '{
 "model": "test",
 "messages": [{
  "role": "system",
  "content": "请计算99x99，直接给结果"
 }],
 "max_tokens": 256,
 "presence_penalty": 1.03,
 "frequency_penalty": 1.0,
 "seed": null,
 "temperature": 0.5,
 "top_p": 0.95,
 "stream": false
}' http://127.0.0.1:1025/v1/chat/completions
