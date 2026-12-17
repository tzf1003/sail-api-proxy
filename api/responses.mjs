const UPSTREAM = "https://api.sailresearch.com/v1/responses";
const SERVICE_TIER = "flex";

const REQUEST_STRIP = new Set([
  "host",
  "connection",
  "keep-alive",
  "proxy-authenticate",
  "proxy-authorization",
  "te",
  "trailer",
  "transfer-encoding",
  "upgrade",
  "content-length",
]);

const RESPONSE_STRIP = new Set([
  "connection",
  "keep-alive",
  "proxy-authenticate",
  "proxy-authorization",
  "te",
  "trailer",
  "transfer-encoding",
  "upgrade",
  "content-encoding",
  "content-length",
]);

const NO_STORE_HEADERS = {
  "cache-control": "no-store, no-cache, must-revalidate, max-age=0",
  "cdn-cache-control": "no-store",
  "vercel-cdn-cache-control": "no-store",
};

export default {
  async fetch(request) {
    const headers = new Headers(request.headers);
    for (const name of REQUEST_STRIP) headers.delete(name);
    headers.set("accept-encoding", "identity");
    headers.set("X-Sail-Service-Tier", SERVICE_TIER);

    const search = new URL(request.url).search;
    const init = { method: request.method, headers, redirect: "manual" };
    if (request.body && request.method !== "GET" && request.method !== "HEAD") {
      init.body = request.body;
      init.duplex = "half";
    }

    let upstream;
    try {
      upstream = await fetch(`${UPSTREAM}${search}`, init);
    } catch {
      return new Response(
        JSON.stringify({ error: { message: "Upstream request failed", type: "proxy_error" } }),
        {
          status: 502,
          headers: { ...NO_STORE_HEADERS, "content-type": "application/json" },
        }
      );
    }

    const responseHeaders = new Headers(upstream.headers);
    for (const name of RESPONSE_STRIP) responseHeaders.delete(name);
    for (const [key, value] of Object.entries(NO_STORE_HEADERS)) {
      responseHeaders.set(key, value);
    }
    responseHeaders.set("x-sail-proxy-service-tier", SERVICE_TIER);

    return new Response(upstream.body, {
      status: upstream.status,
      statusText: upstream.statusText,
      headers: responseHeaders,
    });
  },
};
