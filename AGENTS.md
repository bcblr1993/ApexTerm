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

### 0. TDD 先写测试再开发原则 (Test-Driven Development Rule — 长期强制执行)
- 任何新特性开发、协议增强或缺陷修复**必须严格遵循 TDD（Red → Green → Refactor）**：
  1. 先编写覆盖**正常路径、边界条件、异常容错与安全防线**的自动化测试（确保修复前/实现前可复现失败）；
  2. 再实现最小且干净的业务代码使测试 100% 变绿，且保持 Swift 6 零警告与零 `.plist` 测试残留；
  3. 同步将新增测试场景沉淀到 `TEST_SCENARIOS.md`（并视情况纳入对应发布质量门禁 `RG-*`），确保持续演进永不回归。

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
5. **在线更新门禁 (RG-07 - 每版必测)**：打标并创建 GitHub Release 后必须运行 `./scripts/verify_online_update.py <VERSION>`，校验 Releases API、Assets（DMG/tar.gz/SHA256SUMS.txt）、HTTP 200/302、解压 Bundle ID `com.apexterm.app` 与可执行权限及 SHA-256 逐字节对齐。
6. **窗口分屏磁吸与 UI 对齐门禁 (RG-08 - 每版必测)**：须通过 `TitlebarZoomAndUIRegressionTests`（`TC-WIN-01 ~ 08`），确保 `minWidth <= 640`/`minHeight <= 440`、16pt 网格（`ApexStyle.s4`）、顶部操作区右吸附与标题栏双击缩放。
7. **核心扩展能力门禁 (RG-09 - 每版必测)**：须通过 `SSHTunnelTests`（`TC-TUN-01 ~ 08`）、`QuickCommandBarTests`（`TC-CMD-01 ~ 08`）与 `CommandPaletteTests`（`TC-PAL-01 ~ 08`）。
8. **运维监控与安全审计门禁 (RG-10 - 每版必测)**：须通过 `ProcessInspectorTests`（`TC-PROC-01 ~ 08`，含核心进程/自身 Shell 保护）、`SSHKeyVaultTests`（`TC-KEY-01 ~ 08`，SHA256 指纹与 Keychain 隔离）与 `SessionAuditLoggingTests`（`TC-LOG-01 ~ 08`，ANSI 过滤/轮转/`⌘⌥C` 提取）。
9. **iCloud 同步门禁 (RG-11)**：须通过 `iCloudSyncTests`（`TC-ICLOUD-01 ~ 08`）：Payload Roundtrip、零明文脱敏、Smart Merge、Force Upload/Download 与损坏回滚。
10. **SSH 证书认证门禁 (RG-12)**：须通过 `SSHCertificateAuthenticationTests`（`TC-CERT-01 ~ 08`）：`-i`/`-o CertificateFile`、`~/.ssh/config` 解析、隧道证书、iCloud 脱敏与 `*-cert.pub` 自动发现。
11. **代码审查回归门禁 (RG-13 - 每版必测)**：须通过 `CodeReviewRegressionTests`（`TC-REV-01 ~ 20`）：证书/私钥口令判定与 sshpass `-P passphrase`、隧道凭据解析、`~/.ssh/config` 首值优先与 `Match` 隔离、编辑校验与分组归并、SemVer 预发布排序、无障碍标签与设置 6 标签不溢出、按钮动画不位移、主题对比度 ≥ 4.5:1、钥匙串引用沿用及弹窗对齐。
12. **终端类型与 terminfo 门禁 (RG-14 - 每版必测)**：须通过 `TerminalTypeTests`（`TC-TERM-01 ~ 08`）：按会话注入 TERM、兼容回退 `xterm-256color`、无 `infocmp` 目录探测、motd/CRLF 容错与安全降级目标。
13. **现代终端/容器/高级 SSH/SFTP 门禁 (RG-15 - 每版必测)**：须通过 `ModernTerminalProtocolTests`（OSC 52/DEC 2026/OSC 133）、`AgentlessContainerOpsTests`（Docker/Podman/Systemd 与 `sshd` 护栏）、`SSHAdvancedOptionsTests`（多跳 `-J`/环路/`-A` 禁入 `scp`/`ProxyCommand` 脱敏/沙盒校验）与 `SFTPOpsAndHighlightTests`（打包解压转义/`find`/`grep -F`/大文件高亮降级 <5ms）。
14. **v1.32.0 全链路顺滑与安全门禁 (RG-16 - 每版必测)**：须通过 `V32MonitorAndReconnectTests`、`V32OpsWorkflowTests`、`V32TerminalReflowAndShellTests`、`V32TriggerAndURLSecurityTests`（23 项覆盖 `TC-V32-01 ~ 20`：休眠错峰自愈、持久监控单流、多挂载点/GPU、Reflow/Shell 集成、高危粘贴与 `[PROD]` 护栏、触发器、URL 注入拦截与锁屏延后）。
15. **v1.33.0 ZMODEM/Kitty/TUI/K8s 门禁 (RG-17 - 每版必测)**：须通过 `V33ZmodemTests`、`V33KittyAndTUITests`、`V33KubernetesOpsTests`、`V33IntegrationTests`（36 项：CRC/ZDLE/ZRPOS/防穿越、Kitty 5 标志栈与宽字符/TUI 框线、无代理 K8s 与 `kube-system` 护栏及集成接线）。
16. **主流终端/SSH 客户端全场景合规门禁 (RG-18 - 每版必测)**：须通过 `MainstreamVTConformanceTests`（`TC-VT-01 ~ 12`）、`MainstreamClientParityGapTests`（12 项）与 `V36*`（`V36CoreSecurityAndFeaturesTests`、`V36SSHAndZmodemReliabilityTests`、`V36IntegrationAndUITests`）；设置 `APEX_LIVE_SSH_HOST`/`APEX_LIVE_SSH_USER` 时可选运行 `LiveServerComprehensiveE2ETests`（`TC-LIVE-01 ~ 16`，严禁硬编码凭据，未设置自动 `XCTSkip`）。
17. **多源云同步可靠性与字体排版门禁 (RG-19 - 每版必测)**：须通过 `MultiSourceSyncAndReliabilityTests`（24 项：iCloud/SFTP/GitHub 三源路由、多轮零丢单、并发合并、同步中本地编辑保留、本机凭据/`proxyCommand` 保留、写失败隔离、`.corrupted` 备份、4s 防抖推送与防回环、定时调度、GitHub SHA 锁/409/422/401/403、SFTP 路径安全与原子写入、标题栏状态胶囊及纯钥匙串隔离）、`SyncSwitchControlTests`（`TC-SYNCSW-01 ~ 07`：总开关与独立开关持久化、状态保留、并行同步、单源故障隔离与防抖阻断）、`BitwardenSyncTests`（`TC-BW-01 ~ 10`：RFC 9106 Argon2id/PBKDF2/AES-CBC-HMAC、自托管 Vaultwarden 直连、可选 SSH 密码/私钥加密同步与跨源零泄漏）与 `TypographyAndFontScaleTests`（5 项：`9–32pt` 缩放、5 档字重与粗体派生、4 档 `UIFontScale`、持久化与重置，零 `.plist` 残留）。
18. **菜单栏快捷连接、本地 Shell 档案与 SFTP 预览对比门禁 (RG-20 - 每版必测)**：须通过 `V37MenuBarAndLocalShellTests`（本地 Shell 预设/路径安全回退、应用锁防护菜单栏面板与单次事件消费）与 `V37SFTPQuickLookAndCompareTests`（`TC-V37-SFTP-01 ~ 08`：Quick Look 缓存隔离清理、O(N) 目录差异对比同步及万级列表 `<15ms` 极速解析）。
19. **VT220/xterm 协议完备性、提示符巡航、动态标题与命令块排障门禁 (RG-21 - 每版必测)**：须通过 `V38VTCompletenessAndPromptNavTests`（`DEC ?1004` 焦点报告去重隔离、`DEC ?7` `DECAWM`、`DEC ?6` `DECOM`、`HTS`/`TBC`/`CHT`/`CBT` 位图制表位、`OSC 0/2` 动态标题与 `⌘↑`/`⌘↓` 提示符跳转）与 `V38TerminalTitleAndOutputFilterTests`（动态标题净化/重复抑制、`CommandBlockInspectorModel` 失败筛选/跨输出检索/收藏与脱敏排障 Markdown 导出）。
20. **WebDAV 私有云同步、一键端口转发与五阶段 SSH 连接诊断门禁 (RG-22 - 每版必测)**：须通过 `V39WebDAVSyncTests`（`TC01 ~ 10`：HTTPS/回环校验、防穿越、Basic/Bearer 钥匙串隔离、幂等 `MKCOL`、`ETag`/`If-Match` `412` 乐观锁、`.corrupted` 备份与双设备 Smart Merge）与 `V39PortForwardAndDoctorTests`（`TC-V39-01 ~ 11`：通配符地址归一、无冲突本地端口分配与复用、安全浏览器 URL、五阶段非阻塞 SSH 诊断与脱敏 Markdown 报告）。
21. **核心 UI 排版、侧边栏约束与更新弹窗防裁切门禁 (RG-23 - 每版必测)**：须通过 `UILayoutPolishRegressionTests`（`TC-UI-POLISH-01 ~ 09`）、`UIQualityOverhaulTests` 与 `V321UpdaterSignatureTests`，覆盖多源云同步四源两栏对齐与 `Text(verbatim:)` 防占位蓝链、SFTP/操作习惯 `ApexStepperRow`、`SSHKeyImportSheetView` 零重复标签、`SessionEditModal` 四种认证模式与克隆态、`AboutView` 特性胶囊单行等高、`SidebarView` `.collapsible(false)` 零悬停漂移与 `.navigationSplitViewColumnWidth(min: 200, ideal: 252, max: 300)`，以及 `UpdateSheetView` 全 8 状态固定尺寸零裁切与 `ReleaseInfo.sanitizedReleaseNotes` 剥离 `<!-- aethernative ... -->` 隐藏元数据；涉及界面变更发布前须运行 `./scripts/capture_ui_previews.sh` 完成核心页面实机截图自检（验证完成后清理临时截图目录）。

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
9. **创建 GitHub Release 并上传分发资产**：先将中英文简介及逐项更新说明写进发布说明文件的隐藏 `<!-- aethernative ... -->` YAML 区块（`summary.zh/en`、`notes[].title.zh/en`、`notes[].items[].zh/en`），用 `ruby scripts/check_site_release_notes.rb < release-notes.md` 检查；缺失时补齐再发布。
   ```bash
   gh release create "v<VERSION>" \
     .build/AetherTerm-v<VERSION>-macos-arm64.dmg \
     .build/AetherTerm-v<VERSION>-macos-arm64.tar.gz \
     .build/SHA256SUMS.txt \
     --title "AetherTerm v<VERSION>" \
     --notes-file release-notes.md
   ```
10. **在线更新全链路闭环验收门禁（每版必测）**：
    ```bash
    python3 scripts/verify_online_update.py <VERSION>
    ```
    断言 GitHub API 返回、分发包下载连通性、更新包解压验证、Bundle 规范及 SHA-256 清单 100% 绿色通过；
11. **官方网站同步核验**：
    确认官方网站触发同步并部署上线，核验 `releases.yaml`、中英文版本页的简介与更新说明、官网下载链接。发布/编辑 Release 或手动同步时，GitHub Actions 会检查双语元数据，缺失则在运行日志和摘要中提醒，不阻断原有下载同步。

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
