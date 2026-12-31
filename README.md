# 米家中枢发现

适用于小米主路由中的 Wiro iStoreOS 23.05.5。在 Wiro 的「系统 → 软件包」上传 `dist/luci-app-miot-central_1.0.0-1_all.ipk`，也可在 iStore 的「手动安装」上传。刷新后打开「服务 → 米家中枢发现」。

## 首次切换

1. 启用跨网桥发现。要沿用原先的范围，只选「智能家居」`br-smarthome`。主网 `br-lan` 已由小米固件提供发现服务。
2. 如果页面显示「旧脚本管理中」，勾选接管并保存。插件会在宿主防火墙中停用旧启动项 `miot_central_iot_boot` 和匹配的 `miot_central_iot_mdns`、`smarthome_central_mqtt` 两条规则。原目录 `/data/miot-central-iot` 可供回退。
3. 页面提示等待重启时，手动重启一次小米主路由。此后调整网桥直接保存即可。页面显示「已发现中枢」后，确认目标网桥显示「应答中」，再用连接该网桥的设备检查米家中枢发现。取消选择后，客户端旧缓存最长可能保留约 60 秒。

## 网络范围与配置恢复

插件从 `br-lan` 查询 `_miot-central._tcp.local`，在选中的 IPv4 网桥上应答中枢的服务及地址查询。通过 Wiro 的 iptables 兼容层维护 `WIRO_MIOT` 链，允许所选网桥直连子网向 224.0.0.251 的 UDP 5353 组播查询，以及到主网网关的 TCP 18883 连接。选择访客网络也会为这两个目的开放例外。

配置保存在小米宿主的 `/data/wiro/config/miot-central.json`。升级前可单独备份它。升级后恢复 Wiro 及原有网桥，重新安装 IPK 即可读取保留的配置。若该文件已被清除，在页面重新选择网桥。

卸载会停止插件并移除它的防火墙链，配置文件保留。若要恢复旧脚本，先卸载插件，确认原目录和三个旧配置节仍存在，再在小米宿主执行以下命令并手动重启主路由。

```sh
uci set firewall.miot_central_iot_boot.enabled='1'
uci set firewall.miot_central_iot_mdns.enabled='1'
uci set firewall.smarthome_central_mqtt.enabled='1'
uci commit firewall
```

## 重新打包

在源码目录执行 `python3 build.py`，生成的 IPK 位于 `dist/`。打包使用 Python 标准库。运行时依赖 Wiro 的宿主挂载、Lua、nixio、rpcd 和 iptables 兼容层。
