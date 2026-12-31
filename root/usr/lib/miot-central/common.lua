local nixio = require('nixio')
local fs = require('nixio.fs')
local json = require('luci.jsonc')
local uci = require('uci')
local app = {
    config = '/host/data/wiro/config/miot-central.json',
    status = '/tmp/miot-central.status'
}

-- Read a small configuration, status or sysfs file.
function app.read(path)
    local file = io.open(path, 'r')
    if not file then return nil end
    local data = file:read('*a')
    file:close()
    return data
end

-- Publish a complete JSON snapshot by renaming it on the same filesystem.
function app.write(path, data)
    local temp = path .. '.new'
    local file = assert(io.open(temp, 'w'))
    local ok = file:write(json.stringify(data), '\n')
    if not file:close() or not ok then
        os.remove(temp)
        error('写入失败，请检查可用空间')
    end
    assert(os.rename(temp, path))
end

-- Only allow kernel interface names that are also safe as iptables arguments.
function app.valid(name)
    return type(name) == 'string' and #name <= 15 and name:match('^[%w_][%w_.-]*$') ~= nil
end

-- Resolve both device-based OpenWrt LANs and older Xiaomi configurations listing bridge ports.
local function sourceBridge(devices)
    if not fs.access('/tmp/miot-central-uci') then fs.mkdir('/tmp/miot-central-uci', '700') end
    local host = uci.cursor('/host/etc/config', '/tmp/miot-central-uci')
    local lan = host:get_all('network', 'lan') or {}
    if app.valid(lan.device) then return lan.device end
    if devices[lan.ifname] then return lan.ifname end
    local address = type(lan.ipaddr) == 'table' and lan.ipaddr[1] or lan.ipaddr
    if type(address) == 'string' then
        local ip = address:match('^[^/]+')
        for name, device in pairs(devices) do
            if device.ip and device.ip == ip then return name end
        end
    end
    return 'br-lan'
end

-- Enumerate actual Linux bridges, including bridges awaiting DHCP or link setup.
function app.bridges()
    local devices = {}
    for name in fs.dir('/sys/class/net') do
        local path = '/sys/class/net/' .. name
        if app.valid(name) and fs.access(path .. '/bridge') then
            devices[name] = { name = name, index = tonumber(app.read(path .. '/ifindex')) }
        end
    end
    for _, addr in ipairs(nixio.getifaddrs()) do
        local device = devices[addr.name]
        if device and not device.ip and addr.family == 'inet' and addr.prefix and addr.prefix > 0 then
            device.ip, device.prefix = addr.addr, addr.prefix
        end
    end
    return devices, sourceBridge(devices)
end

-- Validate persisted names independently of currently available interfaces.
function app.validate(config)
    assert(type(config) == 'table' and type(config.enabled) == 'boolean'
        and type(config.bridges) == 'table', '配置格式错误')
    local seen = {}
    for key, name in pairs(config.bridges) do
        assert(type(key) == 'number' and key >= 1 and key <= #config.bridges
            and app.valid(name) and not seen[name], '网桥选择无效')
        seen[name] = true
    end
    assert(not config.enabled or #config.bridges > 0, '请至少选择一个目标网桥')
    return config
end

-- Leave new installations inactive until the administrator explicitly applies them.
function app.settings()
    local data = app.read(app.config)
    if not data then return { enabled = false, bridges = {} } end
    return app.validate(json.parse(data))
end

return app
