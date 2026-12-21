-- empwifi: employee guest-wifi RPC backend for GL.iNet firmware 4.x
-- Admin methods (admin_*) require a logged-in admin session (root aclgroup), enforced by
-- the oui dispatcher. Employee methods (emp_*) are registered as no-auth (see postinst)
-- and enforce an employee password + short-lived token inside this module, because the
-- public /wifi page is unauthenticated and anyone on the LAN can reach /rpc.
--
-- WiFi work is delegated to the stock `repeater` RPC module; this module only gates access
-- and passes a whitelisted argument set, so employees can never reach advanced settings.

local rpc = require "oui.rpc"
local uci = require "uci"
local ubus = require "oui.ubus"

local M = {}

local CONFIG = "empwifi"
local AUTOOPEN = "/usr/share/empwifi/autoopen.sh"
local TOKEN_FILE = "/tmp/empwifi.session"
local FAIL_FILE = "/tmp/empwifi.fail"
local TOKEN_TTL = 3600
local MAX_TOKENS = 20          -- cap concurrent employee sessions (bounds /tmp session file)
local FAIL_MAX = 5
local FAIL_WINDOW = 300
local UPGRADE_RPC = "/usr/lib/oui-httpd/rpc/upgrade"   -- GL's own firmware-upgrade RPC module
local FW_FILE = "/tmp/empwifi.fw"        -- last answer of GL's firmware check: "new <time> <version>" | "none <time>"
local FW_NEXT = "/tmp/empwifi.fw-next"   -- earliest time (epoch) the next check may start
local FW_TTL = 86400                     -- an answer is good for a day
local FW_RETRY = 3600                    -- after a failed or unfinished check, wait an hour
local FW_OFFLINE_RETRY = 60              -- offline: try again soon, the router is usually about to connect

local function tohex(s)
    return (s:gsub('.', function(c) return string.format('%02x', c:byte()) end))
end

local function read_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local d = f:read("*a")
    f:close()
    return d
end

local function rand_hex(n)
    -- read EXACTLY n bytes; never f:read("*a") on /dev/urandom (it never EOFs -> OOM).
    -- Fail CLOSED: if the CSPRNG is unavailable, return nil so callers refuse to issue a
    -- token/salt rather than fall back to a time-seeded (predictable) value.
    local f = io.open("/dev/urandom", "rb")
    if not f then return nil end
    local b = f:read(n)
    f:close()
    if not b or #b < n then return nil end
    return tohex(b)
end

-- constant-time string equality (no early-exit byte compare). Token/hash are fixed length,
-- so leaking length via the #a ~= #b check is not sensitive.
local function consttime_eq(a, b)
    if type(a) ~= "string" or type(b) ~= "string" or #a ~= #b then return false end
    local diff = 0
    for i = 1, #a do
        if a:byte(i) ~= b:byte(i) then diff = diff + 1 end
    end
    return diff == 0
end

local function hash_pw(salt, pw)
    -- salted SHA-1 with light key-stretching (no external deps in the nginx Lua env);
    -- raises offline-cracking cost well above a single hash for this shared-gate use.
    local h = ngx.sha1_bin((salt or "") .. ":" .. (pw or ""))
    for _ = 1, 4096 do h = ngx.sha1_bin(h .. (pw or "")) end
    return tohex(h)
end

-- Reject NUL and control characters. This is the maximal input-layer filter we can apply
-- to ssid/key: it blocks the real injection vector (newline/CR breaking out into a new
-- UCI / wpa_supplicant config line). We deliberately do NOT charset-restrict beyond this:
-- legitimate SSIDs contain '&' ("AT&T WiFi"), "'" ("Joe's Coffee"), spaces, '('; legitimate
-- WPA passphrases contain '$ & ! @ #'. A shell-metachar whitelist would break exactly the
-- networks employees need to join. ssid/key are passed to repeater.connect as a Lua TABLE
-- (no shell in this module); shell-safety of those values is GL's repeater module's job,
-- which its own admin UI relies on identically. (Verify on-device: probe SSID `a$(id)b`.)
local function printable(s)
    return type(s) == "string" and s:find("%c") == nil
end

-- CSRF guard for the no-auth employee surface. A cross-origin attacker page can send a
-- "simple" POST (text/plain) to /rpc with no preflight, but CANNOT set a custom header
-- without triggering one. Requiring X-Empwifi on every emp_* call defeats that path; the
-- public /wifi page sets it. (curl callers must add `-H 'X-Empwifi: 1'`.)
local function csrf_ok()
    local h = ngx.req.get_headers()
    return type(h) == "table" and h["x-empwifi"] ~= nil
end

-- best-effort: keep /tmp state files out of "other" reads (paths are constants -> no injection)
local function chmod_600(path)
    os.execute("chmod 600 '" .. path .. "' 2>/dev/null")
end

local function get(opt, default)
    local v = uci.cursor():get(CONFIG, "global", opt)
    if v == nil then return default end
    return v
end

-- Capability probe: camouflage ("disguise") support is chipset-dependent. Detect it from
-- the installed repeater module rather than assuming, so non-supporting devices degrade.
local function camouflage_supported()
    local c = read_file("/usr/lib/oui-httpd/rpc/repeater")
    return c ~= nil and c:find("disguise", 1, true) ~= nil
end

-- Disconnect (drop the current uplink) is the stock repeater module's `disconnect` method,
-- the antonym of the `connect` we already delegate to. Detect it the same way as camouflage
-- so the /wifi page hides the button on any firmware that lacks it, instead of surfacing a
-- control that would error.
local function disconnect_supported()
    local c = read_file("/usr/lib/oui-httpd/rpc/repeater")
    return c ~= nil and c:find("disconnect", 1, true) ~= nil
end

-- SSIDs the router already holds a saved profile (with stored key) for, from the repeater's
-- own UCI `network` sections. Used to (a) flag scan results the page can rejoin without
-- re-prompting for a password, and (b) sort those first. Returns a set keyed by SSID.
local function saved_ssids()
    local set = {}
    uci.cursor():foreach("repeater", "network", function(s)
        if s.ssid and s.ssid ~= "" then set[s.ssid] = true end
    end)
    return set
end

-- The network the repeater is connected to, or nil when it is not connected. repeater.get_status
-- has the SSID at the top level on older firmware; 4.10.x (seen on a GL-E5800, 4.10.4) has it
-- only under config.ssid.
-- Why GL's repeater last failed to connect: the values it sets (repeater daemon on 4.10.4,
-- reset at the start of every connect attempt). Anything else is not passed on.
local FAIL_TYPES = { key = true, ["not-found"] = true, timeout = true, ["no-ip"] = true }

local function connected_ssid(st)
    if type(st) ~= "table" or not (st.state == 2 or st.state_s == "connected") then return nil end
    if st.ssid ~= nil then return st.ssid end
    return type(st.config) == "table" and st.config.ssid or nil
end

-- An auto-generated password is written as PLAINTEXT by postinst (the shell has no
-- ngx.sha1_bin to hash with). On the first RPC touch, hash it into emp_password/pw_salt so
-- login verifies normally. The plaintext is kept in emp_password_plain solely so the
-- admin-gated page can display it to hand out; no emp_* (no-auth) method ever returns it.
local function ensure_materialized()
    local plain = get("emp_password_plain", "")
    if plain ~= "" and get("emp_password", "") == "" then
        local salt = rand_hex(8)
        if not salt then return end
        local c = uci.cursor()
        c:set(CONFIG, "global", "pw_salt", salt)
        c:set(CONFIG, "global", "emp_password", hash_pw(salt, plain))
        c:commit(CONFIG)
    end
end

-- token handling -------------------------------------------------------------

-- The session file holds one "token expiry" line per active employee, so concurrent staff
-- do not evict each other. Reads prune expired lines; writes cap to MAX_TOKENS.
local function live_tokens()
    local now = os.time()
    local out = {}
    local data = read_file(TOKEN_FILE)
    if data then
        for tok, exp in data:gmatch("(%S+)%s+(%d+)") do
            if now <= (tonumber(exp) or 0) then out[#out + 1] = { tok = tok, exp = tonumber(exp) } end
        end
    end
    return out
end

local function write_tokens(list)
    local f = io.open(TOKEN_FILE, "w")
    if not f then return false end
    local first = math.max(1, #list - MAX_TOKENS + 1)
    for i = first, #list do
        f:write(list[i].tok .. " " .. tostring(list[i].exp) .. "\n")
    end
    f:close()
    chmod_600(TOKEN_FILE)
    return true
end

local function new_token()
    local tok = rand_hex(16)
    if not tok then return nil end          -- CSPRNG unavailable -> refuse to issue a token
    local list = live_tokens()
    list[#list + 1] = { tok = tok, exp = os.time() + TOKEN_TTL }
    if not write_tokens(list) then return nil end
    return tok
end

local function token_valid(tok)
    if get("no_password", "0") == "1" then return true end
    if type(tok) ~= "string" or #tok < 8 then return false end
    for _, e in ipairs(live_tokens()) do
        if consttime_eq(e.tok, tok) then return true end
    end
    return false
end

-- simple lockout on repeated bad employee logins
local function fail_state()
    local line = read_file(FAIL_FILE)
    if not line then return 0, 0 end
    local cnt, ts = line:match("^(%d+)%s+(%d+)")
    return tonumber(cnt) or 0, tonumber(ts) or 0
end

local function fail_ok()
    local cnt, ts = fail_state()
    if os.time() - ts > FAIL_WINDOW then return true end
    return cnt < FAIL_MAX
end

local function fail_record()
    local cnt, ts = fail_state()
    if os.time() - ts > FAIL_WINDOW then cnt, ts = 0, os.time() end
    local f = io.open(FAIL_FILE, "w")
    if f then f:write((cnt + 1) .. " " .. ts); f:close(); chmod_600(FAIL_FILE) end
end

local function authed(args)
    return csrf_ok() and token_valid(args and args.token)
end

-- firmware update notice -------------------------------------------------------
--
-- When GL has a firmware update for this router, the employee page shows one line asking staff
-- to tell whoever manages it. Nothing here installs anything. The answer comes from GL's own
-- `upgrade.check_firmware_online`, the call its admin UI makes after login (read from the 4.3.19
-- and 4.3.31 MT1300 images): it fetches GL's firmware list, compares versions, and changes no
-- settings; it only rewrites its own /tmp cache files. It makes a few HTTPS requests with 3 s
-- timeouts, so it runs in a background timer and the page reads the cached answer: an answer is
-- kept for a day, a failed check is retried after an hour, and an offline router is probed again
-- after a minute. GL fetches with TLS certificate checks off (ssl_verify = false), so the answer
-- is untrusted: only a version of digits and dots is kept, and the page shows its own fixed
-- text, never GL's release notes.

local function fw_check_supported()
    local c = read_file(UPGRADE_RPC)
    return c ~= nil and c:find("check_firmware_online", 1, true) ~= nil
end

local function write_file(path, data)
    local f = io.open(path, "w")
    if not f then
        ngx.log(ngx.ERR, "empwifi: cannot write ", path)
        return false
    end
    f:write(data)
    f:close()
    return true
end

local function fw_set_next(at)
    write_file(FW_NEXT, tostring(at))
end

-- Runs in an ngx timer (cosockets allowed, no request). The cosocket calls are NOT under pcall:
-- see the LuaJIT note in emp_health.
local function fw_check(premature)
    if premature then return end
    -- Offline, GL's check returns the same shape as "no update", so tell the two apart first with
    -- GL's own connectivity probe (a TCP connect to its track IPs, 1 s each), which its check uses.
    local loaded, utils = pcall(require, "oui.utils")
    if loaded and type(utils) == "table" and type(utils.get_net_status) == "function"
        and not utils.get_net_status() then
        fw_set_next(os.time() + FW_OFFLINE_RETRY)
        return
    end
    local res = rpc.call("upgrade", "check_firmware_online", {})
    if type(res) ~= "table" or res.err_code ~= nil then
        -- GL's server unreachable, a venue page instead of the list, or another error: keep the
        -- last answer and try again in an hour
        ngx.log(ngx.WARN, "empwifi: firmware check failed: ",
            type(res) == "table" and tostring(res.err_msg) or tostring(res))
        fw_set_next(os.time() + FW_RETRY)
        return
    end
    local v = res.version_new
    local line
    if v == nil or v == false or v == "" then
        line = "none " .. os.time()
    elseif type(v) ~= "string" or #v > 20 or not v:match("^%d+%.%d+[%.%d]*$") then
        ngx.log(ngx.WARN, "empwifi: firmware check returned an unexpected version")
        fw_set_next(os.time() + FW_RETRY)
        return
    elseif res.prompt == false then
        -- the admin pressed Ignore on GL's own update prompt: stay quiet too
        line = "none " .. os.time()
    else
        line = "new " .. os.time() .. " " .. v
    end
    write_file(FW_FILE, line)
end

-- The new firmware version the page should mention, or nil. Starts a background check when there
-- is no answer yet or it is a day old, unless one started recently. While the uplink shows a venue
-- sign-in page, GL would only fetch that page instead of its list, so no check starts then.
local function fw_update(portal)
    if get("fw_notice", "1") == "0" then return nil end
    local now = os.time()
    local st, ts, ver = (read_file(FW_FILE) or ""):match("^(%l+) (%d+) ?(%S*)")
    local age = st and now - tonumber(ts)
    if not (age and age >= 0 and age < FW_TTL) and not portal then
        local nxt = tonumber(read_file(FW_NEXT) or "") or 0
        -- a next time further ahead than any we set means the clock went back: ignore it
        if now >= nxt or nxt > now + FW_TTL then
            if not fw_check_supported() then
                fw_set_next(now + FW_TTL)             -- not on this firmware: look again tomorrow
            else
                fw_set_next(now + FW_RETRY)           -- also holds off other workers meanwhile
                local ok, err = ngx.timer.at(0, fw_check)
                if not ok then ngx.log(ngx.ERR, "empwifi: cannot start the firmware check: ", tostring(err)) end
            end
        end
    end
    if st == "new" and ver ~= "" then return ver end
    return nil
end

-- admin methods (admin session required by dispatcher) -----------------------

function M.admin_get_config()
    ensure_materialized()
    return {
        no_password = get("no_password", "0") == "1",
        has_password = get("emp_password", "") ~= "",
        -- non-empty only while an auto-generated password is in effect (cleared once the
        -- admin sets their own); admin-gated method, so safe to return for display.
        generated_password = get("emp_password_plain", ""),
        camouflage_default = get("camouflage_default", "1") == "1",
        camouflage_supported = camouflage_supported(),
        banner_text = get("banner_text", ""),
        banner_scope = get("banner_scope", "both"),
        auto_open = get("auto_open", "1") ~= "0",
        fw_notice = get("fw_notice", "1") ~= "0",
        fw_notice_supported = fw_check_supported()
    }
end

function M.admin_set_config(args)
    args = args or {}
    local c = uci.cursor()
    local auto_open_was = get("auto_open", "1") ~= "0"

    if not c:get(CONFIG, "global") then
        c:set(CONFIG, "global", "empwifi")
    end

    if type(args.no_password) == "boolean" then
        c:set(CONFIG, "global", "no_password", args.no_password and "1" or "0")
    end

    if type(args.camouflage_default) == "boolean" then
        c:set(CONFIG, "global", "camouflage_default", args.camouflage_default and "1" or "0")
    end

    if args.clear_password == true then
        c:set(CONFIG, "global", "emp_password", "")
        c:set(CONFIG, "global", "pw_salt", "")
        c:set(CONFIG, "global", "emp_password_plain", "")
    elseif type(args.emp_password) == "string" and #args.emp_password > 0 then
        if #args.emp_password < 8 then
            return rpc.ERROR_CODE_INVALID_PARAMS, "password_too_short"
        end
        if #args.emp_password > 128 then
            return rpc.ERROR_CODE_INVALID_PARAMS, "password_too_long"
        end
        local salt = rand_hex(8)
        if not salt then
            return rpc.ERROR_CODE_INTERNAL_ERROR, "rng_unavailable"
        end
        c:set(CONFIG, "global", "pw_salt", salt)
        c:set(CONFIG, "global", "emp_password", hash_pw(salt, args.emp_password))
        -- admin chose their own password -> stop displaying the auto-generated one
        c:set(CONFIG, "global", "emp_password_plain", "")
    end

    -- Admin-authored banner for the public /wifi page. Stored raw and rendered as
    -- textContent on that page (never innerHTML), so no HTML/script can execute; the
    -- printable() control-char filter additionally keeps it single-line. Length-capped.
    if type(args.banner_text) == "string" then
        if #args.banner_text > 280 then
            return rpc.ERROR_CODE_INVALID_PARAMS, "banner_too_long"
        end
        if args.banner_text ~= "" and not printable(args.banner_text) then
            return rpc.ERROR_CODE_INVALID_PARAMS, "banner_invalid"
        end
        c:set(CONFIG, "global", "banner_text", args.banner_text)
    end
    if type(args.banner_scope) == "string" then
        local sc = args.banner_scope
        if sc ~= "off" and sc ~= "unauth" and sc ~= "authed" and sc ~= "both" then
            return rpc.ERROR_CODE_INVALID_PARAMS, "banner_scope_invalid"
        end
        c:set(CONFIG, "global", "banner_scope", sc)
    end

    if type(args.auto_open) == "boolean" then
        c:set(CONFIG, "global", "auto_open", args.auto_open and "1" or "0")
    end

    if type(args.fw_notice) == "boolean" then
        c:set(CONFIG, "global", "fw_notice", args.fw_notice and "1" or "0")
    end

    c:commit(CONFIG)

    -- Apply an auto-open change now instead of at the next interface event. The setting is
    -- saved either way; report it if the DNS override could not be brought in line with it.
    if type(args.auto_open) == "boolean" and args.auto_open ~= auto_open_was then
        local rc = os.execute("sh " .. AUTOOPEN .. " reconcile >/dev/null 2>&1")
        if rc ~= 0 and rc ~= true then
            return rpc.ERROR_CODE_INTERNAL_ERROR, "auto_open_failed"
        end
    end
    return M.admin_get_config()
end

-- employee methods (no-auth at oui layer; gated here) ------------------------

function M.emp_login(args)
    if not csrf_ok() then return rpc.ERROR_CODE_ACCESS, "unauthorized" end
    args = args or {}
    ensure_materialized()   -- make an auto-generated password usable before first admin visit

    if get("no_password", "0") == "1" then
        local tok = new_token()
        if not tok then return rpc.ERROR_CODE_INTERNAL_ERROR, "token_failed" end
        return { token = tok, no_password = true }
    end

    if not fail_ok() then
        return rpc.ERROR_CODE_ACCESS, "locked_out"
    end

    local stored = get("emp_password", "")
    if stored == "" then
        return rpc.ERROR_CODE_ACCESS, "not_configured"
    end

    local salt = get("pw_salt", "")
    if type(args.password) ~= "string" or not consttime_eq(hash_pw(salt, args.password), stored) then
        -- Deliberately do NOT reset the failure counter on an interleaved success: a legit
        -- login must not wipe an attacker's in-progress brute-force budget. The window decay
        -- in fail_record() is the only thing that clears it.
        fail_record()
        return rpc.ERROR_CODE_ACCESS, "bad_password"
    end

    local tok = new_token()
    if not tok then return rpc.ERROR_CODE_INTERNAL_ERROR, "token_failed" end
    return { token = tok }
end

function M.emp_scan(args)
    if not authed(args) then return rpc.ERROR_CODE_ACCESS, "unauthorized" end

    local res = rpc.call("repeater", "scan", {})
    if type(res) ~= "table" then return rpc.ERROR_CODE_INTERNAL_ERROR, "scan_failed" end

    -- repeater.scan -> { res = { {ssid, bssid, band, channel, signal,
    --   encryption = {enabled, description}}, ... } }. Expose only what the page needs.
    local src = res.res or res.results or res.list or {}
    local saved = saved_ssids()
    local out = {}
    if type(src) == "table" then
        for _, ap in ipairs(src) do
            if type(ap) == "table" and ap.ssid and ap.ssid ~= "" then
                local enc = ap.encryption
                local secured = type(enc) == "table" and enc.enabled == true or false
                out[#out + 1] = {
                    ssid = ap.ssid,
                    bssid = ap.bssid,
                    band = ap.band,
                    signal = ap.signal,
                    secured = secured,
                    saved = saved[ap.ssid] == true,
                    encryption = type(enc) == "table" and enc.description or ""
                }
            end
        end
    end
    return { list = out }
end

function M.emp_join(args)
    if not authed(args) then return rpc.ERROR_CODE_ACCESS, "unauthorized" end
    args = args or {}

    if type(args.ssid) ~= "string" or #args.ssid == 0 or #args.ssid > 32 or not printable(args.ssid) then
        return rpc.ERROR_CODE_INVALID_PARAMS, "invalid_ssid"
    end

    local key = args.key
    if key ~= nil and type(key) ~= "string" then
        return rpc.ERROR_CODE_INVALID_PARAMS, "invalid_key"
    end
    if type(key) == "string" and (#key > 64 or (#key > 0 and not printable(key))) then
        return rpc.ERROR_CODE_INVALID_PARAMS, "invalid_key"
    end

    -- whitelist: only ssid/key/manual/disguise reach the repeater. No advanced fields, ever.
    local connect_args = { ssid = args.ssid }
    if type(key) == "string" and #key > 0 then
        connect_args.key = key
    end
    -- A name typed in by hand (hidden network). `manual` makes GL's repeater probe for the SSID
    -- instead of expecting it in the scan results (4.10.4 sets its scan_ssid from it).
    if args.hidden == true then
        connect_args.manual = true
    end
    -- A boolean, not 1: 4.10.x checks it with validator.base(v, 'boolean') and rejects the
    -- whole join otherwise ("invalid disguise"); older firmware only tests it for truth.
    if camouflage_supported() and get("camouflage_default", "1") == "1" then
        connect_args.disguise = true
    end

    local res = rpc.call("repeater", "connect", connect_args)
    if type(res) == "number" then return res, "connect_failed" end
    return { ok = true }
end

function M.emp_status(args)
    if not authed(args) then return rpc.ERROR_CODE_ACCESS, "unauthorized" end

    local res = rpc.call("repeater", "get_status", {})
    if type(res) ~= "table" then return {} end

    -- repeater.get_status: state==2/state_s=="connected" when up; `connected` is an uptime
    -- string; ip is under ipv4.ip. Normalise to a clean boolean for the page. The status also
    -- carries the uplink's key (config.key), so only these fields are ever passed on.
    local up = res.state == 2 or res.state_s == "connected"
    return {
        connected = up or false,
        state = res.state_s or res.state,
        ssid = connected_ssid(res),
        uptime = res.connected,
        signal = res.signal,
        ip = type(res.ipv4) == "table" and res.ipv4.ip or res.ip,
        -- the joined network wants a web sign-in (hotel/venue portal). Reported by 4.10.4;
        -- firmware that does not report it leaves this nil and the page shows nothing.
        portal = up and res.portal == true or nil,
        -- why the last join failed (wrong key, not found, no address, timeout), if reported
        fail = FAIL_TYPES[res.fail_type] and res.fail_type or nil,
        -- lets the page show a Disconnect button only where the repeater supports it
        can_disconnect = disconnect_supported(),
        -- GL has a firmware update for this router (its version; the page shows fixed text)
        fw_update = fw_update(up and res.portal == true)
    }
end

function M.emp_disconnect(args)
    if not authed(args) then return rpc.ERROR_CODE_ACCESS, "unauthorized" end
    if not disconnect_supported() then
        return rpc.ERROR_CODE_INVALID_PARAMS, "unsupported"
    end
    -- Drop the current uplink. Nothing employee-supplied reaches the repeater here, so there
    -- is no injection surface; access is gated by the same token/CSRF check as every emp_*.
    local res = rpc.call("repeater", "disconnect", {})
    if type(res) == "number" then return res, "disconnect_failed" end
    return { ok = true }
end

-- Persist the just-connected network as a saved profile, so the page shows it as "Saved" and
-- can rejoin it later without re-entering the password. The stock repeater exposes no public
-- "add network" method (saving is buried inside its compiled `connect`), so we write the
-- profile ourselves, matching the schema of its own `network` sections.
--
-- Two guarantees, both important:
--  * Save ONLY on a real success. The page calls this after emp_status polls to connected,
--    and we independently re-check repeater.get_status here -- writing nothing unless the
--    router actually reports connected to this exact SSID. A wrong-password attempt never
--    reaches "connected", so it is never saved. (The check also means an authed caller can
--    only ever persist the one network it is genuinely on -- no saved-list spam.)
--  * Do NOT disturb the live link. This is purely ADDITIVE: it adds one section and never
--    touches existing sections, the `selected` flag, `macaddr`, or global repeater settings,
--    and triggers no reload -- so GL's auto-switcher/MAC-clone state is left exactly as is.
function M.emp_remember(args)
    if not authed(args) then return rpc.ERROR_CODE_ACCESS, "unauthorized" end
    args = args or {}
    if type(args.ssid) ~= "string" or #args.ssid == 0 or #args.ssid > 32 or not printable(args.ssid) then
        return rpc.ERROR_CODE_INVALID_PARAMS, "invalid_ssid"
    end
    local key = args.key
    if key ~= nil and (type(key) ~= "string" or #key > 64 or (#key > 0 and not printable(key))) then
        return rpc.ERROR_CODE_INVALID_PARAMS, "invalid_key"
    end

    -- Remember only what we are genuinely connected to right now.
    if connected_ssid(rpc.call("repeater", "get_status", {})) ~= args.ssid then
        return { saved = false }
    end

    local c = uci.cursor()
    local existing = nil
    c:foreach("repeater", "network", function(s)
        if s.ssid == args.ssid then existing = s[".name"]; return false end
    end)

    if existing then
        -- already saved: only refresh the key if the caller supplied a (possibly new) one
        if type(key) == "string" and #key > 0 then
            c:set("repeater", existing, "key", key)
            c:commit("repeater")
        end
        return { saved = true }
    end

    local sid = c:add("repeater", "network")
    if not sid then return rpc.ERROR_CODE_INTERNAL_ERROR, "save_failed" end
    c:set("repeater", sid, "ssid", args.ssid)
    if type(key) == "string" and #key > 0 then c:set("repeater", sid, "key", key) end
    c:set("repeater", sid, "proto", "dhcp")
    c:set("repeater", sid, "network", "wwan")
    c:set("repeater", sid, "auto_portal", "0")
    c:set("repeater", sid, "hostname", "*")
    -- mirror the connect-time camouflage choice so a later rejoin keeps the same behaviour
    local disguise = (camouflage_supported() and get("camouflage_default", "1") == "1") and "1" or "0"
    c:set("repeater", sid, "disguise", disguise)
    c:commit("repeater")
    return { saved = true }
end

-- One thermal zone's reading in degC, or nil when unreadable or implausible: a sensor that is
-- off reports a placeholder (the GL-E5800's radio zones read -273000, i.e. absolute zero).
local function zone_temp(z)
    local raw = read_file("/sys/class/thermal/thermal_zone" .. z .. "/temp")
    local n = raw and tonumber(raw:match("%-?%d+"))
    if not n then return nil end
    if n >= 1000 or n <= -1000 then n = n / 1000 end                -- millidegrees -> degrees
    if n < 1 or n > 150 then return nil end
    return n
end

-- CPU temperature from thermal-zone sysfs: the hottest zone whose type names "cpu" (the
-- GL-E5800 has 39 zones; its CPU ones, cpuss-0..3, are zones 15-18), else the first other
-- zone with a plausible reading. Returns an integer degC, or nil if there is none.
local function cpu_temp()
    local cpu, other = {}, {}
    for z = 0, 255 do
        local ty = read_file("/sys/class/thermal/thermal_zone" .. z .. "/type")
        if not ty then break end
        if ty:lower():find("cpu", 1, true) then cpu[#cpu + 1] = z else other[#other + 1] = z end
    end
    local best
    for _, z in ipairs(cpu) do
        local n = zone_temp(z)
        if n and (best == nil or n > best) then best = n end
    end
    if best == nil then
        for _, z in ipairs(other) do
            best = zone_temp(z)
            if best then break end
        end
    end
    return best and math.floor(best + 0.5) or nil
end

-- No-auth device status + banner for the public /wifi page. CPU temp is a direct sysfs read;
-- battery comes from the MCU object directly (light, and the PSK-bearing system.get_status
-- blob is never touched). "mcu" is the GL battery MCU (e.g. gl-puli-mcu on the XE3000); if it
-- is absent or named differently on another battery model, fall back to the portable
-- system.get_status aggregate so the widget still works fleet-wide. Devices with no battery
-- (no mcu object, no system.mcu, e.g. GL-MT1300 Beryl) yield has_battery=false and the page
-- hides the battery widget. No token required (status/banner readable pre-login); CSRF header
-- still enforced for consistency with the rest of the emp_* surface.
function M.emp_health(args)
    if not csrf_ok() then return rpc.ERROR_CODE_ACCESS, "unauthorized" end
    args = args or {}
    local out = {}

    -- Each sensor group is gathered under pcall: a failed read (unreadable sysfs, MCU
    -- unreachable, malformed ubus reply, missing /proc) omits just that field instead of
    -- failing the whole call. The page null-checks every field, so it degrades to showing
    -- only what this device actually provides (or hides the widget if nothing is available).
    pcall(function()
        local ct = cpu_temp()
        if ct then out.cpu_temp = ct end
    end)

    -- Battery/MCU: called DIRECTLY, never under pcall. oui.ubus.call and rpc.call use
    -- OpenResty cosockets that yield, and this LuaJIT build raises "attempt to yield across
    -- C-call boundary" if that yield happens inside pcall -- which silently killed the read
    -- when it was wrapped for "graceful degradation". Soft failures return nil and are handled
    -- by the type checks below (a device with no MCU -> no battery, widget hides it), so the
    -- direct calls degrade gracefully without pcall. Direct MCU object first (light); fall back
    -- to the portable system.get_status aggregate only if it yields nothing.
    local m = ubus.call("mcu", "status", {})
    if not (type(m) == "table" and type(m.charge_percent) == "number") then
        local s = rpc.call("system", "get_status", {})
        m = (type(s) == "table" and type(s.system) == "table") and s.system.mcu or nil
    end
    if type(m) == "table" and type(m.charge_percent) == "number" then
        out.has_battery = true
        out.battery = m.charge_percent
        out.charging = (m.charging_status or 0) ~= 0
        if type(m.temperature) == "number" then out.mcu_temp = m.temperature end
    end

    -- 1-minute CPU load + core count (direct /proc reads) so the page can render load as a
    -- percentage of capacity (load / cores * 100).
    pcall(function()
        local la = read_file("/proc/loadavg")
        local one = la and la:match("^%s*([%d%.]+)")
        if one then out.load = tonumber(one) end
        local cores = 0
        for line in (read_file("/proc/cpuinfo") or ""):gmatch("[^\n]+") do
            if line:match("^processor%s*:") then cores = cores + 1 end
        end
        if cores > 0 then out.cores = cores end
    end)

    -- Banner shown per admin scope (off|unauth|authed|both). "authed" == the caller holds a
    -- valid employee token (token_valid is also true in no-password mode: no gate to be
    -- behind). Gated here so a scope=authed banner never reaches an unauthenticated caller.
    local text = get("banner_text", "")
    local scope = get("banner_scope", "both")
    if text ~= "" and scope ~= "off" then
        local is_authed = token_valid(args.token)
        if scope == "both"
            or (scope == "unauth" and not is_authed)
            or (scope == "authed" and is_authed) then
            out.banner = text
        end
    end

    return out
end

function M.emp_list(args)
    if not authed(args) then return rpc.ERROR_CODE_ACCESS, "unauthorized" end

    local out = {}
    uci.cursor():foreach("repeater", "network", function(s)
        if s.ssid then out[#out + 1] = { ssid = s.ssid } end
    end)
    return { list = out }
end

return M
