# AetherTerm macOS - Engineering, Verification & Release Standards (SOP)

本文档参考并对齐行业顶级开源项目（AetherRoute）工程规范，定义 AetherTerm 项目从日常开发、代码提交、自动化测试、质量门禁到正式签发构建的全生命周期标准作业程序（SOP）。AI 助手及所有参与开发者**必须无条件严格遵守**。

---

## 🛡️ 一、安全与零捆绑红线 (Zero-Bundle & Security Standards)

1. **严禁打包任何私有配置、服务器信息与凭证**：
   - 最终的分发安装包（`.app`、`.dmg`、`.tar.gz`）中**绝对严禁**包含任何开发者的私有服务器 IP、端口、登录用户名、密码、SSH 私钥（`id_rsa`, `*.pem`, `*.key`）以及本地测试会话库（`sessions*.json`）。
   - 代码库必须通过 `.gitignore` 彻底阻断任何含有真实凭据与网络端点的敏感文件。
2. **发布前静态安全扫描门禁**：
   - 发布打包流水线必须包含安全检查脚本，自动扫描 `Contents/MacOS` 与 `Contents/Resources`，确保 Mach-O 二进制与资源目录无任何私钥或敏感明文泄漏。

---

## 🌿 二、分支开发与 Git 提交规范 (Conventional Commits)

1. **分支基线与工作流**：
   - 功能开发与复杂重构在专门分支（如 `feature/*` 或 `fix/*`）进行；
   - 严禁在存在未追踪脏工作区（dirty working tree）或测试未通过的状态下执行正式构建与 Tag 打标；
   - 正式发布与 Tag 必须基于主干（`master` / `main`）生成。
2. **Conventional Commits 提交格式**：
   所有 Git 提交信息必须遵循语义化提交标准，格式为 `<type>(<scope>): <description>`：
   - `feat:` 新增功能（如 `feat(settings): 新增终端配色与字体选择面板`）
   - `fix:` 修复缺陷（如 `fix(terminal): 修复方向键行内移动光标错位问题`）
   - `test:` 新增或调整自动化测试用例（如 `test(product): 新增 AppSettings 与 SemVer 单元测试`）
   - `perf:` 性能与算法优化（如 `perf(buffer): 提升 ANSI 颜色解析吞吐至 200k spans/s`）
   - `refactor:` 代码重构（不改变外部功能）
   - `docs:` 文档与说明变更
   - `chore(release):` 版本发布、构建配置或依赖维护

---

## 📋 三、版本号与构建号规范 (Versioning & Build Numbers)

1. **语义化版本（Semantic Versioning）**：
   - 格式：`vMAJOR.MINOR.PATCH`（例如 `v1.2.0`）。
   - `PATCH`：纯 Bug 修复与小幅细节微调；
   - `MINOR`：新增产品特性、功能增强且向下兼容；
   - `MAJOR`：破坏性架构升级或底层协议重大重构。
2. **构建号（Build Number）**：
   - 格式：`YYYYMMDDNN`（例如 `2026092501` 表示 2026年9月25日第 1 次构建）。
   - 构建号必须全局单调递增，供 macOS 系统及内部更新管理器准确判定构建序列。
3. **版本号全局原子对齐**：
   每次发布前，必须确保以下三处版本信息严格一致：
   - `Info.plist`（`CFBundleShortVersionString` 与 `CFBundleVersion`）
   - `CHANGELOG.md` 顶端版本标题与发布日期
   - Git Tag（带注释的 Tag，如 `git tag -a v1.2.0 -m "Release v1.2.0"`）

---

## 🧪 四、全量自动化测试与质量门禁 (Pre-Release Quality Gates)

在执行任何发布构建（Release Build）前，**必须无条件通过全部自动化测试门禁**，任何单一测试失败立即熔断，严禁带病发布：

```bash
# 执行 Tart 虚拟机验收门禁与全量测试
./scripts/test_vm_acceptance.sh

# 必须 100% 通过（0 failures）
swift test
```

### 质量验收标准：
1. **Tart VM 虚拟机验收与集成测试**：
   - 每次发布版本前，通过 `./scripts/test_vm_acceptance.sh` 执行针对 Tart 虚拟机的真实链路与本地全量门禁；
   - 虚拟机集成测试覆盖真实 PTY 交互、SFTP 双向传输完整性、Linux Agentless 系统监控采集；
2. **单元与功能测试**：90+ 自动化测试用例全部绿色（涵盖 Core 核心、SSH 协议、Terminal 终端引擎、UI 状态、分屏与 ProductFeature）；
3. **8 大性能基准测试（Benchmarks）**：
   - [Benchmark 1] RingBuffer 写入吞吐：≥ 50,000 行/秒 (≥ 5.0 MB/秒)
   - [Benchmark 2] ANSI / TrueColor 颜色解析速度：≥ 150,000 spans/秒
   - [Benchmark 3] 内存水位与驻留集（RSS）：峰值 ≤ 250 MB，熔断截断正常
   - [Benchmark 4] 16 线程高并发争用写入吞吐：≥ 1,000,000 writes/秒
   - [Benchmark 5] 64 核 Linux 无代理系统指标解析速度：≥ 8,000 次/秒
   - [Benchmark 6] OpenSSH 500 主机批量解析吞吐：≥ 80,000 hosts/秒
   - [Benchmark 7] SFTP 任务中心 100 任务并发调度性能：≥ 800 tasks/秒
   - [Benchmark 8] 终端物理按键直通与全链路键入延迟：≤ 15.0 微秒 (μs)
4. **编译器状态**：Swift 6 模式下零警告（Zero Warnings）。
5. **在线更新与版本发布闭环门禁 (RG-07: Online Update Gate - 每版必测)**：
   - 每次发布打标并创建 GitHub Release 后，**必须无条件运行 `./scripts/verify_online_update.py <VERSION>` 验收在线更新链路**；
   - 必须通过 5 项端到端在线更新检查：
     1. GitHub Releases API (`https://api.github.com/repos/bcblr1993/ApexTerm/releases/latest`) 准确返回目标版本标签；
     2. Release Assets 完整性（DMG、tar.gz 与 SHA256SUMS.txt 齐全且体积正常）；
     3. 下载链接连通性（DMG 与 tar.gz 返回 HTTP 200/302，严禁 404）；
     4. 模拟客户端解压校验（解压后应用包存在、Bundle ID 为 `com.apexterm.app`、版本一致、主程序 Mach-O 具备可执行权限）；
     5. 远端 SHA256SUMS.txt 与本地构建清单逐字节对齐。
   - 任何一项校验失败立即熔断排查，严禁发布不可在线更新的死版本。
6. **窗口分屏磁吸与 UI 对齐规范门禁 (RG-08: Window Tiling & UI Alignment Gate - 每版必测)**：
   - 每次发布新版本前，**必须无条件通过 `TitlebarZoomAndUIRegressionTests`（含 TC-WIN-01 ~ TC-WIN-08）**；
   - 重点断言：
     1. 拖拽到屏幕边缘自动分屏/磁吸尺寸约束：`minWidth <= 640`, `minHeight <= 440`，保证各机型（1280x800, 1440x900 等）50/50 均匀对半均分，严禁因硬编码尺寸造成分屏占比失衡；
     2. 全局 UI 统一网格体系规范（`ApexStyle.s4 = 16pt` 基准线与无错位）；
     3. 顶部工作区操作按钮区（复制/分屏/指标/文件）右侧吸附与标题栏空白双击缩放。
   - 任何单项未通过立即熔断打包流水线。
7. **核心功能与扩展能力门禁 (RG-09: Core Capabilities & Extensions Gate - 每版必测)**：
   - 每次发布新版本前，**必须无条件通过核心扩展用例集（含 24 项自动化测试）**：
     1. `SSHTunnelTests`（含 TC-TUN-01 ~ TC-TUN-08）：覆盖 Local/Remote/Dynamic SOCKS5 端口转发配置合法性、OpenSSH `-L`/`-R`/`-D` 参数构建、端口冲突防范、自动启动与生命周期持久化；
     2. `QuickCommandBarTests`（含 TC-CMD-01 ~ TC-CMD-08）：覆盖常用运维命令预设、分类动态过滤、`{{var}}` 占位符提取与动态插值、`{{date}}` 解析与安全换行发送；
     3. `CommandPaletteTests`（含 TC-PAL-01 ~ TC-PAL-08）：覆盖全局 Spotlight 调色板搜索（`⌘P` / `⌘K`）、前缀路由（`>` 功能 / `@` 主机 / `/` 路径 / `#` 命令）、模糊匹配与权重排序、快捷键分发。
   - 任何单项未通过立即熔断打包流水线。
8. **运维深度监控与安全审计门禁 (RG-10: Process Inspector, SSH Key Vault & Session Audit Logging Gate - 每版必测)**：
   - 每次发布新版本前，**必须无条件通过深度运维用例集（含 24 项新增自动化测试）**：
     1. `ProcessInspectorTests`（含 TC-PROC-01 ~ TC-PROC-08）：覆盖 Top 45 进程指标解析、内存 KiB/MiB 换算、核心关键进程保护判定（PID 1、systemd、init、sshd、当前 Shell 自身防自杀）、进程信号分发（SIGTERM 15、SIGKILL 9、SIGHUP 1）、systemd 服务状态解析；
     2. `SSHKeyVaultTests`（含 TC-KEY-01 ~ TC-KEY-08）：覆盖集中式 Ed25519/RSA/ECDSA 密钥保险库、SHA256 公钥指纹计算、Keychain 隔离存储私钥与口令、一键免密部署脚本（umask 077/chmod 700/600）生成与防重复导入；
     3. `SessionAuditLoggingTests`（含 TC-LOG-01 ~ TC-LOG-08）：覆盖异步全量 PTY 流录制、ANSI 转义序列与控制符过滤、50MB 日志自动切割轮转、上一条执行命令输出精准提取（`⌘⌥C`）与边缘提示符识别。
   - 任何单项未通过立即熔断打包流水线。
9. **iCloud 云端多设备同步与容灾门禁 (RG-11: iCloud Multi-Device Sync & Cloud Vault Gate - 每版必测)**：
   - 每次发布新版本前，**必须无条件通过 `iCloudSyncTests`（含 TC-ICLOUD-01 ~ TC-ICLOUD-08）**：
     1. `TC-ICLOUD-01`：会话、命令片段、触发器、SFTP 书签与 SSH 隧道全量 Payload 序列化与 ISO8601 Roundtrip 校验；
     2. `TC-ICLOUD-02`：安全红线校验，断言绝无明文密码与私钥 PEM 泄露至云端（严格基于钥匙串引用隔离）；
     3. `TC-ICLOUD-03`：首次初始化云端上传链路；
     4. `TC-ICLOUD-04`：跨设备（Mac A 与 Mac B）智能双向无损合并（Smart Merge）；
     5. `TC-ICLOUD-05`：本地覆盖云端（Force Upload）策略生效校验；
     6. `TC-ICLOUD-06`：云端覆盖本地（Force Download）策略生效校验；
     7. `TC-ICLOUD-07`：云端损坏文件容灾防御与原子备份（`cloud_vault.backup.json`）回滚断言；
     8. `TC-ICLOUD-08`：同步状态流转（idle -> syncing -> success/error）与响应式反馈。
   - 任何单项未通过立即熔断打包流水线。
10. **OpenSSH 证书文件认证与自动发现门禁 (RG-12: SSH Certificate Authentication Gate - 每版必测)**：
   - 每次发布新版本前，**必须无条件通过 `SSHCertificateAuthenticationTests`（含 TC-CERT-01 ~ TC-CERT-08）**：
     1. `TC-CERT-01`：证书认证会话模型序列化、JSON Roundtrip 编码解码与字段访问器校验；
     2. `TC-CERT-02`：OpenSSH 命令行 `-i <keyPath>` 与 `-o CertificateFile=<certPath>` 认证参数构建；
     3. `TC-CERT-03`：OpenSSH 配置文件 `~/.ssh/config` 中 `CertificateFile` 指令解析与会话转换；
     4. `TC-CERT-04`：SSH 隧道（Local/Remote/Dynamic SOCKS5）带证书认证的进程构建验证；
     5. `TC-CERT-05`：iCloud 云端同步零捆绑与脱敏校验（私钥 PEM 阻断脱敏，证书路径与凭证引用保全）；
     6. `TC-CERT-06`：证书文件智能就近自动发现算法（`<key>-cert.pub` 自动绑定与回退）；
     7. `TC-CERT-07`：OpenSSH 证书格式解析与类型元数据断言（Ed25519/RSA/ECDSA 证书识别与普通公钥防误认）；
     8. `TC-CERT-08`：旧版本历史无证书会话的向下无缝兼容。
   - 任何单项未通过立即熔断打包流水线。

11. **全量代码审查回归门禁 (RG-13: Code Review Regression Gate - 每版必测)**：
   - 每次发布新版本前，**必须无条件通过 `CodeReviewRegressionTests`（含 TC-REV-01 ~ TC-REV-20）**：
     1. `TC-REV-01 ~ 03`：证书/私钥会话口令类型判定（passphrase 而非 password）、sshpass `-P passphrase` 提示匹配与商店版桥接参数解析；
     2. `TC-REV-04 ~ 06`：隧道凭据统一解析（证书口令、历史内联密码、托管钥匙串引用防误用）与 sshpass 前缀构建；
     3. `TC-REV-07 ~ 09`：`~/.ssh/config` 首值优先语义、`Match` 块隔离、仅 `CertificateFile` 时私钥推导与 `.pub` 路径证书发现；
     4. `TC-REV-10 ~ 11`：会话编辑表单认证校验、标签解析、跳板机候选过滤与侧边栏文件夹归一化/搜索空组隐藏；
     5. `TC-REV-12`：在线更新 SemVer 预发布版本排序；
     6. `TC-REV-13 ~ 14`：纯图标按钮/菜单触发器无障碍标签接线、设置窗口 6 个工具栏标签不溢出；
     7. `TC-REV-15`：会话编辑弹窗已有分组列举与大小写/空格归并；
     8. `TC-REV-16`：操作按钮动画仅作用于视觉修饰符（防止弹窗打开时保存按钮位置跳动）；
     9. `TC-REV-17`：全部主题下主按钮白字对比度 ≥ 4.5:1；
     10. `TC-REV-18`：隧道编辑弹窗分段选项不溢出、端口 1–65535 校验与字段去空格；
     11. `TC-REV-19`：会话密码/口令写入沿用当前钥匙串引用，无权修改旧条目时换新引用；
     12. `TC-REV-20`：隧道管理弹窗头部标题居左、操作按钮居右，与底栏左右边距一致。
   - 任何单项未通过立即熔断打包流水线。

12. **终端类型与 terminfo 兼容门禁 (RG-14: Terminal Type & Terminfo Compatibility Gate - 每版必测)**：
   - 每次发布新版本前，**必须无条件通过 `TerminalTypeTests`（含 TC-TERM-01 ~ TC-TERM-08）**：
     1. `TC-TERM-01 ~ 02`：PTY 环境按会话 `terminalType` 注入唯一 TERM，客户端级覆盖无需重建会话，本地终端不受影响；
     2. `TC-TERM-03 ~ 05`：旧版会话 JSON 缺省回退 `xterm-256color`、未知值回退不抛错、编码往返与 iCloud 脱敏后字段保留；
     3. `TC-TERM-06`：远端 terminfo 探测脚本在 `infocmp` 与无 `infocmp` 目录扫描（字母/十六进制两种布局）下均判定正确；
     4. `TC-TERM-07`：探测输出解析容忍 motd 噪音与 CRLF，无法判定时静默不提示；
     5. `TC-TERM-08`：「切换并重连」降级目标（`xterm-256color`/`linux`→`xterm`，`xterm`→`vt100`）不会回到缺失类型。
   - 任何单项未通过立即熔断打包流水线。

13. **现代终端协议、无代理容器运维、高级 SSH 选项与 SFTP 运维门禁 (RG-15: Modern Terminal, Agentless Containers, Advanced SSH & SFTP Ops Gate - 每版必测)**：
   - 每次发布新版本前，**必须无条件通过 `v1.24.0` 新增 4 大自动化测试套件（含 TC-V24-01 ~ TC-V24-20）**：
     1. `ModernTerminalProtocolTests`（`TC-V24-01 ~ 06`）：覆盖 OSC 52 解码/100KB 上限/160KB 未闭合流防护、`?` 剪贴板读取拒绝、`deny/ask/allow` 策略路由、DEC 2026 同步帧抑制与 120ms 看门狗自动释放、分片序列重装配、OSC 133 提示符书签导航与非零退出码输出提取；
     2. `AgentlessContainerOpsTests`（`TC-V24-07 ~ 11`）：覆盖 Docker/Podman 制表符输出解析与无引擎空态、容器 ID/Systemd Unit 注入拦截、核心 Systemd 服务（`sshd` 等）禁 stop 护栏、`exec`/`logs`/`journalctl` 与动态发现解析、无权限 stderr 透传；
     3. `SSHAdvancedOptionsTests`（`TC-V24-12 ~ 16`）：覆盖旧版 Session 向下兼容、多跳 `-J`/`-A`（仅交互 SSH，绝不下发至 `scp`）/`-C`/`ProxyCommand` 与环路检测、`~/.ssh/config` 首值优先语义、iCloud/`.aetherpack` 对 `ProxyCommand` 脱敏与 `jumpServerChain` UUID 重映射、App Store 沙盒校验告警；
     4. `SFTPOpsAndHighlightTests`（`TC-V24-17 ~ 20`）：覆盖含空格/引号/中文路径的 `.tar.gz`/`.zip` 打包解压安全转义、`find`/`grep -F` 远端搜索命令构建与冒号保真解析、`SyntaxHighlighter` 对 YAML/JSON/Shell/Dockerfile/Nginx 高亮识别与 >512KB 自动降级耗时断言（<5ms）。
   - 任何单项未通过立即熔断打包流水线。

14. **v1.32.0 全链路顺滑与安全闭环门禁 (RG-16: v1.32.0 Full-Lifecycle Smoothness & Security Gate - 每版必测)**：
   - 每次发布新版本前，**必须无条件通过 `v1.32.0` 新增 4 大自动化测试套件（23 项测试覆盖 `TC-V32-01 ~ TC-V32-20`）**：
     1. `V32MonitorAndReconnectTests`（6 项）：覆盖网络休眠唤醒错峰自愈与 sanitized tmux 恢复、持久化监控单流帧边界与防孤儿机制、多挂载点磁盘 IO/GPU 采集及 Benchmark 5 吞吐、远程日志增量过滤防抖、多跳跳转链超时防静默降级、以及 SFTP FilePromise 取消与 `TransferManager` 同步（`TC-V32-06 ~ 09`, `TC-V32-18`）；
     2. `V32OpsWorkflowTests`（3 项）：覆盖侧栏智能筛选/置顶排序/快速直连保存、`BatchOutputClusterer` 批量输出聚类 Diff 与状态栏隧道摘要格式化、以及生产 tier 防护/响应式弹窗尺寸与命令面板动作（`TC-V32-14`, `TC-V32-15`, `TC-V32-19`）；
     3. `V32TerminalReflowAndShellTests`（9 项）：覆盖软硬换行无损复制、双向缩放 Reflow 与提示符书签同步、大批量写入 Reflow 性能与内存边界、本地/远端内存级 Shell 集成注入（含用户先输入及备用屏防误注入护栏）、多行粘贴与生产环境高危粘贴防护、以及跨模块设置联动（`TC-V32-01 ~ 05`, `TC-V32-12 ~ 13`）；
     4. `V32TriggerAndURLSecurityTests`（5 项）：覆盖触发器 CRUD/预设/正则沙盒预览、会话新字段/批量模板/iCloud 增量同步与 `AppSettings`、`IncomingURLRouter` 注入拦截与锁屏延后路由、以及设置 6 标签页布局与 `L10n` 合规（`TC-V32-10 ~ 11`, `TC-V32-16 ~ 17`, `TC-V32-20`）。
   - 任何单项未通过立即熔断打包流水线。

15. **v1.33.0 ZMODEM、Kitty 键盘协议、TUI 宽度与无代理 Kubernetes 运维门禁 (RG-17: v1.33.0 ZMODEM, Kitty Keyboard Protocol, TUI Width & Agentless Kubernetes Ops Gate - 每版必测)**：
    - 每次发布新版本前，**必须无条件通过 `v1.33.0` 新增 4 大自动化测试套件（36 项测试）**：
      1. `V33ZmodemTests`（13 项）：覆盖 CRC-16-XMODEM / CRC-32 向量校验、HEX / BIN16 / BIN32 帧编解码、`ZDLE` 全字节转义、分片字节边界探测与普通终端输出直通、内存环回多文件收发、`rz` 上传触发、`ZRPOS` 断点恢复、路径穿越拦截、大小上限、` (1)`/`(2)` 防覆盖后缀、`5×CAN + 5×BS` 取消恢复及畸形流容错；
      2. `V33KittyAndTUITests`（9 项）：覆盖 Kitty 标志位掩码裁剪、主/备用屏栈隔离与 `RIS` 重置、`CSI` 分片序列重装配、5 项增强标志编码与 `flags == 0` 传统回退、`modifyOtherKeys` 优先级，以及 CJK / Variation Selector / ZWJ / 组合附标 / 框线 TUI 对齐；
      3. `V33KubernetesOpsTests`（8 项）：覆盖 `custom-columns` / `-o wide` Pod 解析、Context 与 Namespace 解析、防注入白名单、多容器日志与 `kubectl exec` 构建、`kube-system` 受保护命名空间护栏、无 `kubectl` / 无 `kubeconfig` 降级及实时日志流与视图实例化；
      4. `V33IntegrationTests`（6 项）：覆盖 `AppSettings.zmodemEnabled` 持久化与重置、`NativeSSHSession` ZMODEM 门控与防覆盖收发、`TerminalPaneItem` 进度/取消序列、`NativeTerminalView` Kitty 编码/回退与查询响应、`TerminalPaneItem` 查询响应回传及 `ProcessInspectorView` Kubernetes 标签页集成。
    - 任何单项未通过立即熔断打包流水线。

---

## 🔏 五、构建、Apple 签名与安全公证规范 (Code Signing Standards)

1. **架构原生针对性**：
   - 面向 Apple Silicon (arm64) 架构独立编译生产级可执行文件，开启完整编译器优化（`-O`）。
2. **Hardened Runtime 与 Developer ID 官方签名**：
   - 签名证书必须为官方证书：`Developer ID Application: YanNan Chen (5984KQD4D7)`；
   - 必须为所有附带独立工具（如 `sshpass`）及主应用执行完整的深层递归签名；
   - 签名校验断言：
     ```bash
     codesign --verify --deep --strict --verbose=2 /path/to/AetherTerm.app
     ```
     必须输出 `valid on disk` 且 `satisfies its Designated Requirement`。
3. **安全分发校验**：
   - 每次打包必须同时产出 `.dmg` 磁盘镜像、`.tar.gz` 独立包以及 `SHA256SUMS.txt` 校验清单。

---

## 📝 六、CHANGELOG 维护规范 (Standard Release Notes)

每次发布必须在 `CHANGELOG.md` 顶端依序记录更新条目，并统一采用以下分类结构：
- **✨ 新增特性 (Features)**：具体功能技术说明与用户获益；
- **⚡️ 体验优化 (Improvements)**：UI/UX 微调、性能提升与交互改进；
- **🐞 问题修复 (Bug Fixes)**：具体异常现象、排查根因与底层修复方案；
- **🧪 质量门禁与性能对比 (Verification & Benchmarks)**：测试用例数量、通过率与 Benchmark 实测数据。

---

## 🔄 七、标准发布流水线执行清单 (Release Execution Checklist)

每次准备发布新版本时，AI 助手严格按以下顺序自动化执行：

1. `git status` 确认工作区干净，无未暂存残留；
2. 运行 `swift test` 确保 100% 通过测试门禁；
3. 更新 `CHANGELOG.md`，添加当前版本的完整更新日志；
4. 运行发布打包脚本：`APEX_SKIP_LOCAL_INSTALL=1 ./scripts/build_app.sh <VERSION> <BUILD>`；**严禁在发布流程中自动覆盖本机 `/Applications/AetherTerm.app`**（所有 `codesign`/`spctl`/`stapler` 校验均直接针对 `.build/AetherTerm.app` 与发布包执行；除非用户明确要求，否则本机由用户自行升级或通过应用内更新验证）；
5. 脚本自动完成：清理缓存 -> 测试门禁 -> Release 编译 -> 捆绑与 Info.plist 对齐 -> Developer ID 签名与公证 -> 深度验签（`.build/AetherTerm.app` 与发布包）-> 产出 DMG/tar.gz 与 SHA256SUMS（默认跳过 `/Applications` 覆盖安装）；
6. 提交 Git 变更：`git commit -m "chore(release): 发布 v<VERSION> 正式版"`；
7. 打带注释的 Git Tag：`git tag -a "v<VERSION>" -m "Release v<VERSION>"`；
8. **推送主干与 Tag 至 GitHub**：
   ```bash
   git push origin master && git push origin "v<VERSION>"
   ```
9. **创建 GitHub Release 并上传分发资产**：
   ```bash
   gh release create "v<VERSION>" \
     .build/AetherTerm-v<VERSION>-macos-arm64.dmg \
     .build/AetherTerm-v<VERSION>-macos-arm64.tar.gz \
     .build/SHA256SUMS.txt \
     --title "AetherTerm v<VERSION>" \
     --notes "..."
   ```
10. **在线更新全链路闭环验收门禁（每版必测）**：
    ```bash
    python3 scripts/verify_online_update.py <VERSION>
    ```
    断言 GitHub API 返回、分发包下载连通性、更新包解压验证、Bundle 规范及 SHA-256 清单 100% 绿色通过；
11. **官方网站同步核验**：
    确认官方网站触发同步并部署上线，核验 `releases.yaml` 与官网下载链接。

## 产品名称兼容

产品展示名为 AetherTerm，官网 id 为 aetherterm。源码仓库、Swift 模块、主可执行文件、Bundle ID、会话目录和钥匙串标识保留历史兼容值，详见 docs/branding.md。正式 DMG 使用 AetherTerm.app；tar 更新包保留旧更新器要求的 ApexTerm.app 内部目录。

## 每次发布后的磁盘清理（必须执行）
- 构建前检查本项目产物占用及磁盘可用空间；空间不足先清理已确认可删除的旧产物，不能继续堆积。
- 每次新版本发布并完成适用平台的签名公证、官网更新、应用内升级与功能验收后，必须清理本项目之前版本遗留的可再生成构建产物及测试临时文件，不能只发布不收尾，避免持续占用磁盘。
- 清理范围包括已确认归属本项目且不再使用的旧预览包、解包后的旧测试 App、旧构建中间产物、临时 DMG 挂载目录、重复下载和解压副本、测试夹具、测试进程及 VM 内对应临时文件。测试产生的偏好设置须恢复，临时挂载须卸载。仍在使用的构建和其他任务的环境不得清理。
- 清理前必须列出具体路径并检查实际内容、归属及用途，记录占用；禁止仅凭名称、版本号或宽泛通配符递归删除。用户已授权上述明确的项目构建与测试临时文件清理，无需逐次重复确认；归属或保留需求不明确的文件先确认。
- 源码、Git 历史、历版正式安装包与正式源码归档、签名及公证记录、必要的验收报告和发布截图必须保留；签名密钥、凭据、用户数据和其他项目文件禁止清理。删除旧构建目录时必须先将其中需要保留的正式产物及证据妥善归档并验证，不能整目录直接删除。
- 应用内升级验收所需的上一正式版本基线必须保留到升级测试通过；之后可以清理其解包和安装的测试副本，但保留正式安装包以便回归及回滚。当前版本仅保留必要的预览包、正式发布产物和验收证据，去除重复临时副本。
- 发布收尾必须验证保留产物可用、临时挂载已卸载、测试进程已退出、VM 环境已恢复，并报告清理路径、实际释放空间及当前磁盘剩余空间。未完成清理及验证，不得宣称发布流程全部完成。项目发布清理授权不改变应用面向用户的清理确认与安全规则。
