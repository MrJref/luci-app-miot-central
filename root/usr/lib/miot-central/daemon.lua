local base = '/usr/lib/miot-central/'
local app = dofile(base .. 'common.lua')
local mdns = dofile(base .. 'mdns.lua')
local nixio = require('nixio')
local firewall = base .. 'firewall '
local config = app.settings()

-- Check boot eligibility without touching the active network or firewall.
if arg[1] == 'enabled' then
    os.exit(config.enabled and not app.read(app.reboot) and not app.legacy() and 0 or 1)
end

local fds, cached, lan, installed = {}, nil, nil, nil
local nextQuery, nextCheck = 0, 0

-- Return a numeric subnet identifier for checking the source of inbound datagrams.
local function subnet(ip, prefix)
    local value = 0
    for octet in ip:gmatch('%d+') do value = value * 256 + tonumber(octet) end
    return math.floor(value / 2 ^ (32 - prefix))
end

-- Include ifindex so a removed and recreated bridge gets a fresh multicast membership.
local function identity(device)
    return device.index .. ':' .. device.ip .. '/' .. device.prefix
end

-- Keep only live sockets and retry failed joins without disrupting other bridges.
local function listeners(devices, state)
    local active = {}
    for i = #fds, 1, -1 do
        local old = fds[i]
        local device = devices[old.name]
        if not device or not device.ip or old.key ~= identity(device) then
            old.fd:close()
            table.remove(fds, i)
        else
            active[old.name] = true
        end
    end
    local rules = {}
    for _, name in ipairs(config.bridges) do
        local device = devices[name]
        local status = 'waiting'
        if device and device.ip then
            if not active[name] then
                local sock = mdns.listen(name, device.ip)
                if sock then
                    fds[#fds + 1] = {
                        fd = sock, events = nixio.poll_flags('in'), name = name, key = identity(device),
                        network = subnet(device.ip, device.prefix), prefix = device.prefix
                    }
                    active[name] = true
                end
            end
            if active[name] then
                status = 'listening'
                rules[#rules + 1] = name .. ' ' .. device.ip .. '/' .. device.prefix
            else
                status = 'failed'
            end
        end
        state[name] = status
    end
    return table.concat(rules, ' ')
end

-- Install only the exceptions needed by working listeners and repair a host firewall reload.
local function reconcile(now)
    local devices, sourceName = app.bridges()
    local source = devices[sourceName]
    -- A formerly selected target can become the LAN after a network change.
    devices[sourceName] = nil
    local state = {}
    local address = source and source.ip or nil
    if address ~= lan then
        lan, cached, nextQuery = address, nil, 0
    end
    if lan and now >= nextQuery then
        cached = mdns.discover(lan)
        nextQuery = now + (cached and 30 or 5)
    end
    local rules = listeners(devices, state)
    local desired = 'clear'
    if cached and #rules > 0 then desired = 'apply ' .. lan .. ' ' .. rules end
    if installed ~= desired or (desired ~= 'clear' and now >= nextCheck
            and os.execute(firewall .. 'check >/dev/null 2>&1') ~= 0) then
        installed = os.execute(firewall .. desired) == 0 and desired or nil
    end
    if now >= nextCheck then nextCheck = now + 10 end
    app.write(app.status, {
        updated = now, lan = lan, central = cached ~= nil, firewall = installed ~= nil, devices = state
    })
end

-- Only process queries from the directly connected network of each selected bridge.
local function receive()
    if #fds == 0 then
        nixio.nanosleep(1)
        return
    end
    if (nixio.poll(fds, 1000) or 0) <= 0 then return end
    for _, entry in ipairs(fds) do
        if entry.revents and entry.revents % 2 == 1 then
            local packet, peer, port = entry.fd:recvfrom(4096)
            if packet and cached and installed and peer and port and port > 0
                    and subnet(peer, entry.prefix) == entry.network then
                pcall(mdns.reply, entry.fd, packet, peer, port, cached)
            end
        end
    end
end

-- Use uptime so clock synchronization cannot delay address reconciliation.
local nextScan = 0
while true do
    local now = nixio.sysinfo().uptime
    if now >= nextScan then
        reconcile(now)
        nextScan = now + 5
    end
    receive()
end
