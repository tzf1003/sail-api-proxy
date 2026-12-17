# sail-api-proxy

Vercel 原生 External Rewrite 反向代理：`/v1/*` → `https://api.sailresearch.com/v1/*`；仅 `/v1/responses` 由单个轻量 Node.js Function 在请求体 `background: true` 时注入 `X-Sail-Service-Tier: flex` 后流式转发。

基于 Vercel 官方模板 [`cdn/api-proxy-rewrite`](https://github.com/vercel/examples/tree/main/cdn/api-proxy-rewrite) 做最小化改造，并删除了模板的 CDN 缓存、缓存标签和 Next.js 演示站点：

- **极简架构**：除 `/v1/responses` 外全部由 `vercel.json` 的 External Rewrite 完成，无 Functions、无构建步骤、零运行时依赖。`/v1/responses`（含末尾 `/`）由 `api/responses.mjs` 转发：仅当请求体 `background: true` 时注入 `X-Sail-Service-Tier: flex` 并返回 `x-sail-proxy-service-tier: flex`；同步请求不注入，保持上游默认 service tier。
- **固定上游**：目标地址写死在 `vercel.json` / `api/responses.mjs`，请求无法指定其它目标。
- **禁止缓存**：通过 `x-vercel-enable-rewrite-caching: 0` 关闭 Vercel 对 external rewrite 上游缓存头的默认遵循，并返回 `Cache-Control: no-store` / `CDN-Cache-Control: no-store` / `Vercel-CDN-Cache-Control: no-store`；Function 路径也显式返回相同禁缓存头。
- **原样透传**：`Authorization`、请求参数、请求体、响应体、HTTP 状态码原样透传；仅 `/v1/responses` 在 `background: true` 时额外向上游添加 `X-Sail-Service-Tier: flex` 请求头，请求体字节原样转发。项目代码不记录、不保存 API Key、请求体或模型输出。
- **不重试**：没有任何重试逻辑；上游失败或断开即向客户端返回对应错误/中断状态，避免重复计费。
- **OpenAI 兼容 + SSE**：普通 JSON 与 `text/event-stream` 流式响应均原样流式转发。

## 目录结构

```text
sail-api-proxy/
├── vercel.json            # rewrite 路由 + 禁缓存 header
├── api/
│   └── responses.mjs      # /v1/responses：background=true 时注入 X-Sail-Service-Tier: flex 并流式转发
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

# Responses API（后台 + Flex；代理自动向上游注入 X-Sail-Service-Tier: flex）
curl -sS https://sail-api-proxy.vercel.app/v1/responses \
  -H "Authorization: Bearer $SAIL_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "zai-org/GLM-5.3",
    "input": "Explain the key ideas behind transformers.",
    "background": true,
    "service_tier": "flex"
  }'

# 轮询后台 response_id（路径带 ID，仍走 External Rewrite，不经过 Function）
curl -sS https://sail-api-proxy.vercel.app/v1/responses/<response_id> \
  -H "Authorization: Bearer $SAIL_API_KEY"
```

兼容说明：

- 路径 `/v1/models`、`/v1/chat/completions`、`/v1/responses/{id}` 及任意 `/v1/*` 子路径都会映射到上游同名路径；query string 由 Vercel 透传。
- 精确路径 `/v1/responses`（以及 `/v1/responses/`）由 `api/responses.mjs` 处理：向上游固定地址 `https://api.sailresearch.com/v1/responses` 转发；当请求体为合法 JSON 且 `background === true` 时自动设置 `X-Sail-Service-Tier: flex`，同步请求（未设置或 `background: false`）不注入 flex；方法、query、请求体字节、响应状态码与响应流原样透传。
- Sail 规则：请求体中的 `service_tier` 优先于该请求头；如客户端在 body 里发送了其它 `service_tier`（如 `asap` / `balanced`），实际会以 body 为准。Flex 仅支持 Responses API 后台模式，请求体需包含 `"background": true`；同步/前台请求应使用 `asap` 或 `balanced`，否则上游返回 HTTP 400（`completion_window "flex" is only available for background responses ...`）。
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
- 部署：Vercel CLI 59.0.0，`framework: null`，静态文件 + External Rewrite + 仅 `/v1/responses` 的单个 Node.js Function；验证时 API Key 仅通过临时环境变量 `SAIL_API_KEY` 使用，未写入仓库或 Vercel 项目环境变量。
- `/v1/responses` Flex 头注入（当前部署 `dpl_8aYQCzGJoTXx4TFB4Wn3ourPfH2T`，2026-12-17）：仅当请求体为合法 JSON 且 `background === true` 时注入 `X-Sail-Service-Tier: flex`，并返回 `x-sail-proxy-service-tier: flex` 便于观测；同步请求不注入，保持上游默认 tier。初版部署 `dpl_6wx8L25csGG5cBj9Eqe98QAEbBEd` 曾对所有 `/v1/responses` 无条件注入 flex，导致同步调用被上游拒绝（HTTP 400 `completion_window "flex" is only available for background responses ...`），现已修复。本地 mock 8 项断言通过（固定上游 URL、方法/query/请求体/状态码/SSE 流式透传、同步不注入并保留客户端已有 tier 头、`background:true` 注入、`background:false`/非法 JSON/GET 不注入、剥离 hop-by-hop 与 `content-encoding`/`content-length`、上游异常返回 502 且不重试）。线上无 Key 验证：同步请求、`background:false`、非法 JSON、带 query string 均返回上游 401 且响应无 `x-sail-proxy-service-tier`；`background:true` 返回上游 401 且带 `x-sail-proxy-service-tier: flex`；自定义域名 `https://sail.54321000.xyz` 同样生效；`GET /v1/models` 返回上游 401（上游现要求鉴权）且不带该头。当前会话无可用 Key，线上真实 202 推理需调用方用有效 Key 复测。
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
- **平台日志**：项目自身不记录 API Key、请求体或响应体；`/v1/responses` 的 Function 也不打印请求/响应内容。Vercel 平台仍按其自身策略保留访问与函数调用元数据（路径、状态码、耗时等）。不要把 API Key 放在 URL query 中。
- **无自动重试**：External Rewrite 与 `/v1/responses` Function 均不做应用层重试；上游未处理请求时的连接错误由代理返回网关错误。客户端重试提交型推理请求前应确认幂等性/计费影响。
- **套餐**：部署仅使用现有账户套餐；未开通/升级 Pro。Hobby 套餐受 Vercel 的配额与使用条款约束；如流量增大需自行评估。
- **SSE 缓冲**：除 `/v1/responses` 外，Vercel 平台层 External Rewrite 不经过 Next.js/Serverless 代码；Next.js 自身的 `rewrites` 在开启 gzip 时存在已知 SSE 缓冲问题（vercel/next.js#102264），本项目不使用 Next.js，规避该问题。`/v1/responses` 的 Function 响应体使用 Web Streams 直接透传上游 `ReadableStream`，不做整段响应缓冲（请求体需读入内存以判断 `background`，上限 4.5 MB）；部署后仍应以 `sse_probe.py` 的 TTFB、首事件耗时和最大块间隔为准。
- **`/v1/responses` Function 限制**：Node.js Function 运行在默认区域 `iad1`（观测到上海侧接入 `hnd1`，再转到 `iad1`），相比 External Rewrite 多一次函数调用；Hobby 最长运行 300 秒、请求体默认上限 4.5 MB（流式响应不受 4.5 MB 响应体限制）。Flex 为后台模式，`POST /v1/responses` 通常快速返回 HTTP 202，后续用 `/v1/responses/{id}` 轮询（走 External Rewrite，不经过 Function），因此不依赖 Function 长驻。前台流式 `/v1/responses` 仍受 300 秒 Function 时长限制。
- **请求体**：除 `/v1/responses` 外的 `/v1/*` 请求体全部由 External Rewrite 透传，没有函数层 4.5 MB payload 限制（该限制适用于 Vercel Functions）；`/v1/responses` 经 Function 转发，默认受 4.5 MB 请求体限制。超大请求体仍受 Vercel CDN 及上游自身限制约束。
- **部署 URL 保护**：单次部署 URL（如 `sail-api-proxy-*.vercel.app`）可能启用了 Vercel Authentication，直接 `curl` 返回 `Protected by Vercel Authentication`；请使用生产域名 `https://sail-api-proxy.vercel.app` / `https://sail.54321000.xyz`，或使用 `vercel curl <deployment-url>`。
- **Service tier**：`/v1/responses` 仅在请求体 `background === true` 时自动注入 `X-Sail-Service-Tier: flex`；同步请求不注入，避免上游 400。请求体里的 `service_tier` 优先级更高，不要与 flex 冲突。Flex 需要同时设置 `"background": true`。
- **上游限流**：上游账户额度/限流返回的 429、`Retry-After` 等会原样透传；代理不重试，避免重复计费。
