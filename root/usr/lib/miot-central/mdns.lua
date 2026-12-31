local nixio = require('nixio')
local mdns = {}
local multicast, port = '224.0.0.251', 5353
local classIn, typeA, typePtr, typeTxt, typeSrv, typeAny = 1, 1, 12, 16, 33, 255

-- Encode an uncompressed DNS name from its individual labels.
local function nameOf(...)
    local labels = {...}
    for index, label in ipairs(labels) do
        labels[index] = string.char(#label) .. label
    end
    return table.concat(labels) .. '\0'
end

-- Encode or read an unsigned 16-bit DNS field.
local function word(value)
    return string.char(math.floor(value / 256), value % 256)
end

-- Read two network-order bytes and reject truncated fields.
local function getWord(packet, offset)
    local high, low = packet:byte(offset, offset + 1)
    assert(low, 'truncated DNS field')
    return high * 256 + low
end

-- Expand DNS compression pointers and return the next field in the packet.
local function readName(packet, offset)
    local pieces, after, total = {}, nil, 0
    for _ = 1, 128 do
        local size = assert(packet:byte(offset), 'truncated DNS name')
        if size == 0 then
            return table.concat(pieces) .. '\0', after or offset + 1
        end
        if size >= 192 then
            local target = getWord(packet, offset) - 49152 + 1
            assert(target < offset, 'invalid DNS compression pointer')
            after = after or offset + 2
            offset = target
        else
            total = total + size + 1
            assert(size <= 63 and total < 255 and offset + size <= #packet, 'invalid DNS label')
            pieces[#pieces + 1] = packet:sub(offset, offset + size)
            offset = offset + size + 1
        end
    end
    error('DNS name exceeds the label limit')
end

-- Read the question section and the offset of the first resource record.
local function readQuestions(packet)
    local offset, questions = 13, {}
    local count = getWord(packet, 5)
    assert(count <= 20, 'too many DNS questions')
    for index = 1, count do
        local name
        name, offset = readName(packet, offset)
        questions[index] = { name = name:lower(), kind = getWord(packet, offset), class = getWord(packet, offset + 2) }
        offset = offset + 4
    end
    return questions, offset
end

-- Decode the native answer so its records can be sent without compression pointers.
local function nativeRecords(packet)
    local _, offset = readQuestions(packet)
    local count = getWord(packet, 7) + getWord(packet, 9) + getWord(packet, 11)
    assert(count <= 60, 'too many DNS records')
    local records = {}
    for index = 1, count do
        local name
        name, offset = readName(packet, offset)
        local kind, class = getWord(packet, offset), getWord(packet, offset + 2)
        local length = getWord(packet, offset + 8)
        local first, last = offset + 10, offset + 9 + length
        assert(last <= #packet, 'truncated DNS record')
        local data = packet:sub(first, last)
        if kind == typePtr then
            local expanded, after = readName(packet, first)
            assert(after == last + 1, 'invalid DNS pointer record')
            data = expanded
        elseif kind == typeSrv then
            assert(length >= 7, 'truncated DNS service record')
            local expanded, after = readName(packet, first + 6)
            assert(after == last + 1, 'invalid DNS service target')
            data = packet:sub(first, first + 5) .. expanded
        end
        -- Ignore goodbye records so an expired advertisement cannot pass a discovery test.
        if getWord(packet, offset + 4) ~= 0 or getWord(packet, offset + 6) ~= 0 then
            records[#records + 1] = { name = name, kind = kind, class = class % 32768, data = data }
        end
        offset = last + 1
    end
    return records
end

local service = nameOf('_miot-central', '_tcp', 'local')
local directory = nameOf('_services', '_dns-sd', '_udp', 'local')

-- Convert a configured IPv4 address to its four DNS A-record bytes.
local function ipv4Bytes(address)
    local a, b, c, d = address:match('^(%d+)%.(%d+)%.(%d+)%.(%d+)$')
    assert(d, 'an IPv4 address is required')
    return string.char(tonumber(a), tonumber(b), tonumber(c), tonumber(d))
end

-- Keep only the local Xiaomi central service and its own IPv4 endpoint.
local function selectCentral(records, lan)
    -- Match only records belonging to this DNS-SD instance.
    local function find(name, kind)
        for _, record in ipairs(records) do
            if record.class == classIn and record.name:lower() == name:lower() and record.kind == kind then
                return record
            end
        end
    end

    local ptr = find(service, typePtr)
    if not ptr then return end
    local srv = find(ptr.data, typeSrv)
    if not srv or getWord(srv.data, 5) ~= 18883 then return end
    local address = find(srv.data:sub(7), typeA)
    if not address or address.data ~= ipv4Bytes(lan) then return end

    return {
        ptr, srv, address, find(ptr.data, typeTxt),
        directory = { name = directory, kind = typePtr, data = service },
    }
end

-- Use the same PTR question for native discovery and per-bridge multicast diagnostics.
local function sendQuestion(udp, id)
    local question = id .. '\0\0\0\1\0\0\0\0\0\0' .. service .. word(typePtr) .. word(classIn)
    assert(udp:sendto(question, multicast, port), '无法发送 mDNS 组播查询')
end

-- Query the stock mDNS daemon for fresh details instead of storing a device identity.
local function query(udp, lan)
    local id = word(28749)
    assert(udp:bind(lan, 0))
    assert(udp:setopt('ip', 'multicast_if', lan))
    assert(udp:setopt('ip', 'multicast_ttl', 255))
    sendQuestion(udp, id)

    local fds = { { fd = udp, events = nixio.poll_flags('in') } }
    for _ = 1, 4 do
        if (nixio.poll(fds, 600) or 0) <= 0 then break end
        local packet, sender, senderPort = udp:recvfrom(4096)
        if sender == lan and senderPort == port and packet:sub(1, 2) == id and (packet:byte(3) or 0) >= 128 then
            local valid, records = pcall(nativeRecords, packet)
            if valid then
                local central = selectCentral(records, lan)
                if central then return central end
            end
        end
    end
end

-- Close the transient query socket on timeouts and interface changes too.
function mdns.discover(lan)
    local udp = assert(nixio.socket('inet', 'dgram'))
    local ok, central = pcall(query, udp, lan)
    udp:close()
    if ok then return central end
end

-- Encode an answer with the legacy or multicast DNS TTL and cache semantics.
local function marshal(record, legacy)
    local class = classIn
    if not legacy and record.kind ~= typePtr then class = class + 32768 end
    return record.name .. word(record.kind) .. word(class) .. '\0\0' .. word(legacy and 10 or 60)
        .. word(#record.data) .. record.data
end

-- Answer questions about the central service only, on the selected interface.
function mdns.reply(sock, packet, peer, peerPort, central)
    if getWord(packet, 3) >= 2048 then return end
    local questions = readQuestions(packet)
    local answers, additional, emitted = {}, {}, {}
    local legacy, qu = peerPort ~= port, false
    -- Emit each RR once even when several questions match.
    local function add(record, target)
        if record and not emitted[record] then
            emitted[record] = true
            target[#target + 1] = marshal(record, legacy)
        end
    end
    -- Match a typed or ANY query.
    local function match(record, query)
        return record.name:lower() == query.name and (record.kind == query.kind or query.kind == typeAny)
    end

    for _, query in ipairs(questions) do
        if query.class % 32768 == classIn then
            for _, record in ipairs(central) do
                if match(record, query) then
                    add(record, answers)
                    qu = qu or query.class > 32768
                end
            end
            if match(central.directory, query) then
                add(central.directory, answers)
                qu = qu or query.class > 32768
            end
        end
    end
    if #answers == 0 then return end
    if emitted[central[1]] or emitted[central[2]] then
        for _, record in ipairs(central) do add(record, additional) end
    end

    local questionData = {}
    if legacy then
        for _, query in ipairs(questions) do
            questionData[#questionData + 1] = query.name .. word(query.kind) .. word(query.class % 32768)
        end
    end
    local id = legacy and packet:sub(1, 2) or '\0\0'
    local result = id .. '\132\0' .. word(#questionData) .. word(#answers) .. '\0\0' .. word(#additional)
        .. table.concat(questionData) .. table.concat(answers) .. table.concat(additional)
    if legacy or qu then
        sock:sendto(result, peer, peerPort)
    else
        sock:sendto(result, multicast, port)
    end
end

-- Restrict both multicast and unicast answers to the selected input bridge.
local function bind(receiver, bridge, address)
    assert(receiver:setopt('socket', 'reuseaddr', 1))
    assert(receiver:setopt('socket', 'bindtodevice', bridge))
    assert(receiver:bind('0.0.0.0', port))
    assert(receiver:setopt('ip', 'add_membership', multicast, address))
    assert(receiver:setopt('ip', 'multicast_if', address))
    assert(receiver:setopt('ip', 'multicast_ttl', 255))
    assert(receiver:setopt('ip', 'multicast_loop', 1))
end

-- Release partially bound sockets immediately so the next retry can succeed.
function mdns.listen(bridge, address)
    local receiver = assert(nixio.socket('inet', 'dgram'))
    local ok, err = pcall(bind, receiver, bridge, address)
    if ok then return receiver end
    receiver:close()
    return nil, err
end

-- Keep the RPC bounded even when other multicast traffic arrives continuously.
local function milliseconds()
    local seconds, micros = nixio.gettimeofday()
    return seconds * 1000 + math.floor(micros / 1000)
end

-- A real multicast query must receive a matching reply on this bridge, not our own question.
local function probe(sock, device, lan)
    local fds = { { fd = sock, events = nixio.poll_flags('in') } }
    local started = milliseconds()
    sendQuestion(sock, word(0))
    for _ = 1, 256 do
        local remaining = 2000 - (milliseconds() - started)
        if remaining <= 0 or remaining > 2000 then break end
        local ready, errno = nixio.poll(fds, remaining)
        if not ready and errno then return { error = '等待 mDNS 应答时发生网络错误' } end
        if not ready or ready == 0 then break end
        local packet, sender, senderPort = sock:recvfrom(4096)
        if packet and sender == device.ip and senderPort == port and packet:sub(1, 2) == word(0)
                and packet:byte(3) == 132 and packet:byte(4) == 0 then
            local valid, records = pcall(nativeRecords, packet)
            if valid and selectCentral(records, lan) then
                return { address = lan, port = 18883, elapsed = milliseconds() - started }
            end
        end
    end
    return { error = '未收到匹配的中枢应答，请检查网桥选择和中枢状态' }
end

-- Use a short-lived listener without changing the daemon, firewall or saved selection.
function mdns.test(device, lan)
    local sock = assert(mdns.listen(device.name, device.ip), '无法监听该网桥的 UDP 5353 端口')
    local ok, result = pcall(probe, sock, device, lan)
    sock:close()
    if not ok then return { error = '组播查询失败，请检查网桥状态' } end
    return result
end

return mdns
