-- Employee WiFi auto-open: answers the OS connectivity checks that nginx routes here (see
-- /etc/nginx/gl-conf.d/empwifi.conf). dnsmasq points those hostnames at this router only while
-- the router has no uplink (autoopen.sh). The answer is then a redirect to the employee page,
-- which makes the device show "Sign in to network".
--
-- With the hosts file gone, the client is still using an answer from before the uplink came
-- back (dnsmasq hands it out with TTL 0, but a client can hold it briefly). Then reply exactly
-- as the real service does (bodies copied from the live endpoints), so the device marks the
-- network online instead of captive.

local ACTIVE = "/tmp/hosts/empwifi"

local REPLIES = {
    ["/hotspot-detect.html"] = { "text/html", "<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>\n" },
    ["/connecttest.txt"] = { "text/plain", "Microsoft Connect Test" },
    ["/ncsi.txt"] = { "text/plain", "Microsoft NCSI" },
    ["/success.txt"] = { "text/plain", "success\n" },
    ["/canonical.html"] = { "text/html", '<meta http-equiv="refresh" content="0;url=https://support.mozilla.org/kb/captive-portal"/>' }
}

ngx.header["Cache-Control"] = "no-store"

local f = io.open(ACTIVE, "r")
if f then
    f:close()
    -- the address the client reached us on, i.e. this router on the client's network
    local addr = ngx.var.server_addr or ""
    if addr:find(":", 1, true) then addr = "[" .. addr .. "]" end
    return ngx.redirect("http://" .. addr .. "/wifi/", ngx.HTTP_MOVED_TEMPORARILY)
end

local reply = REPLIES[(ngx.var.request_uri or ""):match("^[^?]*")]
if reply then
    ngx.status = ngx.HTTP_OK
    ngx.header["Content-Type"] = reply[1]
    ngx.print(reply[2])
    return ngx.exit(ngx.OK)
end
-- generate_204 (Android, ChromeOS) and anything else on these hosts
return ngx.exit(ngx.HTTP_NO_CONTENT)
