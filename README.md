# Luanium

**Luanium** is a minimal Universal Web Compiler Framework written in pure Luau for Roblox executor environments. It provides HTTP transport adapters, a callback-based compile pipeline, basic parsers for HTML / CSS / JSON, language detection, a plugin registry, and resource limits.

Version: **1.0.1**

> **1.0.1 — bug-fix release.** `<!DOCTYPE ...>` no longer corrupts the HTML tree, `<script>`/`<style>` bodies are now parsed as raw text instead of markup, CSS `:pseudo-classes` / `::pseudo-elements` no longer lose their colon, registering a plugin no longer leaves a stale `GetCapabilities()` snapshot, `Compile()` now respects an explicit `language` the same way `Parse`/`Transform`/`Validate` already did, a cached GET response is served even past the session request cap, and `allowRemoteFetch` is enforced everywhere (not just in `:Fetch`) — and is finally configurable, via the new `Configure()`/`GetConfig()`. Full list in **Changelog** at the bottom.

Repository structure (exactly two files):

```
luanium.luau   — complete library source (core, HTTP, parsers, plugins, API)
README.md      — this document
```

No package manifests, no extra modules, no test files, no CI configs.

---

## Load & initialize

```lua
local Luanium = loadstring(
    game:HttpGet("https://raw.githubusercontent.com/gaphop123/Luanium/main/luanium.luau")
)()

print(Luanium:GetVersion())  -- "1.0.1"
```

Replace the URL with a real raw file URL when you host the library. Luanium does **not** auto-update or execute code from untrusted sources beyond what you explicitly request via the HTTP API.

Distinguish three failure classes:

| Stage            | Typical cause                          |
|------------------|----------------------------------------|
| Load             | `HttpGet` / network / invalid Luau     |
| Init             | File does not return the `Luanium` table |
| API use          | Bad config, missing backend, limits    |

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

Response / callback result shape:

```lua
{
    success    = true | false,
    stage      = "http",
    output     = bodyString,          -- on success
    error      = { code, message },   -- on failure
    metadata   = {
        statusCode = number,
        headers    = table,
        fromCache  = boolean,
    },
    diagnostics = {},
    warnings    = {},
    language    = nil,
}
```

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
-- The returned table may omit `Success` entirely — it's inferred from
-- `StatusCode` (200-299 = success), the same way built-in transports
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
    diagnostics = { { severity, message, line?, column? }, ... },
    warnings    = { ... },
    error       = { code = string, message = string } | nil,
    metadata    = table,
}
```

The callback is invoked **exactly once** (or the function returns the result synchronously). There is no built-in async cancellation or timeout of the compile pipeline itself; only HTTP may honour a transport-level timeout.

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
```

An explicit `config.language` (anything other than `nil`/`"auto"`) is always respected by `Parse`, `Transform`, `Validate`, and `Compile` — auto-detection, including any plugin `detect()` hook, only runs when the language is left unset or `"auto"`.

### Config fields

| Field          | Description                                      |
|----------------|--------------------------------------------------|
| `source`       | Input source string (required for compile/parse) |
| `language`     | `"auto"` or explicit id (`html`, `css`, …)       |
| `target`       | `source` \| `ast` \| `ir` \| `luau` \| `remote`  |
| `remoteUrl`    | Required when `target = "remote"`                |
| `remoteHeaders`| Optional headers for remote backend              |
| `timeout`      | Passed to HTTP when using remote                 |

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

-- Parse CSS
Luanium:Parse({
    source = "body { color: red; } /* c */",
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

| Language     | Detect | Parse | Transform | Compile | Notes |
|--------------|--------|-------|-----------|---------|-------|
| HTML         | ✓      | ✓     | ✓ (ast/ir/source) | ✓ | Tags, attributes, text, comments, `<!DOCTYPE ...>` declarations. `<script>`/`<style>` bodies are parsed as raw text, not markup. Not browser-grade. |
| CSS          | ✓      | ✓     | ✓         | ✓       | Rules, selectors (including `:pseudo-classes` / `::pseudo-elements`), declarations, comments, strings. No full at-rules/cascade. |
| JSON         | ✓      | ✓     | ✓         | ✓       | Uses `HttpService:JSONDecode/Encode` when available; see **JSON helper** below. |
| JavaScript   | ✓      | ✗*    | ✗         | ✗       | *Structural bracket/string check only. Full parse → plugin or remote. |
| TypeScript   | ✓      | ✗*    | ✗         | ✗       | Same limitation as JS. |
| JSX / TSX    | ✓      | ✗     | ✗         | ✗       | Detection heuristic only. |
| PHP          | ✓      | ✗     | ✗         | ✗       | Recognition only. No PHP runtime. |
| Markdown     | ✓      | ✗     | ✗         | ✗       | Extend via plugin. |
| YAML         | ✓      | ✗     | ✗         | ✗       | Extend via plugin. |
| XML          | ✓      | ✗     | ✗         | ✗       | Extend via plugin. |

When a backend or full parser is missing the result uses:

- `error.code = "BACKEND_UNAVAILABLE"` or `"PARSER_UNAVAILABLE"`

Regex is **not** treated as a substitute for a real JavaScript/TypeScript parser. HTML/CSS/JS/React/PHP cannot be executed inside Luau by this library.

---

## JSON helper

`Json.parse`/`Json.serialize` are exposed directly as `Luanium.Json`, independent of the compile pipeline:

```lua
local ok, data = Luanium.Json.parse('{"a":1,"b":[1,2,3]}')
local ok2, str = Luanium.Json.serialize({ a = 1, b = { 1, 2, 3 } })
```

Both use `HttpService:JSONDecode`/`JSONEncode` when available (the standard Roblox case) and fall back to a minimal built-in implementation otherwise — the fallback decoder only accepts an empty object/array (`{}`/`[]`); full fallback parsing requires `HttpService`.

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
- If `capabilities.parse/transform/compile` is `true`, the matching function must exist.
- Invalid plugins are rejected; undeclared capabilities are never advertised.
- Built-in language entries are extended when a plugin supplies new languages.
- `RegisterPlugin`/`UnregisterPlugin` invalidate the cached `GetCapabilities()`/`GetLanguages()` snapshot, so a newly added (or removed) language shows up on the very next call — it's no longer necessary to call either before anything else to see an accurate snapshot.
- A plugin's `detect()` is only ever consulted during auto-detection; it cannot override a `config.language` you set explicitly on `Parse`/`Transform`/`Validate`/`Compile`.

---

## Cache & resource limits

Defaults — adjustable at runtime via `Luanium:Configure({...})` (previously these could only be changed by editing the library's source constants):

| Limit                   | Default | `Configure()` key        |
|-------------------------|---------|---------------------------|
| Max source size         | 2 MiB   | `maxSourceBytes`           |
| Max HTTP response size  | 4 MiB   | `maxResponseBytes`         |
| Max cache entries       | 32      | `maxCacheEntries`          |
| Max cache bytes         | 8 MiB   | `maxCacheBytes`            |
| Max requests / session  | 64      | `maxRequestsPerSession`    |
| Request timeout         | 30 s    | `requestTimeout`           |
| Cache enabled           | `true`  | `allowCache` (boolean)     |
| Remote fetch enabled    | `true`  | `allowRemoteFetch` (boolean) |

```lua
local ok, err = Luanium:Configure({
    maxRequestsPerSession = 200,
    allowRemoteFetch      = false, -- blocks HTTP:Get/Post and :Fetch alike
})

local current = Luanium:GetConfig()
print(current.maxRequestsPerSession)
```

- GET responses may be cached; POST is never cached.
- A cached GET is still served after the session's request cap is hit, or while `allowRemoteFetch` is `false` — a cache hit makes no network call, so neither limit applies to it.
- `Luanium:ClearCache()` drops the in-memory cache.
- `Luanium:ResetSession()` resets the per-session request counter. Previously, once `maxRequestsPerSession` was hit there was no way to recover short of reloading the whole library.
- Nested dependency resolution of arbitrary depth is not performed.

---

## Executor-dependent APIs

| Feature              | Depends on                                      |
|----------------------|-------------------------------------------------|
| Full HTTP GET/POST   | `syn.request` / `http_request` / `request` / `http.request` |
| GET fallback         | `game:HttpGet`                                  |
| JSON parse/serialize | `game:GetService("HttpService")` (falls back to a minimal built-in codec otherwise) |
| Custom transport     | Your own function                               |
| Everything else (parsing, plugins, `Configure`/`GetConfig`, caching) | Nothing — pure Luau |

Call `Luanium.HTTP:GetCapabilities()` and `Luanium:GetCapabilities()` at runtime to see what is actually available in the current executor. The library does not claim universal executor support.

---

## Technical & security limits

1. **No code execution** of HTML, JavaScript, PHP, TypeScript, or any fetched payload.
2. **No `loadstring`** on untrusted content.
3. **No auth bypass**, CAPTCHA solving, or cookie/token harvesting.
4. **No automatic POST retry**.
5. **Partial parsers only** for HTML/CSS; JS/TS are structural checks.
6. **Remote backends** are entirely under user control (`target = "remote"` + `remoteUrl`).
7. **Single-file distribution** — no external Luau modules are required at runtime.
8. Callback is called once; there is no pipeline-level cancellation API.

---

## Quick reference

```lua
local Luanium = loadstring(game:HttpGet("https://raw.githubusercontent.com/OWNER/Luanium/main/luanium.luau"))()

-- Version & capabilities
print(Luanium:GetVersion())
local caps = Luanium:GetCapabilities()

-- Runtime configuration (new in 1.0.1)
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
end)

-- Plugin
Luanium:RegisterPlugin({ ... })
Luanium:UnregisterPlugin("PluginName")

-- Cleanup
Luanium:ClearCache()
Luanium:ResetSession()
```

---

## Changelog

### 1.0.1 — bug fixes + runtime configuration

**Fixed**
- `<!DOCTYPE html>` (and any other `<!...>` declaration) was tokenized as a regular start tag, pushed onto the parse stack, and never closed — nesting the entire rest of the document one level deeper and producing a false "unclosed tag" diagnostic for nearly every real HTML document. Declarations are now their own non-nesting node.
- Content inside `<script>`/`<style>` was tokenized as normal markup, so any `<` in inline JS/CSS (comparisons, template strings, a literal `</script>` inside a string) could desynchronize the parser. Their bodies are now treated as raw text up to the matching end tag.
- CSS pseudo-classes/elements (`:hover`, `::before`, ...) lost their colon and gained a stray space while the selector was rebuilt from tokens — `a:hover` became `a hover`.
- `GetCapabilities()`/`GetLanguages()` cached a one-time snapshot, so a plugin registered after the first call never showed up. The cache is now invalidated on `RegisterPlugin`/`UnregisterPlugin`.
- `Compile()` always re-ran language auto-detection (including any plugin `detect()` hook), silently overriding an explicit `config.language`, unlike `Parse`/`Transform`/`Validate`, which already respected it.
- The per-session request cap was checked *before* the cache lookup, so once the cap was hit, even already-cached URLs started failing instead of being served from cache.
- `allowRemoteFetch` was only enforced in `:Fetch()`; `HTTP:Get`/`HTTP:Post` (and anything built on them, like `target = "remote"` transforms) could bypass it entirely. It's now enforced centrally, in addition to the existing `:Fetch()` check.
- A custom HTTP transport returning a table without an explicit `.Success` field was rejected outright instead of letting the existing status-code inference handle it.
- `Json.serialize`'s array/object detection only checked that keys were numeric, not that they formed the dense sequence `1..n`, so a sparse or oddly-keyed table could silently serialize as a corrupted array.
- If the only available native HTTP transport threw an error, the real error message was discarded in favor of a generic "no transport available".
- A dead expression in the HTML parse stage that always evaluated to `true` regardless of its condition was simplified (no behavior change — HTML parsing was already, and remains, lenient about diagnostics).

**Added**
- `Luanium:Configure(options)` / `Luanium:GetConfig()` — adjust the limits in **Cache & resource limits** at runtime instead of editing the library's source.
- `Luanium:ResetSession()` — reset the per-session request counter.
- `Luanium:UnregisterPlugin(name)` — companion to `RegisterPlugin`.
- `Luanium.Json` — `Json.parse`/`Json.serialize` are now exposed publicly (see **JSON helper**), not just reachable indirectly through the compile pipeline.

### 1.0.0

Initial release.

---

## License / distribution

Ship only the two files. Host `luanium.luau` at any raw URL you control. Do not claim features that the single-file implementation does not provide.
