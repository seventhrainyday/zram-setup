# zram-setup

在 Linux 上一键启用 zram 压缩内存交换（zram swap）的脚本。

## 一键使用

已有 root 权限时直接执行（无需 sudo）：

```bash
curl -fsSL https://raw.githubusercontent.com/seventhrainyday/zram-setup/main/zram-setup.sh | bash
```

普通用户用 sudo：

```bash
curl -fsSL https://raw.githubusercontent.com/seventhrainyday/zram-setup/main/zram-setup.sh | sudo bash
```

> 如果机器上没有 `sudo`（比如很多 VPS 默认只有 root），用上面「无需 sudo」那条命令即可。

自定义 zram 大小（例如 2G）：

```bash
curl -fsSL https://raw.githubusercontent.com/seventhrainyday/zram-setup/main/zram-setup.sh | sudo bash -s -- --size 2G
```

## 它做了什么

- 加载 zram 内核模块，创建 `/dev/zram0` 并设为 swap
- 默认 zram 大小 = 物理内存的 50%（上限 4 GB），`zstd` 压缩，swap 优先级 100
- 写入 `/etc/sysctl.d/99-zram-setup.conf`：`vm.swappiness = 100`、`vm.page-cluster = 0`
- 创建 systemd 服务 `zram-setup.service`，开机自动生效
- 重复运行会按新参数重建 zram，`uninstall` 可一键还原

## 用法

| 命令 | 说明 |
| --- | --- |
| `sudo bash zram-setup.sh` | 安装并立即启用（默认 50% 内存，上限 4G） |
| `sudo bash zram-setup.sh --size 2G` | 指定 zram 大小，支持 `K` / `M` / `G` 或 `50%` |
| `sudo bash zram-setup.sh --algo lz4` | 指定压缩算法（默认 `zstd`） |
| `sudo bash zram-setup.sh --priority 100` | 指定 swap 优先级（默认 100） |
| `sudo bash zram-setup.sh status` | 查看当前状态 |
| `sudo bash zram-setup.sh uninstall` | 停用并清理 |

## 说明

- 需要 root 权限和内核 zram 支持（主流发行版内核均已内置）。
- 支持 systemd 的系统（Debian / Ubuntu / CentOS / Rocky / Alma / Fedora / Arch 等）会自动配置开机自启；非 systemd 系统仅立即生效，并会提示手动加入开机启动。
- 默认值是面向小内存机器的常见推荐：zram 为内存的一半，`vm.swappiness=100`、`vm.page-cluster=0`。
