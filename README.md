# Tailscale 中国大陆直连管理工具

macOS 上基于 Tailscale Exit Node 的中国大陆 IPv4 + IPv6 双栈直连路由管理脚本。将国内 IP 流量指向本地物理网关，国外流量经 Tailscale Exit Node 转发，避免国内访问走 VPN 绕路。

## 一键安装

```bash
sudo curl -fsSL https://raw.githubusercontent.com/hellodeveye/tailscale-cn-direct/main/cn-direct.sh -o /usr/local/bin/cn-direct && sudo chmod +x /usr/local/bin/cn-direct
```

## 前置条件

- **macOS**（依赖 `route`、`netstat` macOS 特有参数）
- **Tailscale** 已登录并选择 Exit Node
- 已安装命令：`curl` `dig` `netstat` `route` `awk`（macOS 自带）

## 用法

```text
cn-direct <命令>
```

### 常用命令

| 命令 | 说明 |
|------|------|
| `on` | 启用中国大陆直连路由 |
| `off` | 关闭中国大陆直连路由 |
| `status` | 查看配置和路由状态 |
| `check <域名>` | 检查网站走本地直连还是 Exit Node |
| `add <IP/CIDR>` | 添加额外直连路由 |
| `del <IP/CIDR>` | 删除额外直连路由 |

### 维护命令

| 命令 | 说明 |
|------|------|
| `doctor` | 诊断路由、Exit Node、DNS 和 HTTPS 连通性 |
| `update` | 更新中国 IPv4/IPv6 地址列表 |
| `reconcile` | 检测并自动修复路由状态 |
| `install-daemon` | 安装自动恢复守护进程（每 5 分钟） |
| `uninstall-daemon` | 卸载自动恢复守护进程 |

## 工作流程

```text
Tailscale Exit Node
      ↑ (国外流量)
本地物理网关
      ↑ (国内流量)
    cn-direct
   (路由表管理)
```

1. `cn-direct on` 下载中国 IP 列表，将国内地址段路由到本地网关
2. 默认路由保持指向 Tailscale Exit Node，国外流量不受影响
3. `install-daemon` 安装 launchd 守护进程，开机自启并每 5 分钟检查路由健康状态

## 配置文件

- 状态目录：`~/.tailscale-cn-direct`（可通过 `CN_DIRECT_STATE_DIR` 环境变量覆盖）
- 自定义路由：`~/.tailscale-cn-direct/extra_ips.txt`
- 日志（守护进程）：`/var/log/tailscale-cn-direct.log`

### 环境变量

| 变量 | 默认值 | 说明 |
|------|--------|------|
| `CN_DIRECT_STATE_DIR` | `~/.tailscale-cn-direct` | 状态和路由数据目录 |
| `CN_DIRECT_MIN_IPV4_PREFIX` | `8` | IPv4 最小前缀长度 |
| `CN_DIRECT_MIN_IPV6_PREFIX` | `16` | IPv6 最小前缀长度 |
| `CN_DIRECT_UPDATE_MAX_AGE` | `604800` | 路由列表最大有效期（秒，默认 7 天） |

## 数据来源

中国 IP 列表来自 [gaoyifan/china-operator-ip](https://github.com/gaoyifan/china-operator-ip)，通过 jsDelivr CDN 加速下载。

## License

MIT
