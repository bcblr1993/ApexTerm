# ApexTerm 全量版本发布测试规范与验收场景矩阵 (TEST_SCENARIOS)

> **发布准则**：本规范参考 GitHub 知名开源终端 **electerm**、**FinalShell**、**Termius**、**Tabby** 等主流 SSH 终端软件的核心功能架构与生产事故复盘整理。
> **每次正式版本发布前，必须完整通过本测试矩阵中的所有 P0（阻塞级）与 P1（严重级）场景。若有任意一项 P0 失败，严禁打包发布！**

---

## 一、 测试分级与发布门禁机制 (Release Gates)

| 等级 | 标识 | 定义 | 发布门禁要求 |
| :--- | :--- | :--- | :--- |
| **P0** | 🔴 阻塞 (Blocker) | 导致软件崩溃、数据丢失、SSH 连不上、密码泄露、UI 卡死、无法退出的致命问题 | **100% 通过**，0 容忍 |
| **P1** | 🟠 严重 (Critical) | 核心功能受损、终端花屏、乱码、SFTP 传输失败、快捷键失效、内存泄漏 | **100% 通过** |
| **P2** | 🟡 一般 (Major) | 次要功能异常、边缘格式解析偏差、文案缺失、样式轻微错位 | 允许有已知排期，通过率 ≥ 95% |
| **P3** | 🟢 轻微 (Minor) | 提示细节、操作手感优化、极端低频场景建议 | 不阻塞发布，纳入后续迭代 |

---

## 二、 全量核心测试场景矩阵 (9 大维度 100 个核心测试用例)

### 模块 1：SSH 连接与多模态身份认证 (SSH Connection & Authentication)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 |
| :--- | :--- | :---: | :--- | :--- |
| **TC-SSH-01** | 标准密码认证 | P0 | 输入常规主机 IP、端口 22、用户名及字母数字密码连接 | 握手顺畅，1 秒内成功获取远端 Shell 提示符 |
| **TC-SSH-02** | 复杂特殊字符密码登录 | P0 | 密码包含 `!@#$%^&*()_+~|}{[]:;?><,./'"`、空格、中文或超长 64 位 | 密码传参无转义截断，安全入库钥匙串并成功登录 |
| **TC-SSH-03** | RSA 私钥认证 | P0 | 配置 OpenSSH 格式或 PEM 格式 RSA 私钥 (2048/4096 位) | 免密直连成功，无需输入密码 |
| **TC-SSH-04** | Ed25519 现代私钥认证 | P0 | 配置 OpenSSH Ed25519 格式私钥连接现代 Linux (Ubuntu 22.04+) | 正常完成椭圆曲线非对称密钥协商并登入 |
| **TC-SSH-05** | 口令保护私钥 (Passphrase) | P1 | 加载带 Passphrase 密码保护的私钥文件连接 | 弹出输入 Passphrase 弹窗，输入正确登入；输入错误提示重试；取消中止连接 |
| **TC-SSH-06** | macOS Keychain 凭据隔离 | P0 | 添加会话保存密码，重启 App 后重新连接 | 密码从系统钥匙串安全解出，不写明文 sessions.json，无二次输入密码弹窗 |
| **TC-SSH-07** | 非标准 SSH 端口 | P0 | 连接配置在 `2222`、`52022` 等高位自定义端口的服务器 | 正确建立 TCP 连接与 SSH 隧道，无端口阻断 |
| **TC-SSH-08** | IPv6 地址直连 | P1 | 输入标准 IPv6 格式地址（如 `[2001:db8::1]` 或纯文本） | 正确解析 IPv6 路由并发起 SSH 握手 |
| **TC-SSH-09** | 域名与 `/etc/hosts` 解析 | P1 | 使用 `example.com` 或本地 `/etc/hosts` 自定义别名主机名连接 | 本地 DNS/hosts 解析正常并连接成功 |
| **TC-SSH-10** | 跳板机 / 堡垒机连接 (JumpHost) | P1 | 配置 `ProxyJump` 跳板机（A 跳 B）后连接内网目标服务器 | 成功穿透跳板机，终端呈现目标内网机器提示符 |
| **TC-SSH-11** | SOCKS5 / HTTP 局部代理透传 | P1 | 配置应用代理服务器连接受限内网节点 | 流量经代理协议路由转发并成功登录 |
| **TC-SSH-12** | 首次连接 Host Key 指纹确认 | P0 | 首次连接未知主机，触发 `known_hosts` 指纹验证 | 弹出指纹比对提示（SHA256:xxx），确认后记录，不再重复提示 |
| **TC-SSH-13** | 中间人攻击防范 (Host Key 变更) | P0 | 目标机重装导致 Host Key 变化时连接 | 立即弹出醒目红色安全拦截警报，阻止连接，防止 MITM 篡改 |
| **TC-SSH-14** | 异常连接超时防护 | P0 | 输入一个不可达的保留 IP (如 `192.0.2.1`) 或已被防火墙静默丢弃的 IP | 5 秒后抛出明确超时提示，UI 线程绝对不可转圈卡死 |
| **TC-SSH-15** | 心跳保活与睡眠唤醒重连 | P0 | 持续挂机 30 分钟 / MacBook 盖盖休眠 10 分钟后开盖 | 自动发送 KeepAlive 保活不掉线；若已断网，UI 显式标明断开并提供一键重连 |

---

### 模块 2：终端模拟引擎与渲染 (Terminal Emulation & Rendering)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 |
| :--- | :--- | :---: | :--- | :--- |
| **TC-TERM-01** | ANSI 16 色与粗体高亮 | P0 | 执行 `msgcat --color=test` 或基础 ANSI 测试脚本 | 16 种色彩渲染无色偏，粗体亮色对比分明 |
| **TC-TERM-02** | ANSI 256 色色板渲染 | P0 | 运行 `curl -sL https://raw.githubusercontent.com/chriskempson/base16-shell/master/profile_helper.sh` | 256 色阶平滑过渡，无黑块或颜色错位 |
| **TC-TERM-03** | 24-bit TrueColor (全彩) | P1 | 运行 `printf "\x1b[38;2;255;100;0mTRUECOLOR\x1b[0m\n"` 及渐变脚本 | 真实 1670 万色平滑渐变输出，无色阶断层 |
| **TC-TERM-04** | 文本样式修饰 | P1 | 输出下划线、斜体、删除线、反白 (Reverse) 字符 | AppKit/SwiftUI 文本容器精准渲染修饰样式 |
| **TC-TERM-05** | 备用屏幕缓冲区 (Alternate Screen) | P0 | 打开 `vim /etc/hosts`、`htop`、`tmux`、`less`，随后按 `:q` 退出 | 退出后瞬间还原进入前的终端历史，无残影或多余空行 |
| **TC-TERM-06** | 窗口动态缩放 (SIGWINCH 信号) | P0 | 左右拖拽调整窗口大小、分屏或全屏切换 | 远端 PTY 即时接收新行列数值，全屏程序重排自适应，无错位换行 |
| **TC-TERM-07** | CJK (中日韩) 双宽字符与标点 | P0 | 输出大量中文、日语假名、全角标点，输入光标移动穿透 | 中文字符占 2 个半角宽度，光标严格对齐，不发生字符撕裂 |
| **TC-TERM-08** | Emoji 与 Nerd Font / Powerline 图标 | P1 | 输出 `🚀⚡💻` 及 Oh-My-Zsh git 分支箭头、开发图标 | 图标居中显示、字距正常，无重叠或显示为问号方块 |
| **TC-TERM-09** | 中文输入法 (IME) 上屏与候选 | P0 | 使用系统原生拼音输入法输入长中文句子 | 候选词框定位准确，输入过程中无幽灵字符，回车/空格正常上屏 |
| **TC-TERM-10** | 鼠标选择与系统剪贴板互通 | P0 | 鼠标拖拽选择文本、双击选单词、三击选行，按 Cmd+C 与 Cmd+V | 复制内容准确无乱码进入系统剪贴板，粘贴无截断 |
| **TC-TERM-11** | 括号粘贴保护 (Bracketed Paste) | P0 | 复制一段包含多行 `rm -rf` 或换行的脚本直接粘贴到终端 | 识别括号粘贴转义，不直接自动逐行触发回车执行，防误操作 |
| **TC-TERM-12** | 鼠标事件跟踪 (SGR Mouse Mode) | P1 | 在 `htop` 中鼠标点击列头排序，在 `mc` 中点击菜单 | 远程控制台准确捕获鼠标点击坐标与滚动动作 |
| **TC-TERM-13** | 环形滚动历史 (RingBuffer) 淘汰 | P0 | 设置最大滚动历史 5000 行，持续输出 100,000 行文本 | 旧日志平滑丢弃，总行数稳定在上限，内存稳定不爆炸 |
| **TC-TERM-14** | 清屏指令响应 | P0 | 执行 `clear`、`printf '\033c'` 以及按快捷键 Cmd+K | 终端视图与滚动条立即清空，光标归位至左上角 |
| **TC-TERM-15** | 终端光标多形态切换 | P2 | 切换光标为方块 (Block)、竖线 (Beam)、下划线 (Underline) | 光标样式随设置实时生效，闪烁动画平滑无掉帧 |

---

### 模块 3：SFTP 文件管理与双向数据同步 (SFTP & File Transfer)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 |
| :--- | :--- | :---: | :--- | :--- |
| **TC-SFTP-01** | 根目录与多层级深层浏览 | P0 | 导航至 `/`、`/var/log`、深层嵌套 10 层目录并返回 | 文件树加载完整，面包屑导航定位准确 |
| **TC-SFTP-02** | 软链接 (Symlink) 识别 | P1 | 浏览包含软链接的目录（如 `/bin` -> `usr/bin`） | 标识软链接图标，双击进入时能正确定位目标文件或目录 |
| **TC-SFTP-03** | 隐藏点文件 (.dotfiles) 显示 | P1 | 浏览用户主目录 `~`，查看 `.bashrc`、`.ssh` 等隐藏项 | 正确列出隐藏文件，支持按文件名过滤筛选 |
| **TC-SFTP-04** | 文件与目录权限查看/修改 | P1 | 右键查看文件属性，修改权限为 755 或 644 | 远端成功执行 chmod，文件列表属性即时刷新更新 |
| **TC-SFTP-05** | 基础文件系统操作 | P0 | 新建文件、新建文件夹、重命名、单文件删除、批量删除 | 操作完成无报错，文件列表即时同步刷新，删除有确认保护 |
| **TC-SFTP-06** | Finder 本地拖拽上传 | P0 | 从 macOS 桌面拖拽多个文件/大文件夹到 SFTP 视图 | 自动建立上传传输任务，目标路径完整，文件结构保持一致 |
| **TC-SFTP-07** | 一键下载至系统 Downloads | P0 | 选中远端文件，点击下载至本地「下载」目录 | 成功写入本地文件，校验文件大小与 MD5 完全一致 |
| **TC-SFTP-08** | 大文件传输稳定性 (1GB+ / 10GB+) | P0 | 上传/下载 5GB ISO 镜像文件 | 传输平稳，实时显示传输速度 (MB/s)、进度百分比与剩余时间，零 OOM 崩溃 |
| **TC-SFTP-09** | 传输中断与重连续传 | P1 | 在传输大文件到 50% 时模拟断网 3 秒后恢复 | 提示连接恢复，支持继续传输未完成数据，而非全部从零重传 |
| **TC-SFTP-10** | 同名文件覆盖冲突处理 | P1 | 上传同名文件到目标目录 | 弹出冲突处理弹窗（覆盖 / 跳过 / 重命名），行为符合选项 |
| **TC-SFTP-11** | 特殊字符与中文路径编码 | P0 | 上传名为 `测试 目录 #1 (v2.0) [正式].tar.gz` 的文件 | UTF-8 编码传输完整，无路径解析截断或乱码文件名 |
| **TC-SFTP-12** | 终端目录与 SFTP 联动 (OSC 7 / 633) | P1 | 在终端输入 `cd /tmp` 或 `cd /etc/nginx` | SFTP 面板自动跟随跳转至终端当前路径 |
| **TC-SFTP-13** | 轻量内置编辑器快速修改 | P1 | 双击远程文本文件 (如 `nginx.conf`)，编辑内容并 Cmd+S 保存 | 安全写入远端文件，自动备份，无需繁琐下载到本地再上传 |

---

### 模块 4：会话与资产管理系统 (Session Management & Sidebar)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 |
| :--- | :--- | :---: | :--- | :--- |
| **TC-SESS-01** | **首次安装开箱洁净度 (Clean Slate)** | **P0** | 彻底清空数据目录全新启动应用 | **绝对不出现任何开发者的测试机、内网 IP (`100.64.x.x`) 或演示机器** |
| **TC-SESS-02** | 空白状态交互 (Empty State) | P1 | 在无任何会话时观察侧边栏 | 展示优雅的占位图标与文案，点击引导按钮顺畅唤起新建弹窗 |
| **TC-SESS-03** | 会话增删改查 (CRUD) 闭环 | P0 | 新建会话、修改主机/端口/账号、删除会话 | 数据准确落地 `sessions.json`，侧边栏即时响应更新 |
| **TC-SESS-04** | 会话快速克隆 (Duplicate) | P1 | 右键现有会话选择“复制会话” | 自动生成 `(副本)` 后缀会话，保留所有配置项供快速微调 |
| **TC-SESS-05** | 自定义分组与层级折叠 | P1 | 创建不同分组（生产环境/测试环境），折叠/展开分组 | 分组内机器准确收纳，折叠状态在切换标签后保持持久 |
| **TC-SESS-06** | 毫秒级多维度搜索过滤 | P0 | 在搜索框输入名称、IP 片段、标签或端口 | 列表实时毫秒级过滤呈现匹配项，清空搜索还原完整树 |
| **TC-SESS-07** | 会话配置安全导出与导入 | P1 | 将会话导出为 JSON 文件，清空后重新导入 | 资产配置无损还原，敏感密码安全脱敏或加密保存 |
| **TC-SESS-08** | 标签与机器状态高亮指示灯 | P2 | 给主机设置不同主题颜色（红/橙/绿/蓝） | 侧边栏及终端标签页准确显示对应机器颜色标识，便于环境识别 |
| **TC-SESS-09** | 防误删二次确认 | P1 | 点击删除正在使用或配置完整的会话 | 弹出模态二次确认弹窗，必须显式确认才执行物理删除 |

---

### 模块 5：进阶生产力工具 (Productivity & Advanced Tools)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 |
| :--- | :--- | :---: | :--- | :--- |
| **TC-PROD-01** | 快捷命令片段 (Snippets) 一键执行 | P1 | 自建常用诊断命令（如 `df -h`、`docker ps`），点击运行 | 快速将命令无缝发送至当前焦点终端并执行输出 |
| **TC-PROD-02** | 模板变量动态插值替换 | P1 | 创建包含 `{{host}}`、`{{user}}` 的参数化快捷命令 | 点击运行时自动替换为当前活动会话的实际主机与用户名 |
| **TC-PROD-03** | 关键词高亮智能触发器 (Triggers) | P0 | 终端输出包含 `error`、`failed`、`exception` 或 IPv4 地址 | 关键词自动以醒目红色/蓝色背景高亮显示，正则匹配无遗漏 |
| **TC-PROD-04** | 多标签页高效管理 | P0 | Cmd+T 新建标签，按 Cmd+1~9 快速在多个活动会话间切换 | 标签切换毫秒级响应，各终端独立输入输出，无串流干扰 |
| **TC-PROD-05** | 活动会话防误关闭保护 | P0 | 在有正在前台运行命令（如 `ping`、`top`）的标签上按 Cmd+W | 弹出防误触弹窗提示，确认关闭后才断开连接释放资源 |
| **TC-PROD-06** | 键盘广播多路同屏执行 (Broadcast) | P0 | 打开 3 个同环境终端，开启广播输入栏输入 `uptime` | 回车后 3 个终端同时收到命令并同步输出执行结果 |
| **TC-PROD-07** | 无代理 (Agentless) 性能监控探针 | P0 | 连接标准 Linux/macOS 服务器，开启性能监控胶囊 | 无需在目标机安装任何 agent，自动采集 CPU%、内存使用、磁盘及上下行网速 |
| **TC-PROD-08** | 端口转发与 SSH 隧道 (-L / -R / -D) | P1 | 配置本地端口 8080 映射远端内网 80 服务 | 本地浏览器访问 `http://localhost:8080` 成功穿透访问远端内网服务 |
| **TC-PROD-09** | 终端会话日志落盘导出 | P2 | 点击导出当前会话完整交互历史 | 生成标准 UTF-8 文本或 HTML 格式日志文件 |

---

### 模块 6：UI / UX 与 macOS 原生系统适配 (UI, UX & macOS Integration)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 |
| :--- | :--- | :---: | :--- | :--- |
| **TC-UI-01** | 深色 / 浅色模式原生无缝切换 | P0 | 在 macOS 系统设置中切换 Dark / Light 模式 | 界面文字、背景色、分割线、侧边栏即时自适应，无反白或文字不可读 |
| **TC-UI-02** | Retina 高分屏高刷 (120Hz ProMotion) | P0 | 在 MacBook Pro Liquid Retina XDR 屏幕上滚动大量文本 | 文本边缘极度锐利，无模糊晕色，滚动 120 FPS 丝般顺滑 |
| **TC-UI-03** | 外接 4K 显示器拖拽跨屏 | P1 | 将 App 窗口从笔记本屏幕拖拽到外接 4K 显示器并缩放 | 字体渲染 DPI 即时适配，无字体骤然变大或模糊现象 |
| **TC-UI-04** | macOS 原生标准快捷键 | P0 | 验证 Cmd+C、Cmd+V、Cmd+W、Cmd+Q、Cmd+F、Cmd+K 行为 | 快捷键严格遵循 macOS 人机交互准则 (HIG)，无按键冲突阻断 |
| **TC-UI-05** | 侧边栏与工作区分割条拖拽 | P1 | 鼠标拖拽调整侧边栏宽度，双击快速折叠 | 拖拽手势跟手顺畅，支持最小宽度与最大宽度限制 |
| **TC-UI-06** | 终端字体无级缩放 | P1 | 按 Cmd + '+' 放大，Cmd + '-' 缩小，Cmd + '0' 重置基准大小 | 终端行列尺寸根据字号变化即时触发重绘，字符不变形 |
| **TC-UI-07** | 异常错误友好中文提示 | P0 | 故意输入错误密码或无效 IP 测试报错弹窗 | 提示通俗易懂的中文诊断引导，严禁向普通用户抛出原始底层崩溃栈 |
| **TC-UI-08** | 焦点捕获与键盘导航 | P1 | 在弹出模态框中按 Tab 切换输入框，按 Esc 取消，按 Enter 提交 | 键盘焦点管理闭环，全键盘可操作 |

---

### 模块 7：性能压测、极限边界与稳定性场景 (Performance & Stress Testing)

| 用例 ID | 场景描述 | 压测手段与标准 | 预期达标基准 |
| :--- | :--- | :--- | :--- |
| **TC-PERF-01** | **海量字符洪峰冲刷测试 (Flood Test)** | 在终端执行 `yes "ApexTerm High Throughput Pipeline Stress Testing Payload"` 或 `find / -ls`，持续高频输出 60 秒 | 主线程绝对不可假死无响应，UI 帧率保持 ≥ 30 FPS，内存受限在 RingBuffer 范围内不无限制暴涨，随时按 `Ctrl+C` 立即停止 |
| **TC-PERF-02** | **高频刷新复杂控制流压测** | 执行 `cmatrix`、`htop -d 1` 或 `glances` 持续运行 30 分钟 | GPU 显存占用平稳，CPU 使用率低于 15%，无丢行或控制符解析错乱 |
| **TC-PERF-03** | **7x24 小时长时间保活无泄漏** | 保持 3 个活动会话挂机 24 小时，定时运行健康探针 | 驻留内存 (RSS) 增幅低于 20MB，0 内存泄漏 (Zero Leaks)，连接持续保活 |
| **TC-PERF-04** | **高并发多会话同时运行** | 同时打开 20 个活动 SSH 终端并发执行 `top` | App 总 CPU 占用低于 30%，内存低于 350MB，各标签响应延迟 < 20ms |
| **TC-PERF-05** | **极端弱网与丢包仿真** | 使用网络环境调节器模拟 300ms 延迟 + 25% 随机丢包 | 键盘敲击具有按键回显保护缓冲，SFTP 具备断线重连，不崩溃抛错 |
| **TC-PERF-06** | **冷启动与就绪响应时间** | 彻底杀掉进程后点击应用图标冷启动 | 到达可交互主界面时间 < 0.8s，启动瞬时无白屏闪烁 |
| **TC-PERF-07** | **后台待机功耗与能耗指标** | 将应用置于后台最小化待机 1 小时 | 待机 CPU 占用 < 0.2%，定时器唤醒频率 (Idle Wakeups) < 10 次/秒 |
| **TC-PERF-08** | **5 万行超大文本瞬时粘贴** | 剪贴板放入 50,000 行纯文本一次性粘贴到终端 | 启动缓冲分片写入管道，界面出现加载进度，绝对不抛 OOM 闪退 |

---

### 模块 9：本地终端与系统原生 Shell 集成 (Local Terminal & System Shell Integration)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 |
| :--- | :--- | :---: | :--- | :--- |
| **TC-LOC-01** | 默认登录 Shell 探测与启动 | P0 | 打开本地终端，检查调用的系统 Shell | 准确读取 `$SHELL`（默认 `/bin/zsh`），以登录 Shell 模式启动，50ms 内获取提示符 |
| **TC-LOC-02** | 环境变量继承与设置 | P0 | 在本地终端执行 `echo $TERM $COLORTERM $LANG` | 正确包含 `xterm-256color`、`truecolor`、`en_US.UTF-8` 及用户的完整系统 PATH |
| **TC-LOC-03** | 初始工作目录 (CWD) 设置 | P0 | 本地终端启动后执行 `pwd` | 默认定位在当前用户主目录 (`~` / `$HOME`) 或指定的工作区路径 |
| **TC-LOC-04** | PTY 双向输入输出与回显 | P0 | 输入命令、方向键移动、Ctrl+C 中断、中文与标点输入 | 字符无乱码、不丢字、中断信号生效，上屏平滑无卡顿 |
| **TC-LOC-05** | 本地文件系统浏览器秒级加载 | P0 | 联动开启底部文件面板浏览本地目录 | 使用原生文件系统 API 毫秒级展示文件列表，图标与权限识别准确 |
| **TC-LOC-06** | 本地文件操作 CRUD 闭环 | P0 | 在文件面板中新建文件/目录、重命名、删除本地文件 | 本地物理文件真实变动，列表即时同步刷新，删除二次确认有效 |
| **TC-LOC-07** | 本地 Shell 正常退出与断开处理 | P0 | 在本地终端中输入 `exit` 或按 Ctrl+D | PTY 正常关闭，会话状态更新为已断开，支持一键重新连接 |
| **TC-LOC-08** | 会话配置向下兼容性 | P0 | 反序列化历史未包含 `sessionType` 字段的 `sessions.json` | 100% 成功解析且自动归为 `.ssh` 远程会话，无任何反序列化报错 |
| **TC-LOC-09** | 本地会话分屏与多标签混合并存 | P1 | 本地终端与远程 SSH 终端同屏分屏或在不同标签页并存 | 各自 PTY 隔离运行，输入输出与尺寸缩放完全独立互不影响 |
| **TC-LOC-10** | 多会话广播兼容性 | P1 | 开启广播栏向同时包含本地终端与 SSH 终端的所有会话广播指令 | 所有会话并行接收并执行指令，无挂死或死锁 |
| **TC-LOC-11** | 快捷键开箱即用一键新建 | P0 | 按快捷键 ⇧⌘T 或点击标签栏本地终端新建按钮 | 瞬间创建并聚焦新的本地终端标签页，无需填写任何连接配置 |
| **TC-LOC-12** | 本地系统指标采集适配 | P1 | 观察本地终端的顶部微型胶囊与指标详情 | 正确展示本地 Mac 的 CPU、物理内存与磁盘使用率，标明“本地会话” |
| **TC-LOC-13** | 本地文件系统异常路径与容错 | P1 | 访问不存在的路径、尝试向只读路径写入、无效的 chmod 八进制权限值 | 优雅抛出标准错误码与中文提示，严禁主线程闪退，保持 UI 稳定性 |
| **TC-LOC-14** | PTY 洪峰吞吐与非阻塞冲刷压测 | P0 | 在本地终端中高频产生海量字符输出（≥ 50KB / 1500+ 行） | Darwin PTY 读缓冲区非阻塞平滑消费，100% 完整接收，无死锁或内存溢出 |

#### 本地终端全量自动化测试场景执行与覆盖矩阵 (Local Terminal Test Matrix)

| 场景 ID | 测试场景描述 | 优先级 | 测试分层 | 对应自动化测试函数 (Automated Test Case) | 验证状态 |
| :--- | :--- | :---: | :---: | :--- | :---: |
| **TC-LOC-01** | 默认登录 Shell 探测与启动 | P0 | 单元测试 | `LocalTerminalSessionTests.testShellResolutionReturnsExecutable` | ✅ 100% Passed |
| **TC-LOC-02** | 环境变量继承与设置 (TERM/COLORTERM/LANG) | P0 | 集成测试 | `LocalTerminalSessionTests.testLocalTerminalEnvironmentAndOutput` | ✅ 100% Passed |
| **TC-LOC-03** | 初始工作目录 (CWD) 设置与路径波浪号展开 | P0 | 单元/集成 | `LocalTerminalSessionTests.testLocalTerminalWorkingDirectoryAndPathExpansion` | ✅ 100% Passed |
| **TC-LOC-04** | PTY 双向输入输出与回显 | P0 | 集成测试 | `LocalTerminalSessionTests.testLocalTerminalSessionConnectAndEcho` | ✅ 100% Passed |
| **TC-LOC-05** | 本地文件系统浏览器秒级加载与目录优先排序 | P0 | 单元测试 | `LocalTerminalSessionTests.testLocalDirectoryListing` | ✅ 100% Passed |
| **TC-LOC-06** | 本地文件操作 CRUD 闭环 (创建/重命名/权限/删除) | P0 | 单元测试 | `LocalTerminalSessionTests.testLocalFileOperationsCRUD` | ✅ 100% Passed |
| **TC-LOC-07** | 本地 Shell 正常退出与断开处理 (exit / Ctrl+D) | P0 | 集成测试 | `LocalTerminalSessionTests.testLocalTerminalShellExitHandling` | ✅ 100% Passed |
| **TC-LOC-08** | 会话配置向下兼容性 (旧版本 sessions.json 解码) | P0 | 单元测试 | `SessionTypeCompatibilityTests.testLegacySessionJSONDecodesAsSSHByDefault`<br>`SessionTypeCompatibilityTests.testLocalSessionCreationAndRoundtrip`<br>`SessionTypeCompatibilityTests.testSessionStoreAddAndFilterLocalSession` | ✅ 100% Passed |
| **TC-LOC-09** | 本地会话分屏与多标签混合并存 (水平/垂直) | P1 | 集成测试 | `LocalTerminalSessionTests.testLocalSessionSplitPaneCreationAndIndependence` | ✅ 100% Passed |
| **TC-LOC-10** | 多会话广播兼容性 (本地终端与 SSH 终端混合同步) | P1 | 并发测试 | `LocalTerminalSessionTests.testBroadcastWithMixedLocalAndRemoteSessions` | ✅ 100% Passed |
| **TC-LOC-11** | 快捷键开箱即用与工厂单例构造 | P0 | 单元测试 | `LocalTerminalSessionTests.testFactoryInstantiatesLocalSession`<br>`LocalTerminalSessionTests.testLocalSessionPropertiesAndDefaults` | ✅ 100% Passed |
| **TC-LOC-12** | 本地系统指标采集适配 (CPU/内存/磁盘瞬时采样) | P1 | 集成测试 | `LocalTerminalSessionTests.testLocalMetricsCollection` | ✅ 100% Passed |
| **TC-LOC-13** | 本地文件系统异常路径与权限容错 | P1 | 边界测试 | `LocalTerminalSessionTests.testLocalFileSystemEdgeCases` | ✅ 100% Passed |
| **TC-LOC-14** | PTY 控制信号中断 (Ctrl+C) 与非阻塞吞吐压测 | P0 | 压力测试 | `LocalTerminalSessionTests.testLocalTerminalInterruptSignal`<br>`LocalTerminalSessionTests.testLocalTerminalHighThroughputPTY` | ✅ 100% Passed |

---

### 模块 8：版本发布安全与打包门禁 (Release Gate Checklist)

每次准备打包新版本时，必须逐条对照以下 Checklist：

- [ ] **RG-01 自动化测试门禁**：运行 `swift test`，所有单元测试与集成测试必须 100% Passed。
- [ ] **RG-02 干净数据源审计**：
  - 检查 `SessionStore.swift`，确保 **没有任何自动注入的测试服务器**（如 `macmini-vm`、`100.64.x.x`、`k8s-prod-*`）。
  - 确保默认 `folders` 为 `[]`，默认 `snippets` 为 `[]`。
- [ ] **RG-03 生产模式编译校验**：执行 `swift build -c release` 零错误、零破坏性警告。
- [ ] **RG-04 Apple 官方代码签名合规**：
  - 检查 bundle 内部所有二进制与可执行文件（含 `ApexTerm` 与内嵌 helper）。
  - 执行 `codesign -vvv --deep --strict .build/ApexTerm.app` 必须输出 `valid on disk` 与 `satisfies its Designated Requirement`。
- [ ] **RG-05 安装包完整性验证**：
  - 校验生成的 `.dmg` 磁盘映像能否在全新的 macOS 机器上挂载并直接拖拽至 `/Applications` 运行。
  - 校验解压 `.tar.gz` 独立包能否直接双击启动。
- [ ] **RG-06 发布前 10 分钟快速冒烟测试 (Smoke Test)**：
  1. 打开全新打包的 App，确认侧边栏为空白引导页（或仅有用户自己的会话），无乱七八糟的 mock 数据。
  2. 新建一台真实 SSH 服务器并连接，确认 1 秒内进入终端。
  3. 执行 `ls -la`、`top`、`clear`，验证终端字符与清屏正常。
  4. 切换到 SFTP 面板，浏览并下载一个文件，验证下载正常。
  5. 验证快捷键 Cmd+W 关闭标签，Cmd+Q 正常退出应用。
- [ ] **RG-07 在线更新服务链路与发布物闭环校验 (Online Update & GitHub Release Gate - 每版必测)**：
  1. **远端 GitHub 发布状态验证**：必须成功通过 `git push origin master --tags` 与 `gh release create v<VERSION>`；
  2. **最新版本 API 可查性**：`https://api.github.com/repos/bcblr1993/ApexTerm/releases/latest` 必须正确返回匹配的目标版本号；
  3. **分发包连通性**：`.dmg` 与 `.tar.gz` 真实下载链接必须返回 HTTP 200/302，严禁 404；
  4. **解压与沙盒规范**：在线更新包内应用名必须为 `AetherTerm.app` 或 `ApexTerm.app`，Bundle ID 必须为 `com.apexterm.app`，主二进制具可执行权限；
  5. **自动化脚本一键验收**：执行 `python3 scripts/verify_online_update.py <VERSION>` 必须 100% Passed。

---

### 模块 10：在线更新与版本升级端到端场景矩阵 (Online Update Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-UPD-01** | GitHub Releases API 在线版本检测 | P0 | 客户端启动或手动触发“检查更新”，请求远端 GitHub Releases 接口 | 成功捕获最新 release 信息，准确识别版本号、发布日期与 Release Notes | `UpdateCheckTests.testGitHubReleaseAssetParsing`<br>`verify_online_update.py` |
| **TC-UPD-02** | 语义化版本比对逻辑 (SemVer Diff) | P0 | 比对本地版本与远端版本（如 `1.6.3` vs `1.7.0`，`v2.0.0` vs `1.9.9`） | 远端版本严格更新时流转至 `updateAvailable`；版本一致或更低时显示 `upToDate` | `UpdateCheckTests.testSemverComparison` |
| **TC-UPD-03** | 远程分发包资源优选与下载流控 | P0 | 解析 assets 列表，优选 macOS arm64 `tar.gz`（回退 `dmg`）并流式下载 | 准确读取文件大小，下载进度条 0%~100% 平滑更新，支持中途取消与重试 | `UpdateCheckTests.testStartInAppUpdateFlowWithProgressAndStaging` |
| **TC-UPD-04** | 更新包沙盒解压与签名安全校验 | P0 | 下载后自动在临时目录解压，校验 Info.plist 与主程序 Mach-O 结构 | 校验 Bundle ID 必须为 `com.apexterm.app`，主程序存在且具备可执行权限，否则抛错拦截 | `UpdateCheckTests.testRenamedAndLegacyUpdateBundlesAreAccepted`<br>`verify_online_update.py` |
| **TC-UPD-05** | 原子替换与重启安装 (Relaunch & Rollback) | P0 | 点击“重新启动并更新”，触发外部替换脚本，关闭旧进程，原子替换到 `/Applications` 并重启应用 | 目标应用安全替换为新版本，原旧版本进入 `/tmp` 回滚备份，重启后成功进入新版本终端，历史会话与钥匙串 100% 保持 | `UpdateCheckTests.testReplacementMigratesLegacyWithoutLosingRollbackOrSessionData` |

---

### 模块 11：macOS 原生窗口交互与 UI 像素级对齐 (Window Interaction & UI Alignment Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-WIN-01** | 标题栏/工具栏空白区域双击放大窗口 | P0 | 鼠标双击顶部工具栏中央空白区域（工作区标题右侧至操作按钮左侧） | 窗口触发 macOS 原生 `performZoom` 平滑放大至屏幕最大可用区域；再次双击平滑恢复原始窗口几何尺寸 | `TitlebarZoomAndUIRegressionTests.testTitlebarDoubleClickPerformsZoom` |
| **TC-WIN-02** | 双击标题栏交互控件不触发窗口缩放 | P0 | 鼠标快速连续双击复制会话按钮、分屏菜单、CPU 指标胶囊、文件面板开关或红黄绿交通灯 | 仅触发按钮或菜单本身的点击响应，严格不误触发窗口缩放 | `TitlebarZoomAndUIRegressionTests.testTitlebarEmptyAreaDetection` |
| **TC-WIN-03** | 系统双击标题栏偏好响应 (AppleActionOnDoubleClick) | P1 | 校验用户系统设置 `AppleActionOnDoubleClick` 为 "Minimize" 或 "None" 时的行为 | 为 "Minimize" 时窗口平滑最小化至 Dock；为 "None" 时静默无动作；为 "Maximize"/"Zoom"/默认时执行全屏缩放 | `TitlebarZoomAndUIRegressionTests.testTitlebarDoubleClickRespectsMinimizePreference`<br>`TitlebarZoomAndUIRegressionTests.testTitlebarDoubleClickRespectsNonePreference` |
| **TC-WIN-04** | 工具栏标题与工作区内容垂直基准对齐 | P1 | 启动应用并连接本地或 SSH 会话，观察工具栏标题、标签栏首项、终端 Prompt 与 SFTP 面板的左侧起始轴 | 工具栏会话标题 (`本地终端` / 主机名) 与下方标签页 (`● 本地终端 ×`)、终端 Shell 提示符、SFTP 面板垂直基准严格对齐（~16pt 起始），无紧贴分割线或错位突出现象 | `TitlebarZoomAndUIRegressionTests.testWorkspaceToolbarAlignedTitle` |
| **TC-WIN-05** | 侧边栏搜索头与会话列表行边距像素级对齐 | P1 | 观察侧边栏顶部搜索框、添加会话按钮 `+` 与下方会话列表项快捷连接按钮 `↗` 的右侧边距 | 侧边栏搜索头与列表内容统一采用 16pt 水平边距，操作按钮与会话名称垂直边缘完美对齐，无右侧凹凸差 | `TitlebarZoomAndUIRegressionTests` |
| **TC-WIN-06** | 工作区操作按钮区（复制/分屏/指标/文件）右侧吸附 | P0 | 观察顶部工具栏操作按钮（复制会话、分屏、CPU 指标胶囊、文件面板开关）在不同窗口宽度下的排布位置 | 操作按钮组始终位于窗口最右侧（trailing 端），与左侧会话标题之间保留宽阔的空白可点击区域，严禁挤压在左侧标题旁 | `TitlebarZoomAndUIRegressionTests.testWorkspaceActionControlsOnRightSide` |
| **TC-WIN-07** | 全局 UI 统一网格体系规范 (4pt/8pt Grid) | P0 | 审查侧边栏与工作区全组件水平边距（标头、搜索框、会话列表行、标签栏、广播条、SFTP 工具条、底部状态栏） | 全链路严格对齐 `ApexStyle.s4` (16pt) 水平基准线；本地终端与 SSH 会话统一采用标准 SessionRow 与 22x22 快捷连接按钮，无错位与右侧凸出悬挂 | `TitlebarZoomAndUIRegressionTests.testSidebarAndDetailViewDesignSystem16ptGrid` |
| **TC-WIN-08** | macOS 边缘吸附/半屏分屏平分 (Half-Screen Tiling & Snapping) | P0 | 拖动主窗口至屏幕边缘触发系统磁吸，或使用 macOS Sequoia 窗口分屏磁贴与第三方窗口管理器（Raycast / Rectangle / Magnet）执行 50/50 分屏 | 窗口最小尺寸限制降至 600x400pt（低于 1280x800 及 1440x900 屏幕半宽 640/720pt）；分屏时完美占据 50.0% 屏幕宽度与相邻窗口均分，彻底解决旧版本因 960pt 最小宽度硬编码导致分屏占用 66.5% 严重挤压相邻窗口的缺陷 | `TitlebarZoomAndUIRegressionTests.testWindowMinimumDimensionsSupportHalfScreenTiling` |
| **TC-WIN-09** | 工作区分隔条拖动稳定性 | P1 | 自动检查所有工作区分隔条的坐标系和起拖距离。手动在监控采样时左右拖动右侧面板、上下拖动 SFTP，并在终端分屏中慢拖、暂停、触及上下限后反向拖动和松手 | 起拖距离 ≤ 1pt，使用全局坐标。手动确认分隔条跟随指针，停止时不抖动，越界时保持尺寸限制，释放后不回跳 | `UILayoutPolishRegressionTests.testWorkspaceDividersTrackPointerInStableCoordinates` + 人工验收 |
| **TC-WIN-10** | 分隔条连续拖动与边界 | P1 | AppKit 向工作区发送逐点鼠标事件，交替慢拖、暂停、逆向和释放，检查终端视口和持久化次数。覆盖高度 0–2160pt、窄屏及分屏受限起点 | 视口误差不超过 0.5pt，松手只写一次，监控手柄不会被拖没，拖动和保存约束一致 | `WorkspaceResizeRegressionTests` |
| **TC-WIN-11** | 监控、文件与悬停 | P1 | 带采样数据的 160/240/372pt 监控栏与 240/320/680/880pt 文件栏，浅色和大字号深色 | 时间标签不重叠，图例不拆字，当前目录靠右可见，窄屏操作可以滚动，快捷命令与分隔条悬停不缩放 | `WorkspaceResizeRegressionTests`、预览截图 |

---

### 模块 12：极速生产力与高频交互打磨场景矩阵 (Productivity & Experience Polish Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-EXP-01** | 动态等宽字体枚举与 Nerd Font 识别 | P0 | 打开偏好设置“终端外观”面板，查看字体下拉列表；验证系统已安装的等宽字体（如 MesloLGS NF、Fira Code、Hack、JetBrains Mono、SF Mono 等）被准确检索并自动标记 `[Nerd Font]` / `NF` 徽标 | 彻底摆脱 6 个硬编码字体限制，自动发现并优先呈现精选等宽字体与已安装的 Nerd Fonts，选择后无缝实时应用 | `ExperiencePolishTests.testTerminalFontManagerEnumerationAndNerdFontRecognition` |
| **TC-EXP-02** | 标签页快捷循环切换 (Tab Cycling) | P0 | 打开多个终端会话标签页，使用快捷键 `⌘⇧]` (下一个)、`⌘⇧[` (上一个) 或 `⌃Tab` 连续切换 | 标签页严格按左右几何顺序循环切换，到达末端自动 wrap-around 循环回首个标签，焦点与对应终端/SFTP状态同步激活 | `ExperiencePolishTests.testTabCyclingNavigationPreviousAndNext` |
| **TC-EXP-03** | 终端多分屏全屏聚焦放大与无损还原 (Split Pane Zoom) | P0 | 在包含 2 个以上分屏窗格的标签页中，聚焦某一窗格并按下 `⌘⇧Enter` 或从菜单触发“全屏放大/恢复分屏”；再次按下或点击右上角还原胶囊 | 当前活动窗格平滑全屏独占整个终端展示区域（背景窗格无损正常收发后台数据流）；右上角浮现“分屏已放大”指示与还原按钮；再次触发或关闭分屏窗格安全恢复原始分屏比例 | `ExperiencePolishTests.testSplitPaneMaximizeAndRestore` |
| **TC-EXP-04** | 终端多分屏窗格焦点快捷巡航 (Split Pane Focus Navigation) | P0 | 在水平或垂直分屏状态下，按下 `⌘⌥→` / `⌘⌥↓` 或 `⌘⌥←` / `⌘⌥↑` 循环导航焦点 | 窗格焦点高亮平滑转移至目标窗格，键盘击键与快捷操作直接作用于新激活窗格 | `ExperiencePolishTests.testSplitPaneFocusNavigation` |
| **TC-EXP-05** | 全局快捷键速查表原子对齐与精准引导 | P1 | 按下 `⌘/` 打开快捷键速查表，核对所有快捷键文案与注册命令的一致性 | `⌘⇧T` 精确对齐“新建本地终端”，新增标签循环 `⌘⇧]` / `⌘⇧[`、分屏全屏聚焦 `⌘⇧↵`、分屏焦点循环、重新连接 `⌘R`、文件查找 `⌘F` 及 SFTP 路径聚焦 `⌘L`，无遗留陈旧文案 | `ExperiencePolishTests.testShortcutsSheetAccuracyAndCommandConsistency` |
| **TC-EXP-06** | SFTP 高频系统目录预设与自定义路径书签 | P0 | 打开 SFTP 面板，点击路径栏旁书签图标，点击预设快捷目录（`~`、`/var/log`、`/etc`、`/tmp`、`/opt`）或“收藏当前路径” | 快速跳转至指定目录并触发远程文件流刷新；收藏路径在重启后依然持久化保存在书签列表中，支持随时取消收藏 | `ExperiencePolishTests.testSFTPBookmarksPresetAndCustomPersistence` |

---

### 模块 13：SSH 端口转发与隧道生命周期矩阵 (SSH Port Forwarding & Tunnels Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-TUN-01** | 端口范围校验与参数合法性约束 | P0 | 配置 Local/Remote/Dynamic 隧道，测试非法端口 (0, 65536, -1) 与空地址 | 端口严格限制在 1 ~ 65535 范围内，非法参数立即标记无效，防止底层进程崩溃 | `SSHTunnelTests.testTunnelValidationAndPortBounds` |
| **TC-TUN-02** | OpenSSH Specifier 标准参数构建 | P0 | 校验本地端口转发 `-L`、远程反向穿透 `-R` 与动态 SOCKS5 代理 `-D` 的规范化格式 | 准确生成 `-L 127.0.0.1:8080:target:80`、`-R 0.0.0.0:9000:localhost:3000` 与 `-D 127.0.0.1:1080` | `SSHTunnelTests.testOpenSSHSpecifiers` |
| **TC-TUN-03** | 隧道配置持久化与 CRUD 维护 | P0 | 创建、编辑名称、删除端口转发隧道，并重启重新读取 `tunnels.json` | 隧道配置安全原子持久化存储，重启后无缝完整恢复所有端口与关联会话 | `SSHTunnelTests.testTunnelManagerPersistenceAndCRUD` |
| **TC-TUN-04** | 本地监听端口冲突防御与拦截 | P0 | 尝试添加两个相同本地绑定地址与端口的隧道 | 核心管理器抛出 `portConflict` 错误并予以拦截，杜绝端口冲突导致进程异常退出 | `SSHTunnelTests.testTunnelManagerPortConflictPrevention` |
| **TC-TUN-05** | 完整 OpenSSH 隧道启动参数生成 | P0 | 生成带有私钥 `-i`、目标会话端口 `-p`、`-N` (无交互命令)、`-T` 与 `ExitOnForwardFailure=yes` 的命令行 | 参数符合 OpenSSH 标准规范，会话保活与认证参数齐备 | `SSHTunnelTests.testBuildSSHArguments` |
| **TC-TUN-06** | 隧道生命周期状态机流转 | P0 | 模拟启动、运行中、异常退出与手动停止流程 | 状态准确从 `.stopped` -> `.starting` -> `.active` -> `.failed(reason)` 流转，UI 实时指示 | `SSHTunnelTests.testTunnelLifecycleStates` |
| **TC-TUN-07** | 会话关联与按会话过滤 | P1 | 过滤指定 `sessionId` 拥有的所有端口转发隧道 | 准确返回对应会话配置的所有隧道列表，不同主机间配置严格隔离 | `SSHTunnelTests.testSessionFiltering` |
| **TC-TUN-08** | 随会话连接自动启动隧道 | P0 | 勾选“连接会话时自动启动此隧道”后连接目标 SSH 会话 | 会话连接成功后后台自动拉起该隧道进程，状态平滑进入 `.active` | `SSHTunnelTests.testAutoStartConfigurationPersistence` |

---

### 模块 14：终端底部快捷命令栏与全局调色板搜索矩阵 (Quick Command Bar & Command Palette Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-CMD-01** | 快捷命令 `{{var}}` 动态变量提取 | P0 | 解析带有 `{{service}}`、`{{container}}` 等占位符的命令，自动剔除内置 `{{date}}` | 准确提取需要用户输入的变量名列表，去重且不把内置日期作为变量提示 | `QuickCommandBarTests.testVariableExtractionAndDeduplication` |
| **TC-CMD-02** | 占位符上下文安全替换与日期解析 | P0 | 填充用户参数值并执行命令解析，包含内置日期 | 占位符被准确替换，`{{date}}` 自动解析为当前 `yyyy-MM-dd` 格式 | `QuickCommandBarTests.testContextResolutionAndInterpolation` |
| **TC-CMD-03** | 精选常用运维预设命令库覆盖 | P0 | 审查内置默认快捷命令库（系统概览、磁盘、内存、进程服务、Docker、网络、日志） | 内置 15+ 条核心高频运维命令，覆盖全部五大标准分类，语法规范标准 | `QuickCommandBarTests.testCuratedDefaultSnippetsCompleteness` |
| **TC-CMD-04** | 快捷命令分类过滤与快速检索 | P1 | 在快捷命令栏中点击不同分类胶囊标签（系统、Docker、网络等） | 列表动态响应并过滤展示目标分类下的命令项，全部/单类自由切换 | `QuickCommandBarTests.testDynamicCategoryFiltering` |
| **TC-CMD-05** | 终端即时击键回车与命令流发送 | P0 | 点击快捷命令（无变量或填完变量后点击执行） | 拼接命令结尾换行符 `\n` 并以 UTF-8 字节流直接下发至活动终端 PTY 会话 | `QuickCommandBarTests.testExecutionPayloadGeneration` |
| **TC-CMD-06** | 复杂管道符、特殊符号与多层引号转义安全 | P0 | 在复杂 awk/grep/sed 管道流命令中使用变量 | 变量替换后不破坏单双引号或管道结构，安全送达远程 Shell 执行 | `QuickCommandBarTests.testSpecialCharacterPreservation` |
| **TC-PAL-01** | 全局 Spotlight 调色板聚合检索 | P0 | 按下 `⌘P` 或从菜单打开全局命令面板，检索会话、SFTP路径、快捷命令与系统功能 | 聚合检索 4 大维度资源，实时响应输入，支持模糊搜索 | `CommandPaletteTests.testPaletteItemConstruction` |
| **TC-PAL-02** | 前缀路由符号过滤机制 | P0 | 输入 `>` 仅搜索功能操作；`@` 仅搜索主机会话；`/` 仅搜索 SFTP 目录；`#` 仅搜索快捷命令 | 快速按前缀窄化搜索范围，匹配结果严格限定在目标分类内 | `CommandPaletteTests.testPrefixFilterRouting` |
| **TC-PAL-03** | 模糊匹配与权重相关性打分算法 | P0 | 测试完全匹配、前缀匹配、子串匹配与子序列匹配的优先级 | 精确匹配得分最高排首位，前缀次之，子串与子序列依次排列，确保高频项优先命中 | `CommandPaletteTests.testRankingExactVsSubstring` |
| **TC-PAL-04** | 键盘上下光标快速巡航与回车即时分发 | P0 | 使用键盘 `↑` / `↓` 移动选择项，按下 `↵` 执行，`ESC` 取消 | 选中国际化响应流畅，列表自动滚动聚焦，执行对应动作后平滑退出调色板 | `CommandPaletteTests.testAppActionsCompleteness` |

---

### 模块 15：Linux 远程进程与核心服务可视化监视控制矩阵 (Process & Service Inspector Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-PROC-01** | `ps -eo` 真实进程流多列零拷贝解析 | P0 | 解析包含 PID, USER, %CPU, %MEM, RSS, VSZ, STAT, COMMAND, ARGS 的 9 列标准输出 | 准确映射到 `ProcessDetailItem` 模型，RSS/VSZ 精确换算为字节单位，命令行参数解析完整 | `ProcessInspectorTests.testParsePSOutput` |
| **TC-PROC-02** | 关键受保护核心系统进程拦截 | P0 | 测试 PID 1、systemd、init、sshd、launchd、kthreadd、login 等核心进程的终止操作 | `isProtected` 标记为 `true`，终止按钮禁用并提示安全防护理由，杜绝误杀系统核心 | `ProcessInspectorTests.testProcessProtection` |
| **TC-PROC-03** | 当前会话自身 Shell 进程防自杀保护 | P0 | 尝试在进程列表中终止当前 SSH 会话自身的 Shell PID | 触发 `canKill(sessionPid:)` 校验，返回不允许终止自身会话 Shell，防止意外断开当前连接 | `ProcessInspectorTests.testCanKillSelfSession` |
| **TC-PROC-04** | 用户非特权业务进程终止授权 | P0 | 对 node、python、nginx worker、sidekiq 等常规业务进程请求终止 | `canKill` 授权通过，可正常分发终止信号 | `ProcessInspectorTests.testCanKillNormalProcess` |
| **TC-PROC-05** | UNIX 信号命名与数值标准对齐 | P0 | 验证 SIGTERM (15: 优雅退出)、SIGKILL (9: 强制结束)、SIGHUP (1: 重新加载配置) 枚举值与文案 | 信号代码准确对应 UNIX 标准规范，文案语义清晰明确 | `ProcessInspectorTests.testProcessSignalValues` |
| **TC-PROC-06** | 进程列表按 CPU% 与物理内存排序 | P0 | 按 CPU 使用率或 RSS 物理内存降序对进程列表执行排序 | 列表正确依数值大小排列，高负载进程迅速置顶 | `ProcessInspectorTests.testProcessSorting` |
| **TC-PROC-07** | Linux Systemd 核心服务状态批量解析 | P0 | 解析 systemctl is-active 输出流（nginx, redis, mysql, docker, sshd） | 准确生成 `SystemdServiceItem` 列表，绿色/灰色/红色状态胶囊准确映射 | `ProcessInspectorTests.testParseSystemdServices` |
| **TC-PROC-08** | 物理内存人类可读格式化展示 | P1 | 验证 50MB、2GB、512KB 等不同内存尺寸的格式化输出 | 准确展示为易读的 KB/MB/GB 字符，符合 macOS 原生风格 | `ProcessInspectorTests.testFormattedMemoryString` |

---

### 模块 16：集中式 SSH 密钥保险库与一键免密分发矩阵 (SSH Key Vault & Deployment Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-KEY-01** | OpenSSH Ed25519 SHA256 指纹计算 | P0 | 传入标准 `ssh-ed25519` 公钥字符串，验证计算出的 SHA256 摘要 | 输出标准 `SHA256:<base64-without-padding>` 格式，与 `ssh-keygen -l` 逐字节对齐 | `SSHKeyVaultTests.testFingerprintCalculationEd25519` |
| **TC-KEY-02** | 密钥算法特征自适应识别 | P0 | 自动探测识别 Ed25519、RSA-4096、ECDSA (P-256) | 准确识别公钥算法并在 UI 上呈现专属徽章 (绿色 Ed25519 等) | `SSHKeyVaultTests.testDetectAlgorithm` |
| **TC-KEY-03** | 一键免密部署脚本安全加固生成 | P0 | 生成一键部署公钥至远端 `~/.ssh/authorized_keys` 的完整 Shell 脚本 | 脚本包含 `umask 077`、`chmod 700 ~/.ssh`、`chmod 600 authorized_keys`，单引号安全转义 | `SSHKeyVaultTests.testGenerateDeployCommand` |
| **TC-KEY-04** | 密钥保险库添加与 UUID 索引检索 | P0 | 将新密钥身份录入 `SSHKeyVaultManager` 并按 UUID 查询 | 密钥安全入库，元数据持久化，通过 UUID 快速准确检索 | `SSHKeyVaultTests.testAddAndRetrieveKey` |
| **TC-KEY-05** | 相同指纹重复密钥防御与拦截 | P0 | 尝试向保险库导入指纹完全相同的重复密钥 | 触发 `duplicateKey(fingerprint)` 错误并拦截，防止冗余脏数据堆积 | `SSHKeyVaultTests.testDuplicateKeyPrevention` |
| **TC-KEY-06** | 密钥保险库与 Keychain 密钥级联清除 | P0 | 删除指定密钥身份 | 保险库列表移除该项，同时级联异步清除 macOS Keychain 中的私钥与口令明文 | `SSHKeyVaultTests.testDeleteKey` |
| **TC-KEY-07** | 空私钥内容与格式合法性校验 | P0 | 传入空白或空字符串私钥执行导入 | 拦截并抛出 `privateKeyEmpty`，提示用户补充有效私钥 | `SSHKeyVaultTests.testEmptyPrivateKeyValidation` |
| **TC-KEY-08** | 保险库元数据跨实例原子持久化回环 | P0 | 写入密钥后创建独立 Manager 实例重新从目录反序列化 | 密钥名称、算法、公钥、Keychain 引用及口令保护标记 100% 还原 | `SSHKeyVaultTests.testVaultPersistence` |

---

### 模块 17：终端会话审计与上一条命令输出提取矩阵 (Session Audit Logging & Output Extraction Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-LOG-01** | ANSI 转义序列、色彩与控制符过滤 | P0 | 传入包含 ANSI 颜色码、光标移动及清除行控制符的高频流 | 彻底剔除 `\x1B[...]` 等转义序列，还原干净整洁纯文本日志 | `SessionAuditLoggingTests.testStripANSISequences` |
| **TC-LOG-02** | 会话审计日志文件创建与头部戳记 | P0 | 开启自动审计记录，创建终端会话 | 自动在指定目录下创建标准格式 `.log` 文件，写入会话目标、用户名、主机与时间戳头部 | `SessionAuditLoggingTests.testSessionLoggerFileCreationAndHeader` |
| **TC-LOG-03** | 异步纯文本日志流写入性能 | P0 | 向活动会话高频推送数据块 | 异步队列无损写入磁盘，不阻塞主线程与 PTY 吞吐性能，内容与过滤后文本一致 | `SessionAuditLoggingTests.testSessionLoggerAppendPlainText` |
| **TC-LOG-04** | 原始 ANSI 数据流日志格式支持 | P0 | 配置日志格式为 `.rawAnsi` 并写入终端彩色彩蛋数据 | 保留原始终端控制字符与色彩格式，供 asciinema 等工具回放 | `SessionAuditLoggingTests.testSessionLoggerAppendRawAnsi` |
| **TC-LOG-05** | 会话安全关闭与尾部戳记固化 | P0 | 会话退出或断开连接触发 `logger.close()` | 写入“Session Log Ended”时间戳尾部，安全 flush 缓冲区并关闭文件句柄 | `SessionAuditLoggingTests.testSessionLoggerClose` |
| **TC-LOG-06** | 上一条命令输出提取 (标准 Shell 提示符) | P0 | 包含 `ubuntu@cloud:~$ ` 提示符与命令输出多行日志，执行提取 | 精准切出上一条命令输出主体，不包含前后提示符与无关上下文 | `SessionAuditLoggingTests.testExtractLastCommandOutputBasic` |
| **TC-LOG-07** | 现代多样化提示符自适应提取 (`❯`, `➜`) | P0 | 包含 zsh、starship 等现代单字符或花哨提示符的终端记录 | 准确识别提示符边界，一键快捷键 `⌘⌥C` 无损提取整段命令输出至剪贴板 | `SessionAuditLoggingTests.testExtractLastCommandOutputAlternativePrompts` |
| **TC-LOG-08** | 空缓冲区与单一提示符边界防御 | P0 | 在空终端或只有首行提示符的情况下触发提取 | 安全返回 `nil`，界面提示“未检测到上一条命令输出”，无崩溃或越界异常 | `SessionAuditLoggingTests.testExtractLastCommandOutputEmpty` |

---

### 模块 18：主流终端 VT100/VT220/xterm/Ghostty/iTerm2 合规矩阵 (Mainstream VT Conformance Matrix)

> **引擎能力边界说明**：当前 `TerminalRingBuffer` 已完整实现 DEC 私有模式 `1, 6 (DECOM), 7 (DECAWM), 25, 47, 1000, 1002, 1003, 1004 (Focus Reporting), 1006, 1047, 1049, 2004, 2026`、可编程水平制表位 (`HTS` `ESC H` / `TBC` `CSI 0/3 g` / `CHT` `CSI I` / `CBT` `CSI Z`)、`DECSTR` (`CSI ! p`) 软复位与 `RIS` (`ESC c`) 全复位、DECSTBM、SGR 冒号子参数、OSC `0/2/7/8/9/52/133/777/1337`（含 `OSC 0/2` 动态窗口标题实时跟踪回调）及控制串隔离，全面对齐 VT100/VT220/xterm/Ghostty/iTerm2 规范。

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-VT-01** | 光标移动完整矩阵与边界钳制 (`CUP`/`HVP`/`CUU`/`CUD`/`CUF`/`CUB`/`CNL`/`CPL`/`CHA`/`VPA`) | P0 | 在普通与备用屏中执行 `0;0H`、`;f`、`99999;99999f` 及 `A/B/C/D/E/F/G/d` | 零值按标准回退为 1，越界安全钳制到 `[0, rows-1]` × `[0, cols-1]` | `MainstreamVTConformanceTests.testTC_VT_01_CursorMovementBoundsAndDefaults` |
| **TC-VT-02** | `DECSC`/`DECRC` (`ESC 7/8`) 与 `CSI s/u` 及窗口缩放钳制 | P0 | 保存光标、移动后还原，并在还原前缩小终端尺寸 | 光标准确恢复并在缩小尺寸后安全钳制不越界 | `MainstreamVTConformanceTests.testTC_VT_02_DECSC_DECRC_And_CSISaveRestore` |
| **TC-VT-03** | 备用屏幕 `?1049h/l`、`?1047h/l` 与 `?47h/l` 样式及历史语义对齐 | P0 | 分别在彩色样式下进入/退出 `?1049`、`?1047`、`?47` | `?1049h` 进入时重置样式，`?1047h`/`?47h` 保留样式，三者退出均无损恢复普通屏历史与样式 | `MainstreamVTConformanceTests.testTC_VT_03_AlternateScreen1049_1047_47_StyleAndHistorySemantics` |
| **TC-VT-04** | 固定 8 列制表位 (`\t`) 展开与右边界钳制 | P0 | 在普通模式与备用屏中连续输出 `\t` 至右边界 | 普通模式展开为空格至 8 的倍数，备用屏推进光标并钳制于右边界 | `MainstreamVTConformanceTests.testTC_VT_04_TabStops8ColumnExpansionAndRightMarginClamp` |
| **TC-VT-05** | 屏幕与行擦除 (`0J/1J/2J/3J`, `0K/1K/2K`) 与 BCE 背景色擦除 | P0 | 在普通与备用屏下带/不带背景色执行全套 `ED`/`EL` | 各模式精准擦除对应区域，开启背景色时按 BCE 填充背景空格 | `MainstreamVTConformanceTests.testTC_VT_05_EraseDisplayAndEraseLineModesWithBCE` |
| **TC-VT-06** | `DECSTBM` 滚动区与 `IND`/`NEL`/`RI`/`IL`/`DL`/`SU`/`SD` | P0 | 设置 `2;5r` 滚动区，分别在区内与区外执行 `ESC D/E/M` 与 `L/M/S/T` | 页眉页脚完全不动，滚动区内上下滚屏与插删行精准无偏移 | `MainstreamVTConformanceTests.testTC_VT_06_DECSTBM_ScrollRegion_IL_DL_SU_SD_IND_NEL_RI` |
| **TC-VT-07** | 行内字符编辑 (`ICH @`/`DCH P`/`ECH X`) 与宽字符 CJK 安全 | P0 | 在 ASCII 与中文双宽字符上执行插/删/擦除字符 | 半覆盖宽字符自动规范化清除，不残留损坏续接格 | `MainstreamVTConformanceTests.testTC_VT_07_CharacterEdit_ICH_DCH_ECH_WideGlyphSafety` |
| **TC-VT-08** | 鼠标协议全矩阵 (`1000`/`1002`/`1003` + SGR `1006` + 传统 X10) | P0 | 验证 `1000` 抑制拖拽、`1002` 按键拖拽、`1003` 悬停 `35`、中键 `1/33`、Opt/Ctrl 修饰位、Shift/Cmd 旁路及 X10 3 字节 `<=223` 钳制 | 所有鼠标编码、修饰位与本地选择旁路严格对齐 xterm/Ghostty 规范 | `MainstreamVTConformanceTests.testTC_VT_08_MouseTracking1000_1002_1003_SGR1006_And_LegacyX10` |
| **TC-VT-09** | SGR 全属性切换、冒号子参数与私有前缀拒绝 | P0 | 组合 `1/2/3/4/7/9` 与 `22/23/24/27/29/39/49`、`90-107`、`4:0`、`38:2:CS:R:G:B`、越界 RGB 及 `>4;2m` | 单独复位精准，RGB 钳制 `[0, 255]`，`>4;2m` 不污染 SGR 样式 | `MainstreamVTConformanceTests.testTC_VT_09_SGRCompleteAttributeToggleAndColonSubparameters` |
| **TC-VT-10** | OSC `0/2/7/8/9/52/133/777` BEL/ST 单字节分片解析 | P0 | 逐字节喂入含 UTF-8/CJK 的全部 OSC 序列（含 `52;?` 拒绝与 `9;4` 忽略） | 任意分包边界零丢字，`52;?` 拒绝读取，`9;4` 进度条不误弹通知 | `MainstreamVTConformanceTests.testTC_VT_10_OSC0_2_7_8_9_52_133_777_BELAndSTFragmentedByteByByte` |
| **TC-VT-11** | DCS/PM/APC/SOS 控制串隔离、3 字节字符集与超长未闭合恢复 | P0 | 逐字节输入 `ESC P/^/_/X`、`ESC ( B` 及 >160KB 未闭合 OSC/DCS | 控制载荷绝不泄漏为可见文本，超长畸形流熔断后恢复正常输出 | `MainstreamVTConformanceTests.testTC_VT_11_ControlStringIsolation_DCS_PM_APC_SOS_CharsetAndOversizedRecovery` |
| **TC-VT-12** | `exportTranscript(includeANSI:)` 软换行重拼与纯文本/ANSI 双模导出 | P0 | 对含彩色软换行、硬换行及备用屏内容的缓冲区分别执行纯文本与 ANSI 导出 | 软换行无损拼接为逻辑行，纯文本去转义、ANSI 保留 SGR，备用屏裁剪空尾行 | `MainstreamVTConformanceTests.testTC_VT_12_ExportTranscriptPlainAndANSIWithSoftWrapRejoin` |

---

### 模块 19：现代终端协议、Kitty 键盘、Reflow 与 Shell 集成矩阵 (Modern Protocols, Kitty Keyboard & Reflow Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-V24-01~06** | OSC 52 剪贴板安全策略、DEC 2026 同步输出看门狗与 OSC 133 提示符导航 | P0 | 测试 OSC 52 100KB 上限与 `deny/ask/allow`、`?2026h` 120ms 看门狗与 OSC 133 退出码提取 | 拒绝剪贴板读取，无撕裂帧且永不假死，提示符书签与退出码准确 | `ModernTerminalProtocolTests` |
| **TC-TERM-01~08** | `TERM` 注入、历史兼容回退与无 `infocmp` 远端 terminfo 探测 | P0 | 测试 `xterm-256color`/`xterm`/`vt100` 注入、motd 噪音容错与降级重连目标 | 远端缺失 terminfo 时精准提示降级，本地终端不受影响 | `TerminalTypeTests` |
| **TC-V32-01~05** | 软硬换行无损复制、双向缩放 Reflow 与内存级 Shell 集成注入 | P0 | 缩放列宽验证逻辑行重排与提示符书签重映射；验证备用屏与用户先输入防误注入护栏 | 复制无伪换行，缩放不丢内容，Shell 集成零污染远程文件 | `V32TerminalReflowAndShellTests` |
| **TC-V33-KITTY** | Kitty 键盘协议 5 标志栈隔离、`modifyOtherKeys` 与 Unicode/TUI 宽字符对齐 | P0 | 验证主/备屏 Kitty 标志栈独立、`RIS` 复位、增强编码、Emoji ZWJ/VS/组合附标宽度 | 现代 TUI（Neovim/Helix/tmux）快捷键与框线 100% 对齐 | `V33KittyAndTUITests`, `V33IntegrationTests` |

---

### 模块 20：高级 SSH 架构、多跳链、证书、IdentityAgent、自定义 `-o` 与安全纵深矩阵 (Advanced SSH & Security Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-CERT-01~08** | OpenSSH 证书认证 (`-i` + `-o CertificateFile`) 与 `*-cert.pub` 自动发现 | P0 | 验证证书会话、隧道、iCloud 脱敏及 `~/.ssh/config` 仅 `CertificateFile` 推导私钥 | 全链路支持短期 SSH 证书登录且零凭据外泄 | `SSHCertificateAuthenticationTests` |
| **TC-V24-12~16** | 多跳 `-J` 环路检测、`-A`/`-C`/`ProxyCommand` 与 App Store 沙盒校验 | P0 | 测试直接/传递跳板环路、交互 SSH vs `scp` 参数差异及沙盒外部工具告警 | 杜绝死循环与 `scp` 非法参数，沙盒风险前置提示 | `SSHAdvancedOptionsTests` |
| **TC-V36-SSH** | OpenSSH `regress/` 组合矩阵 (`-J` IPv4/IPv6 + `IdentityAgent` + 自定义 `-o` + `-X` + `--`)、`~/.ssh/config` 往返、`ssh://` 注入防御与 `known_hosts` 多算法共存/MITM 冲突 | P0 | 验证 `LocalCommand`/`ProxyCommand` 注入拦截、IPv6 括号规则、多算法共存无误报与同算法不同指纹 MITM 报警 | 参数构建与安全防护全面对齐 OpenSSH/Termius 标杆 | `MainstreamClientParityGapTests.testPillar2_*`, `V36SSHAndZmodemReliabilityTests`, `V36IntegrationAndUITests` |
| **TC-V36-SEC** | 纵深安全防御：审计日志单字节/彩色分片脱敏、`ApexLog` 脱敏、iCloud v2 凭据保留合并与 `.aetherpack` AES-256-GCM 篡改校验 | P0 | 验证 Bearer/Basic/PEM/`password=`/URL 凭据跨分片脱敏、iCloud 同步保留本地 Keychain 引用、篡改包头解密失败 | 任何日志、云同步与分享包路径均零明文凭据泄漏 | `MainstreamClientParityGapTests.testPillar5_SecurityDefenseInDepthAuditRedactionICloudV2AndAetherPack` |

---

### 模块 21：SFTP 运维、外部编辑、日志追踪、ZMODEM、容器、K8s、批量聚类与多窗口矩阵 (SFTP, Ops, Containers, K8s & Productivity Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-V24-07~11** | 无代理 Docker/Podman/Systemd 运维与 `sshd` 禁停护栏 | P0 | 验证制表符解析、容器 ID/Unit 注入拦截与 `sshd`/`systemd-journald` 停止拦截 | 兼容多引擎且核心系统服务防误停 | `AgentlessContainerOpsTests` |
| **TC-V24-17~20** | SFTP 压缩解压、远端 `find`/`grep -F` 与大文件语法高亮降级 | P0 | 验证连字符前缀 `./-name` 防参数注入、复合后缀 `.tar.gz/.tar.bz2/.tar.xz`、冒号路径解析与 >512KB 降级 | 全特殊字符安全转义，大文件打开 <5ms 不卡顿 | `SFTPOpsAndHighlightTests`, `MainstreamClientParityGapTests.testPillar3_*` |
| **TC-V33-ZMODEM** | ZMODEM `sz`/`rz` 协议 CRC-16/32、ZDLE、ZRPOS 续传、路径穿越与防覆盖 | P0 | 环回校验收发、路径穿越拦截、体积上限、5×CAN 取消与畸形包容错 | 无 SFTP 环境直通终端安全传输文件 | `V33ZmodemTests`, `V36SSHAndZmodemReliabilityTests` |
| **TC-V33-K8S** | 无代理 Kubernetes Pods 发现、多容器日志、`kubectl exec` 与 `kube-system` 护栏 | P0 | 验证 `custom-columns` 解析、RFC-1123 白名单、无 `kubectl` 优雅降级与系统命名空间保护 | 零注入风险，防止误删集群核心 Pod | `V33KubernetesOpsTests` |
| **TC-V36-OPS** | ExternalEdit 冲突状态机、持久监控单流分帧容错、全入口 `[PROD]` 护栏、批量输出聚类 Diff、多窗口会话隔离、标签关闭保护与 5 前缀调色板 (`>`/`@`/`/`/`#`/`!`) | P0 | 覆盖保留本地/重载远端冲突解决、64 核指标与分帧截断、生产环境全链路保护及工作区快照往返 | 运维高危操作多重护栏齐全，多窗口与工作区状态无串扰 | `MainstreamClientParityGapTests.testPillar3_ExternalEdit*`, `testPillar4_*`, `testPillar5_*`, `V32MonitorAndReconnectTests`, `V32OpsWorkflowTests` |

---

### 模块 22：真实远程主机全链路 E2E 验收矩阵 (Live Remote Server Comprehensive E2E Matrix)

> **零硬编码安全规范**：本模块位于 `Tests/ApexSSHTests/LiveServerComprehensiveE2ETests.swift`，**严禁**在任何代码、文档或脚本中硬编码真实 IP、主机名、用户名或密码。所有连接目标均通过环境变量按需注入，未设置 `APEX_LIVE_SSH_HOST` 或 `APEX_LIVE_SSH_USER` 时自动 `XCTSkip`；测试期间自动创建 `/tmp/aetherterm_live_e2e_<UUID>` 远端与本地隔离目录，并在 `defer` 中彻底清理。
>
> **环境变量约定**：`APEX_LIVE_SSH_HOST`（必填）、`APEX_LIVE_SSH_USER`（必填）、`APEX_LIVE_SSH_PORT`（可选，默认 `22`）、认证按优先级读取 `APEX_LIVE_SSH_CERT_PATH` + `APEX_LIVE_SSH_KEY_PATH` -> `APEX_LIVE_SSH_KEY_PATH`（可选 `APEX_LIVE_SSH_KEY_PASSPHRASE`）-> `APEX_LIVE_SSH_PASS` / `APEX_LIVE_SSH_PASSWORD` -> SSH Agent。

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-LIVE-01** | `testConnection` 鉴权校验、实时 RTT 与 ControlMaster 套接字清理 | P0 | 有效凭据测试连通与延迟、错误密码校验失败处理、连接探测更新 `lastLatencyMs` 并验证断开后清理 socket | 鉴权与错误返回准确，断开后零残留 ControlMaster 套接字 | `LiveServerComprehensiveE2ETests.testTC_LIVE_01_TestConnectionAuthAndPassiveLatencyRTT` |
| **TC-LIVE-02** | 交互式 PTY、UTF-8/CJK/Emoji、TrueColor、窗口缩放、退出码/stderr 分离与 Transcript 导出 | P0 | 验证 `stty size` 从 `80x24` 调整为 `100x30`，`executeCommandWithResult` 校验退出码 `0`/`42` 与独立 `stderr`，验证纯文本/ANSI 导出 | 真实 PTY 渲染、缩放、退出码分离与导出 100% 准确 | `LiveServerComprehensiveE2ETests.testTC_LIVE_02_InteractivePTY_UTF8_ANSI_Resize_ExitCodes_Transcript` |
| **TC-LIVE-03** | 备用屏幕、括号粘贴、`cd /tmp` 目录联动与 `TerminfoProbe` | P0 | 远端输出 `?1049h/l`、发送 `\e[200~...\e[201~`、执行 `cd /tmp` 同步路径、探测存在与缺失 terminfo | 退出备用屏状态干净，路径回调准确，terminfo 探测准确判定 `.present`/`.missing` | `LiveServerComprehensiveE2ETests.testTC_LIVE_03_AltScreen_BracketedPaste_DirectorySync_TerminfoProbe` |
| **TC-LIVE-04** | SFTP 全 CRUD、特殊字符、0 字节 + 256KB 随机二进制、SHA-256 校验与递归删除 | P0 | 创建含空格/单引号/中文/`$literal` 目录，上传下载 0B/256KB 随机/UTF-8 文件并比对逐字节与远端 SHA-256，执行重命名、`chmod 600` 与递归删除 | 全量数据逐字节及 SHA-256 一致，权限与目录清理无残留 | `LiveServerComprehensiveE2ETests.testTC_LIVE_04_SFTP_CRUD_SpecialChars_Binary256KB_Empty_Nested_SHA256` |
| **TC-LIVE-05** | SFTP 副本 (`cp -a --`)、软链接 (`ln -s --`)、`.tar.gz` 打包解压与远端搜索 | P0 | 执行 `duplicateCommand`、`createSymlinkCommand`、打包解压与含冒号内容的 `find`/`grep -F` | 所有远端操作退出码 0，搜索精准定位文件名与行号 | `LiveServerComprehensiveE2ETests.testTC_LIVE_05_SFTP_Duplicate_Symlink_ArchiveExtract_RemoteSearch` |
| **TC-LIVE-06** | `TransferManager` 取消/重试与 `.aetherpart` 临时文件零残留 | P0 | 发起下载并取消/重试至完成，扫描本地目标目录 | 最终文件完整落盘，目录内无任何 `.aetherpart` 残留 | `LiveServerComprehensiveE2ETests.testTC_LIVE_06_TransferManager_CancelRetry_AetherpartCleanup` |
| **TC-LIVE-07** | `ExternalEditSessionManager` 实机热同步与远端冲突解决闭环 | P0 | 打开远端文件 -> 本地原子保存自动上传 -> 远端外部修改 -> 本地再次编辑触发 `.conflict` -> 强制覆盖解决 -> `stopAllSessions()` 清理 | 自动同步与冲突检出准确，停止后本地临时目录彻底删除 | `LiveServerComprehensiveE2ETests.testTC_LIVE_07_ExternalEdit_HotSync_And_ConflictRoundtrip` |
| **TC-LIVE-08** | 无代理监控：静态信息、双采样增量指标与持久分帧单流解析 | P0 | 运行 `staticProbeCommand`、两次 `autoProbeCommand` 与有界 `persistentStreamProbeCommand` + `AgentlessFrameDecoder` | CPU 核心/内存/磁盘/运行时间 > 0，CPU 位于 `0...100%`，单流分帧完整且无孤儿进程 | `LiveServerComprehensiveE2ETests.testTC_LIVE_08_AgentlessMonitoring_Static_Delta_And_PersistentStream` |
| **TC-LIVE-09** | 进程监视器、监听端口与 Systemd/Journalctl 实机探测 | P0 | 校验 `ProcessListParser` 含受保护进程、`ListeningPortParser` 包含 SSH 端口、兼容非 systemd 主机优雅探测 | 进程与监听端口解析完整，systemd 探测平滑无异常 | `LiveServerComprehensiveE2ETests.testTC_LIVE_09_ProcessInspector_ListeningPorts_Systemd_Journalctl` |
| **TC-LIVE-10** | `RemoteLogTailStreamer` 实机 `tail -F` 实时追加、过滤与清理 | P0 | 启动远端日志实时流，通过 `executeCommand` 追加新行，校验实时到达与关键词过滤，停止流 | 新追加行实时送达，过滤精确，取消后进程干净退出 | `LiveServerComprehensiveE2ETests.testTC_LIVE_10_RemoteLogTailStreamer_LiveAppend_Filter_And_Cleanup` |
| **TC-LIVE-11** | `SSHTunnelManager` 实机本地转发 (`-L`) 与动态 SOCKS5 (`-D`) | P0 | 启动 `-L` 转发并用原始 TCP 读取 `SSH-2.0-` 横幅；启动 `-D` 并完成 `[0x05,0x01,0x00]` -> `[0x05,0x00]` 握手；执行 `stopAll()` | 双隧道真实数据面贯通，停止后状态全部回归 `.stopped` | `LiveServerComprehensiveE2ETests.testTC_LIVE_11_SSHTunnels_LocalForwardAndDynamicSOCKS5` |
| **TC-LIVE-12** | 批量执行 (`Snippet` 插值 + 聚类 + CSV/Markdown 导出) 与 Docker/K8s/ZMODEM 能力探测 | P0 | 运行带 `{{token}}`/`{{date}}` 的批量命令并验证聚类与导出，无损探测远端容器、`kubectl` 与 `sz`/`rz` | 批量执行、聚类与报告导出全通，可选工具缺失时不误报失败 | `LiveServerComprehensiveE2ETests.testTC_LIVE_12_BatchOps_QuickCommands_And_OptionalDockerK8sZmodem` |
| **TC-LIVE-13** | 自定义 SFTP 多源云同步实机连通测试、推拉与并发 Smart Merge 闭环 | P0 | 使用 `SFTPSyncBackend` 指向 `/tmp/aetherterm_live_e2e_<UUID>/cloud_vault.json` 执行 `testConnection()`、Device A 推送与 `chmod 600` 校验、Device B 拉取、双端并发修改 + 本地 `proxyCommand` 保留 + `.bak` 原子备份与 `defer` 清理 | 双端数据零丢失，本地 `proxyCommand` 不泄漏云端且双端各自保留，远端主文件与 `.bak` 均为 `600` 权限，退出后临时目录彻底清除 | `LiveServerComprehensiveE2ETests.testTC_LIVE_13_CustomSFTPCloudSync_RealServerPushPullMergeRoundtrip` |
| **TC-LIVE-14** | SFTP 实机目录差异对比 (`SFTPDirectoryComparator`) 与非破坏性选择同步闭环 | P0 | 在本地与远端 `/tmp/aetherterm_live_e2e_<UUID>` 构造 `.onlyLocal`、`.onlyRemote`、`.modified`（本地较新/远端较新）与 `.identical` 文件集，执行 `SFTPFolderCompareViewModel` + `TransferManager` 选择性双向上传下载同步并二次对比 | 首次对比精准分类全部 4 类状态且跳过 `.identical`；同步后二次对比 `differenceCount == 0`、5 项全为 `.identical`、文件内容与时间戳对齐且零 `.aetherpart`/临时目录残留 | `LiveServerComprehensiveE2ETests.testTC_LIVE_14_SFTPDirectoryCompareAndSelectiveSyncRoundtrip` |
| **TC-LIVE-15** | 实机 PTY VT220/xterm 完备协议、`OSC 2` 动态标题、`DEC ?1004`/`?7`/`?6`、可编程制表位与 `OSC 133` 命令块排障报告闭环 | P0 | 经真实远程 SSH PTY 输出 `OSC 2` 标题、`?1004h`、`?7l` 右边界覆写、`HTS`/`TBC`/`CHT`/`CBT` 自定义制表位、`DECSTBM`+`?6h` 相对寻址与钳制、`DECSTR` 软复位，以及成功/失败 `OSC 133` 命令块与含 Bearer 凭据输出 | `TerminalPaneItem.dynamicTerminalTitle` 实时同步；焦点上报、不自动换行、原点模式与自定义制表位逐列精确；`CommandBlockInspectorModel` 精准筛选失败块且导出的排障 Markdown 自动脱敏 Bearer 密钥 | `LiveServerComprehensiveE2ETests.testTC_LIVE_15_VT220Completeness_OSCWindowTitle_FocusAndCommandInspector` |
| **TC-LIVE-16** | 五阶段 `SSHConnectionDoctor` 实机网络诊断与监听端口一键本地转发 (`QuickPortForwardPlanner` -> `SSHTunnelManager`) 闭环 | P0 | 对真实远程主机执行 `SSHConnectionDoctor` 五阶段渐进探测并导出脱敏报告；运行 `listeningPortsProbeCommand` 发现远端 SSH 监听端口，调用 `QuickPortForwardPlanner` 生成无冲突本地 `-L` 隧道并通过 TCP 读取 `SSH-2.0-` 横幅后 `stopAll()` | Stage 1~4 全部通过（TCP RTT > 0、捕获真实 `SSH-2.0-` 横幅），脱敏 Markdown 零真实 IP/主机/用户名泄漏；一键规划的本地转发隧道真实数据面贯通、重复规划自动复用且 `stopAll()` 干净回收 | `LiveServerComprehensiveE2ETests.testTC_LIVE_16_SSHConnectionDoctorAndQuickPortForwardLiveRoundtrip` |

---

### 模块 23：多源云端同步可靠性与终端/全局字体排版矩阵 (Multi-Source Cloud Sync & Typography / UI Font Scale Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-SYNC-01** | 多轮多设备往返同步与并发 `syncNow()` 合并零丢单 | P0 | 双设备连续 6 轮增改同步；在写操作进行中并发触发多次 `syncNow()` 及本地新增/编辑 | 全部会话/片段/文件夹/隧道无丢失，并发请求合并排队不丢单，同步中本地编辑自动触发后续推送 | `MultiSourceSyncAndReliabilityTests` |
| **TC-SYNC-02** | 本地凭据/`proxyCommand` 保留、写失败隔离与 `.corrupted` 容灾备份 | P0 | 验证远端写失败不破坏本地 baseline；远端损坏/截断 JSON 自动归档 `.corrupted.<timestamp>` (`0o600`) | 绝不泄漏凭据或 `proxyCommand` 至云端，异常远端内容不污染本地库且保留取证备份 | `MultiSourceSyncAndReliabilityTests` |
| **TC-SYNC-03** | 变更后 4 秒防抖自动推送、双层防回环、幂等跳过冗余写盘与可配置定时周期 | P0 | 短时间高频修改本地库验证合并为单次推送；远端 Smart Merge 合并写回本地后静置 >4× 防抖周期验证 0 二次回环；运行态 `@Published`/无差异写回零远端写入；校验 15m/30m/60m/手动周期 | 高频编辑零同步风暴，彻底消除 4 秒防抖死循环与无变更重复写盘，定时调度精确响应开关与周期切换 | `MultiSourceSyncAndReliabilityTests` |
| **TC-SYNC-04** | GitHub 仓库同步源：URL 解析、路径安全、Contents API SHA 乐观锁与错误诊断 | P0 | 解析 `https://`/`git@`/`owner/repo`，拦截 `..` 与非 HTTPS；通过 `MockURLProtocol` 验证 404 创建、200 更新、409/422 冲突失效与 401/403 诊断 | 完整支持私有仓库安全同步，PAT 仅存 Keychain，冲突与鉴权错误提示清晰准确 | `MultiSourceSyncAndReliabilityTests` |
| **TC-SYNC-05** | 自定义 SFTP 同步源：路径防注入、`$HOME` 引号转义与原子写入 | P0 | 校验路径穿越与 Shell 元字符拦截、`~/...` 保留 `$HOME` 展开、`.tmp.<UUID>` + `chmod 600` + `.bak` + `mv -f` 与 `sshpass -f` 零明文 argv | 原子落盘无半截文件，凭据绝不出现在进程参数表，支持已有会话与自定义端点双模式 | `MultiSourceSyncAndReliabilityTests` |
| **TC-SYNC-06** | 多源切换、标题栏同步状态胶囊与直达设置联动 | P0 | 切换 iCloud/SFTP/GitHub 源，验证标题栏 `SyncStatusTitlebarPill` 同步中/绿灯脉冲/冲突/失败状态流转及 `.aetherTermOpenCloudSyncSettings` 跳转至备份同步标签页 | 状态反馈即时醒目，标题栏右侧对齐且不破坏双栏分屏与双击缩放 (`RG-08`) | `MultiSourceSyncAndReliabilityTests`, `TitlebarZoomAndUIRegressionTests` |
| **TC-TYPO-01** | 终端字号 `9.0–32.0pt` 缩放、快捷键 (`⌘+`/`⌘-`/`⌘0`) 与选区/滚动保真 | P0 | 测试 `9–32pt` 边界钳制、快速预设 (`12/13/14/16/18pt`)、终端视图与菜单快捷键缩放及不向远端 PTY 发送字符 | 字号严格钳制在 `9...32pt`，实时重排并保留选区/滚动位置，绝不透传远端输入 | `TypographyAndFontScaleTests`, `TerminalFontShortcutTests` |
| **TC-TYPO-02** | 终端 5 档等宽字重 (`TerminalFontWeight`) 与粗体 ANSI 派生 | P0 | 切换细体/标准/中等/半粗/粗体，验证等宽字体解析与 ANSI Bold 变体权重严格递增 | 所有字重均正确解析等宽字形并保持粗体视觉层次清晰 | `TypographyAndFontScaleTests` |
| **TC-TYPO-03** | 全局界面字号缩放 (`UIFontScale`) 与默认重置持久化 | P0 | 切换紧凑 (`0.92×`)/标准 (`1.00×`)/舒适 (`1.10×`)/大号 (`1.22×`)，校验 `ApexStyle.scaledSize`/`scaledFont` 与 `resetToDefaults()` 还原 | 全局界面字体与设置预览即时联动缩放，持久化往返准确且零 `.plist` 残留 | `TypographyAndFontScaleTests` |

---

### 模块 24：菜单栏快捷连接、本地 Shell 配置档案、SFTP 快速预览与目录差异对比同步矩阵 (v1.37.0 Menu Bar, Local Shell, Quick Look & Directory Compare/Sync Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-V37-SHELL-01** | 本地 Shell 预设 (`systemDefault`/`zsh`/`bash`/`fish`/`custom`) 与启动目录策略校验及回退 | P0 | 测试有效可执行文件、相对路径、目录路径、不存在路径、NUL/控制字符路径与无效启动目录 | 非法/不可执行路径 100% 安全回退至系统登录 Shell 与 `$HOME`，`forkpty` 与沙盒 `posix_spawnp` 双链路统一登录参数 `-l` | `V37MenuBarAndLocalShellTests` |
| **TC-V37-MENU-01** | macOS 菜单栏快捷连接面板排序、实时检索、应用锁防护与单次事件分发 | P0 | 验证置顶/最近使用前 8 主机排序、名称/主机/分组/标签搜索、SSH 隧道状态与启停、`AppLock` 锁定态隐藏敏感主机/隧道信息，以及菜单栏连接/新建本地终端通知单次消费 | 锁定态零敏感元数据暴露，搜索与一键连接/启停隧道即时响应，多窗口环境无重复打开标签页 | `V37MenuBarAndLocalShellTests` |
| **TC-V37-SFTP-01~03** | `SFTPDirectoryComparator` O(N) 目录差异分类、2s 时间容差、方向预设与安全文件名校验 | P0 | 验证 `.onlyLocal`/`.onlyRemote`/`.modified` (`localNewer`/`remoteNewer`/`sameTimestamp`)/`.typeMismatch`/`.identical` 分类、隐藏文件开关、`bidirectionalNewer`/`mirrorLocalToRemote`/`mirrorRemoteToLocal` 预设及 `..`/路径分隔符拦截 | 分类与计数 100% 精确，绝不执行破坏性删除，`.typeMismatch` 与非法文件名强制隔离跳过 | `V37SFTPQuickLookAndCompareTests.testTC_V37_SFTP_01` ~ `03` |
| **TC-V37-SFTP-04~05** | `SFTPFolderCompareViewModel` 本地读取、行级勾选切换与 `TransferManager` 批量同步入队 | P0 | 加载真实本地目录与远端列表，切换方向预设与单行动作，执行 `enqueueSelectedTransfers` | 仅入队所选上传/下载项，批次完成后准确回调快照并自动复位 `isSyncing` | `V37SFTPQuickLookAndCompareTests.testTC_V37_SFTP_04` ~ `05` |
| **TC-V37-SFTP-06** | `SFTPQuickLookController` 原生空格预览护栏、会话级 `0o700` 缓存防穿越与断开自动清理 | P0 | 校验文件夹/断链/>15MB 体积上限拦截、`../` 与反斜杠文件名净化、焦点在重命名/路径栏/搜索框时抑制 `Space` 误触，以及会话断开自动清理缓存目录 | 仅常规安全文件进入 Quick Look，缓存权限严格 `0700` 且断开即刻清除零残留 | `V37SFTPQuickLookAndCompareTests.testTC_V37_SFTP_06` |
| **TC-V37-SFTP-07~08** | `SFTPItem.parseDirectoryListing` 零正则单遍 UTF-8 扫描兼容矩阵与万级条目 `<15ms` 基准 | P0 | 校验 GNU epoch/ISO/BSD 3 段日期、前导空格文件名、CRLF、中文、含空格软链与特殊权限位 (`suid`/`sgid`/`sticky`)，并在 Debug 下解析 10,000 条 `ls -la` 输出 | 全格式逐字段精确对齐，10,000 条目录列表 Debug 解析稳定 `< 15ms`（实测 ~6ms） | `V37SFTPQuickLookAndCompareTests.testTC_V37_SFTP_07` ~ `08` |

---

### 模块 25：VT220/xterm 协议完备性、提示符快捷巡航、动态终端标题与命令块排障矩阵 (v1.38.0 VT220/xterm Completeness, Prompt Marks Navigation, Dynamic Title & Command Block Inspector Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-V38-VT-01** | `DEC ?1004` Focus In/Out 焦点报告、去重防抖与多窗格焦点隔离 | P0 | 单字节分片输入 `\e[?1000;1004;1006h`，校验 `encodeFocusEvent`、`DECSTR`/`RIS` 复位，以及双窗格切换第一响应者与窗口激活/失焦事件 | 仅当前聚焦且开启 `?1004h` 的窗格在状态变化时单次发送 `\e[I`/`\e[O`，兄弟窗格与重复通知零误报 | `V38VTCompletenessAndPromptNavTests.testV38_DEC1004_*`, `testV38_NativeTerminalView_FocusReportingDeduplicationAndPaneIsolation` |
| **TC-V38-VT-02** | `DEC ?7` (`DECAWM`) 自动换行开关、右边界覆写与双宽 CJK 字形保护 | P0 | 在普通与备用屏关闭 `?7l` 后持续向行尾输出 ASCII 与中文双宽字符、测试挂起换行取消及 `?7h`/`DECSTR`/`RIS` 恢复 | `?7l` 下光标钳制于 `cols - 1` 原地覆写且半覆盖宽字符干净清除不越界，恢复 `?7h` 后正常软换行 | `V38VTCompletenessAndPromptNavTests.testV38_DEC7_DECAWM_*` |
| **TC-V38-VT-03** | `DEC ?6` (`DECOM`) 原点模式与 `DECSTBM` 滚动区相对定位及钳制 | P0 | 设置 `3;7r` 滚动区并开启 `?6h`，测试自动归位 `(scrollTop, 0)`、`CUP`/`HVP`/`VPA` 相对行号与越界钳制、动态更新 `DECSTBM` 及 `?6l` 恢复 | `?6h` 下所有绝对行寻址均相对于 `scrollTop` 且严格钳制在滚动区内，绝不污染区外页眉页脚 | `V38VTCompletenessAndPromptNavTests.testV38_DEC6_DECOM_*` |
| **TC-V38-VT-04** | 零堆分配位图可编程水平制表位 (`HTS`/`TBC`/`CHT`/`CBT`) 与 `>512` 列扩容 | P0 | 执行 `CSI 3 g` 全清、`ESC H` 自定义设位、`CSI 0 g` 单点清除、`CSI Ps I`/`CSI Ps Z` 前后多跳与缩放至 `600` 列超宽视口 | `≤512` 列内联 `UInt64×8` 位图零堆分配，超宽扩容保留自定义位并无缝延伸 8 列默认制表位，`RIS` 还原默认 8 列间隔 | `V38VTCompletenessAndPromptNavTests.testV38_ProgrammableTabStops_*` |
| **TC-V38-VT-05** | `OSC 0` / `OSC 2` 动态窗口标题无锁回调、控制符/Bidi 净化与 `TerminalPaneItem` 联动 | P0 | 逐字节分片输入 BEL/ST 结尾的 `OSC 0/2`（含 CJK/Emoji、C0/C1/Bidi 欺骗字符与 `>256` 超长串），校验 `OSC 1` 隔离、空标题清空、`RIS` 复位、与会话名重复抑制及偏好开关 | 彻底剥离 ANSI/控制符/Bidi 覆盖并限制上限，与会话/标签同名时自动隐藏避免冗余，关闭开关或 `tearDown()` 即刻归零 | `V38VTCompletenessAndPromptNavTests.testV38_OSC0_And_OSC2_*`, `V38TerminalTitleAndOutputFilterTests` |
| **TC-V38-NAV-01** | iTerm2 风格 `OSC 133` 提示符上下巡航 (`⌘↑` / `⌘↓`)、备用屏直通与行首瞬态高亮 | P0 | 在多段命令历史中触发 `⌘↑`/`⌘↓` 及菜单通知 `.aetherTermJumpPreviousPrompt`/`.aetherTermJumpNextPrompt`，验证备用屏 (`?1049h`) 按键直通、应用锁拦截与可编辑输入框透传 | 普通屏精准在 `OSC 133` 提示符行间上下跳转并渲染瞬态视觉标记，备用屏 TUI、锁定态与文本输入框零冲突 | `V38VTCompletenessAndPromptNavTests.testV38_PromptMarksNavigation_*`, `V38TerminalTitleAndOutputFilterTests` |
| **TC-V38-CMD-01** | `CommandBlockInspectorModel` 失败筛选、跨输出检索、收藏持久化与排障 Markdown 脱敏导出 | P0 | 在命令面板 `!` 模式切换 `全部 / 仅失败 / 已收藏`，检索命令+目录+输出预览关键词，收藏命令并导出含反引号代码块与 Bearer/密码输出的排障 Markdown | `.failedOnly` 精准隔离非零退出码（排除 `0` 与运行中），自适应扩展围栏防代码块逃逸，自动调用 `SessionLogRedactor` 脱敏敏感凭据 | `V38TerminalTitleAndOutputFilterTests`, `LiveServerComprehensiveE2ETests.testTC_LIVE_15_*` |

---

### 模块 26：WebDAV 自建私有云同步、监听端口一键本地转发与五阶段 SSH 连接诊断矩阵 (v1.39.0 WebDAV Sync, 1-Click Port Forwarding & 5-Stage SSH Connection Doctor Matrix)

| 用例 ID | 场景描述 | 优先级 | 测试步骤 / 验证方法 | 预期结果 | 自动化覆盖 / 状态 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **TC-V39-DAV-01~03** | WebDAV 端点 HTTPS 强制（仅放行本地回环 HTTP）、相对路径防穿越/防注入与 Basic/Bearer 钥匙串零明文隔离 | P0 | 校验远程 `http://` 拒绝、`http://127.0.0.1`/`localhost`/`[::1]` 放行、`..`/控制符/`?`/`#` 路径拦截，以及 Basic/Bearer 凭据仅存 `SyncCredentialStore` | 非安全传输与路径注入 100% 拦截，`UserDefaults` 与同步载荷零密码/Token 残留 | `V39WebDAVSyncTests.testTC01` ~ `testTC03` |
| **TC-V39-DAV-04~08** | RFC 4918 `GET`/`MKCOL`/`PUT` 幂等建目录、强 `ETag` `If-Match` `412` 并发冲突锁、`401/403` 诊断与 `.corrupted` 归档 | P0 | 验证首次 `404 -> nil`、`200` 提取强 `ETag`（过滤 `W/` 弱标签）、逐级幂等 `MKCOL` (`201/405/301`)、`.bak` 备份、`If-Match` 触发 `412` 冲突失效及损坏 JSON 自动备份 `.corrupted.<ts>` | 兼容坚果云/Nextcloud/ownCloud/群晖/Nginx WebDAV，并发覆写零静默丢数据，损坏载荷可追溯恢复 | `V39WebDAVSyncTests.testTC04` ~ `testTC08` |
| **TC-V39-DAV-09~10** | `PROPFIND Depth: 0` 连通性探测（含毫秒延迟）与双设备 WebDAV Smart Merge 全链路同步 | P0 | 执行 `testConnection()` 校验基础端点与父目录可达性；模拟双设备经 `.webdav` 源并发增改会话/片段并保留设备本地凭据 | 连通性延迟测量与错误提示清晰，双设备 Smart Merge 零丢单且本地凭据完整保留 | `V39WebDAVSyncTests.testTC09` ~ `testTC10`, `MultiSourceSyncAndReliabilityTests` |
| **TC-V39-PORT-01~04** | `QuickPortForwardPlanner` 通配符归一、无冲突本地端口分配 (`>=1024`)、既有隧道复用与安全浏览器 URL | P0 | 测试 `*`/`0.0.0.0`/`::`/`[::]` 归一至 `127.0.0.1`、保留显式绑定 IP、特权端口 `<1024` 与本地占用端口自动偏移避让、活动 `-L` 隧道去重复用及 Web 端口/进程 `http(s)://127.0.0.1:<port>` 生成 | 零端口冲突、零重复创建隧道，进程与端口看板支持一键「转发到本地」与「浏览器打开」 | `V39PortForwardAndDoctorTests` (`TC-V39-01 ~ 04`, `11`), `LiveServerComprehensiveE2ETests.testTC_LIVE_16_*` |
| **TC-V39-DOC-01~07** | `SSHConnectionDoctor` 五阶段非阻塞诊断（配置/密钥权限、DNS、TCP RTT、SSH-2.0 横幅、BatchMode 协商分类）、取消安全与脱敏 Markdown 报告 | P0 | 覆盖 `0644` 私钥 `chmod 600` 修复提示、跳板环路、DNS 失败、非阻塞 `O_NONBLOCK` TCP 超时/拒绝、`SSH-2.0` vs HTTP 错配/EOF、HostKey 冲突/旧算法 `HostKeyAlgorithms` 建议/允许认证方式、任务取消与 `formatMarkdownReport(redacted: true)` | 全程非阻塞可随时取消，精准定位故障阶段与可复制修复方案，脱敏报告彻底擦除主机名、解析 IP、用户名与本地家目录路径 | `V39PortForwardAndDoctorTests` (`TC-V39-05 ~ 11`), `LiveServerComprehensiveE2ETests.testTC_LIVE_16_*` |
| **TC-V391-HANG-01~06** | `MenuBarExtra(isInserted:)` 幂等写回与异步延迟护栏（杜绝 macOS 27 `NSStatusItem.isVisible` KVO 启动死循环） | P0 | 模拟 `MenuBarExtraController` 每次场景图更新通过 `isVisible` KVO 回调 `isInserted` Binding setter；验证无护栏复现死循环、幂等护栏零 `objectWillChange` 发布、真实 ⌘-拖拽移除单次持久化、UI 测试抑制态绝不写回或震荡、及 `ApexTermApp.menuBarInsertionBinding` 源码接线 | 启动后主线程 0 反馈死循环、0 `Publishing changes from within view updates` 警告、空载 CPU < 2% | `V39HangRegressionTests` (`TC-V391-HANG-01 ~ 06`) |
| **TC-V392-SYNC-01~02** | iCloud/多源自动同步双层防回环（同步锁阻断 + 同步内容摘要比对）与幂等跳过无差异写盘 | P0 | 开启 `isAutoSyncEnabled` + `pushOnChangeEnabled` 执行 `performSmartMerge` 拉取远端会话/隧道后静置 `>4×` 防抖间隔；触发 `SSHTunnelManager` 运行态 `objectWillChange` 及无差异 `replaceAllSessions` 后验证零冗余写盘，随后真实新增会话验证自动推送仍即时生效 | Smart Merge 零 4 秒防抖死循环、无差异同步零重复写 `cloud_vault.json` 与本地 JSON、空载 CPU 稳定 `< 2%` | `MultiSourceSyncAndReliabilityTests` (`testDebouncedSyncDoesNotFeedbackLoopAfterSmartMerge`, `testUnrelatedRuntimeChangeAndIdenticalPayloadDoNotTriggerRedundantWrites`) |
| **TC-V393-MON-01** | 顶部监控胶囊自定义显示指标（CPU / 内存 / 磁盘 / 网络）持久化、预设切换与至少保留 1 项约束 | P0 | 校验 `MetricCapsuleField` 规范化排序、取消勾选最后一项时的保护约束、4 档预设切换、`AppSettings.metricCapsuleFields` 持久化与 `resetToDefaults()` 还原，以及多选指标紧凑速率格式化（`B/s`~`G/s`）与跨已选指标最高告警级别联动 | 顶部胶囊按用户所选指标紧凑单行展示且始终保留至少 1 项，告警色与多指标实时同步，右键菜单与面板菜单即时生效 | `V39MetricCapsuleAndIPTests` |
| **TC-V393-MON-02** | 系统监控悬浮/停靠面板服务器 IP 展示与一键复制（含 IPv6、非默认端口与本地 Shell 隐藏） | P0 | 验证 IPv4/IPv6/域名在默认 22 端口与非标准端口下的端点胶囊展示格式、一键复制仅输出纯净 IP/主机地址（剥离端口与中括号）并触发 1.5s 绿色确认态，以及本地终端隐藏 IP 复制入口 | 远端 SSH 会话在悬浮与侧边停靠监控面板均可一键复制纯服务器 IP，本地 Shell 零误展示 | `V39MetricCapsuleAndIPTests` |
| **TC-V200-QA-01~16** | v2.0.0 渲染架构重写与全量页面零闪烁门禁（全工程零 `.repeatForever`、零 AppKit `ProgressView`、纯 `TimelineView+Canvas` 加载组件、移除所有非作用域 `.animation(_:body:)` 闭包、macOS 26+ `.sharedBackgroundVisibility(.hidden)` 工具栏胶囊、`SessionEditModal` 同步零首帧闪烁初始化、`UpdateSheetPresenterBridge` 根场景隔离、动态 `NSColor` 系统浅/深色切换、5 处应用锁弹窗防绕过、`KnownHosts` 原子批量冲突清理、`Zsh` ANSI-C `$'\e]133;B\a'` 提示符集成修复及安全防泄漏全链路回归） | P0 | 覆盖 `TC-QA-01 ~ 16` 全量自动化测试，并结合 macOS 27 实机 12 页面多帧连拍零闪烁校验、真实 SSH 服务器端到端验收及统一运行日志零 Fault 审计 | 零明文口令入参、零 `.repeatForever`、零 AppKit `ProgressView`、零 `CA commit` 告警、零弹窗/登录页/工具栏闪烁、本地 Zsh 提示符零转义乱码、全部 12 页面与真实服务器链路 100% 稳定 | `V39QualityAuditRegressionTests` |
| **TC-UI-POLISH-01~09** | **RG-23** 核心 UI 排版、多状态布局矩阵、侧边栏宽度/悬停约束与更新弹窗全状态防裁切回归 | P0 | 校验 `ApexFormFieldRow` 两栏对齐与 `Text(verbatim:)` 防占位蓝链、`ApexStepperRow` 数值贴合步进器、`SSHKeyImportSheetView` 纵向堆叠零重复标签、`SessionEditModal` 创建/编辑/克隆与 4 认证模式、`AboutView` 特性胶囊严格单行、`SidebarView` 在 `200/252/300pt` 下无溢出且 `.collapsible(false)` + `.navigationSplitViewColumnWidth`，以及 `UpdateSheetView` 全 8 状态（`idle`/`checking`/`updateAvailable`/`downloading`/`preparing`/`readyToRestart`/`upToDate`/`failed`）统一 `468 × 392pt` 零裁切与 `ReleaseInfo.sanitizedReleaseNotes` 剥离 `<!-- aethernative ... -->` | 全核心页面多状态渲染零溢出/零裁切/零蓝链/零悬停漂移/零内部同步 YAML 泄漏，并通过 `./scripts/capture_ui_previews.sh` 支持一键 Retina 截图自检 | `UILayoutPolishRegressionTests`, `UIQualityOverhaulTests`, `V321UpdaterSignatureTests` (`RG-23`) |
| **TC-UI-POLISH-10** | 检查更新与当前版本日志 | P1 | 在新版本、已安装同版本、已安装更高版本下检查长日志，并检查仅含隐藏元数据的日志 | 同版本和新版可滚动阅读，标题和底部按钮固定。版本不匹配不展示旧日志，空日志明确提示 | `UILayoutPolishRegressionTests.testUpdateNotesScrollForAvailableAndMatchingInstalledVersion`、浅色与深色截图 |
| **TC-UI-POLISH-11** | 更新状态连续性 | P1 | 长日志进入下载、准备、待重启，检查失败后重试，重新检查已就绪版本，异常未闭合注释 | 8 种状态标题和操作区位置稳定，日志独立滚动，检查失败不复用旧包，待重启不被检查覆盖，隐藏元数据不外露 | `WorkspaceResizeRegressionTests`、`UILayoutPolishRegressionTests`、`V321UpdaterSignatureTests` |
| **TC-SYNCSW-01~07** | **RG-19** 多源云同步总开关与各同步源独立开关持久化、状态隔离、并行同步、单源故障隔离与防抖阻断回归 | P0 | 使用纯内存 `UserDefaults`（零 `.plist` 残留）与 `SpyCloudStorageBackend` 逐项验证：总开关/各源独立开关持久化与旧版兼容迁移、总开关关闭时阻断自动推送/定时同步/手动同步并完整保留各源开关状态、总开关开启但 0 源启用时的友好拦截、同时启用多个同步源仅同步已开启后端且未启用源零 IO、单源失败不影响其他健康源正常落盘、未启用源仍支持独立连接测试，以及关闭总开关取消在途 4 秒防抖推送 | 总开关与各源独立开关分层控制严格生效，多源同步隔离容错零相互阻塞，未开启源零多余网络请求 | `SyncSwitchControlTests` (`RG-19`) |
| **TC-BW-01~10** | **RG-19** 纯原生自托管 Bitwarden / Vaultwarden 端到端加密引擎与同步回归（PBKDF2/Argon2id、可选 SSH 密码与私钥同步） | P0 | 验证纯 Swift `BitwardenArgon2id` 与 RFC 9106 Section 5.3 官方测试向量逐字节一致、PBKDF2/HKDF-Expand/AES-256-CBC-HMAC 加密与篡改 MAC 拒收、自托管 HTTPS/子路径/云端/回环路由校验、零凭据落盘 `UserDefaults`、API Key 登录与 >64KB zlib 压缩无重入更新、Argon2id + 主密码 + TOTP 2FA 及错密码拦截、双机脱敏双向合并、可选 `syncCredentials` 端到端加密同步 SSH 密码/私钥口令/密钥保险库私钥、多源开启时 Bitwarden 凭据零泄漏至 iCloud/SFTP/GitHub/WebDAV，以及 HTTP 401 令牌自动刷新重试 | 无需安装 `bw` CLI 即可端到端加密直连自托管 Vaultwarden / Bitwarden，服务器全程仅存密文，且可选 SSH 凭据严格隔离在 Bitwarden 内 | `BitwardenSyncTests` (`RG-19`) |

---

### 发布说明同步检查

| 用例 ID | 场景描述 | 预期结果 | 自动化覆盖 |
| :--- | :--- | :--- | :--- |
| **TC-RELEASE-NOTES-01** | 官网双语 Release 元数据完整、CRLF、无区块、缺少任一语言、空更新条目、非法 YAML/不安全标签 | 完整内容通过，异常返回非零并指出缺失字段，Actions 显示提醒但继续下载同步 | `scripts/tests/test_site_release_notes.py` |

---

## 三、 历史高频 Bug 与排查指南 (electerm / FinalShell 经验总结)

1. **Bug 1: 终端持续输出海量日志导致 UI 完全死锁**
   - **根本原因**：直接在主线程向 Text 视图追加高频字符串，导致主事件循环卡死。
   - **防护手段**：必须使用后台 RingBuffer 环形缓冲区，限制最大行数，并按 16ms (60Hz) 或 8ms (120Hz) 批量合并冲刷到渲染层。
2. **Bug 2: 退出 `vim` 或 `htop` 后终端留下一屏乱码或光标丢失**
   - **根本原因**：未能正确响应终端退出备用缓冲区的 DEC 模式转义序列 (`\033[?1049l` / `\033[?25h`)。
   - **防护手段**：VTParser 必须拦截并处理备用屏幕恢复与显示光标控制码。
3. **Bug 3: 复制粘贴多行 Shell 命令意外被全部自动执行**
   - **根本原因**：未启用括号粘贴模式 (Bracketed Paste Mode)，换行符被当作即时回车。
   - **防护手段**：在检测到粘贴内容包含 `\n` 且远端开启保护时，包裹 `\033[200~` 和 `\033[201~` 序列。
4. **Bug 4: 中文字符和英文字符混排时，光标位置左右漂移**
   - **根本原因**：字体非等宽或东亚字符宽 (East Asian Width) 未计为双列宽 (2 columns)。
   - **防护手段**：严格使用 wcwidth 算法计算字符列宽，采用系统原生 SF Mono / Menlo 等宽字体渲染。

## macOS 界面一致性与小窗口回归（RG-23）

运行 `swift test --filter 'InterfaceConsistencyTests|UILayoutPolishRegressionTests|UIQualityOverhaulTests'`。运行 `./scripts/capture_ui_previews.sh <临时目录>` 可生成浅色、深色和大字号预览，检查后清理临时目录。预览可能显示本机路径、偏好和同步状态，只在本机查看。

| 场景 | 检查内容 |
| --- | --- |
| TC-UI-24 | 四档字号下，中文、英文、加载中按钮同排等高，小号至少 24 pt，常规至少 30 pt。悬停不缩放。 |
| TC-UI-25 | 分组管理在 540 × 420 下测试超长名称、默认组、空组和普通组。图标与强调色两行等宽，末项可见。长名称可悬停查看。核对新建、移入、改名、合并、删除确认文案。 |
| TC-UI-26 | 600 × 400 工作区、200 pt 侧栏、双栏终端和 SFTP 矮面板。加载、无连接、空目录与失败时状态随可用高度切换，失败可重试。命令面板避免重复分类文案。 |
| TC-UI-27 | 720 pt 进程监视器下，Kubernetes 表头及行内操作不被裁切。核对端口、容器、服务与日志页的列、标题和操作位置。 |
| TC-UI-28 | 设置六页、五种同步源、密钥导入、主机指纹、外部编辑和审计日志空状态。路径中间截断并可查看全文，搜索条顶对齐。 |
| TC-UI-29 | 更新八种状态和长错误文案，版本缺失时隐藏空版本标签。检查锁屏、命令变量、批量任务、分享导入导出、隧道与确认框。 |

检查范围与证据见 [界面检查记录](docs/ui-audit-20261228.md)。

### TC-UI-AX-222 · 自绘加载状态与监控详情
- 编辑器保存时检查按钮被禁用且无障碍值为“保存中”，完成后恢复；保存中继续输入应保留未保存提示。涵盖重试、取消和关闭保护。
- 更新检查与 SFTP 列表加载时验证实际状态文本。自绘动画为装饰，使用状态文本向辅助技术提供上下文。
- 多主题下核验网络实时吞吐和 CPU、内存及交换历史图标题，保留可见性、断连与重连断言。

### TC-BW-222 · Bitwarden 密文长度和同步反馈
- 模拟服务端在密文备注超过 10,000 字符或自定义字段值超过 5,000 字符时返回 HTTP 400。验证边界 7,439 / 7,440 字节、可压缩与难压缩数据、旧格式读取、单条笔记更新及缺块拒读，大配置切回小配置不留分片。
- 检查同步错误仅出现一次，连接结果与同步状态分开显示，两种覆盖操作仍需确认；超限错误使用中文提示，其他错误保留原始原因。
- SSH / SFTP 验收使用面包屑进入路径编辑，验证取消、提交与缩放；Vim 多行粘贴须实际确认。侧栏主机计数包含无障碍单位。

### TC-SFTP-DROP-222 · 空目录接收 Finder 上传
- 空剪贴板和网页地址不触发上传，包含空格的本地文件路径完整保留。
- 真机交互通过 Finder 拖入空目录，检查列表可见、传输非模态、远端 SHA-256 和手动展开的完成记录。窗口吸附后使用未遮挡的实际落点。
- Finder 拖入窗口时即使应用激活也不可替换拖放接收区。加载和空目录共用接收区，拖动时只显示松开上传提示。

### TC-AUDIT-224 · 五维全面审计安全、稳定性、协议与性能加固（`ComprehensiveAuditHardeningTests`）
- **安全与合规**：`SSHArgumentBuilder` 拒绝 `PKCS11Provider`/`SecurityKeyProvider`/`UserKnownHostsFile`/`RemoteForward`/`ForwardAgent`/`StrictHostKeyChecking=no` 等高危指令；`.aetherpack` 导入默认剥离未授权 `proxyCommand` 且 `SharePackCrypto` 将 header 纳入 AES-GCM AAD 校验；`ZmodemTransferSession` 在安装回调时强制审批 `ZRQINIT` 且落地文件自动加 `com.apple.quarantine`；`ExternalEditSessionManager` 拦截 `.command`/`.tool`/`.terminal`/`.pkg` 默认执行并强制 `chmod 0600` + Quarantine；`UpdateManager` 强制 HTTPS、防降级重定向、生产默认 SHA-256 Fail-Closed 与防签名降级校验；`BitwardenCrypto` 拒绝含 `macKey` 时的 Type 0 降级密文并限制 PBKDF2/Argon2id 参数范围；`PrivacyInfo.xcprivacy` 声明 `SystemBootTime` (`35F9.1`) 及顶层隐私字段；本地 JSON 存储与直连复用目录均强制 `0700`/`0600`。
- **稳定性与网络协议**：`SSHTunnelManager.drainTunnelLog` 防止关闭后 fd Use-After-Close 阻塞主线程，远程 `-R` 隧道等待转发确认且将 `remote port forwarding failed`/`administratively prohibited` 判为永久失败；`NativeSSHSession` 阻塞管道读取移出 Swift 协作线程池、持久监控流改用 `DispatchSourceRead` 消除 `readabilityHandler` 竞态、断网健康检查驱逐故障 `ControlMaster` 打破多标签活锁；`NetworkWakeMonitor` 断网清空网卡签名并修复唤醒竞态与 `start()` TOCTOU；`iCloudSyncManager` 修复同步中删除会话复活、书签墓碑永久锁死与远端损坏阻断强制上传；`GitHubSyncBackend` 改用 `.ephemeral` 并支持 >1MB Blob API 回退；`SFTPSyncBackend` 补齐执行超时、真实任务取消与 `sh -c` 兼容；补齐 VT `DA1`/`DA2`/`DSR`/`CPR`、备用屏重入幂等、`DECAWM` 恢复、`CSI ;5H`、Kitty `F3`/小键盘回车、`SSHConfigParser` 通配继承与重复块合并（O(N)）、ZMODEM `ESCCTL`/`ZRPOS` 帧头重同步与 4 GiB 校验。
- **UI 与性能**：应用锁通知联动关闭 Quick Look、隧道/笔记/云同步/监控/外部编辑 Popover 及 SFTP 弹窗；`ApexTermApp` 多窗口按窗独立持有 `WorkspaceWindowController`；终端查找防回溯超时+增量高亮、`⌘` 悬停按行缓存、`glyphAdvanceCache` 满额淘汰、`SessionLogger` 轮转文件数封顶（≤10）、命令面板 `!` 历史缓存、目录对比与 QuickEditor Diff 移出 `@MainActor`。
