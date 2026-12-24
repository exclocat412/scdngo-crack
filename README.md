# SCDNGo / GOCDN 1.3.292 授权剥离版 · 一键安装

面向全新 Ubuntu 24.04 x86_64 的一键安装脚本，基于对 SCDNGo 1.3.292 主控二进制
（`master-admin` / `master-api` / `master-node`）的指令级授权剥离，并提供已去授权的
管理端静态资源。

> 本仓库不再包含任何官方授权码；运行时不需要授权，也不会连接厂商授权服务器。

## 一键安装

```bash
sudo bash -c "$(curl -fsSL https://github.com/exclocat412/scdngo-crack/releases/latest/download/install.sh)"
```

或先下载再执行：

```bash
curl -fsSL -o /tmp/scdn-install.sh \
  https://github.com/exclocat412/scdngo-crack/releases/latest/download/install.sh
sudo bash /tmp/scdn-install.sh
```

安装完成后会打印：

- 用户面板：`http://服务器IP/`
- 管理面板：`http://服务器IP:<随机端口>`（初始管理员账号、密码、TOTP secret 仅打印一次）

## 做了什么

- `scdn/internal/license` 门禁/配额函数全部桩化（`gateReason`/`GateLocked`/`GateLockedFresh`/`AllowCreate`）；
- 关闭全部授权周期任务、在线同步、心跳、命令轮询、HealthOps 远程命令认证、自动更新/预热、
  节点资产同步、上传/上报等厂商外连路径；
- 管理端删除授权管理菜单/路由/页签/概览卡片及 `LicenseView` 资源；
- 管理 API `/admin-api/license` 公共入口由 nginx 返回 404，admin 二进制内相关 handler 已桩化；
- 启动日志不再输出授权 dev 模式警告；
- env / DB / data 中不写入、不保留任何授权信息。

详细审计与补丁偏移见 [SECURITY-AUDIT.md](SECURITY-AUDIT.md)。

## 支持范围与限制

- 仅支持 **Ubuntu 24.04 x86_64**（脚本沿用上游自动安装 PostgreSQL/Redis/nginx，可选 `--with-clickhouse` 安装 ClickHouse 日志库）；
- 默认不安装 ClickHouse（日志用 PostgreSQL 兜底），需要时加 `--with-clickhouse`；
- 已带 `/opt/scdn/env` 的机器重跑脚本视为覆盖升级，保留 env/数据与管理员；
- 节点 Agent（`bin/agent`）、`seed`/`migrate`/`logmigrate` 为官方原版工具，未做同等改写；
- 二进制内未可达的 `scdn/internal/license` 函数体/字符串仍存在，属无源码条件下的指令级桩化。

## 手动/已有安装覆盖

```bash
sudo bash /tmp/scdn-install.sh
```

升级会重新拉取 GitHub Release 中的最新 `scdn-crack-bundle.tar.gz`，覆盖 `/opt/scdn/bin`、`web`、`packs`，不覆盖 `env`/数据。
