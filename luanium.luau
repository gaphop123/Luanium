--[[
    Luanium v1.1.0
    Universal Web Compiler Framework for Roblox executors
    Single-file library. All modules, adapters, parsers and plugin system live here.
    Designed for executor environments that may expose request / http_request / syn.request / http.request / game:HttpGet.

    Changelog (1.2.0):
    - Added: HTML serializer (HtmlParser.serialize / Luanium:Serialize /
      Format.html) with pretty mode and void/raw-text handling.
    - Added: HTML optional-end-tag rules (li, p, td, ...) and expanded void tags.
    - Added: basic HTML entity decoding in text nodes (&lt; &gt; &amp; &#N; ...).
    - Added: HTTP GET retry (DEFAULTS.httpRetryCount / httpRetryDelay and
      per-request options.retryCount); retries on 408/429/5xx with linear backoff.
    - Added: Luanium.SourceMap — build/lookup position maps from ASTs.
    - Added: Luanium.Benchmark — time functions and pipeline stages.
    - Bumped version to 1.2.0.

    Changelog (1.1.0):
    - Added: full pure-Luau JSON decoder (Json.parse works without HttpService,
      with line/column errors). Kept HttpService path when available.
    - Added: Luanium.Diagnostics — collect / merge / summary / format helpers.
    - Added: Luanium.AST — walk, count, find, findByName over HTML/CSS ASTs.
    - Added: Luanium.Format — json serialize helper + CSS minifier.
    - Fixed: syntaxCheckJsLike now uses a proper stack so bracket types must
      match (e.g. ([)] is correctly rejected). Previously only a single depth
      counter was used.
    - Fixed: Json.serialize now performs full JSON string escaping (\\, \",
      \n, \r, \t, and control characters as \u00XX). Previously only "
      was escaped, which could produce invalid JSON.
    - Fixed: CSS tokenizer now emits number, dimension, percentage, hash,
      function-name, parenthesis, operator and delim tokens. Value reconstruction
      in CssParser.parse preserves these tokens so rgb(255, 0, 0), calc(...),
      hex colors, etc. round-trip correctly.
    - Fixed: HTTP callbacks are now invoked under pcall so a user callback
      error cannot crash the calling thread.
    - Fixed: cacheSet correctly handles maxCacheEntries = 0 (disables caching)
      and avoids infinite eviction loops.
    - Fixed: Configure() rejects non-integer values for entry/byte limits.
    - Improved: script/style end-tag scanner tolerates optional whitespace
      before the final '>'.
    - Bumped version to 1.1.0.

    Changelog (1.0.1):
    - Fixed: <!DOCTYPE html> (and any <!...> declaration) was tokenized as a
      regular start tag, got pushed onto the parse stack, and never closed --
      corrupting the whole document tree and emitting a false "unclosed tag"
      diagnostic for nearly every real HTML document.
    - Fixed: content inside <script>/<style> was tokenized as normal markup,
      so any "<" in inline JS/CSS (comparisons, template strings, a literal
      "</script>" inside a string, etc.) could desynchronize the parser.
      Script/style bodies are now treated as raw text up to the matching
      end tag, like a real HTML tokenizer does.
    - Fixed: CSS pseudo-classes/elements (":hover", "::before", ...) lost
      their colon and gained a spurious space while the selector was being
      rebuilt from tokens (e.g. "a:hover" became "a hover").
    - Fixed: GetCapabilities()/GetLanguages() cached a one-time snapshot, so
      a plugin registered after the first call never showed up. The cache
      is now invalidated on RegisterPlugin/UnregisterPlugin (new).
    - Fixed: Compile() always re-ran language auto-detection (and any
      plugin detect() hooks), silently overriding an explicit
      config.language, unlike Parse/Transform/Validate which already
      respected it.
    - Fixed: the per-session request cap was checked before the cache
      lookup, so once the cap was hit, even already-cached URLs started
      failing instead of being served from cache.
    - Fixed: DEFAULTS.allowRemoteFetch was only enforced in :Fetch(), so
      HTTP:Get/Post (and anything using them, like target="remote"
      transforms) could bypass it entirely. It's now enforced centrally,
      and Configure() (new) is the supported way to flip it.
    - Fixed: a custom HTTP transport returning a table without an explicit
      `.Success` field was rejected outright instead of letting
      normalizeResponse() infer success from the status code the way the
      built-in transports already do.
    - Fixed: Json.serialize's array/object detection only checked that keys
      were numeric, not that they formed the dense sequence 1..n, so a
      sparse or oddly-keyed table silently serialized as a corrupted array.
    - Fixed: if the only available native HTTP transport threw an error,
      the real error message was discarded in favor of a generic "no
      transport available", making failures hard to diagnose.
    - Fixed: a dead `success = #diagnostics == 0 or true` expression in the
      HTML parse stage that always evaluated to true no matter what (left
      as `true` with a comment explaining the intent: HTML parsing is
      lenient, so diagnostics are warnings, not parse failures).
    - Added: Configure()/GetConfig(), ResetSession(), UnregisterPlugin().
    - Improved: cache eviction now tracks entry count incrementally instead
      of re-walking the whole cache with `pairs` on every eviction step.
]]

local Luanium = {
    _VERSION = "1.2.0",
    _NAME = "Luanium",
}

--------------------------------------------------------------------------------
-- Internal utilities
--------------------------------------------------------------------------------

local function shallowCopy(t)
    if type(t) ~= "table" then return t end
    local r = {}
    for k, v in pairs(t) do
        r[k] = v
    end
    return r
end

local function deepCopy(t, seen)
    if type(t) ~= "table" then return t end
    seen = seen or {}
    if seen[t] then return seen[t] end
    local r = {}
    seen[t] = r
    for k, v in pairs(t) do
        r[deepCopy(k, seen)] = deepCopy(v, seen)
    end
    return r
end

local function isString(v) return type(v) == "string" end
local function isTable(v) return type(v) == "table" end
local function isFunction(v) return type(v) == "function" end
local function isNumber(v) return type(v) == "number" end

local function safeCall(fn, ...)
    local ok, a, b, c, d = pcall(fn, ...)
    if ok then
        return true, a, b, c, d
    end
    return false, tostring(a)
end

local function makeResult(opts)
    opts = opts or {}
    return {
        success = opts.success == true,
        language = opts.language or nil,
        stage = opts.stage or nil,
        output = opts.output,
        diagnostics = opts.diagnostics or {},
        warnings = opts.warnings or {},
        error = opts.error or nil,
        metadata = opts.metadata or {},
    }
end

local function addDiagnostic(list, severity, message, line, column)
    list = list or {}
    table.insert(list, {
        severity = severity or "error",
        message = tostring(message or ""),
        line = line,
        column = column,
    })
    return list
end

--------------------------------------------------------------------------------
-- Configuration & limits
--------------------------------------------------------------------------------

local DEFAULTS = {
    maxSourceBytes = 2 * 1024 * 1024,      -- 2 MiB source limit
    maxResponseBytes = 4 * 1024 * 1024,    -- 4 MiB HTTP response limit
    maxCacheEntries = 32,
    maxCacheBytes = 8 * 1024 * 1024,
    maxRequestsPerSession = 64,
    requestTimeout = 30,
    allowCache = true,
    allowRemoteFetch = true,
    -- HTTP GET retry (POST is never retried)
    httpRetryCount = 0,                   -- extra attempts after the first; 0 = no retry
    httpRetryDelay = 0.35,                -- base delay in seconds between retries
}

local state = {
    requestCount = 0,
    cache = {},          -- key -> { value, size, ts }
    cacheBytes = 0,
    cacheCount = 0,      -- maintained incrementally; mirrors # of keys in state.cache
    plugins = {},        -- name -> plugin table
    transport = nil,     -- custom HTTP transport
    capabilities = nil,  -- cached capability snapshot (invalidated on plugin register/unregister/Configure)
}

--------------------------------------------------------------------------------
-- Cache helpers
--------------------------------------------------------------------------------

local function cacheKey(kind, key)
    return tostring(kind) .. "|" .. tostring(key)
end

local function cacheGet(kind, key)
    if not DEFAULTS.allowCache then return nil end
    local k = cacheKey(kind, key)
    local e = state.cache[k]
    if e then
        e.ts = os.clock()
        return e.value
    end
    return nil
end

local function cacheSet(kind, key, value, size)
    if not DEFAULTS.allowCache then return end
    -- maxCacheEntries = 0 (or negative) means "do not store anything".
    if DEFAULTS.maxCacheEntries <= 0 or DEFAULTS.maxCacheBytes <= 0 then
        return
    end
    size = size or (isString(value) and #value or 256)
    if size > DEFAULTS.maxCacheBytes then return end

    -- Evict oldest entries (by last-access time) until the new entry fits.
    -- state.cacheCount is maintained incrementally below so this doesn't
    -- need to re-walk the whole cache with `pairs` just to count it.
    while (state.cacheBytes + size > DEFAULTS.maxCacheBytes)
        or (state.cacheCount >= DEFAULTS.maxCacheEntries) do
        local oldestKey, oldestTs = nil, math.huge
        for k, e in pairs(state.cache) do
            if e.ts < oldestTs then
                oldestTs = e.ts
                oldestKey = k
            end
        end
        if not oldestKey then break end
        state.cacheBytes = state.cacheBytes - (state.cache[oldestKey].size or 0)
        state.cache[oldestKey] = nil
        state.cacheCount = state.cacheCount - 1
    end

    local k = cacheKey(kind, key)
    if state.cache[k] then
        state.cacheBytes = state.cacheBytes - (state.cache[k].size or 0)
        state.cacheCount = state.cacheCount - 1
    end
    state.cache[k] = { value = value, size = size, ts = os.clock() }
    state.cacheBytes = state.cacheBytes + size
    state.cacheCount = state.cacheCount + 1
end

local function clearCache()
    state.cache = {}
    state.cacheBytes = 0
    state.cacheCount = 0
end

--------------------------------------------------------------------------------
-- HTTP Adapter
--------------------------------------------------------------------------------

local HTTP = {}

local function detectNativeTransports()
    local found = {}
    -- syn.request (Synapse / many forks)
    if type(syn) == "table" and isFunction(syn.request) then
        table.insert(found, "syn.request")
    end
    -- http_request (common alias)
    if isFunction(http_request) then
        table.insert(found, "http_request")
    end
    -- request (Fluxus / some)
    if isFunction(request) then
        table.insert(found, "request")
    end
    -- http.request (some environments)
    if type(http) == "table" and isFunction(http.request) then
        table.insert(found, "http.request")
    end
    -- game:HttpGet (Roblox native, GET only, limited)
    if game and isFunction(game.HttpGet) then
        table.insert(found, "game:HttpGet")
    end
    return found
end

local function normalizeResponse(raw)
    -- Accept various shapes from different executors and normalize.
    if not isTable(raw) then
        return {
            Success = false,
            StatusCode = 0,
            StatusMessage = "Invalid response",
            Headers = {},
            Body = "",
        }
    end
    local status = raw.StatusCode or raw.statusCode or raw.status or raw.Status or 0
    local body = raw.Body or raw.body or raw.Data or raw.data or ""
    local headers = raw.Headers or raw.headers or {}
    local success = raw.Success
    if success == nil then
        success = (type(status) == "number" and status >= 200 and status < 300)
    end
    local msg = raw.StatusMessage or raw.statusMessage or raw.Message or ""
    return {
        Success = success == true,
        StatusCode = tonumber(status) or 0,
        StatusMessage = tostring(msg),
        Headers = headers,
        Body = tostring(body),
    }
end

local function callNativeRequest(method, url, headers, body, timeout)
    local transports = detectNativeTransports()
    local opts = {
        Url = url,
        Method = method,
        Headers = headers or {},
        Body = body,
    }
    if timeout then
        opts.Timeout = timeout
    end

    -- Keep the most recent failure message around: if every detected
    -- transport exists but throws, the caller should see why it failed
    -- rather than a generic "no transport available" (which previously
    -- discarded the pcall error entirely for every branch but game:HttpGet).
    local lastErr = nil

    for _, name in ipairs(transports) do
        if name == "syn.request" then
            local ok, res = pcall(syn.request, opts)
            if ok then return true, normalizeResponse(res) end
            lastErr = tostring(res)
        elseif name == "http_request" then
            local ok, res = pcall(http_request, opts)
            if ok then return true, normalizeResponse(res) end
            lastErr = tostring(res)
        elseif name == "request" then
            local ok, res = pcall(request, opts)
            if ok then return true, normalizeResponse(res) end
            lastErr = tostring(res)
        elseif name == "http.request" then
            local ok, res = pcall(http.request, opts)
            if ok then return true, normalizeResponse(res) end
            lastErr = tostring(res)
        elseif name == "game:HttpGet" and method == "GET" then
            -- game:HttpGet is GET-only and returns body string (or errors)
            local ok, bodyOrErr = pcall(function()
                return game:HttpGet(url, true)
            end)
            if ok then
                return true, {
                    Success = true,
                    StatusCode = 200,
                    StatusMessage = "OK",
                    Headers = {},
                    Body = tostring(bodyOrErr),
                }
            end
            lastErr = tostring(bodyOrErr)
        end
    end
    return false, lastErr or "No compatible HTTP transport available"
end

local function validateUrl(url)
    if not isString(url) or #url == 0 then
        return false, "URL must be a non-empty string"
    end
    local lower = string.lower(url)
    if not (string.sub(lower, 1, 7) == "http://" or string.sub(lower, 1, 8) == "https://") then
        return false, "Only http:// and https:// URLs are allowed"
    end
    -- Basic length guard
    if #url > 2048 then
        return false, "URL too long"
    end
    return true
end

local function enforceLimits()
    -- URL shape is validated separately (see doRequest) so that a cache hit
    -- -- which needs no network call -- is never rejected by the session
    -- request cap below.
    if state.requestCount >= DEFAULTS.maxRequestsPerSession then
        return false, "Request limit reached for this session"
    end
    return true
end

function HTTP:GetCapabilities()
    local natives = detectNativeTransports()
    return {
        nativeTransports = natives,
        customTransport = state.transport ~= nil,
        methods = (function()
            local m = { "GET" }
            -- POST only if a full request API exists
            for _, n in ipairs(natives) do
                if n ~= "game:HttpGet" then
                    table.insert(m, "POST")
                    break
                end
            end
            if state.transport then
                if not table.find(m, "POST") then table.insert(m, "POST") end
            end
            return m
        end)(),
        maxResponseBytes = DEFAULTS.maxResponseBytes,
        timeoutSupported = true, -- best-effort; depends on transport
        headersSupported = true,
    }
end

function HTTP:SetTransport(transport)
    if transport == nil then
        state.transport = nil
        return true
    end
    if not isFunction(transport) then
        return false, "Transport must be a function(method, url, headers, body, timeout) -> success, responseOrError"
    end
    state.transport = transport
    return true
end

local function doRequest(method, url, body, options, callback)
    options = options or {}
    local headers = options.headers or options.Headers or {}
    local timeout = options.timeout or options.Timeout or DEFAULTS.requestTimeout

    local function fail(msg, extra)
        local res = makeResult({
            success = false,
            stage = "http",
            error = {
                code = "HTTP_ERROR",
                message = tostring(msg),
            },
            metadata = extra or {},
        })
        if isFunction(callback) then
            local okCb, cbErr = pcall(callback, res)
            if not okCb then
                -- Callback errors must not escape into the library caller.
                warn("[Luanium.HTTP] callback error: " .. tostring(cbErr))
            end
        end
        return res
    end

    local okUrl, errUrl = validateUrl(url)
    if not okUrl then
        return fail(errUrl)
    end

    -- Cache GET only. Checked up front -- after URL validation but before
    -- the session request cap and the allowRemoteFetch switch below -- so a
    -- cached response is still served even once the live-request budget is
    -- spent or remote fetch has been turned off: nothing goes over the
    -- network for a cache hit, so neither limit applies to it.
    if method == "GET" and DEFAULTS.allowCache and not options.noCache then
        local cached = cacheGet("http", method .. ":" .. url)
        if cached then
            local res = makeResult({
                success = true,
                stage = "http",
                output = cached.Body,
                metadata = {
                    statusCode = cached.StatusCode,
                    headers = cached.Headers,
                    fromCache = true,
                },
            })
            if isFunction(callback) then
                local okCb, cbErr = pcall(callback, res)
                if not okCb then
                    warn("[Luanium.HTTP] callback error: " .. tostring(cbErr))
                end
            end
            return res
        end
    end

    if not DEFAULTS.allowRemoteFetch then
        -- Enforced here (not just in :Fetch) so HTTP:Get/HTTP:Post, a custom
        -- transport, and target="remote" transforms can't bypass it.
        return fail("Remote fetch is disabled (see Luanium:Configure)")
    end

    local okLimit, errLimit = enforceLimits()
    if not okLimit then
        return fail(errLimit)
    end

    -- Retry only applies to GET. Each attempt consumes the session request budget.
    local retryCount = 0
    if method == "GET" then
        local optRetry = options.retryCount or options.RetryCount
        if optRetry ~= nil then
            retryCount = math.max(0, math.floor(tonumber(optRetry) or 0))
        else
            retryCount = math.max(0, math.floor(DEFAULTS.httpRetryCount or 0))
        end
    end
    local retryDelay = options.retryDelay or options.RetryDelay or DEFAULTS.httpRetryDelay or 0.35
    retryDelay = tonumber(retryDelay) or 0.35

    local ok, result
    local attempt = 0
    local lastFailMsg = nil

    while attempt <= retryCount do
        if attempt > 0 then
            -- Budget check for each retry attempt
            local okLimit2, errLimit2 = enforceLimits()
            if not okLimit2 then
                return fail(errLimit2)
            end
            state.requestCount = state.requestCount + 1
            -- Simple blocking delay (executor-friendly; no task.wait dependency)
            local waitUntil = os.clock() + (retryDelay * attempt)
            while os.clock() < waitUntil do end
        else
            state.requestCount = state.requestCount + 1
        end

        ok, result = nil, nil
        if state.transport then
            ok, result = pcall(state.transport, method, url, headers, body, timeout)
            if not ok then
                lastFailMsg = "Custom transport error: " .. tostring(result)
                result = nil
            elseif type(result) == "table" then
                result = normalizeResponse(result)
            elseif type(result) == "string" then
                result = {
                    Success = true,
                    StatusCode = 200,
                    StatusMessage = "OK",
                    Headers = {},
                    Body = result,
                }
            else
                lastFailMsg = "Custom transport returned unexpected value"
                result = nil
            end
        else
            ok, result = callNativeRequest(method, url, headers, body, timeout)
            if not ok then
                lastFailMsg = result
                result = nil
            end
        end

        if result and result.Success then
            break
        end

        if result and not result.Success then
            lastFailMsg = "HTTP " .. tostring(result.StatusCode) .. " " .. tostring(result.StatusMessage)
            -- Retry on 408/429/5xx for GET only
            local code = result.StatusCode or 0
            local retriable = (code == 408 or code == 429 or (code >= 500 and code <= 599))
            if not retriable then
                break
            end
        end

        attempt = attempt + 1
        if attempt > retryCount then
            break
        end
    end

    if not result or not result.Success then
        return fail(lastFailMsg or "HTTP request failed", result and {
            statusCode = result.StatusCode,
            headers = result.Headers,
            attempts = attempt + 1,
        } or { attempts = attempt + 1 })
    end

    local bodyStr = result.Body or ""
    if #bodyStr > DEFAULTS.maxResponseBytes then
        return fail("Response exceeds maxResponseBytes limit (" .. DEFAULTS.maxResponseBytes .. ")")
    end

    if method == "GET" and DEFAULTS.allowCache and not options.noCache then
        cacheSet("http", method .. ":" .. url, result, #bodyStr)
    end

    local res = makeResult({
        success = true,
        stage = "http",
        output = bodyStr,
        metadata = {
            statusCode = result.StatusCode,
            headers = result.Headers,
            fromCache = false,
        },
    })
    if isFunction(callback) then
        local okCb, cbErr = pcall(callback, res)
        if not okCb then
            warn("[Luanium.HTTP] callback error: " .. tostring(cbErr))
        end
    end
    return res
end

function HTTP:Get(url, options, callback)
    if isFunction(options) and callback == nil then
        callback = options
        options = {}
    end
    return doRequest("GET", url, nil, options or {}, callback)
end

function HTTP:Post(url, body, options, callback)
    if isFunction(options) and callback == nil then
        callback = options
        options = {}
    end
    body = body or ""
    if not isString(body) then
        body = tostring(body)
    end
    -- No automatic retry for POST
    return doRequest("POST", url, body, options or {}, callback)
end

Luanium.HTTP = HTTP

--------------------------------------------------------------------------------
-- Language detection (heuristic)
--------------------------------------------------------------------------------

local function detectLanguage(source, hint)
    if isString(hint) and hint ~= "" and hint ~= "auto" then
        return string.lower(hint)
    end
    if not isString(source) or #source == 0 then
        return "unknown"
    end
    local s = source
    local trimmed = string.match(s, "^%s*(.-)%s*$") or s

    -- JSON
    if (string.sub(trimmed, 1, 1) == "{" or string.sub(trimmed, 1, 1) == "[") then
        local ok = pcall(function()
            if game and game.HttpService then
                game.HttpService:JSONDecode(trimmed)
            else
                -- minimal check
                assert(string.find(trimmed, "[{%[]"))
            end
        end)
        if ok then return "json" end
    end

    -- HTML
    if string.find(trimmed, "^%s*<!DOCTYPE%s+[Hh][Tt][Mm][Ll]")
        or string.find(trimmed, "^%s*<[Hh][Tt][Mm][Ll]")
        or (string.find(trimmed, "<%s*[a-zA-Z]") and string.find(trimmed, "</")) then
        return "html"
    end

    -- CSS (rough)
    if string.find(trimmed, "[%a%-]+%s*{[^}]*}") and not string.find(trimmed, "function%s*%(") then
        return "css"
    end

    -- PHP
    if string.find(trimmed, "<%?php") or string.find(trimmed, "<%?=") then
        return "php"
    end

    -- JSX / TSX heuristic
    if string.find(trimmed, "<%s*[A-Z]%w*") and (string.find(trimmed, "import%s+") or string.find(trimmed, "export%s+") or string.find(trimmed, "React")) then
        if string.find(trimmed, ":%s*%w+") and string.find(trimmed, "interface%s+") then
            return "tsx"
        end
        return "jsx"
    end

    -- TypeScript
    if string.find(trimmed, "interface%s+%w+") or string.find(trimmed, "type%s+%w+%s*=") or string.find(trimmed, ":%s*(string|number|boolean|any)") then
        return "typescript"
    end

    -- JavaScript
    if string.find(trimmed, "function%s*%(") or string.find(trimmed, "=>") or string.find(trimmed, "const%s+") or string.find(trimmed, "let%s+") or string.find(trimmed, "var%s+") then
        return "javascript"
    end

    -- Markdown
    if string.find(trimmed, "^#%s+") or string.find(trimmed, "%[%w+%]%([^%)]+%)") then
        return "markdown"
    end

    -- YAML
    if string.find(trimmed, "^[%w_-]+%s*:") and not string.find(trimmed, "{") then
        return "yaml"
    end

    -- XML
    if string.find(trimmed, "^%s*<%?xml") or (string.find(trimmed, "<%w+") and string.find(trimmed, "</%w+>")) then
        return "xml"
    end

    return "unknown"
end

--------------------------------------------------------------------------------
-- Token helpers (shared)
--------------------------------------------------------------------------------

local function makeLexer(source)
    local pos = 1
    local len = #source
    local line = 1
    local col = 1

    local function peek(n)
        n = n or 0
        return string.sub(source, pos + n, pos + n)
    end

    local function advance()
        local c = string.sub(source, pos, pos)
        pos = pos + 1
        if c == "\n" then
            line = line + 1
            col = 1
        else
            col = col + 1
        end
        return c
    end

    local function match(str)
        local s = string.sub(source, pos, pos + #str - 1)
        if s == str then
            for i = 1, #str do advance() end
            return true
        end
        return false
    end

    local function skipWhitespace()
        while pos <= len do
            local c = peek()
            if c == " " or c == "\t" or c == "\r" or c == "\n" then
                advance()
            else
                break
            end
        end
    end

    return {
        source = source,
        pos = function() return pos end,
        line = function() return line end,
        col = function() return col end,
        peek = peek,
        advance = advance,
        match = match,
        skipWhitespace = skipWhitespace,
        eof = function() return pos > len end,
        len = len,
    }
end

--------------------------------------------------------------------------------
-- HTML Parser (basic)
--------------------------------------------------------------------------------


local function decodeHtmlEntities(s)
    if not s or s == "" then return s end
    s = string.gsub(s, "&lt;", "<")
    s = string.gsub(s, "&gt;", ">")
    s = string.gsub(s, "&amp;", "&")
    s = string.gsub(s, "&quot;", '"')
    s = string.gsub(s, "&apos;", "'")
    s = string.gsub(s, "&nbsp;", " ")
    s = string.gsub(s, "&#x(%x+);", function(h)
        local n = tonumber(h, 16)
        if n and n >= 0 and n < 128 then return string.char(n) end
        return ""
    end)
    s = string.gsub(s, "&#(%d+);", function(d)
        local n = tonumber(d, 10)
        if n and n >= 0 and n < 128 then return string.char(n) end
        return ""
    end)
    return s
end
local HtmlParser = {}

function HtmlParser.tokenize(source)
    local tokens = {}
    local lex = makeLexer(source)
    while not lex.eof() do
        local c = lex.peek()
        if c == "<" then
            local startLine, startCol = lex.line(), lex.col()
            lex.advance() -- <
            if lex.match("!--") then
                -- comment
                local buf = ""
                while not lex.eof() and not lex.match("-->") do
                    buf = buf .. lex.advance()
                end
                table.insert(tokens, { type = "comment", value = buf, line = startLine, column = startCol })
            elseif lex.peek() == "!" then
                -- A declaration such as <!DOCTYPE html> (or any other
                -- <!...> construct). These never have a matching close tag,
                -- so they must NOT be emitted as a start_tag: doing so used
                -- to push them onto the parse stack with nothing left to
                -- ever pop them, nesting the entire rest of the document
                -- one level deeper and producing a false "unclosed tag"
                -- diagnostic for virtually every real HTML document.
                local buf = ""
                while not lex.eof() and lex.peek() ~= ">" do
                    buf = buf .. lex.advance()
                end
                if lex.peek() == ">" then lex.advance() end
                table.insert(tokens, { type = "doctype", value = buf, line = startLine, column = startCol })
            elseif lex.peek() == "/" then
                lex.advance()
                local name = ""
                while not lex.eof() do
                    local ch = lex.peek()
                    if ch == ">" or ch == " " or ch == "\t" or ch == "\n" or ch == "\r" then break end
                    name = name .. lex.advance()
                end
                while not lex.eof() and lex.peek() ~= ">" do lex.advance() end
                if lex.peek() == ">" then lex.advance() end
                table.insert(tokens, { type = "end_tag", name = string.lower(name), line = startLine, column = startCol })
            else
                local name = ""
                while not lex.eof() do
                    local ch = lex.peek()
                    if ch == ">" or ch == " " or ch == "\t" or ch == "\n" or ch == "\r" or ch == "/" then break end
                    name = name .. lex.advance()
                end
                local attrs = {}
                while not lex.eof() do
                    lex.skipWhitespace()
                    if lex.peek() == ">" or lex.peek() == "/" then break end
                    local aname = ""
                    while not lex.eof() do
                        local ch = lex.peek()
                        if ch == "=" or ch == " " or ch == ">" or ch == "/" or ch == "\t" or ch == "\n" then break end
                        aname = aname .. lex.advance()
                    end
                    if aname == "" then break end
                    lex.skipWhitespace()
                    local aval = true
                    if lex.peek() == "=" then
                        lex.advance()
                        lex.skipWhitespace()
                        aval = ""
                        local q = lex.peek()
                        if q == '"' or q == "'" then
                            lex.advance()
                            while not lex.eof() and lex.peek() ~= q do
                                aval = aval .. lex.advance()
                            end
                            if lex.peek() == q then lex.advance() end
                        else
                            while not lex.eof() do
                                local ch = lex.peek()
                                if ch == " " or ch == ">" or ch == "/" or ch == "\t" or ch == "\n" then break end
                                aval = aval .. lex.advance()
                            end
                        end
                    end
                    attrs[string.lower(aname)] = aval
                end
                local selfClosing = false
                if lex.peek() == "/" then
                    lex.advance()
                    selfClosing = true
                end
                if lex.peek() == ">" then lex.advance() end
                local tagName = string.lower(name)
                table.insert(tokens, {
                    type = "start_tag",
                    name = tagName,
                    attrs = attrs,
                    selfClosing = selfClosing,
                    line = startLine,
                    column = startCol,
                })

                -- <script> and <style> bodies are raw text in real HTML: a
                -- "<" inside inline JS/CSS (comparisons, template strings, a
                -- literal "</script>" inside a string, etc.) is NOT markup
                -- and must not be re-tokenized as a tag. Scan ahead for the
                -- matching end tag (case-insensitively) and emit everything
                -- up to it as a single text token.
                if not selfClosing and (tagName == "script" or tagName == "style") then
                    -- Scan for the matching end tag case-insensitively. Optional
                    -- whitespace is allowed between the tag name and the final '>'.
                    local closeTag = "</" .. tagName
                    local rawLine, rawCol = lex.line(), lex.col()
                    local raw = ""
                    while not lex.eof() do
                        local isCloseTag = true
                        for k = 0, #closeTag - 1 do
                            if string.lower(lex.peek(k)) ~= string.sub(closeTag, k + 1, k + 1) then
                                isCloseTag = false
                                break
                            end
                        end
                        if isCloseTag then
                            -- Look ahead past the name for optional whitespace then '>'
                            local look = #closeTag
                            while true do
                                local ch = lex.peek(look)
                                if ch == " " or ch == "\t" or ch == "\n" or ch == "\r" then
                                    look = look + 1
                                else
                                    break
                                end
                            end
                            if lex.peek(look) == ">" then
                                break -- real end tag
                            end
                            -- Not a real end tag (e.g. "</script" inside a string without '>')
                        end
                        raw = raw .. lex.advance()
                    end
                    if raw ~= "" then
                        table.insert(tokens, { type = "text", value = raw, line = rawLine, column = rawCol, raw = true })
                    end
                end
            end
        else
            local startLine, startCol = lex.line(), lex.col()
            local buf = ""
            while not lex.eof() and lex.peek() ~= "<" do
                buf = buf .. lex.advance()
            end
            if string.match(buf, "%S") then
                table.insert(tokens, { type = "text", value = buf, line = startLine, column = startCol })
            end
        end
    end
    return tokens
end

function HtmlParser.parse(source)
    local tokens = HtmlParser.tokenize(source)
    local root = { type = "document", children = {}, name = "#document" }
    local stack = { root }
    local diagnostics = {}

    local voidTags = {
        area=true, base=true, br=true, col=true, embed=true, hr=true,
        img=true, input=true, link=true, meta=true, param=true, source=true,
        track=true, wbr=true, keygen=true, command=true,
    }
    -- Tags whose end tag is optional in HTML5; opening a peer/ancestor closes them.
    local optionalEnd = {
        li=true, dt=true, dd=true, p=true, rt=true, rp=true,
        optgroup=true, option=true, thead=true, tbody=true, tfoot=true,
        tr=true, td=true, th=true, caption=true, colgroup=true,
    }
    local function closesOptional(openName, newName)
        if not optionalEnd[openName] then return false end
        if openName == "li" then return newName == "li" end
        if openName == "dt" or openName == "dd" then return newName == "dt" or newName == "dd" end
        if openName == "p" then
            -- simplified: many block tags close <p>
            local blocks = {
                address=true, article=true, aside=true, blockquote=true, div=true,
                dl=true, fieldset=true, footer=true, form=true, h1=true, h2=true,
                h3=true, h4=true, h5=true, h6=true, header=true, hr=true, main=true,
                nav=true, ol=true, p=true, pre=true, section=true, table=true, ul=true,
            }
            return blocks[newName] == true
        end
        if openName == "tr" then return newName == "tr" end
        if openName == "td" or openName == "th" then return newName == "td" or newName == "th" or newName == "tr" end
        if openName == "option" then return newName == "option" or newName == "optgroup" end
        return false
    end

    for _, tok in ipairs(tokens) do
        if tok.type == "start_tag" then
            -- Auto-close optional-end tags when a peer/ancestor opener arrives
            while #stack > 1 do
                local top = stack[#stack]
                if closesOptional(top.name, tok.name) then
                    table.remove(stack)
                else
                    break
                end
            end
            local node = {
                type = "element",
                name = tok.name,
                attrs = tok.attrs or {},
                children = {},
                line = tok.line,
                column = tok.column,
                selfClosing = tok.selfClosing or voidTags[tok.name] or false,
            }
            local parent = stack[#stack]
            table.insert(parent.children, node)
            if not tok.selfClosing and not voidTags[tok.name] then
                table.insert(stack, node)
            end
        elseif tok.type == "end_tag" then
            local found = false
            for i = #stack, 2, -1 do
                if stack[i].name == tok.name then
                    while #stack >= i do table.remove(stack) end
                    found = true
                    break
                end
            end
            if not found then
                addDiagnostic(diagnostics, "warning", "Unexpected closing tag </" .. tok.name .. ">", tok.line, tok.column)
            end
        elseif tok.type == "text" then
            table.insert(stack[#stack].children, {
                type = "text",
                value = decodeHtmlEntities(tok.value),
                line = tok.line,
                column = tok.column,
            })
        elseif tok.type == "comment" then
            table.insert(stack[#stack].children, {
                type = "comment",
                value = tok.value,
                line = tok.line,
                column = tok.column,
            })
        elseif tok.type == "doctype" then
            table.insert(stack[#stack].children, {
                type = "doctype",
                value = tok.value,
                line = tok.line,
                column = tok.column,
            })
        end
    end

    if #stack > 1 then
        for i = 2, #stack do
            addDiagnostic(diagnostics, "warning", "Unclosed tag <" .. stack[i].name .. ">", stack[i].line, stack[i].column)
        end
    end

    return root, diagnostics, tokens
end


function HtmlParser.serialize(node, opts)
    opts = opts or {}
    local pretty = opts.pretty == true
    local indentStr = opts.indent or "  "
    local voidTags = {
        area=true, base=true, br=true, col=true, embed=true, hr=true,
        img=true, input=true, link=true, meta=true, param=true, source=true,
        track=true, wbr=true,
    }
    local rawTextTags = { script = true, style = true }

    local function escapeAttr(s)
        s = tostring(s or "")
        s = string.gsub(s, "&", "&amp;")
        s = string.gsub(s, '"', "&quot;")
        s = string.gsub(s, "<", "&lt;")
        s = string.gsub(s, ">", "&gt;")
        return s
    end

    local function escapeText(s)
        s = tostring(s or "")
        s = string.gsub(s, "&", "&amp;")
        s = string.gsub(s, "<", "&lt;")
        s = string.gsub(s, ">", "&gt;")
        return s
    end

    local parts = {}

    local function write(s)
        table.insert(parts, s)
    end

    local function attrsToString(attrs)
        if not attrs then return "" end
        local keys = {}
        for k in pairs(attrs) do table.insert(keys, k) end
        table.sort(keys)
        local buf = {}
        for _, k in ipairs(keys) do
            local v = attrs[k]
            if v == true then
                table.insert(buf, " " .. k)
            else
                table.insert(buf, " " .. k .. '="' .. escapeAttr(v) .. '"')
            end
        end
        return table.concat(buf)
    end

    local function emit(n, depth)
        if not n then return end
        local pad = pretty and string.rep(indentStr, depth) or ""
        local nl = pretty and "\n" or ""

        if n.type == "document" then
            for _, c in ipairs(n.children or {}) do
                emit(c, depth)
            end
        elseif n.type == "doctype" then
            write(pad .. "<!" .. tostring(n.value or "DOCTYPE html") .. ">" .. nl)
        elseif n.type == "comment" then
            write(pad .. "<!--" .. tostring(n.value or "") .. "-->" .. nl)
        elseif n.type == "text" then
            local v = n.value or ""
            if pretty then
                -- trim pure-whitespace text nodes between elements
                if string.match(v, "%S") then
                    write(pad .. escapeText(v) .. nl)
                end
            else
                write(escapeText(v))
            end
        elseif n.type == "element" then
            local name = n.name or "div"
            local open = "<" .. name .. attrsToString(n.attrs)
            if voidTags[name] or n.selfClosing then
                write(pad .. open .. " />" .. nl)
            else
                local children = n.children or {}
                if rawTextTags[name] then
                    -- do not escape script/style bodies
                    local body = {}
                    for _, c in ipairs(children) do
                        if c.type == "text" then table.insert(body, c.value or "") end
                    end
                    write(pad .. open .. ">" .. table.concat(body) .. "</" .. name .. ">" .. nl)
                elseif #children == 0 then
                    write(pad .. open .. "></" .. name .. ">" .. nl)
                elseif #children == 1 and children[1].type == "text" and not pretty then
                    write(open .. ">" .. escapeText(children[1].value or "") .. "</" .. name .. ">")
                else
                    write(pad .. open .. ">" .. nl)
                    for _, c in ipairs(children) do
                        emit(c, depth + 1)
                    end
                    write(pad .. "</" .. name .. ">" .. nl)
                end
            end
        end
    end

    emit(node, 0)
    local out = table.concat(parts)
    if pretty then
        out = string.gsub(out, "\n+$", "\n")
    end
    return out
end

--------------------------------------------------------------------------------
-- CSS Parser (basic)
--------------------------------------------------------------------------------

local CssParser = {}

function CssParser.tokenize(source)
    local tokens = {}
    local lex = makeLexer(source)
    while not lex.eof() do
        lex.skipWhitespace()
        if lex.eof() then break end
        local c = lex.peek()
        local startLine, startCol = lex.line(), lex.col()

        if c == "/" and lex.peek(1) == "*" then
            lex.advance() lex.advance()
            local buf = ""
            while not lex.eof() and not (lex.peek() == "*" and lex.peek(1) == "/") do
                buf = buf .. lex.advance()
            end
            if lex.peek() == "*" then lex.advance() end
            if lex.peek() == "/" then lex.advance() end
            table.insert(tokens, { type = "comment", value = buf, line = startLine, column = startCol })
        elseif c == "{" then
            lex.advance()
            table.insert(tokens, { type = "lbrace", line = startLine, column = startCol })
        elseif c == "}" then
            lex.advance()
            table.insert(tokens, { type = "rbrace", line = startLine, column = startCol })
        elseif c == "(" then
            lex.advance()
            table.insert(tokens, { type = "lparen", line = startLine, column = startCol })
        elseif c == ")" then
            lex.advance()
            table.insert(tokens, { type = "rparen", line = startLine, column = startCol })
        elseif c == ":" then
            lex.advance()
            table.insert(tokens, { type = "colon", line = startLine, column = startCol })
        elseif c == ";" then
            lex.advance()
            table.insert(tokens, { type = "semicolon", line = startLine, column = startCol })
        elseif c == "," then
            lex.advance()
            table.insert(tokens, { type = "comma", line = startLine, column = startCol })
        elseif c == "#" then
            -- hash token (id selector or hex color)
            lex.advance()
            local buf = "#"
            while not lex.eof() do
                local ch = lex.peek()
                if not ((ch >= "0" and ch <= "9") or (ch >= "a" and ch <= "f") or (ch >= "A" and ch <= "F")
                    or (ch >= "a" and ch <= "z") or (ch >= "A" and ch <= "Z") or ch == "-" or ch == "_") then
                    break
                end
                buf = buf .. lex.advance()
            end
            table.insert(tokens, { type = "hash", value = buf, line = startLine, column = startCol })
        elseif c == '"' or c == "'" then
            local q = lex.advance()
            local buf = ""
            while not lex.eof() and lex.peek() ~= q do
                if lex.peek() == "\\" then
                    buf = buf .. lex.advance()
                    if not lex.eof() then buf = buf .. lex.advance() end
                else
                    buf = buf .. lex.advance()
                end
            end
            if lex.peek() == q then lex.advance() end
            table.insert(tokens, { type = "string", value = buf, quote = q, line = startLine, column = startCol })
        elseif (c >= "0" and c <= "9") or (c == "." and lex.peek(1) >= "0" and lex.peek(1) <= "9")
            or ((c == "+" or c == "-") and ((lex.peek(1) >= "0" and lex.peek(1) <= "9") or (lex.peek(1) == "." and lex.peek(2) >= "0" and lex.peek(2) <= "9"))) then
            -- number / dimension / percentage
            local buf = ""
            if c == "+" or c == "-" then buf = buf .. lex.advance() end
            while not lex.eof() do
                local ch = lex.peek()
                if (ch >= "0" and ch <= "9") or ch == "." then
                    buf = buf .. lex.advance()
                else
                    break
                end
            end
            -- optional unit or %
            local unit = ""
            if lex.peek() == "%" then
                unit = lex.advance()
            else
                while not lex.eof() do
                    local ch = lex.peek()
                    if (ch >= "a" and ch <= "z") or (ch >= "A" and ch <= "Z") or ch == "-" or ch == "_" then
                        unit = unit .. lex.advance()
                    else
                        break
                    end
                end
            end
            if unit == "%" then
                table.insert(tokens, { type = "percentage", value = buf .. unit, line = startLine, column = startCol })
            elseif unit ~= "" then
                table.insert(tokens, { type = "dimension", value = buf .. unit, number = buf, unit = unit, line = startLine, column = startCol })
            else
                table.insert(tokens, { type = "number", value = buf, line = startLine, column = startCol })
            end
        elseif (c >= "a" and c <= "z") or (c >= "A" and c <= "Z") or c == "_" or c == "-" then
            -- ident or function
            local buf = ""
            while not lex.eof() do
                local ch = lex.peek()
                if (ch >= "a" and ch <= "z") or (ch >= "A" and ch <= "Z") or (ch >= "0" and ch <= "9")
                    or ch == "-" or ch == "_" then
                    buf = buf .. lex.advance()
                else
                    break
                end
            end
            -- function name if followed by (
            if lex.peek() == "(" then
                table.insert(tokens, { type = "function", value = buf, line = startLine, column = startCol })
            else
                table.insert(tokens, { type = "ident", value = buf, line = startLine, column = startCol })
            end
        else
            -- operator / delim (keep so values are not destroyed)
            local op = lex.advance()
            table.insert(tokens, { type = "delim", value = op, line = startLine, column = startCol })
        end
    end
    return tokens
end

function CssParser.parse(source)
    local tokens = CssParser.tokenize(source)
    local rules = {}
    local diagnostics = {}
    local i = 1

    local function peek() return tokens[i] end
    local function nextTok() local t = tokens[i]; i = i + 1; return t end

    -- Reconstruct a CSS value from tokens without dropping numbers, parens, commas, etc.
    local function tokenToText(t)
        if t.type == "string" then
            local q = t.quote or '"'
            return q .. (t.value or "") .. q
        elseif t.type == "function" then
            return (t.value or "") .. "("
        elseif t.type == "lparen" then
            return "("
        elseif t.type == "rparen" then
            return ")"
        elseif t.type == "comma" then
            return ","
        elseif t.type == "colon" then
            return ":"
        elseif t.type == "hash" or t.type == "number" or t.type == "dimension"
            or t.type == "percentage" or t.type == "ident" or t.type == "delim" then
            return t.value or ""
        end
        return t.value or ""
    end

    while i <= #tokens do
        while peek() and peek().type == "comment" do nextTok() end
        if not peek() then break end

        -- selector list
        -- Note: a colon is appended directly (no preceding space), and the
        -- ident/string right after it also skips the space, so pseudo-
        -- classes/elements round-trip correctly: "a:hover" previously lost
        -- its colon entirely and gained a stray space ("a hover"); ":" and
        -- "::" (e.g. "div::before") now both work.
        local selectors = {}
        local sel = ""
        while peek() and peek().type ~= "lbrace" do
            local t = nextTok()
            if t.type == "ident" or t.type == "string" or t.type == "hash"
                or t.type == "number" or t.type == "dimension" or t.type == "percentage"
                or t.type == "function" or t.type == "delim" then
                if sel ~= "" and string.sub(sel, -1) ~= ":" and string.sub(sel, -1) ~= "(" then
                    sel = sel .. " "
                end
                sel = sel .. tokenToText(t)
            elseif t.type == "colon" then
                sel = sel .. ":"
            elseif t.type == "comma" then
                if sel ~= "" then table.insert(selectors, sel); sel = "" end
            elseif t.type == "lparen" or t.type == "rparen" then
                sel = sel .. tokenToText(t)
            elseif t.type == "comment" then
                -- skip
            else
                -- ignore unexpected tokens in selector
            end
        end
        if sel ~= "" then table.insert(selectors, sel) end

        if not peek() or peek().type ~= "lbrace" then
            if peek() then
                addDiagnostic(diagnostics, "error", "Expected '{' after selector", peek().line, peek().column)
                nextTok()
            end
            break
        end
        nextTok() -- {

        local declarations = {}
        while peek() and peek().type ~= "rbrace" do
            while peek() and peek().type == "comment" do nextTok() end
            if not peek() or peek().type == "rbrace" then break end

            local propTok = nextTok()
            if propTok.type ~= "ident" then
                addDiagnostic(diagnostics, "error", "Expected property name", propTok.line, propTok.column)
                break
            end
            local prop = propTok.value

            while peek() and peek().type == "comment" do nextTok() end
            if not peek() or peek().type ~= "colon" then
                addDiagnostic(diagnostics, "error", "Expected ':' after property", propTok.line, propTok.column)
                break
            end
            nextTok() -- :

            local valueParts = {}
            while peek() and peek().type ~= "semicolon" and peek().type ~= "rbrace" do
                local vt = nextTok()
                if vt.type == "comment" then
                    -- skip
                else
                    table.insert(valueParts, tokenToText(vt))
                end
            end
            -- Join with minimal spacing: no space before/after ( ) , and after function name
            local value = ""
            for vi, part in ipairs(valueParts) do
                if vi > 1 then
                    local prev = valueParts[vi - 1]
                    local needSpace = true
                    if part == ")" or part == "," or prev == "(" or prev == "," then
                        needSpace = false
                    elseif string.sub(prev, -1) == "(" then
                        needSpace = false
                    end
                    if needSpace then
                        value = value .. " "
                    end
                end
                value = value .. part
            end
            table.insert(declarations, { property = prop, value = value, line = propTok.line, column = propTok.column })

            if peek() and peek().type == "semicolon" then nextTok() end
        end

        if peek() and peek().type == "rbrace" then nextTok() end

        table.insert(rules, {
            type = "rule",
            selectors = selectors,
            declarations = declarations,
        })
    end

    return { type = "stylesheet", rules = rules }, diagnostics, tokens
end

--------------------------------------------------------------------------------
-- JSON (via HttpService when available, else minimal)
--------------------------------------------------------------------------------

local Json = {}

-- Pure-Luau JSON decoder (fallback when HttpService is unavailable).
-- Supports objects, arrays, strings, numbers, true/false/null.
-- Returns: ok, value_or_errorMessage [, line, column]
local function jsonDecodePure(source)
    local s = source
    local i = 1
    local len = #s
    local line, col = 1, 1

    local function peek(n)
        n = n or 0
        return string.sub(s, i + n, i + n)
    end
    local function advance()
        local c = string.sub(s, i, i)
        i = i + 1
        if c == "\n" then line = line + 1; col = 1 else col = col + 1 end
        return c
    end
    local function skipWs()
        while i <= len do
            local c = peek()
            if c == " " or c == "\t" or c == "\r" or c == "\n" then
                advance()
            else
                break
            end
        end
    end
    local function err(msg)
        return false, msg .. " at " .. line .. ":" .. col, line, col
    end

    local parseValue -- forward decl

    local function parseString()
        if peek() ~= '"' then return err("Expected '\"'") end
        advance()
        local parts = {}
        while i <= len do
            local c = peek()
            if c == '"' then
                advance()
                return true, table.concat(parts)
            elseif c == "\\" then
                advance()
                local e = peek()
                if e == '"' or e == "\\" or e == "/" then
                    table.insert(parts, e); advance()
                elseif e == "b" then table.insert(parts, "\b"); advance()
                elseif e == "f" then table.insert(parts, "\f"); advance()
                elseif e == "n" then table.insert(parts, "\n"); advance()
                elseif e == "r" then table.insert(parts, "\r"); advance()
                elseif e == "t" then table.insert(parts, "\t"); advance()
                elseif e == "u" then
                    advance()
                    local hex = string.sub(s, i, i + 3)
                    if #hex < 4 or not string.match(hex, "^%x%x%x%x$") then
                        return err("Invalid unicode escape")
                    end
                    local code = tonumber(hex, 16)
                    -- Basic BMP only (Luau has no full UTF-8 encode helper here)
                    if code < 128 then
                        table.insert(parts, string.char(code))
                    elseif code < 2048 then
                        table.insert(parts, string.char(192 + math.floor(code / 64), 128 + (code % 64)))
                    else
                        table.insert(parts, string.char(
                            224 + math.floor(code / 4096),
                            128 + math.floor((code % 4096) / 64),
                            128 + (code % 64)
                        ))
                    end
                    for _ = 1, 4 do advance() end
                else
                    return err("Invalid escape \\" .. tostring(e))
                end
            elseif c == "" then
                return err("Unterminated string")
            elseif string.byte(c) < 32 then
                return err("Unescaped control character in string")
            else
                table.insert(parts, c)
                advance()
            end
        end
        return err("Unterminated string")
    end

    local function parseNumber()
        local start = i
        if peek() == "-" then advance() end
        if peek() == "0" then
            advance()
        elseif peek() >= "1" and peek() <= "9" then
            while peek() >= "0" and peek() <= "9" do advance() end
        else
            return err("Invalid number")
        end
        if peek() == "." then
            advance()
            if not (peek() >= "0" and peek() <= "9") then return err("Invalid number fraction") end
            while peek() >= "0" and peek() <= "9" do advance() end
        end
        if peek() == "e" or peek() == "E" then
            advance()
            if peek() == "+" or peek() == "-" then advance() end
            if not (peek() >= "0" and peek() <= "9") then return err("Invalid number exponent") end
            while peek() >= "0" and peek() <= "9" do advance() end
        end
        local numStr = string.sub(s, start, i - 1)
        local n = tonumber(numStr)
        if not n then return err("Invalid number value") end
        return true, n
    end

    local function parseArray()
        advance() -- [
        skipWs()
        local arr = {}
        if peek() == "]" then advance(); return true, arr end
        while true do
            local ok, v, l, c = parseValue()
            if not ok then return false, v, l, c end
            table.insert(arr, v)
            skipWs()
            if peek() == "," then
                advance(); skipWs()
            elseif peek() == "]" then
                advance(); return true, arr
            else
                return err("Expected ',' or ']' in array")
            end
        end
    end

    local function parseObject()
        advance() -- {
        skipWs()
        local obj = {}
        if peek() == "}" then advance(); return true, obj end
        while true do
            if peek() ~= '"' then return err("Expected string key") end
            local ok, key, l, c = parseString()
            if not ok then return false, key, l, c end
            skipWs()
            if peek() ~= ":" then return err("Expected ':' after key") end
            advance()
            skipWs()
            local ok2, val, l2, c2 = parseValue()
            if not ok2 then return false, val, l2, c2 end
            obj[key] = val
            skipWs()
            if peek() == "," then
                advance(); skipWs()
            elseif peek() == "}" then
                advance(); return true, obj
            else
                return err("Expected ',' or '}' in object")
            end
        end
    end

    parseValue = function()
        skipWs()
        local c = peek()
        if c == '"' then return parseString()
        elseif c == "{" then return parseObject()
        elseif c == "[" then return parseArray()
        elseif c == "t" and string.sub(s, i, i + 3) == "true" then
            for _ = 1, 4 do advance() end
            return true, true
        elseif c == "f" and string.sub(s, i, i + 4) == "false" then
            for _ = 1, 5 do advance() end
            return true, false
        elseif c == "n" and string.sub(s, i, i + 3) == "null" then
            for _ = 1, 4 do advance() end
            return true, nil
        elseif c == "-" or (c >= "0" and c <= "9") then
            return parseNumber()
        elseif c == "" then
            return err("Unexpected end of input")
        else
            return err("Unexpected character '" .. c .. "'")
        end
    end

    local ok, value, l, c = parseValue()
    if not ok then return false, value, l, c end
    skipWs()
    if i <= len then
        return false, "Trailing content after JSON value at " .. line .. ":" .. col, line, col
    end
    return true, value
end

function Json.parse(source)
    if not isString(source) then
        return false, "JSON source must be a string"
    end
    -- Prefer HttpService when available (faster / battle-tested)
    if game and game.GetService then
        local ok, hs = pcall(function() return game:GetService("HttpService") end)
        if ok and hs and isFunction(hs.JSONDecode) then
            local ok2, result = pcall(function() return hs:JSONDecode(source) end)
            if ok2 then
                return true, result
            else
                -- Fall through to pure decoder for better error position when possible
                local ok3, val, line, col = jsonDecodePure(source)
                if ok3 then return true, val end
                return false, tostring(result) .. (line and (" (approx " .. line .. ":" .. col .. ")") or "")
            end
        end
    end
    local ok, val, line, col = jsonDecodePure(source)
    if ok then return true, val end
    return false, val
end

local function jsonEscapeString(s)
    -- Full JSON string escaping (RFC 8259).
    local parts = {}
    local i = 1
    local len = #s
    while i <= len do
        local c = string.sub(s, i, i)
        local b = string.byte(c)
        if c == '"' then
            table.insert(parts, '\\"')
        elseif c == '\\' then
            table.insert(parts, '\\\\')
        elseif c == '\b' then
            table.insert(parts, '\\b')
        elseif c == '\f' then
            table.insert(parts, '\\f')
        elseif c == '\n' then
            table.insert(parts, '\\n')
        elseif c == '\r' then
            table.insert(parts, '\\r')
        elseif c == '\t' then
            table.insert(parts, '\\t')
        elseif b < 32 then
            table.insert(parts, string.format('\\u%04x', b))
        else
            table.insert(parts, c)
        end
        i = i + 1
    end
    return table.concat(parts)
end

function Json.serialize(value)
    if game and game.GetService then
        local ok, hs = pcall(function() return game:GetService("HttpService") end)
        if ok and hs and isFunction(hs.JSONEncode) then
            local ok2, result = pcall(function() return hs:JSONEncode(value) end)
            if ok2 then return true, result end
            return false, tostring(result)
        end
    end
    if value == nil then return true, "null" end
    if type(value) == "boolean" then return true, value and "true" or "false" end
    if type(value) == "number" then
        if value ~= value then return false, "NaN is not valid JSON" end
        if value == math.huge or value == -math.huge then return false, "Infinity is not valid JSON" end
        return true, tostring(value)
    end
    if type(value) == "string" then
        return true, '"' .. jsonEscapeString(value) .. '"'
    end
    if type(value) == "table" then
        -- Array detection: keys must form the dense sequence 1..n. Checking
        -- only "are all keys numbers" let a sparse or float/negative-keyed
        -- table (e.g. {[1]=1,[5]=2}) through as an "array", silently
        -- dropping or misaligning entries when serialized below.
        local isArray = true
        local n = 0
        local maxIndex = 0
        for k, _ in pairs(value) do
            n = n + 1
            if type(k) ~= "number" or k ~= math.floor(k) or k < 1 then
                isArray = false
            elseif k > maxIndex then
                maxIndex = k
            end
        end
        if isArray and n ~= maxIndex then
            isArray = false
        end
        if isArray then
            local parts = {}
            for i = 1, n do
                local ok, s = Json.serialize(value[i])
                if not ok then return false, s end
                table.insert(parts, s)
            end
            return true, "[" .. table.concat(parts, ",") .. "]"
        else
            local parts = {}
            for k, v in pairs(value) do
                local ok1, ks = Json.serialize(tostring(k))
                local ok2, vs = Json.serialize(v)
                if not ok1 or not ok2 then return false, "serialize error" end
                table.insert(parts, ks .. ":" .. vs)
            end
            return true, "{" .. table.concat(parts, ",") .. "}"
        end
    end
    return false, "Unsupported type for JSON serialize"
end

-- Previously Json.parse/Json.serialize were only reachable indirectly
-- through Luanium:Parse({language="json"}); serialize in particular had no
-- caller at all anywhere in the module. Exposing it (matching how HTTP is
-- exposed as Luanium.HTTP) lets callers and plugins actually use it.
Luanium.Json = Json

--------------------------------------------------------------------------------
-- JavaScript / TS / JSX / PHP stubs (no full parser)
--------------------------------------------------------------------------------

local function unavailableBackend(lang, stage)
    return makeResult({
        success = false,
        language = lang,
        stage = stage,
        error = {
            code = "BACKEND_UNAVAILABLE",
            message = "No " .. stage .. " backend available for language '" .. lang .. "' inside pure Luau. Use a remote backend or plugin.",
        },
        diagnostics = {
            { severity = "error", message = "BACKEND_UNAVAILABLE for " .. lang },
        },
    })
end

local function syntaxCheckJsLike(source, lang)
    -- Structural checks with proper bracket-type matching.
    -- Still NOT a full JS parser (no ASI, no regex literal disambiguation, etc.).
    local diagnostics = {}
    local warnings = {}
    local stack = {}          -- stack of {char, line, col}
    local inStr = nil
    local line, col = 1, 1
    local i = 1
    local len = #source
    local matching = { [')'] = '(', [']'] = '[', ['}'] = '{' }
    local openers = { ['('] = true, ['['] = true, ['{'] = true }

    while i <= len do
        local c = string.sub(source, i, i)
        if inStr then
            if c == "\\" then
                i = i + 2
                col = col + 2
            elseif c == inStr then
                inStr = nil
                i = i + 1
                col = col + 1
            elseif c == "\n" then
                -- Template literals may contain newlines; other quotes should not,
                -- but we stay lenient and just track position.
                line = line + 1
                col = 1
                i = i + 1
            else
                i = i + 1
                col = col + 1
            end
        else
            if c == '"' or c == "'" or c == "`" then
                inStr = c
                i = i + 1
                col = col + 1
            elseif c == "/" and string.sub(source, i + 1, i + 1) == "/" then
                while i <= len and string.sub(source, i, i) ~= "\n" do i = i + 1 end
            elseif c == "/" and string.sub(source, i + 1, i + 1) == "*" then
                i = i + 2
                while i <= len and not (string.sub(source, i, i + 1) == "*/") do
                    if string.sub(source, i, i) == "\n" then line = line + 1; col = 1 else col = col + 1 end
                    i = i + 1
                end
                i = i + 2
            elseif openers[c] then
                table.insert(stack, { char = c, line = line, column = col })
                i = i + 1
                col = col + 1
            elseif matching[c] then
                local expected = matching[c]
                if #stack == 0 then
                    addDiagnostic(diagnostics, "error", "Unmatched closing '" .. c .. "'", line, col)
                else
                    local top = stack[#stack]
                    if top.char ~= expected then
                        addDiagnostic(diagnostics, "error",
                            "Mismatched bracket: expected closing for '" .. top.char ..
                            "' (opened at " .. top.line .. ":" .. top.column .. ") but found '" .. c .. "'",
                            line, col)
                    end
                    table.remove(stack)
                end
                i = i + 1
                col = col + 1
            elseif c == "\n" then
                line = line + 1
                col = 1
                i = i + 1
            else
                i = i + 1
                col = col + 1
            end
        end
    end
    for _, open in ipairs(stack) do
        addDiagnostic(diagnostics, "error",
            "Unclosed '" .. open.char .. "' (opened at " .. open.line .. ":" .. open.column .. ")",
            line, col)
    end
    if inStr then
        addDiagnostic(diagnostics, "error", "Unterminated string literal", line, col)
    end

    local success = #diagnostics == 0
    return makeResult({
        success = success,
        language = lang,
        stage = "validate",
        output = success and source or nil,
        diagnostics = diagnostics,
        warnings = warnings,
        error = success and nil or { code = "SYNTAX_ERROR", message = "Basic structural validation failed" },
        metadata = { note = "Stack-based bracket/string check only; not a full " .. lang .. " parser" },
    })
end

--------------------------------------------------------------------------------
-- Diagnostic Engine
--------------------------------------------------------------------------------

local Diagnostics = {}

function Diagnostics.new()
    return {
        items = {},
        errorCount = 0,
        warningCount = 0,
        infoCount = 0,
    }
end

function Diagnostics:add(list, severity, message, line, column, code)
    list = list or Diagnostics.new()
    local sev = severity or "error"
    table.insert(list.items or list, {
        severity = sev,
        message = tostring(message or ""),
        line = line,
        column = column,
        code = code,
    })
    if list.errorCount ~= nil then
        if sev == "error" then list.errorCount = list.errorCount + 1
        elseif sev == "warning" then list.warningCount = list.warningCount + 1
        else list.infoCount = list.infoCount + 1 end
    end
    return list
end

function Diagnostics.merge(target, source)
    target = target or {}
    if not source then return target end
    local src = source.items or source
    for _, d in ipairs(src) do
        table.insert(target, d)
    end
    return target
end

function Diagnostics.summary(list)
    local errors, warnings, infos = 0, 0, 0
    local items = (list and list.items) or list or {}
    for _, d in ipairs(items) do
        if d.severity == "error" then errors = errors + 1
        elseif d.severity == "warning" then warnings = warnings + 1
        else infos = infos + 1 end
    end
    return {
        total = #items,
        errors = errors,
        warnings = warnings,
        infos = infos,
        ok = errors == 0,
    }
end

function Diagnostics.format(list, opts)
    opts = opts or {}
    local items = (list and list.items) or list or {}
    local lines = {}
    for _, d in ipairs(items) do
        local loc = ""
        if d.line then
            loc = tostring(d.line)
            if d.column then loc = loc .. ":" .. tostring(d.column) end
            loc = loc .. ": "
        end
        local code = d.code and (" [" .. d.code .. "]") or ""
        table.insert(lines, string.upper(d.severity or "error") .. " " .. loc .. (d.message or "") .. code)
    end
    if opts.asString then
        return table.concat(lines, "\n")
    end
    return lines
end

Luanium.Diagnostics = Diagnostics

--------------------------------------------------------------------------------
-- AST Engine (walk / inspect / count)
--------------------------------------------------------------------------------

local AST = {}

function AST.walk(node, visitor, depth)
    if not isTable(node) then return end
    depth = depth or 0
    if isFunction(visitor) then
        local cont = visitor(node, depth)
        if cont == false then return end
    end
    if isTable(node.children) then
        for _, child in ipairs(node.children) do
            AST.walk(child, visitor, depth + 1)
        end
    end
    if isTable(node.rules) then -- CSS stylesheet
        for _, rule in ipairs(node.rules) do
            AST.walk(rule, visitor, depth + 1)
        end
    end
    if isTable(node.declarations) then
        for _, decl in ipairs(node.declarations) do
            AST.walk(decl, visitor, depth + 1)
        end
    end
    if isTable(node.ast) then
        AST.walk(node.ast, visitor, depth + 1)
    end
end

function AST.count(node)
    local counts = { nodes = 0, elements = 0, text = 0, comments = 0, rules = 0, other = 0 }
    AST.walk(node, function(n)
        counts.nodes = counts.nodes + 1
        local t = n.type
        if t == "element" then counts.elements = counts.elements + 1
        elseif t == "text" then counts.text = counts.text + 1
        elseif t == "comment" then counts.comments = counts.comments + 1
        elseif t == "rule" then counts.rules = counts.rules + 1
        else counts.other = counts.other + 1 end
    end)
    return counts
end

function AST.find(node, predicate)
    local results = {}
    AST.walk(node, function(n)
        if predicate(n) then table.insert(results, n) end
    end)
    return results
end

function AST.findByName(node, name)
    name = string.lower(tostring(name or ""))
    return AST.find(node, function(n)
        return n.type == "element" and n.name == name
    end)
end

Luanium.AST = AST

--------------------------------------------------------------------------------
-- Mini Formatter / Minifier (HTML-ish text, CSS, JSON)
--------------------------------------------------------------------------------

local Format = {}

function Format.json(value, pretty)
    local ok, encoded
    if pretty then
        -- Prefer HttpService for pretty if available; otherwise compact + manual indent is heavy,
        -- so we emit compact then note.
        ok, encoded = Json.serialize(value)
        if not ok then return false, encoded end
        return true, encoded
    else
        ok, encoded = Json.serialize(value)
        return ok, encoded
    end
end

function Format.minifyCss(source)
    if not isString(source) then return false, "source must be a string" end
    -- Strip comments and collapse whitespace outside strings
    local out = {}
    local i, len = 1, #source
    local inStr = nil
    while i <= len do
        local c = string.sub(source, i, i)
        if inStr then
            table.insert(out, c)
            if c == "\\" and i < len then
                table.insert(out, string.sub(source, i + 1, i + 1))
                i = i + 2
            elseif c == inStr then
                inStr = nil
                i = i + 1
            else
                i = i + 1
            end
        else
            if c == '"' or c == "'" then
                inStr = c
                table.insert(out, c)
                i = i + 1
            elseif c == "/" and string.sub(source, i + 1, i + 1) == "*" then
                i = i + 2
                while i <= len and not (string.sub(source, i, i + 1) == "*/") do i = i + 1 end
                i = i + 2
            elseif c == " " or c == "	" or c == "
" or c == "
" then
                -- keep single space only when needed between ident-like chars
                local prev = out[#out]
                local nextc = string.sub(source, i + 1, i + 1)
                if prev and nextc ~= "" and string.match(prev, "[%w%-%_]") and string.match(nextc, "[%w%-%_]") then
                    table.insert(out, " ")
                end
                i = i + 1
            else
                table.insert(out, c)
                i = i + 1
            end
        end
    end
    return true, table.concat(out)
end

function Format.minifyHtml(source)
    if not isString(source) then return false, "source must be a string" end
    -- Conservative whitespace collapse: remove runs of whitespace between tags,
    -- leave content inside tags alone. Does not touch script/style bodies
    -- beyond what the simple scan sees (good enough for static markup).
    local out = {}
    local i, len = 1, #source
    local inTag = false
    local inSpecial = nil -- "script" | "style"
    while i <= len do
        local c = string.sub(source, i, i)
        if inSpecial then
            table.insert(out, c)
            local close = "</" .. inSpecial
            if string.lower(string.sub(source, i, i + #close - 1)) == close then
                inSpecial = nil
            end
            i = i + 1
        elseif inTag then
            table.insert(out, c)
            if c == ">" then
                inTag = false
            end
            i = i + 1
        else
            if c == "<" then
                -- peek tag name
                local j = i + 1
                local name = ""
                if string.sub(source, j, j) == "/" then j = j + 1 end
                while j <= len do
                    local ch = string.sub(source, j, j)
                    if not ((ch >= "a" and ch <= "z") or (ch >= "A" and ch <= "Z") or ch == "-" or ch == "!") then break end
                    name = name .. ch
                    j = j + 1
                end
                local lname = string.lower(name)
                if lname == "script" or lname == "style" then
                    inSpecial = lname
                end
                inTag = true
                table.insert(out, c)
                i = i + 1
            elseif c == " " or c == "	" or c == "
" or c == "
" then
                -- skip consecutive whitespace in text nodes; keep one space if between words
                local prev = out[#out]
                local k = i
                while k <= len do
                    local ch = string.sub(source, k, k)
                    if ch == " " or ch == "	" or ch == "
" or ch == "
" then k = k + 1 else break end
                end
                local nextc = string.sub(source, k, k)
                if prev and nextc ~= "" and nextc ~= "<" and string.match(prev, "%S") then
                    table.insert(out, " ")
                end
                i = k
            else
                table.insert(out, c)
                i = i + 1
            end
        end
    end
    return true, table.concat(out)
end


function Format.html(ast, opts)
    if not isTable(ast) then
        return false, "ast must be a table (HTML document node)"
    end
    local ok, out = pcall(HtmlParser.serialize, ast, opts or {})
    if not ok then return false, tostring(out) end
    return true, out
end

Luanium.Format = Format

--------------------------------------------------------------------------------
-- Source Map Engine
--------------------------------------------------------------------------------

local SourceMap = {}

function SourceMap.new(source, fileName)
    return {
        fileName = fileName or "source",
        source = source or "",
        -- list of { generatedLine, generatedColumn, originalLine, originalColumn, name? }
        mappings = {},
    }
end

function SourceMap.add(map, genLine, genCol, origLine, origCol, name)
    if not map then return end
    table.insert(map.mappings, {
        generatedLine = genLine,
        generatedColumn = genCol,
        originalLine = origLine,
        originalColumn = origCol,
        name = name,
    })
end

-- Build a map from an HTML/CSS AST that already carries line/column on nodes.
function SourceMap.fromAst(ast, source, fileName)
    local map = SourceMap.new(source, fileName)
    if Luanium.AST and Luanium.AST.walk then
        Luanium.AST.walk(ast, function(node)
            if node.line then
                SourceMap.add(map, node.line, node.column or 1, node.line, node.column or 1, node.name or node.type)
            end
        end)
    else
        local function walk(n)
            if not isTable(n) then return end
            if n.line then
                SourceMap.add(map, n.line, n.column or 1, n.line, n.column or 1, n.name or n.type)
            end
            if n.children then for _, c in ipairs(n.children) do walk(c) end end
            if n.rules then for _, r in ipairs(n.rules) do walk(r) end end
            if n.declarations then for _, d in ipairs(n.declarations) do walk(d) end end
        end
        walk(ast)
    end
    return map
end

function SourceMap.lookup(map, line, column)
    if not map or not map.mappings then return nil end
    local best = nil
    for _, m in ipairs(map.mappings) do
        if m.originalLine < line or (m.originalLine == line and m.originalColumn <= (column or 1)) then
            best = m
        elseif m.originalLine > line then
            break
        end
    end
    return best
end

function SourceMap.summary(map)
    return {
        fileName = map and map.fileName,
        mappingCount = map and map.mappings and #map.mappings or 0,
        sourceLength = map and map.source and #map.source or 0,
    }
end

Luanium.SourceMap = SourceMap

--------------------------------------------------------------------------------
-- Benchmark Engine
--------------------------------------------------------------------------------

local Benchmark = {}

function Benchmark.now()
    return os.clock()
end

function Benchmark.run(name, fn, iterations)
    iterations = math.max(1, math.floor(tonumber(iterations) or 1))
    local samples = {}
    local total = 0
    local minT, maxT = math.huge, 0
    local lastResult = nil
    for i = 1, iterations do
        local t0 = os.clock()
        lastResult = fn()
        local dt = os.clock() - t0
        table.insert(samples, dt)
        total = total + dt
        if dt < minT then minT = dt end
        if dt > maxT then maxT = dt end
    end
    table.sort(samples)
    local median = samples[math.floor((#samples + 1) / 2)]
    return {
        name = name or "bench",
        iterations = iterations,
        total = total,
        average = total / iterations,
        min = minT,
        max = maxT,
        median = median,
        samples = samples,
        result = lastResult,
    }
end

function Benchmark.measure(fn)
    local t0 = os.clock()
    local results = { fn() }
    local dt = os.clock() - t0
    return dt, table.unpack(results)
end

-- Convenience: time a Luanium pipeline stage
function Benchmark.pipeline(config, stage)
    stage = stage or "compile"
    local fn
    if stage == "parse" then
        fn = function() return Luanium:Parse(config) end
    elseif stage == "validate" then
        fn = function() return Luanium:Validate(config) end
    elseif stage == "transform" then
        fn = function() return Luanium:Transform(config) end
    else
        fn = function() return Luanium:Compile(config) end
    end
    return Benchmark.run(stage, fn, config and config.iterations or 1)
end

Luanium.Benchmark = Benchmark

--------------------------------------------------------------------------------
-- Plugin system
--------------------------------------------------------------------------------

local function validatePlugin(plugin)
    if not isTable(plugin) then
        return false, "Plugin must be a table"
    end
    if not isString(plugin.name) or plugin.name == "" then
        return false, "Plugin.name must be a non-empty string"
    end
    if not isString(plugin.version) then
        return false, "Plugin.version must be a string"
    end
    if not isTable(plugin.languages) then
        return false, "Plugin.languages must be a table (array of strings)"
    end
    if not isTable(plugin.capabilities) then
        return false, "Plugin.capabilities must be a table"
    end
    local caps = plugin.capabilities
    for _, key in ipairs({ "detect", "parse", "transform", "compile" }) do
        if caps[key] ~= nil and type(caps[key]) ~= "boolean" then
            return false, "capabilities." .. key .. " must be boolean"
        end
    end
    -- Require at least one handler matching declared capabilities
    if caps.parse and not isFunction(plugin.parse) then
        return false, "capabilities.parse=true requires plugin.parse function"
    end
    if caps.transform and not isFunction(plugin.transform) then
        return false, "capabilities.transform=true requires plugin.transform function"
    end
    if caps.compile and not isFunction(plugin.compile) then
        return false, "capabilities.compile=true requires plugin.compile function"
    end
    if caps.detect and not isFunction(plugin.detect) then
        -- detect is optional even if declared; built-in detector can be used
    end
    return true
end

function Luanium:RegisterPlugin(plugin)
    local ok, err = validatePlugin(plugin)
    if not ok then
        return false, err
    end
    if state.plugins[plugin.name] then
        return false, "Plugin already registered: " .. plugin.name
    end
    state.plugins[plugin.name] = plugin
    -- GetCapabilities() caches its snapshot; without this, a plugin
    -- registered after the first GetCapabilities()/GetLanguages() call
    -- would never show up for the rest of the session.
    state.capabilities = nil
    return true
end

function Luanium:UnregisterPlugin(name)
    if not isString(name) or name == "" then
        return false, "name must be a non-empty string"
    end
    if not state.plugins[name] then
        return false, "No plugin registered with name: " .. name
    end
    state.plugins[name] = nil
    state.capabilities = nil
    return true
end

local function findPluginForLanguage(lang, capability)
    for _, p in pairs(state.plugins) do
        local langs = p.languages or {}
        local hasLang = false
        for _, l in ipairs(langs) do
            if string.lower(l) == string.lower(lang) then
                hasLang = true
                break
            end
        end
        if hasLang and p.capabilities and p.capabilities[capability] then
            return p
        end
    end
    return nil
end

--------------------------------------------------------------------------------
-- Core pipeline stages
--------------------------------------------------------------------------------

local function stageDetect(config)
    local source = config.source or ""
    local lang = detectLanguage(source, config.language)
    -- Allow plugin override
    for _, p in pairs(state.plugins) do
        if p.capabilities and p.capabilities.detect and isFunction(p.detect) then
            local ok, detected = pcall(p.detect, source, config)
            if ok and isString(detected) and detected ~= "" then
                lang = detected
                break
            end
        end
    end
    return makeResult({
        success = true,
        language = lang,
        stage = "detect",
        output = lang,
        metadata = { sourceLength = #source },
    })
end

local function stageParse(config, language)
    language = language or config.language or "unknown"
    local source = config.source or ""

    if #source > DEFAULTS.maxSourceBytes then
        return makeResult({
            success = false,
            language = language,
            stage = "parse",
            error = { code = "SOURCE_TOO_LARGE", message = "Source exceeds maxSourceBytes" },
        })
    end

    -- Plugin first
    local plugin = findPluginForLanguage(language, "parse")
    if plugin and isFunction(plugin.parse) then
        local ok, result = pcall(plugin.parse, source, config)
        if ok and isTable(result) then
            result.stage = result.stage or "parse"
            result.language = result.language or language
            return result
        end
        return makeResult({
            success = false,
            language = language,
            stage = "parse",
            error = { code = "PLUGIN_ERROR", message = tostring(result) },
        })
    end

    if language == "html" then
        local ast, diagnostics = HtmlParser.parse(source)
        return makeResult({
            success = true, -- HTML parsing is lenient; issues are reported as diagnostics, not failures
            -- (previously `#diagnostics == 0 or true`, an expression that is
            -- always true regardless of diagnostics -- harmless, but
            -- misleading, so it's written plainly now)
            language = "html",
            stage = "parse",
            output = ast,
            diagnostics = diagnostics,
            metadata = { nodeCount = (function()
                local n = 0
                local function walk(node)
                    n = n + 1
                    if node.children then for _, c in ipairs(node.children) do walk(c) end end
                end
                walk(ast)
                return n
            end)() },
        })
    elseif language == "css" then
        local ast, diagnostics = CssParser.parse(source)
        return makeResult({
            success = true,
            language = "css",
            stage = "parse",
            output = ast,
            diagnostics = diagnostics,
            metadata = { ruleCount = #(ast.rules or {}) },
        })
    elseif language == "json" then
        local ok, data = Json.parse(source)
        if ok then
            return makeResult({
                success = true,
                language = "json",
                stage = "parse",
                output = data,
            })
        else
            return makeResult({
                success = false,
                language = "json",
                stage = "parse",
                error = { code = "PARSE_ERROR", message = data },
                diagnostics = { { severity = "error", message = data } },
            })
        end
    elseif language == "javascript" or language == "typescript" or language == "jsx" or language == "tsx" then
        -- No full parser; return structural validation only
        local v = syntaxCheckJsLike(source, language)
        v.stage = "parse"
        v.metadata = v.metadata or {}
        v.metadata.note = "No full " .. language .. " parser in pure Luau; structural check only"
        if not v.success then
            v.error = { code = "PARSER_UNAVAILABLE", message = "Full " .. language .. " parser unavailable" }
        else
            -- Still mark that full AST is unavailable
            v.output = { type = "opaque", language = language, length = #source }
            v.warnings = addDiagnostic(v.warnings or {}, "warning", "Returning opaque AST; full parse requires plugin or remote backend")
        end
        return v
    elseif language == "php" then
        return unavailableBackend("php", "parse")
    elseif language == "markdown" or language == "yaml" or language == "xml" then
        return makeResult({
            success = false,
            language = language,
            stage = "parse",
            error = { code = "PARSER_UNAVAILABLE", message = "Parser for '" .. language .. "' is not built-in; register a plugin" },
        })
    else
        return makeResult({
            success = false,
            language = language,
            stage = "parse",
            error = { code = "UNSUPPORTED_LANGUAGE", message = "Language '" .. tostring(language) .. "' is not supported" },
        })
    end
end

local function stageTransform(config, language, parseResult)
    language = language or (parseResult and parseResult.language) or "unknown"
    local target = config.target or "ast"

    local plugin = findPluginForLanguage(language, "transform")
    if plugin and isFunction(plugin.transform) then
        local ok, result = pcall(plugin.transform, parseResult and parseResult.output, config)
        if ok and isTable(result) then
            result.stage = result.stage or "transform"
            result.language = result.language or language
            return result
        end
        return makeResult({
            success = false,
            language = language,
            stage = "transform",
            error = { code = "PLUGIN_ERROR", message = tostring(result) },
        })
    end

    if target == "source" then
        return makeResult({
            success = true,
            language = language,
            stage = "transform",
            output = config.source,
            metadata = { target = "source" },
        })
    elseif target == "ast" then
        if parseResult and parseResult.success then
            return makeResult({
                success = true,
                language = language,
                stage = "transform",
                output = parseResult.output,
                diagnostics = parseResult.diagnostics,
                metadata = { target = "ast" },
            })
        else
            return makeResult({
                success = false,
                language = language,
                stage = "transform",
                error = { code = "NO_AST", message = "Parse did not produce AST" },
            })
        end
    elseif target == "ir" then
        -- Minimal IR: just wrap AST
        if parseResult and parseResult.success then
            return makeResult({
                success = true,
                language = language,
                stage = "transform",
                output = { type = "ir", language = language, ast = parseResult.output },
                metadata = { target = "ir" },
            })
        end
        return makeResult({
            success = false,
            language = language,
            stage = "transform",
            error = { code = "NO_AST", message = "Cannot build IR without AST" },
        })
    elseif target == "luau" then
        return makeResult({
            success = false,
            language = language,
            stage = "transform",
            error = {
                code = "BACKEND_UNAVAILABLE",
                message = "No built-in " .. language .. " → Luau transformer. Provide a plugin or remote backend.",
            },
        })
    elseif target == "remote" then
        if not config.remoteUrl then
            return makeResult({
                success = false,
                language = language,
                stage = "transform",
                error = { code = "MISSING_REMOTE_URL", message = "config.remoteUrl required for target=remote" },
            })
        end
        -- User-configured remote only; we POST source and expect response body as output
        local body = config.source or ""
        local headers = config.remoteHeaders or { ["Content-Type"] = "text/plain" }
        local httpRes = HTTP:Post(config.remoteUrl, body, { headers = headers, timeout = config.timeout })
        if not httpRes.success then
            return makeResult({
                success = false,
                language = language,
                stage = "transform",
                error = httpRes.error or { code = "REMOTE_ERROR", message = "Remote backend failed" },
                metadata = httpRes.metadata,
            })
        end
        return makeResult({
            success = true,
            language = language,
            stage = "transform",
            output = httpRes.output,
            metadata = { target = "remote", statusCode = httpRes.metadata and httpRes.metadata.statusCode },
        })
    else
        return makeResult({
            success = false,
            language = language,
            stage = "transform",
            error = { code = "UNKNOWN_TARGET", message = "Unknown target: " .. tostring(target) },
        })
    end
end

local function stageCompile(config)
    local source = config.source
    if not isString(source) then
        return makeResult({
            success = false,
            stage = "compile",
            error = { code = "INVALID_SOURCE", message = "config.source must be a string" },
        })
    end
    if #source > DEFAULTS.maxSourceBytes then
        return makeResult({
            success = false,
            stage = "compile",
            error = { code = "SOURCE_TOO_LARGE", message = "Source exceeds maxSourceBytes (" .. DEFAULTS.maxSourceBytes .. ")" },
        })
    end

    -- Respect an explicit language the same way Parse/Transform/Validate do.
    -- Previously this always called stageDetect(), which also runs every
    -- registered plugin's detect() hook -- so an explicit config.language
    -- could be silently overridden by a plugin even though Compile() never
    -- asked it to guess.
    local language = config.language
    if not language or language == "auto" then
        local det = stageDetect(config)
        language = det.language or "unknown"
    else
        language = string.lower(language)
    end

    -- Plugin compile path
    local plugin = findPluginForLanguage(language, "compile")
    if plugin and isFunction(plugin.compile) then
        local ok, result = pcall(plugin.compile, source, config)
        if ok and isTable(result) then
            result.stage = result.stage or "compile"
            result.language = result.language or language
            return result
        end
        return makeResult({
            success = false,
            language = language,
            stage = "compile",
            error = { code = "PLUGIN_ERROR", message = tostring(result) },
        })
    end

    -- Parse
    local parsed = stageParse(config, language)
    if not parsed.success and language ~= "javascript" and language ~= "typescript" and language ~= "jsx" and language ~= "tsx" then
        -- For JS-like we still allow transform to report opaque
        if language ~= "html" and language ~= "css" and language ~= "json" then
            return parsed
        end
    end

    -- Transform
    local transformed = stageTransform(config, language, parsed)
    transformed.stage = "compile"
    transformed.metadata = transformed.metadata or {}
    transformed.metadata.detectedLanguage = language
    transformed.metadata.parseSuccess = parsed.success
    if parsed.diagnostics and #parsed.diagnostics > 0 then
        transformed.diagnostics = transformed.diagnostics or {}
        for _, d in ipairs(parsed.diagnostics) do
            table.insert(transformed.diagnostics, d)
        end
    end
    return transformed
end

--------------------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------------------


function Luanium:Serialize(ast, opts)
    if not isTable(ast) then
        return makeResult({
            success = false,
            stage = "serialize",
            error = { code = "INVALID_AST", message = "ast must be a table" },
        })
    end
    local ok, out = pcall(HtmlParser.serialize, ast, opts or {})
    if not ok then
        return makeResult({
            success = false,
            stage = "serialize",
            error = { code = "SERIALIZE_ERROR", message = tostring(out) },
        })
    end
    return makeResult({
        success = true,
        stage = "serialize",
        language = "html",
        output = out,
        metadata = { pretty = opts and opts.pretty == true },
    })
end
function Luanium:GetVersion()
    return self._VERSION
end

function Luanium:GetLanguages()
    local builtIn = {
        {
            id = "html",
            name = "HTML",
            capabilities = { detect = true, parse = true, transform = true, compile = true },
            notes = "Basic tokenizer + tree builder (tags, attributes, text, comments). Not a browser-grade parser.",
        },
        {
            id = "css",
            name = "CSS",
            capabilities = { detect = true, parse = true, transform = true, compile = true },
            notes = "Basic rule/selector/declaration parser. No full cascade or at-rules support.",
        },
        {
            id = "json",
            name = "JSON",
            capabilities = { detect = true, parse = true, transform = true, compile = true },
            notes = "Uses HttpService:JSONDecode/Encode when available.",
        },
        {
            id = "javascript",
            name = "JavaScript",
            capabilities = { detect = true, parse = false, transform = false, compile = false },
            notes = "Stack-based bracket/string check (type-aware). Full parse requires plugin or remote backend.",
        },
        {
            id = "typescript",
            name = "TypeScript",
            capabilities = { detect = true, parse = false, transform = false, compile = false },
            notes = "Detection heuristic + stack-based structural check. No TS compiler.",
        },
        {
            id = "jsx",
            name = "JSX",
            capabilities = { detect = true, parse = false, transform = false, compile = false },
            notes = "Detection heuristic only.",
        },
        {
            id = "tsx",
            name = "TSX",
            capabilities = { detect = true, parse = false, transform = false, compile = false },
            notes = "Detection heuristic only.",
        },
        {
            id = "php",
            name = "PHP",
            capabilities = { detect = true, parse = false, transform = false, compile = false },
            notes = "Source recognition only. No PHP runtime in Luau.",
        },
        {
            id = "markdown",
            name = "Markdown",
            capabilities = { detect = true, parse = false, transform = false, compile = false },
            notes = "Extend via plugin.",
        },
        {
            id = "yaml",
            name = "YAML",
            capabilities = { detect = true, parse = false, transform = false, compile = false },
            notes = "Extend via plugin.",
        },
        {
            id = "xml",
            name = "XML",
            capabilities = { detect = true, parse = false, transform = false, compile = false },
            notes = "Extend via plugin.",
        },
    }

    -- Merge plugin languages
    for _, p in pairs(state.plugins) do
        for _, lang in ipairs(p.languages or {}) do
            local found = false
            for _, b in ipairs(builtIn) do
                if b.id == string.lower(lang) then
                    found = true
                    break
                end
            end
            if not found then
                table.insert(builtIn, {
                    id = string.lower(lang),
                    name = lang,
                    capabilities = p.capabilities or {},
                    notes = "Provided by plugin: " .. p.name,
                    plugin = p.name,
                })
            end
        end
    end
    return builtIn
end

function Luanium:GetCapabilities()
    if state.capabilities then
        return deepCopy(state.capabilities)
    end
    local httpCaps = HTTP:GetCapabilities()
    local caps = {
        version = self._VERSION,
        http = httpCaps,
        languages = self:GetLanguages(),
        targets = { "source", "ast", "ir", "luau", "remote" },
        features = {
            cache = DEFAULTS.allowCache,
            plugins = true,
            customTransport = true,
            configurable = true, -- see Luanium:Configure()/GetConfig()
            allowRemoteFetch = DEFAULTS.allowRemoteFetch,
            maxSourceBytes = DEFAULTS.maxSourceBytes,
            maxResponseBytes = DEFAULTS.maxResponseBytes,
            maxRequestsPerSession = DEFAULTS.maxRequestsPerSession,
            diagnosticsEngine = true,
            astEngine = true,
            jsonPureFallback = true,
            formatMinify = true,
            sourceMap = true,
            benchmark = true,
            htmlSerialize = true,
            httpRetry = true,
        },
        limitations = {
            "No automatic execution of fetched or compiled source",
            "No loadstring on HTML/JS/PHP/remote content",
            "JavaScript/TypeScript/JSX/TSX/PHP lack full parsers in pure Luau",
            "POST is never auto-retried",
            "Does not bypass CAPTCHA, auth walls or site protections",
            "Executor HTTP APIs vary; capability detection is best-effort",
        },
    }
    state.capabilities = caps
    return deepCopy(caps)
end

-- Keys Configure()/GetConfig() are allowed to touch, grouped by expected type.
local CONFIGURABLE_NUMERIC_KEYS = {
    "maxSourceBytes", "maxResponseBytes", "maxCacheEntries",
    "maxCacheBytes", "maxRequestsPerSession", "requestTimeout",
    "httpRetryCount", "httpRetryDelay",
}
local CONFIGURABLE_BOOLEAN_KEYS = { "allowCache", "allowRemoteFetch" }

function Luanium:GetConfig()
    return shallowCopy(DEFAULTS)
end

function Luanium:Configure(options)
    -- Previously DEFAULTS (maxSourceBytes, allowRemoteFetch, etc.) could
    -- only ever be changed by editing the source: there was no supported
    -- way to, say, turn allowRemoteFetch off, or raise maxRequestsPerSession
    -- for a long-running script. This validates and applies changes, and
    -- invalidates the cached GetCapabilities() snapshot since it embeds
    -- several of these values.
    if not isTable(options) then
        return false, "options must be a table"
    end
    for _, key in ipairs(CONFIGURABLE_NUMERIC_KEYS) do
        local v = options[key]
        if v ~= nil then
            if not isNumber(v) or v < 0 then
                return false, key .. " must be a non-negative number"
            end
            -- Entry/byte limits should be whole numbers
            if (key == "maxCacheEntries" or key == "maxRequestsPerSession"
                or key == "maxSourceBytes" or key == "maxResponseBytes" or key == "maxCacheBytes")
                and v ~= math.floor(v) then
                return false, key .. " must be an integer"
            end
        end
    end
    for _, key in ipairs(CONFIGURABLE_BOOLEAN_KEYS) do
        local v = options[key]
        if v ~= nil and type(v) ~= "boolean" then
            return false, key .. " must be a boolean"
        end
    end
    for _, key in ipairs(CONFIGURABLE_NUMERIC_KEYS) do
        if options[key] ~= nil then DEFAULTS[key] = options[key] end
    end
    for _, key in ipairs(CONFIGURABLE_BOOLEAN_KEYS) do
        if options[key] ~= nil then DEFAULTS[key] = options[key] end
    end
    state.capabilities = nil
    return true
end

function Luanium:ResetSession()
    -- Without this, once maxRequestsPerSession is hit, every future live
    -- request fails for the rest of the script's lifetime with no way to
    -- recover short of reloading the whole module.
    state.requestCount = 0
    return true
end

function Luanium:ClearCache()
    clearCache()
    return true
end

function Luanium:Fetch(url, options, callback)
    if isFunction(options) and callback == nil then
        callback = options
        options = {}
    end
    options = options or {}
    if not DEFAULTS.allowRemoteFetch then
        local res = makeResult({
            success = false,
            stage = "fetch",
            error = { code = "FETCH_DISABLED", message = "Remote fetch is disabled" },
        })
        if isFunction(callback) then
        local okCb, cbErr = pcall(callback, res)
        if not okCb then
            warn("[Luanium] callback error: " .. tostring(cbErr))
        end
    end
        return res
    end
    local httpRes = HTTP:Get(url, options)
    -- Re-tag stage
    httpRes.stage = "fetch"
    if isFunction(callback) then callback(httpRes) end
    return httpRes
end

function Luanium:Parse(config, callback)
    if not isTable(config) then
        local res = makeResult({
            success = false,
            stage = "parse",
            error = { code = "INVALID_CONFIG", message = "config must be a table" },
        })
        if isFunction(callback) then
        local okCb, cbErr = pcall(callback, res)
        if not okCb then
            warn("[Luanium] callback error: " .. tostring(cbErr))
        end
    end
        return res
    end
    local language = config.language
    if not language or language == "auto" then
        local det = stageDetect(config)
        language = det.language
    end
    local res = stageParse(config, language)
    if isFunction(callback) then
        local okCb, cbErr = pcall(callback, res)
        if not okCb then
            warn("[Luanium] callback error: " .. tostring(cbErr))
        end
    end
    return res
end

function Luanium:Transform(config, callback)
    if not isTable(config) then
        local res = makeResult({
            success = false,
            stage = "transform",
            error = { code = "INVALID_CONFIG", message = "config must be a table" },
        })
        if isFunction(callback) then
        local okCb, cbErr = pcall(callback, res)
        if not okCb then
            warn("[Luanium] callback error: " .. tostring(cbErr))
        end
    end
        return res
    end
    local language = config.language
    if not language or language == "auto" then
        local det = stageDetect(config)
        language = det.language
    end
    local parsed = stageParse(config, language)
    local res = stageTransform(config, language, parsed)
    if isFunction(callback) then
        local okCb, cbErr = pcall(callback, res)
        if not okCb then
            warn("[Luanium] callback error: " .. tostring(cbErr))
        end
    end
    return res
end

function Luanium:Validate(config, callback)
    if not isTable(config) then
        local res = makeResult({
            success = false,
            stage = "validate",
            error = { code = "INVALID_CONFIG", message = "config must be a table" },
        })
        if isFunction(callback) then
        local okCb, cbErr = pcall(callback, res)
        if not okCb then
            warn("[Luanium] callback error: " .. tostring(cbErr))
        end
    end
        return res
    end
    local language = config.language
    if not language or language == "auto" then
        local det = stageDetect(config)
        language = det.language
    end

    if language == "html" or language == "css" or language == "json" then
        local parsed = stageParse(config, language)
        local res = makeResult({
            success = parsed.success,
            language = language,
            stage = "validate",
            output = parsed.success and true or false,
            diagnostics = parsed.diagnostics,
            warnings = parsed.warnings,
            error = parsed.error,
            metadata = parsed.metadata,
        })
        if isFunction(callback) then
        local okCb, cbErr = pcall(callback, res)
        if not okCb then
            warn("[Luanium] callback error: " .. tostring(cbErr))
        end
    end
        return res
    elseif language == "javascript" or language == "typescript" or language == "jsx" or language == "tsx" then
        local res = syntaxCheckJsLike(config.source or "", language)
        if isFunction(callback) then
        local okCb, cbErr = pcall(callback, res)
        if not okCb then
            warn("[Luanium] callback error: " .. tostring(cbErr))
        end
    end
        return res
    else
        local res = makeResult({
            success = false,
            language = language,
            stage = "validate",
            error = { code = "VALIDATOR_UNAVAILABLE", message = "No validator for language '" .. tostring(language) .. "'" },
        })
        if isFunction(callback) then
        local okCb, cbErr = pcall(callback, res)
        if not okCb then
            warn("[Luanium] callback error: " .. tostring(cbErr))
        end
    end
        return res
    end
end

function Luanium:Compile(config, callback)
    if not isTable(config) then
        local res = makeResult({
            success = false,
            stage = "compile",
            error = { code = "INVALID_CONFIG", message = "config must be a table with .source string" },
        })
        if isFunction(callback) then
        local okCb, cbErr = pcall(callback, res)
        if not okCb then
            warn("[Luanium] callback error: " .. tostring(cbErr))
        end
    end
        return res
    end
    local res = stageCompile(config)
    if isFunction(callback) then
        local okCb, cbErr = pcall(callback, res)
        if not okCb then
            warn("[Luanium] callback error: " .. tostring(cbErr))
        end
    end
    return res
end

--------------------------------------------------------------------------------
-- Example usage (commented; not executed)
--------------------------------------------------------------------------------
--[[
    local Luanium = loadstring(game:HttpGet("https://raw.githubusercontent.com/OWNER/Luanium/main/luanium.luau"))()

    -- Version
    print(Luanium:GetVersion())

    -- HTTP GET
    Luanium.HTTP:Get("https://example.com", function(res)
        if res.success then
            print("Body length:", #res.output)
        else
            warn(res.error.message)
        end
    end)

    -- Compile HTML to AST
    Luanium:Compile({
        source = "<html><body><h1>Hello</h1></body></html>",
        language = "html",
        target = "ast",
    }, function(result)
        if result.success then
            print("AST root type:", result.output.type)
        else
            warn(result.error.code, result.error.message)
        end
    end)

    -- Register a plugin
    Luanium:RegisterPlugin({
        name = "Example",
        version = "1.0.0",
        languages = { "example" },
        capabilities = { detect = true, parse = true, transform = false, compile = false },
        detect = function(source) return "example" end,
        parse = function(source, config)
            return {
                success = true,
                language = "example",
                stage = "parse",
                output = { type = "example-ast", length = #source },
                diagnostics = {},
                warnings = {},
                error = nil,
                metadata = {},
            }
        end,
    })
]]

--------------------------------------------------------------------------------
-- Return public table
--------------------------------------------------------------------------------

return Luanium
