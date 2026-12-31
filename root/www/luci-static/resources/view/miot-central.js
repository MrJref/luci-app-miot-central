'use strict';
'require view';
'require rpc';
'require poll';
'require ui';

var getStatus = rpc.declare({ object: 'miot-central', method: 'status' });
var testBridge = rpc.declare({ object: 'miot-central', method: 'test', params: [ 'bridge' ] });
var applySettings = rpc.declare({
    object: 'miot-central', method: 'apply', params: [ 'enabled', 'bridges', 'migrate' ]
});

// Use native checkbox semantics so the whole row is keyboard and touch accessible.
function checkbox(label, checked) {
    var input = E('input', { type: 'checkbox', 'aria-label': label });
    input.checked = checked;
    return input;
}

// Explain the state of the running service independently of unsaved edits.
function serviceState(data) {
    var runtime = data.runtime;
    if (data.reboot) return '等待主路由重启';
    if (data.legacy) return '旧脚本管理中';
    if (!data.config.enabled) return '已关闭';
    if (!runtime.updated) return '等待服务启动';
    if (!runtime.lan) return '等待主网 IPv4';
    if (!runtime.central) return '正在查找米家中枢';
    if (!runtime.firewall) return '防火墙规则应用失败';
    return '已发现中枢';
}

// Report each bridge separately when a selected interface is down or fails to bind.
function deviceState(data, device) {
    var runtime = data.runtime;
    if (device.missing) return '网桥不存在';
    if (!device.ip) return '等待 IPv4';
    var status = runtime.devices && runtime.devices[device.name];
    if (status === 'failed') return '监听失败';
    if (status === 'listening' && runtime.central && runtime.firewall) return '应答中';
    if (data.config.enabled && data.config.bridges.indexOf(device.name) >= 0) return '等待生效';
    return '未启用';
}

return view.extend({
    // Load the authenticated backend on entry.
    load: function() { return getStatus(); },

    // Render selected targets and refresh runtime labels without losing pending changes.
    render: function(data) {
        if (data.error) throw new Error(data.error);
        var enabled = checkbox('启用跨网桥发现', data.config.enabled);
        var consent = checkbox('接管旧脚本', false);
        var selected = new Set(data.config.bridges);
        var source = E('span');
        var summary = E('strong', { 'aria-live': 'polite' });
        var list = E('div', { 'class': 'mc-list' });
        var count = E('span');
        var warning = E('div', { 'class': 'mc-warning' });
        var message = E('span', { role: 'status' });
        var saving = false, revision = 0, inventory, devices, lan;
        var testing = new Set();
        var apply = E('button', { 'class': 'btn cbi-button cbi-button-apply', type: 'button' }, '保存并应用');
        var takeover = E('label', { 'class': 'mc-line' }, [ consent,
            E('span', {}, '接管 /data/miot-central-iot，停用旧启动项及匹配的两条放行规则。保存后需手动重启一次小米主路由。') ]);

        // Update validation immediately while preserving disabled selections for later reuse.
        function validate() {
            enabled.disabled = consent.disabled = saving;
            count.textContent = '已选 ' + selected.size + ' 个';
            takeover.hidden = !data.legacy || !enabled.checked;
            apply.disabled = saving || testing.size > 0 || (enabled.checked && (!selected.size || (data.legacy && !consent.checked)));
            message.textContent = enabled.checked && !selected.size ? '请至少选择一个网桥' : '';
            devices.forEach(function(device, index) {
                var item = list.children[index];
                var label = item.querySelector('.mc-state');
                var test = item.querySelector('button');
                item.querySelector('input').disabled = saving;
                test.disabled = saving || testing.has(device.name) || !device.ip || !lan || !lan.ip;
                test.textContent = testing.has(device.name) ? '测试中…' : '测试';
                var checked = selected.has(device.name);
                var current = data.config.bridges.indexOf(device.name) >= 0;
                var pending = checked !== current || (checked && enabled.checked !== data.config.enabled);
                label.textContent = pending ? '待应用' : deviceState(data, device);
                label.dataset.ready = String(label.textContent === '应答中');
            });
        }

        // Display the live result separately from pending edits and the daemon's listener state.
        async function runTest(name, output) {
            testing.add(name);
            output.hidden = false;
            output.dataset.result = 'pending';
            output.textContent = '正在查询米家中枢…';
            validate();
            try {
                var result = await testBridge(name);
                if (result.error) throw new Error(result.error);
                output.dataset.result = 'success';
                output.textContent = '发现中枢 ' + result.address + ':' + result.port + ' · ' + result.elapsed + ' ms';
            } catch (error) {
                output.dataset.result = 'failure';
                output.textContent = '测试失败 · ' + error.message;
            } finally {
                testing.delete(name);
                validate();
            }
        }

        // Keep the test button outside the label so a probe cannot toggle a bridge.
        function row(device) {
            var name = device.name;
            var input = checkbox(name, selected.has(name));
            input.onchange = function() {
                if (input.checked) selected.add(name);
                else selected.delete(name);
                validate();
            };
            var output = E('div', { 'class': 'mc-result', role: 'status', hidden: '' });
            var test = E('button', { type: 'button', 'class': 'btn cbi-button', 'aria-label': '测试 ' + name }, '测试');
            test.onclick = function() { return runTest(name, output); };
            var address = device.ip ? device.ip + '/' + device.prefix : '无 IPv4';
            return E('div', { 'class': 'mc-item' }, [
                E('div', { 'class': 'mc-row' }, [
                    E('label', { 'class': 'mc-line' }, [ input,
                        E('span', { 'class': 'mc-device' }, [ E('strong', {}, name), E('span', {}, address) ]) ]),
                    E('span', { 'class': 'mc-state' }), test
                ]), output
            ]);
        }

        // Preserve checkbox focus when the only change is live listener status.
        function refresh(result) {
            if (result.error) throw new Error(result.error);
            data = result;
            devices = data.devices.filter(function(d) { return d.name !== data.source; });
            devices.sort(function(a, b) { return a.name.localeCompare(b.name); });
            var available = new Set(devices.map(function(d) { return d.name; }));
            selected.forEach(function(name) { if (!available.has(name)) selected.delete(name); });
            lan = data.devices.find(function(d) { return d.name === data.source; });
            source.textContent = '主网 ' + data.source + ' · ' + (lan && lan.ip || '等待 IPv4');
            summary.textContent = serviceState(data);
            summary.dataset.ready = String(summary.textContent === '已发现中枢');
            warning.hidden = !data.reboot;
            warning.textContent = data.reboot ? '旧脚本将在主路由重启后退出。请重启主路由，Wiro 启动后会自动应用选择。' : '';
            var signature = JSON.stringify([devices, lan, data.config, data.runtime.central, data.runtime.firewall]);
            if (signature !== inventory) {
                inventory = signature;
                list.replaceChildren.apply(list, devices.length ? devices.map(row) : [ E('p', {}, '未找到其他网桥') ]);
            }
            validate();
        }

        enabled.onchange = consent.onchange = validate;
        // Submit a single complete configuration and show backend errors without discarding edits.
        apply.onclick = async function() {
            saving = true;
            revision++;
            inventory = null;
            validate();
            try {
                refresh(await applySettings(enabled.checked, JSON.stringify(Array.from(selected)), consent.checked));
                ui.addNotification(null, E('p', {}, data.reboot ? '已保存，请重启小米主路由。' : '配置已应用。'), 'info');
            } catch (error) {
                ui.addNotification(null, E('p', {}, error.message), 'error');
            } finally {
                saving = false;
                validate();
            }
        };
        refresh(data);
        // Ignore in-flight status responses from before a save.
        poll.add(async function() {
            if (saving || testing.size) return;
            var request = revision;
            try {
                var result = await getStatus();
                if (request === revision && !testing.size) refresh(result);
            } catch (error) {
                summary.textContent = '状态读取失败';
                summary.dataset.ready = 'false';
            }
        }, 5);

        return E('div', { id: 'miot-central' }, [
            E('style', {}, [
                '#miot-central{max-width:860px}#miot-central [hidden]{display:none!important}',
                '#miot-central .mc-panel{padding:1.4rem;line-height:1.6}',
                '#miot-central .mc-line,#miot-central .mc-row,#miot-central .mc-bar{display:flex;align-items:center;gap:.8rem;margin:0}',
                '#miot-central .mc-bar{justify-content:space-between;flex-wrap:wrap}',
                '#miot-central .mc-line{cursor:pointer;padding:.95rem 0;flex:1;min-width:0}',
                '#miot-central input[type=checkbox]{margin:0;flex-shrink:0;width:1.1rem;height:1.1rem;accent-color:#087d70}',
                '#miot-central .mc-item{border-top:1px solid rgba(128,140,155,.23);padding:0 .5rem}',
                '#miot-central .mc-row button{margin:0;min-height:36px;padding:.35rem .85rem}',
                '#miot-central .mc-result{padding:0 0 .85rem 1.9rem;font-size:.92em;overflow-wrap:anywhere}',
                '#miot-central [data-result=success]{color:#078575}#miot-central [data-result=failure]{color:#bf5235}',
                '#miot-central .mc-device{display:grid;gap:.1rem;min-width:0;overflow-wrap:anywhere}',
                '#miot-central .mc-device span,#miot-central .mc-state{font-size:.92em;opacity:.82}',
                '#miot-central [data-ready=true]{color:#078575;opacity:1}',
                '#miot-central .mc-warning{background:rgba(225,158,41,.13);border-left:3px solid #d99826;padding:.7rem 1rem}',
                '#miot-central .mc-title{margin:1.4rem 0 .7rem;font-size:1.05em}',
                '#miot-central .mc-actions{margin-top:1.25rem;justify-content:flex-end}',
                '#miot-central button:disabled{opacity:.55;cursor:default}',
                '@media(max-width:520px){#miot-central .mc-panel{padding:1rem}#miot-central .mc-item{padding:0}#miot-central .mc-row,#miot-central .mc-line{gap:.5rem}#miot-central .mc-row button{padding:.3rem .6rem}}'
            ].join('')),
            E('h2', {}, '米家中枢发现'),
            E('div', { 'class': 'cbi-section mc-panel' }, [
                E('div', { 'class': 'mc-bar' }, [ source, summary ]),
                E('label', { 'class': 'mc-line' }, [ enabled, E('strong', {}, '启用跨网桥发现') ]),
                E('div', {}, '允许所选网桥内的设备通过 mDNS 发现中枢，并连接主网地址的 TCP 18883 端口。'),
                E('div', { 'class': 'mc-bar mc-title' }, [ E('strong', {}, '目标网桥'), count ]),
                list, E('div', {}, '测试从路由器发起，使用当前生效的网络配置。'), takeover, warning,
                E('div', { 'class': 'mc-bar mc-actions' }, [ message, apply ])
            ])
        ]);
    },
    handleSaveApply: null,
    handleSave: null,
    handleReset: null
});
