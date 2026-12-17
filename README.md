# sail-api-proxy

Vercel 原生 External Rewrite 反向代理：`/v1/*` → `https://api.sailresearch.com/v1/*`。

基于 Vercel 官方模板 [`cdn/api-proxy-rewrite`](https://github.com/vercel/examples/tree/main/cdn/api-proxy-rewrite) 做最小化改造，并删除了模板的 CDN 缓存、缓存标签和 Next.js 演示站点：

- **无 Serverless / Edge Functions、无构建步骤、零运行时依赖**：整个中转由 `vercel.json` 的 External Rewrite 完成。
- **固定上游**：目标地址写死在 `vercel.json`，请求无法指定其它目标。
- **禁止缓存**：通过 `x-vercel-enable-rewrite-caching: 0` 关闭 Vercel 对 external rewrite 上游缓存头的默认遵循，并返回 `Cache-Control: no-store` / `CDN-Cache-Control: no-store` / `Vercel-CDN-Cache-Control: no-store`。
- **原样透传**：`Authorization`、请求参数、请求体、响应体、HTTP 状态码由 Vercel 边缘代理直接透传；项目代码不读取、不记录、不保存 API Key、请求体或模型输出。
- **不重试**：没有任何重试逻辑；上游失败或断开即向客户端返回对应错误/中断状态，避免重复计费。
- **OpenAI 兼容 + SSE**：普通 JSON 与 `text/event-stream` 流式响应均原样流经 external rewrite。

## 目录结构

```text
sail-api-proxy/
├── vercel.json            # 唯一配置文件：rewrite + 禁缓存 header
├── index.html             # 极简说明页（非 API 功能）
├── .vercelignore          # 部署时排除 README 与测试脚本
├── README.md
└── scripts/
    ├── compare.sh         # 直连 vs 中转：延迟、成功率、状态码对比
    └── sse_probe.py       # SSE 首包/首事件/最大间隔/中断检测
```

## 部署

要求：仅使用当前 Vercel 账号的现有套餐，不升级付费计划。项目名称固定为 `sail-api-proxy`。

### 方式 A：Vercel CLI

```bash
cd sail-api-proxy
vercel link --yes --project sail-api-proxy
vercel deploy --prod --yes
```

### 方式 B：Vercel Dashboard

将本目录导入一个新的独立项目，Project Name 填 `sail-api-proxy`，无需配置环境变量或 Build Command。

## 使用

部署后的 Base URL（默认项目域名）：

```text
https://sail-api-proxy.vercel.app/v1
```

客户端只需把 OpenAI SDK 的 `base_url` 指向该地址，并继续使用自己的 Sail Research API Key：

```python
from openai import OpenAI

client = OpenAI(
    base_url="https://sail-api-proxy.vercel.app/v1",
    api_key="<SAIL_API_KEY>",  # 仅保存在调用方，不写入代理项目
)

resp = client.chat.completions.create(
    model="<model-id>",
    messages=[{"role": "user", "content": "Hello"}],
    stream=True,
)
for chunk in resp:
    print(chunk.choices[0].delta.content or "", end="", flush=True)
```

```bash
# 模型列表
curl -sS https://sail-api-proxy.vercel.app/v1/models \
  -H "Authorization: Bearer $SAIL_API_KEY"

# 普通 Chat Completions
curl -sS https://sail-api-proxy.vercel.app/v1/chat/completions \
  -H "Authorization: Bearer $SAIL_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"<model-id>","messages":[{"role":"user","content":"Say OK"}],"max_tokens":8}'

# SSE 流式（-N 关闭 curl 缓冲）
curl -N -sS https://sail-api-proxy.vercel.app/v1/chat/completions \
  -H "Authorization: Bearer $SAIL_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"<model-id>","messages":[{"role":"user","content":"Count 1 to 10"}],"max_tokens":32,"stream":true}'
```

兼容说明：

- 路径 `/v1/models`、`/v1/chat/completions` 及任意 `/v1/*` 子路径都会映射到上游同名路径；query string 由 Vercel 透传。
- `/v1` 与 `/v1/` 本身也在匹配范围内（`/v1/:path*`）。
- API Key 只从调用方的 `Authorization` 请求头透传给上游；本项目和 Vercel 项目环境变量中不需要、也不应存放 API Key。
- 非 `/v1/*` 请求由静态说明页处理（默认 404），不会转发到上游。

## 直连 vs 中转对比测试

```bash
cd sail-api-proxy

# 未设置 Key：只测 /models 延迟与 401 状态/响应头一致性
ROUNDS=10 ./scripts/compare.sh

# 完整测试（需要可用的 Sail Research API Key；Key 只在进程环境中使用）
SAIL_API_KEY="$SAIL_API_KEY" ROUNDS=20 CHAT_ROUNDS=5 SSE_ROUNDS=3 ./scripts/compare.sh
```

脚本默认对比：

- `DIRECT_BASE=https://api.sailresearch.com/v1`
- `PROXY_BASE=https://sail-api-proxy.vercel.app/v1`
- 指标：HTTP 状态码、成功率、TTFB p50/p95、总耗时 p50/p95/max
- SSE 指标：HTTP 状态、TTFB、首个 `data:` 事件耗时、块间最大间隔、事件数、是否收到 `[DONE]`、是否中断

可单独运行 SSE 探测：

```bash
SAIL_API_KEY="$SAIL_API_KEY" python3 scripts/sse_probe.py https://sail-api-proxy.vercel.app/v1 "<model-id>" 32 180
```

手动对比单次延迟：

```bash
# 直连
curl -sS -o /dev/null -w 'direct: code=%{http_code} ttfb=%{time_starttransfer}s total=%{time_total}s\n' \
  -H "Authorization: Bearer $SAIL_API_KEY" \
  https://api.sailresearch.com/v1/models

# 中转
curl -sS -o /dev/null -w 'proxy:  code=%{http_code} ttfb=%{time_starttransfer}s total=%{time_total}s\n' \
  -H "Authorization: Bearer $SAIL_API_KEY" \
  https://sail-api-proxy.vercel.app/v1/models
```

## 实际部署与验证（2026-12-17）

- 项目：`xsec-labs/sail-api-proxy`（Hobby 套餐，未升级），Production URL：`https://sail-api-proxy.vercel.app`，Base URL：`https://sail-api-proxy.vercel.app/v1`。
- 部署：Vercel CLI 59.0.0，`framework: null`，仅静态文件 + External Rewrite，无 Serverless/Edge Functions；验证时 API Key 仅通过临时环境变量 `SAIL_API_KEY` 使用，未写入仓库或 Vercel 项目环境变量。
- `/v1/models`（带 Key）：直连与中转均 10/10 HTTP 200，返回相同 12 个模型 ID；10 次采样 TTFB p50/p95 直连 757/1705 ms、中转 482/3707 ms（中转含 1 次慢样本），单次配对 742 ms vs 462 ms。
- 普通 Chat Completions（`moonshotai/Kimi-K3`，`max_tokens=8`）：直连与中转均返回 HTTP 200 合法 JSON；单次配对总耗时直连 1932 ms vs 中转 1716 ms。
- SSE 流式（`stream: true`）：中转 HTTP 200，`content-type: text/event-stream`、`transfer-encoding: chunked`，TTFB/首个事件 793 ms，总耗时 1377 ms，17 个 `data:` 事件，收到 `[DONE]`，块间最大间隔 224 ms；直连 HTTP 200，TTFB 877 ms，总耗时 1427 ms，15 个事件，收到 `[DONE]`，最大间隔 206 ms。未观察到响应缓冲或流中断。
- 鉴权透传：无 Key / 无效 Key 分别返回上游 401 JSON（与直连一致）；有效 Key 返回 200。
- 缓存：中转响应带 `cache-control: no-store, no-cache, must-revalidate, max-age=0`、`cdn-cache-control: no-store`，连续请求均为 `x-vercel-cache: MISS`。
- 路由边界：`/` 返回静态页 200；`/vercel.json`、`/README.md`、`/scripts/compare.sh`、`/api/test`、`/v1/../models` 均 404。
- 上游账号的促销额度会触发 HTTP 429（`rate_limit_error`，带 `Retry-After`），代理原样透传状态码和响应；等待额度恢复后可继续请求。代理自身不重试。

## 平台限制与注意事项

- **TTFT 超时 120 秒**：Vercel CDN 对 external origin 最多等待 120 秒直到收到第一个字节（全套餐一致）；超过会返回 504。收到首字节后，只要上游持续发送数据且相邻数据间隔不超过 120 秒，长流式响应可以持续超过 2 分钟。因此非流式超长推理或上游超过 120 秒无任何输出的请求可能被 Vercel 中断；长生成建议使用 `stream: true`。
- **非流式长请求**：非流式 Chat Completions 在上游完整生成结束前不会发送首字节；如需长输出，请使用 SSE 或保持 `max_tokens` 合理。
- **缓存行为**：项目创建日期在 2026-04-06 之后时，Vercel 默认会遵循 upstream 的 `Cache-Control`/`CDN-Cache-Control`/`Vercel-CDN-Cache-Control` 对 external rewrite 响应做 CDN 缓存。本配置通过 `x-vercel-enable-rewrite-caching: 0` 关闭该行为，并输出 `no-store`；部署后需用响应头检查确认。上游 SSE 通常自带 `no-cache`，但代理层不依赖上游头。
- **平台日志**：项目本身不运行任何记录代码，不会加入对 API Key、请求体或响应体的日志；Vercel 平台仍按其自身策略保留访问元数据（路径、状态码、耗时等）。不要把 API Key 放在 URL query 中。
- **无自动重试**：Vercel External Rewrite 不做应用层重试；上游未处理请求时的连接错误由 Vercel 返回网关错误。客户端重试提交型推理请求前应确认幂等性/计费影响。
- **套餐**：部署仅使用现有账户套餐；未开通/升级 Pro。Hobby 套餐受 Vercel 的配额与使用条款约束；如流量增大需自行评估。
- **SSE 缓冲**：Vercel 平台层 External Rewrite 不经过 Next.js/Serverless 代码，理论上逐块转发；Next.js 自身的 `rewrites` 在开启 gzip 时存在已知 SSE 缓冲问题（vercel/next.js#102264），本项目不使用 Next.js，规避该问题。部署后仍应以 `sse_probe.py` 的 TTFB、首事件耗时和最大块间隔为准。
- **请求体**：API 请求体全部透传；本项目没有函数层 4.5 MB payload 限制（该限制适用于 Vercel Functions）。超大请求体仍受 Vercel CDN 及上游自身限制约束。
- **上游限流**：上游账户额度/限流返回的 429、`Retry-After` 等会原样透传；代理不重试，避免重复计费。
