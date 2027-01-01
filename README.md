# Luanium

**Luanium** is a minimal Universal Web Compiler Framework written in pure Luau for Roblox executor environments. It provides HTTP transport adapters, a callback-based compile pipeline, parsers for HTML / CSS / JSON, language detection, a plugin registry, resource limits, and helper engines (Diagnostics, AST, Format, SourceMap, Benchmark).

Version: **1.2.0**

> **1.2.0 — parsers, retry, maps & benches.** HTML gains a serializer, optional-end-tag rules, entity decoding; GET requests can retry on 408/429/5xx; `SourceMap` and `Benchmark` engines land alongside the existing Diagnostics / AST / Format helpers. Full list in **Changelog**.

Repository structure (exactly two files):

```
luanium.luau   — complete library source (core, HTTP, parsers, plugins, engines, API)
README.md      — this document
```

No package manifests, no extra modules, no test files, no CI configs.

---

## Load & initialize

```lua
local Luanium = loadstring(
    game:HttpGet("https://raw.githubusercontent.com/gaphop123/Luanium/main/luanium.luau")
)()

print(Luanium:GetVersion())  -- "1.2.0"
```

Replace the URL with a real raw file URL when you host the library. Luanium does **not** auto-update or execute code from untrusted sources beyond what you explicitly request via the HTTP API.

Distinguish three failure classes:

| Stage   | Typical cause                              |
|---------|--------------------------------------------|
| Load    | `HttpGet` / network / invalid Luau         |
| Init    | File does not return the `Luanium` table   |
| API use | Bad config, missing backend, limits        |

---

## HTTP Adapter

Luanium probes for common executor HTTP APIs and normalizes responses:

- `syn.request`
- `http_request`
- `request`
- `http.request`
- `game:HttpGet` (GET only)

None of these are assumed to exist. You can also register a custom transport.

### API

```lua
Luanium.HTTP:Get(url, options?, callback?)
Luanium.HTTP:Post(url, body, options?, callback?)
Luanium.HTTP:SetTransport(transportFn | nil)
Luanium.HTTP:GetCapabilities()
```

`options` may contain:

- `headers` / `Headers` — table of request headers
- `timeout` / `Timeout` — seconds (best-effort)
- `noCache` — skip GET cache
- `retryCount` / `RetryCount` — extra GET attempts after the first (overrides `httpRetryCount`)
- `retryDelay` / `RetryDelay` — base delay in seconds between retries (linear backoff)

Response / callback result shape:

```lua
{
    success     = true | false,
    stage       = "http",
    output      = bodyString,          -- on success
    error       = { code, message },   -- on failure
    metadata    = {
        statusCode = number,
        headers    = table,
        fromCache  = boolean,
    },
    diagnostics = {},
    warnings    = {},
    language    = nil,
}
```

Callbacks are invoked under `pcall`. An error inside your callback is logged with `warn` and does not propagate into the library caller.

### Examples

```lua
-- GET
Luanium.HTTP:Get("https://example.com", function(res)
    if res.success then
        print(#res.output)
    else
        warn(res.error.code, res.error.message)
    end
end)

-- POST (no automatic retry)
Luanium.HTTP:Post("https://httpbin.org/post", '{"a":1}', {
    headers = { ["Content-Type"] = "application/json" },
    timeout = 15,
}, function(res)
    print(res.success, res.metadata and res.metadata.statusCode)
end)

-- Custom transport
Luanium.HTTP:SetTransport(function(method, url, headers, body, timeout)
    -- must return success, normalizedResponse or error string
    local ok, raw = pcall(syn.request, {
        Url = url, Method = method, Headers = headers, Body = body,
    })
    if not ok then return false, tostring(raw) end
    return true, raw
end)
-- The returned table may omit `Success` entirely — it is inferred from
-- `StatusCode` (200–299 = success), the same way built-in transports
-- are normalized, so a plain `{ StatusCode = 200, Body = "..." }` is fine.

-- Inspect
local caps = Luanium.HTTP:GetCapabilities()
-- caps.nativeTransports, caps.methods, caps.maxResponseBytes, ...
```

**Security notes**

- Only `http://` and `https://` URLs are accepted.
- POST is never auto-retried.
- Luanium does not bypass CAPTCHA, login walls, or other site protections.
- Cookies, tokens, and Roblox credentials are never stored or sent by the library.

---

## Compiler API (callback-based)

All heavy operations share a consistent result table:

```lua
{
    success     = boolean,
    language    = string | nil,
    stage       = "detect" | "parse" | "transform" | "compile" | "validate" | "fetch" | "http",
    output      = any,                 -- AST, source, IR, body, ...
    diagnostics = { { severity, message, line?, column?, code? }, ... },
    warnings    = { ... },
    error       = { code = string, message = string } | nil,
    metadata    = table,
}
```

The callback is invoked **exactly once** (or the function returns the result synchronously). There is no built-in async cancellation or timeout of the compile pipeline itself; only HTTP may honour a transport-level timeout. Callbacks are protected with `pcall`.

### Methods

```lua
Luanium:Compile(config, callback?)
Luanium:Parse(config, callback?)
Luanium:Transform(config, callback?)
Luanium:Validate(config, callback?)
Luanium:Fetch(url, options?, callback?)
Luanium:GetLanguages()
Luanium:GetCapabilities()
Luanium:GetVersion()
Luanium:RegisterPlugin(plugin)
Luanium:UnregisterPlugin(name)
Luanium:ClearCache()
Luanium:ResetSession()
Luanium:Configure(options)
Luanium:GetConfig()
Luanium:Serialize(ast, opts?)   -- HTML AST → string
```

An explicit `config.language` (anything other than `nil` / `"auto"`) is always respected by `Parse`, `Transform`, `Validate`, and `Compile` — auto-detection, including any plugin `detect()` hook, only runs when the language is left unset or `"auto"`.

### Config fields

| Field           | Description                                       |
|-----------------|---------------------------------------------------|
| `source`        | Input source string (required for compile/parse)  |
| `language`      | `"auto"` or explicit id (`html`, `css`, …)        |
| `target`        | `source` \| `ast` \| `ir` \| `luau` \| `remote`   |
| `remoteUrl`     | Required when `target = "remote"`                 |
| `remoteHeaders` | Optional headers for remote backend               |
| `timeout`       | Passed to HTTP when using remote                  |

### Pipeline

```
Input → Detect → Parse → Transform → (optional Backend) → Callback
```

Luanium **never** executes the input source. It never calls `loadstring` on HTML, JavaScript, PHP, or content fetched from the network.

### Examples

```lua
-- Compile HTML → AST
Luanium:Compile({
    source   = "<div class='x'>Hello</div>",
    language = "html",
    target   = "ast",
}, function(result)
    if result.success then
        print(result.output.type)           -- "document"
        print(result.metadata.nodeCount)
    else
        warn(result.error.code, result.error.message)
        for _, d in ipairs(result.diagnostics) do
            print(d.severity, d.message, d.line)
        end
    end
end)

-- Parse CSS (values such as rgb() / calc() / hex are preserved)
Luanium:Parse({
    source = ".box { background: rgb(255, 0, 0); width: calc(100% - 20px); }",
    language = "css",
}, function(r)
    print(r.success, r.metadata.ruleCount)
end)

-- Validate JSON
Luanium:Validate({
    source = '{"ok":true}',
    language = "json",
}, function(r)
    print(r.success)
end)

-- Remote target (user-supplied backend only)
Luanium:Compile({
    source    = "console.log(1)",
    language  = "javascript",
    target    = "remote",
    remoteUrl = "https://your-backend.example/compile",
}, function(r)
    print(r.success, r.output)
end)

-- Fetch helper (wraps HTTP GET)
Luanium:Fetch("https://example.com", function(r)
    print(r.stage, r.success)
end)
```

---

## Language support

| Language   | Detect | Parse | Transform | Compile | Notes |
|------------|--------|-------|-----------|---------|-------|
| HTML       | ✓      | ✓     | ✓ (ast/ir/source) | ✓ | Tags, attributes, text, comments, `<!DOCTYPE ...>`. `<script>` / `<style>` bodies are raw text. Optional end tags (`li`, `p`, `td`, …), expanded void tags, basic entity decode. Serializer available (`Luanium:Serialize` / `Format.html`). Not browser-grade. |
| CSS        | ✓      | ✓     | ✓         | ✓       | Rules, selectors (including `:pseudo-classes` / `::pseudo-elements`), declarations, comments, strings, numbers, dimensions, percentages, hashes, functions, parentheses. No full at-rules/cascade. |
| JSON       | ✓      | ✓     | ✓         | ✓       | `HttpService` when available; otherwise a pure-Luau decoder/encoder with line/column errors and full string escaping. |
| JavaScript | ✓      | ✗*    | ✗         | ✗       | *Stack-based bracket/string check (type-aware: `([)]` is rejected). Full parse → plugin or remote. |
| TypeScript | ✓      | ✗*    | ✗         | ✗       | Same limitation as JS. |
| JSX / TSX  | ✓      | ✗     | ✗         | ✗       | Detection heuristic only. |
| PHP        | ✓      | ✗     | ✗         | ✗       | Recognition only. No PHP runtime. |
| Markdown   | ✓      | ✗     | ✗         | ✗       | Extend via plugin. |
| YAML       | ✓      | ✗     | ✗         | ✗       | Extend via plugin. |
| XML        | ✓      | ✗     | ✗         | ✗       | Extend via plugin. |

When a backend or full parser is missing the result uses:

- `error.code = "BACKEND_UNAVAILABLE"` or `"PARSER_UNAVAILABLE"`

Regex is **not** treated as a substitute for a real JavaScript/TypeScript parser. HTML/CSS/JS/React/PHP cannot be executed inside Luau by this library.

---

## JSON helper

`Json.parse` / `Json.serialize` are exposed as `Luanium.Json`, independent of the compile pipeline:

```lua
local ok, data = Luanium.Json.parse('{"a":1,"b":[1,2,3]}')
local ok2, str = Luanium.Json.serialize({ a = 1, b = { 1, 2, 3 } })

-- Strings are fully escaped (\", \\, \n, \r, \t, control chars as \u00XX)
local ok3, s = Luanium.Json.serialize({ msg = "line1\nline2\t\"quote\"" })
```

- Prefer `HttpService:JSONDecode` / `JSONEncode` when available.
- Otherwise a pure-Luau decoder handles objects, arrays, strings, numbers, `true` / `false` / `null`, with error positions.
- Serializer rejects `NaN` / `Infinity` (not valid JSON).
- Array detection requires dense keys `1..n` (sparse tables serialize as objects).

---

## Helper engines

### Diagnostics — `Luanium.Diagnostics`

```lua
local d = Luanium.Diagnostics.new()
Luanium.Diagnostics.add(d, "error", "Unexpected token", 12, 4, "E001")
Luanium.Diagnostics.add(d, "warning", "Deprecated", 20, 1)

local summary = Luanium.Diagnostics.summary(d)
-- summary.errors, summary.warnings, summary.ok

print(Luanium.Diagnostics.format(d, { asString = true }))
```

### AST — `Luanium.AST`

Works over HTML document trees and CSS stylesheets produced by `Parse` / `Compile`.

```lua
local res = Luanium:Parse({
    source = "<div><span class='x'>hi</span></div>",
    language = "html",
})

local stats = Luanium.AST.count(res.output)
-- stats.nodes, stats.elements, stats.text, ...

local spans = Luanium.AST.findByName(res.output, "span")

Luanium.AST.walk(res.output, function(node, depth)
    if node.type == "element" then
        print(string.rep("  ", depth) .. node.name)
    end
end)
```

### Format — `Luanium.Format`

```lua
local ok, css = Luanium.Format.minifyCss("a { color: red; } /* note */")
local ok2, html = Luanium.Format.minifyHtml("<div>  hello  <span>x</span>  </div>")
local ok3, json = Luanium.Format.json({ a = 1, b = true })

-- HTML AST → string (pretty optional)
local parsed = Luanium:Parse({ source = "<div><p>Hi", language = "html" })
local ok4, rendered = Luanium.Format.html(parsed.output, { pretty = true })
-- or: Luanium:Serialize(parsed.output, { pretty = true })
```

- `minifyCss` strips comments and collapses safe whitespace outside strings.
- `minifyHtml` is conservative: collapses text-node whitespace, leaves `<script>` / `<style>` bodies alone.
- `html` / `Luanium:Serialize` walk the AST and emit markup (void tags, raw script/style, attribute escaping).
- `json` is a thin wrapper around `Luanium.Json.serialize`.

### SourceMap — `Luanium.SourceMap`

Build a simple position map from an AST that already carries `line` / `column` on nodes.

```lua
local res = Luanium:Parse({ source = htmlSource, language = "html" })
local map = Luanium.SourceMap.fromAst(res.output, htmlSource, "page.html")

print(Luanium.SourceMap.summary(map).mappingCount)

local hit = Luanium.SourceMap.lookup(map, 10, 3)
-- hit.originalLine, hit.originalColumn, hit.name
```

### Benchmark — `Luanium.Benchmark`

```lua
local report = Luanium.Benchmark.run("parse-html", function()
    return Luanium:Parse({ source = bigHtml, language = "html" })
end, 20)

print(report.average, report.min, report.max, report.median)

-- Or time a pipeline stage directly
local report2 = Luanium.Benchmark.pipeline({
    source = bigHtml,
    language = "html",
    target = "ast",
    iterations = 10,
}, "compile")
```

### HTTP Retry

GET requests can automatically retry on transport failure or HTTP 408 / 429 / 5xx. POST is never retried.

```lua
-- Global defaults
Luanium:Configure({
    httpRetryCount = 2,    -- two extra attempts (3 total)
    httpRetryDelay = 0.4,  -- base delay; attempt n waits n * delay
})

-- Per-request override
Luanium.HTTP:Get("https://example.com/data", {
    retryCount = 3,
    retryDelay = 0.5,
}, function(res)
    print(res.success, res.metadata and res.metadata.attempts)
end)
```

---

## Plugin system

Register plugins at runtime:

```lua
local ok, err = Luanium:RegisterPlugin({
    name         = "Example",
    version      = "1.0.0",
    languages    = { "example" },
    capabilities = {
        detect    = true,
        parse     = true,
        transform = false,
        compile   = false,
    },
    detect = function(source, config)
        return "example"
    end,
    parse = function(source, config)
        return {
            success     = true,
            language    = "example",
            stage       = "parse",
            output      = { type = "example-ast", length = #source },
            diagnostics = {},
            warnings    = {},
            error       = nil,
            metadata    = {},
        }
    end,
})
```

Remove one later with:

```lua
local ok, err = Luanium:UnregisterPlugin("Example")
```

Rules:

- `name`, `version`, `languages`, `capabilities` are required.
- If `capabilities.parse` / `transform` / `compile` is `true`, the matching function must exist.
- Invalid plugins are rejected; undeclared capabilities are never advertised.
- Built-in language entries are extended when a plugin supplies new languages.
- `RegisterPlugin` / `UnregisterPlugin` invalidate the cached `GetCapabilities()` / `GetLanguages()` snapshot, so a newly added (or removed) language shows up on the very next call.
- A plugin's `detect()` is only consulted during auto-detection; it cannot override an explicit `config.language` on `Parse` / `Transform` / `Validate` / `Compile`.

---

## Cache & resource limits

Defaults — adjustable at runtime via `Luanium:Configure({ ... })`:

| Limit                  | Default | `Configure()` key           |
|------------------------|---------|-----------------------------|
| Max source size        | 2 MiB   | `maxSourceBytes`            |
| Max HTTP response size | 4 MiB   | `maxResponseBytes`          |
| Max cache entries      | 32      | `maxCacheEntries`           |
| Max cache bytes        | 8 MiB   | `maxCacheBytes`             |
| Max requests / session | 64      | `maxRequestsPerSession`     |
| Request timeout        | 30 s    | `requestTimeout`            |
| Cache enabled          | `true`  | `allowCache` (boolean)      |
| Remote fetch enabled   | `true`  | `allowRemoteFetch` (boolean)|
| HTTP GET retry count   | `0`     | `httpRetryCount`            |
| HTTP GET retry delay   | `0.35`s | `httpRetryDelay`            |

```lua
local ok, err = Luanium:Configure({
    maxRequestsPerSession = 200,
    allowRemoteFetch      = false, -- blocks HTTP:Get/Post and :Fetch alike
})

local current = Luanium:GetConfig()
print(current.maxRequestsPerSession)
```

Notes:

- Numeric limit keys must be non-negative integers (entry/byte limits are validated as whole numbers).
- `maxCacheEntries = 0` (or `maxCacheBytes = 0`) disables caching entirely.
- GET responses may be cached; POST is never cached.
- A cached GET is still served after the session request cap is hit, or while `allowRemoteFetch` is `false` — a cache hit makes no network call.
- `Luanium:ClearCache()` drops the in-memory cache.
- `Luanium:ResetSession()` resets the per-session request counter.

---

## Executor-dependent APIs

| Feature            | Depends on |
|--------------------|------------|
| Full HTTP GET/POST | `syn.request` / `http_request` / `request` / `http.request` |
| GET fallback       | `game:HttpGet` |
| JSON (preferred)   | `game:GetService("HttpService")` — pure-Luau fallback always available |
| Custom transport   | Your own function |
| Everything else (parsing, plugins, engines, `Configure`, caching) | Nothing — pure Luau |

Call `Luanium.HTTP:GetCapabilities()` and `Luanium:GetCapabilities()` at runtime to see what is actually available in the current executor.

---

## Technical & security limits

1. **No code execution** of HTML, JavaScript, PHP, TypeScript, or any fetched payload.
2. **No `loadstring`** on untrusted content.
3. **No auth bypass**, CAPTCHA solving, or cookie/token harvesting.
4. **No automatic POST retry**.
5. **Partial parsers only** for HTML/CSS; JS/TS are structural checks (stack-based brackets, not a full grammar).
6. **Remote backends** are entirely under user control (`target = "remote"` + `remoteUrl`).
7. **Single-file distribution** — no external Luau modules are required at runtime.
8. Callback is called once; there is no pipeline-level cancellation API.
9. User callbacks are isolated with `pcall` so they cannot crash the library thread.

---

## Quick reference

```lua
local Luanium = loadstring(game:HttpGet("https://raw.githubusercontent.com/OWNER/Luanium/main/luanium.luau"))()

-- Version & capabilities
print(Luanium:GetVersion())  -- "1.2.0"
local caps = Luanium:GetCapabilities()

-- Runtime configuration
Luanium:Configure({ maxRequestsPerSession = 200 })
local cfg = Luanium:GetConfig()

-- HTTP
Luanium.HTTP:Get("https://example.com", function(r) print(r.success) end)

-- Compile
Luanium:Compile({
    source   = "<p>Hi</p>",
    language = "html",
    target   = "ast",
}, function(r)
    assert(r.success)
    print(r.output.type)
    local stats = Luanium.AST.count(r.output)
end)

-- JSON
local ok, data = Luanium.Json.parse('{"x":1}')
local ok2, text = Luanium.Json.serialize({ x = 1 })

-- Format / serialize
local ok3, minCss = Luanium.Format.minifyCss("a { color: #f00; }")
local ser = Luanium:Serialize(ast, { pretty = true })

-- Benchmark / SourceMap
local bench = Luanium.Benchmark.pipeline({ source = html, language = "html" }, "parse")
local map = Luanium.SourceMap.fromAst(ast, html, "x.html")

-- Plugin
Luanium:RegisterPlugin({ ... })
Luanium:UnregisterPlugin("PluginName")

-- Cleanup
Luanium:ClearCache()
Luanium:ResetSession()
```

---

## Changelog

### 1.2.0 — HTML serialize, retry, SourceMap, Benchmark

**Added**
- HTML serializer: `HtmlParser.serialize`, `Luanium:Serialize(ast, opts?)`, `Luanium.Format.html` — pretty mode, void tags, raw `<script>`/`<style>`, attribute escaping.
- HTML parsing: optional end-tag rules (`li`, `p`, `td`, `tr`, …), expanded void tags, basic named/numeric entity decoding in text nodes.
- HTTP GET retry via `Configure({ httpRetryCount, httpRetryDelay })` or per-request `retryCount` / `retryDelay`. Retries on transport errors and HTTP 408/429/5xx with linear backoff. POST is never retried.
- `Luanium.SourceMap` — `new`, `add`, `fromAst`, `lookup`, `summary`.
- `Luanium.Benchmark` — `run`, `measure`, `pipeline`, `now`.

### 1.1.0 — quality fixes + helper engines

**Fixed**
- `syntaxCheckJsLike` now uses a stack so bracket *types* must match (`([)]` is rejected). Previously only a single depth counter was used.
- `Json.serialize` performs full JSON string escaping (`\\`, `\"`, `\n`, `\r`, `\t`, `\b`, `\f`, control characters as `\u00XX`). Previously only `"` was escaped.
- CSS tokenizer emits `number`, `dimension`, `percentage`, `hash`, `function`, parentheses, and `delim` tokens; value reconstruction preserves `rgb(...)`, `calc(...)`, hex colors, etc.
- HTTP (and other public API) callbacks run under `pcall` so user callback errors cannot crash the calling thread.
- `cacheSet` treats `maxCacheEntries <= 0` / `maxCacheBytes <= 0` as “disable cache” and avoids eviction loops.
- `Configure()` rejects non-integer values for entry/byte limits.
- `<script>` / `<style>` end-tag scanner tolerates optional whitespace before the final `>`.

**Added**
- Pure-Luau JSON decoder used when `HttpService` is unavailable (objects, arrays, strings, numbers, booleans, null; line/column on errors).
- `Luanium.Diagnostics` — collect / merge / summary / format helpers.
- `Luanium.AST` — `walk`, `count`, `find`, `findByName` over HTML/CSS ASTs.
- `Luanium.Format` — `json`, `minifyCss`, `minifyHtml`.

### 1.0.1 — bug fixes + runtime configuration

**Fixed**
- `<!DOCTYPE html>` (and any other `<!...>` declaration) was tokenized as a regular start tag, pushed onto the parse stack, and never closed — nesting the rest of the document one level deeper and producing false “unclosed tag” diagnostics. Declarations are now their own non-nesting node.
- Content inside `<script>` / `<style>` was tokenized as normal markup, so any `<` in inline JS/CSS could desynchronize the parser. Bodies are now raw text up to the matching end tag.
- CSS pseudo-classes/elements (`:hover`, `::before`, …) lost their colon and gained a stray space while selectors were rebuilt (`a:hover` → `a hover`).
- `GetCapabilities()` / `GetLanguages()` cached a one-time snapshot; plugins registered later never appeared. Cache is invalidated on `RegisterPlugin` / `UnregisterPlugin`.
- `Compile()` always re-ran language auto-detection (including plugin `detect()` hooks), silently overriding an explicit `config.language`.
- The per-session request cap was checked before the cache lookup, so cached URLs failed after the cap was hit.
- `allowRemoteFetch` was only enforced in `:Fetch()`; `HTTP:Get` / `HTTP:Post` (and `target = "remote"`) could bypass it. Enforcement is now central.
- A custom HTTP transport returning a table without an explicit `.Success` field was rejected instead of using status-code inference.
- `Json.serialize` array detection only checked numeric keys, not the dense sequence `1..n`, so sparse tables could serialize as corrupted arrays.
- If the only native HTTP transport threw, the real error was discarded in favor of a generic “no transport available”.
- A dead expression in the HTML parse stage that always evaluated to `true` was simplified (behavior unchanged — HTML parsing remains lenient about diagnostics).

**Added**
- `Luanium:Configure(options)` / `Luanium:GetConfig()` — adjust resource limits at runtime.
- `Luanium:ResetSession()` — reset the per-session request counter.
- `Luanium:UnregisterPlugin(name)` — companion to `RegisterPlugin`.
- `Luanium.Json` — public `parse` / `serialize` (previously only reachable indirectly through the compile pipeline).

### 1.0.0

Initial release.

---

## License / distribution

Ship only the two files. Host `luanium.luau` at any raw URL you control. Do not claim features that the single-file implementation does not provide.
