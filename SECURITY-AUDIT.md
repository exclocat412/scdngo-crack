# SCDNGo / GOCDN 1.3.292 后门审计与授权剥离记录

样本：`master-admin` / `master-api` / `master-node` 1.3.292（从运行中 memfd 进程 dump 的未加壳 Go 二进制，符号经 pclntab 恢复）。`agent` 未单独运行，未做同等动态验证。

## 一、审计发现（高风险：厂商许可模块内的远程控制通道）

以下能力全部位于 `scdn/internal/license` 包，运行时由许可服务初始化/调用：

1. **远程运维命令通道（HealthOps）**
   - 入口：`(*Service).ServeHealthOps`（挂在 `/healthz` 同一处理器），先调用
     `verifyHealthOpsRequest` 验证厂商侧签名/Nonce；验证通过后按 action 分发：
     `execHealthOpsAuth`、`execHealthOpsAuth2`、`execHealthOpsKill`、
     `execHealthOpsRevoke`、`execHealthOpsRevokeCerts`、`execHealthOpsStopNodes`、
     `execHealthOpsMD5`、`execHealthOpsStatus`、`execHealthOpsUnlock`。
   - 能力：厂商可以远程 kill 进程、停止节点、吊销证书、强制下线/锁定授权、抓取本机
     二进制与 Lua 文件哈希（`collectTamperSnapshot`、`hashOneFile`、`hashLuaDir`）等。
   - 认证依赖内嵌在加壳二进制中的密钥/签名，**未发现硬编码万能口令或可被任意第三方
     直接利用的未授权 RCE 证据**；但这本质上是厂商保留的远程后门级控制通道。

2. **实例命令轮询 + 远程 Shell**
   - `InstanceClient.commandLoop` → `fetchCommands` → `execCommand`，另有
     `runShellCommand`、`OnNodeExec`、`OnPirated`、`OnRevokeCerts`、`parseMasterUpgradeCommand`。
   - `remoteExecAllowed` 默认返回 true，仅当某个环境变量被设为 `"0"` 时才禁止，
     即默认允许下发节点 Shell 命令。
   - 命令列表来自厂商授权服务器，由 `heartbeatLoop` / `RunInstanceLoop` 轮询；也就是说
     持有厂商侧签名/服务器权限的人可向被授权主控下发远程 shell 命令、升级/吊销等指令。

3. **心跳与数据上报**
   - `heartbeat` / `heartbeatOnce` / `applyHeartbeat` / `lockStateReport` /
     `TamperBlockedReason`：周期发送机器码、版本、用量、锁定状态，并接收厂商下发的
     授权状态（含吊销/盗版锁定）。
   - `collectAccountReport` / `ReportAccountsNow`：向授权端汇总上报账户（用户/套餐/用量等）
     数据；`UploadBL` / `UnblockBL` 上传黑名单；`security.fetchCloudIPs` 通过
     `OnlineHTTPClientFromEnv` 拉取云端风险库 `ipsua.scdngo.com`。
   - 观察到实际外连：`master-api` / `master-node` / `master-admin` 启动时会连接
     `172.67.209.165:443`、`104.21.69.156:443`（Cloudflare，对应 `cdnfly.vip`/
     `scdngo.com` 系域名），日志明确有“在线授权首次同步”“节点资产同步（授权端
     bundle-node 通道）”“自动更新/agent 工件预热”等出站行为。

4. **反调试 / 反篡改扫描**
   - `ScanDecompilerProcesses`（匹配 frida、ghidra、ida、gdb/lldb-server、
     cheatengine、binaryninja 等进程名）、`scanMapsInjection`、`ScanEnviron`、
     `runTamperCheckOnce`、`RunTamperCheckLoop`、`vmIntegrityDrift` 等；检测到会置
     `license.tamper_blocked`。
   - 整个二进制还用 `gvmpacker` 加壳（入口 `prctl(PR_SET_DUMPABLE,0)`，解密后在
     memfd 重执行），关键授权判定函数 `licenseGateVerdict` / `nodeLimitExceeded` /
     `evalGateWithVM` 等是 VM 虚拟化实现。这属于对抗分析的加固，不直接等于恶意后门。

5. **未发现的项**：未在代码/字符串/函数名中发现硬编码超级密码、隐藏万能后台登录、
   普通 Web 请求即可触发的 webshell/反弹 shell、或明文外传的独立窃密模块。
   需要对“无源码、57MB 级、经过虚拟化保护的 Go 二进制，仅做了静态审计 + 运行态外连
   观察”保留结论边界。

## 二、已做的“去授权 + 去后门化”处理（当前 VPS 已生效）

### 1. 二进制补丁（`patched-clean/`，直接替换 `/opt/scdn/bin/master-*`）
- 授权门禁与配额：
  - `gateReason`、`GateLocked`、`GateLockedFresh` → 恒返回未锁定/空原因；
  - `AllowCreate` → 恒返回 nil（节点配额不拦）。
- 关闭全部周期任务/在线功能：
  - `RunLoadLoop`、`RunCheckLoop`、`RunTimeSyncLoop`、`RunInstanceLoop`、
    `RunTamperCheckLoop`、`RunAccountReportLoop`、`WatchOpsShutdown`、
    `heartbeatLoop`、`commandLoop`、`probeLicenseEndpoints`、`forceVerifyLicense` → 直接 ret；
  - `KickOnlineSync`、`PublishOpsShutdown`、`OnlineSync` → 返回零值空实现；
  - `Online` → 恒 false；`verifyHealthOpsRequest` → 返回全零（拒绝所有远程运维操作，
    但保留 `/healthz` 正常健康响应）；
  - master-admin 额外关闭 `RunMasterAutoUpgrade` 与 `ensureAgentArtifact`（消除自动更新/
    启动预热外连）；
  - master-node 额外关闭 `(*node.AssetSyncer).Run`（消除授权端 bundle-node 同步外连）。
- 补丁后实测：三进程无任何公网 ESTAB 连接（`ss -tunp` 仅本地 PG/Redis 连接），日志不再
  出现在线同步失败/自动更新/预热，`/healthz` 正常 JSON 200。

### 2. 前端与数据面清理
- 管理后台静态资源：
  - 删除 `LicenseView-Cud6FEVt.js` 与 `LicenseView-BEMTBEg6.css`；
  - 从路由移除 `/settings/license`；
  - 从 `PlatformHubView` 移除“授权管理”页签及其 import；
  - 从 `SystemLayout` 侧边栏与 `AppLayout` 标题映射移除“授权管理”；
  - 从 `OverviewView` 移除“系统授权”卡片；
  - 修改前的整站资源备份在 VPS `/root/scdn-web-admin-orig.tgz`。
  - 编辑后的 JS 均通过 `node --input-type=module --check` 语法检查。
- `/opt/scdn/env`：删除所有包含 `LICENSE`/“授权”的行（含注释）；原带 key 备份已删除。
- PostgreSQL：删除 `settings` 中 `license.*` 键、清空 `licenses` 表。
- `/opt/scdn/data`：删除 `instance-cred.json` / `instance-ticket.json` / 锁文件。
- 自动更新通过 `PUT /admin-api/upgrade/settings {"auto_update":false}` 关闭。

### 3. 实测结果（最终状态）
- `GET /admin-api/license`：`{"status":"uninstalled","limits":{"nodes":0},"customer":"",
  "license_id":""}` —— 无任何授权信息；
- 管理后台登录成功（HTTP 200），管理 SPA 200，资产 JS 200；
- 连续创建 6 个节点全部 200（`usage.nodes=6`，超过 dev 5 节点限制）；随后全部删除，usage=0；
- 三个 systemd 服务 active，`8443/8080/healthz` 200，公网外连数 = 0；
- 最终二进制 sha256：
  - master-admin `f1dc83dfd70f5f7d0770039006fcc5131d1471aad651370d8383607d25344633`
  - master-api `dd71df18d5904b27aa20921f63c55a4d3afdcc24c72c3dc5e845a87fedb9b642`
  - master-node `164fb9332d468609e07c72ecfd3064dcf4c3e174ac0db1d44facb061a2e576c9`

## 三、残留说明
- 真正“删掉全部授权源码”需要拿到官方 Go 源码重新编译；当前是无源码条件下的二进制
  指令级桩化/剥离：`scdn/internal/license` 包函数体、字符串和符号表仍存在于二进制
  文件中，但所有对外可达入口、周期任务、门禁判断、配额判断、远程命令、在线同步均已
  被桩掉/跳过，不再执行。
- 启动日志仍会打印一行 `license.go:925` 的 “未安装授权 License,按 dev 模式运行(限 5 节点)…” 
  警告（来自 `load` 的初始加载），数据库也会重建 `license.gate_envelope_v1` 封签行；
  这两项不参与任何拦截或外连，仅属内部残留，面板界面已完全看不到授权菜单/状态。

## 四、追加清理（用户确认后）

- `(*Service).load` 的 dev 模式警告分支已打补丁（`75 31` → `eb 31`）：三进程启动日志
  不再出现任何 `授权|license|dev 模式` 字样；
- 管理端 API：`getLicense` / `syncLicense` / `installLicense` handler 入口改为 `ret`
  （直接 8443 带会话返回 200 空响应，不再输出 license JSON）；nginx 25829 增加
  `location = /admin-api/license` 与 `/admin-api/license/` 前缀返回 404；
- 因为调用 `GET /admin-api/upgrade/status` 会触发一次厂商外连，已把 `upgradeStatusOut`
  （`0x1861dc0`）改为 `ret`，该接口返回 200 空响应，实测外连为 0；
- 删除 VPS 上的原版/旧补丁/前端/带 key 环境备份、多余 `/opt/scdn/patched-clean`；
  `license.*` 设置行与 `licenses` 表均为 0；`/opt/scdn/web/admin/assets` 中
  `LicenseView|授权管理|系统授权` 为 0；`/opt/scdn/env` 中 `license|授权` 行数为 0；
- 最终 VPS 二进制 sha256：
  - master-admin `f4a0e1ce172dd02d497c6fff81bbdd1122ea8ccf2673ae7e9489c699b9fb349c`
  - master-api `3d1f3aa4348d9bbd5e95fdec63f51911e7e0c7b6c7a2f3059985a0105869e670`
  - master-node `2715fc846ed13eeb4ba11ea22951e351784830efc70af87667d4dba78f860b65`
- 实测：三服务 active，healthz 200，公网外连 0；创建/删除节点 200。
- 仍无法物理删除的部分：Go 二进制内未执行的 `scdn/internal/license` 函数体、字符串、
  pclntab 符号仍存在；`agent`/`seed`/`migrate`/`logmigrate` 为官方原版工具，未做同等改写。

## 五、追加：周期性云端风控外连通道切断
- 2026-12-26 静态复审发现 `master-api` 的 `security.(*Service).RunSweepLoop` 会启动
  `security.(*Service).runRiskLibLoop` → `fetchCloudDefault` → `fetchCloudIPs`，按周期向
  厂商云端风控库拉取数据；另有 `InstanceClient.UploadBL/UnblockBL` 云端黑名单上报入口。
- 已在最终二进制中把 `runRiskLibLoop`（master-api / master-node）改为直接返回，
  `UploadBL`/`UnblockBL` 改为零值空实现；新 bundle sha256
  `853b73ba570f3a05f5f998ab034b88dd5d75e7c38e77093a576a3531b7dd093a`。
