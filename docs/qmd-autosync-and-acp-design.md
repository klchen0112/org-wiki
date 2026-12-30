# qmd 自动同步与 ACP 问答设计

本文记录两项已确认并落地的设计：保留可选的 `qmd` 并新增后台自动同步模式，以及贯彻「本项目不再使用 `gptel`，统一使用 ACP（`agent-shell`）并返回结果」的长期决策，以 `org-wiki-acp.el` 替代 `org-wiki-gptel.el`。

## 一、可选 `qmd` 自动同步模式

### 改动目标

- 保持 `qmd` 为默认关闭、完全可选的外部检索后端；未安装或未配置 `qmd` 时不启动外部进程、不产生额外开销。
- 新增非阻塞的全局 minor mode `org-wiki-qmd-autosync-mode`，在本地笔记保存、记忆增改忘及周期巡检时自动后台运行 `sync`，在向量检索模式且本地模型就绪时自动续跑 `embed`，减少手动维护遗漏并避免阻塞 Emacs UI 或 MCP 请求。

### 方案

1. **保持可选与无感回退。**
   - `org-wiki-qmd-enabled` 和 `org-wiki-qmd-autosync-mode` 均默认关闭。
   - 启用 `org-wiki-qmd-autosync-mode` 且 `org-wiki-search-backend` 为 `auto` 时，查询会自动使用已就绪的 `qmd`；当 `qmd` 未安装、尚未完成 `setup`、后台同步正在持锁、索引未就绪或查询出错时，所有检索立即回退 Emacs 内部检索，绝不阻塞调用方。

2. **配置项与触发时机。**
   - `org-wiki-qmd-autosync-debounce`（默认 `2` 秒）：合并短时间内的连续文件保存或多次记忆写入。
   - `org-wiki-qmd-autosync-interval`（默认 `300` 秒，设为 `nil` 关闭周期检查）：兜底检测 Emacs 外部的文件新增、修改或删除。
   - `org-wiki-qmd-autosync-embed`（默认 `t`）：当 `org-wiki-qmd-search-mode` 为 `vsearch` 或 `query` 且 `org-wiki-qmd-models` 中所需本地模型均已配置且可读时，在异步 `sync` 提交成功后自动异步续跑 `qmd embed`（模型签名变化或缺少上次成功记录时加 `--force`）。关键词模式（`search`）或模型未配齐时不运行 `embed`，也绝不自动下载模型。
   - **触发来源**：
     - 开启 `org-wiki-qmd-autosync-mode` 时执行一次检查。
     - `after-save-hook`：仅响应本地 `org-wiki-root` 以及 `root-and-roam` 模式下 `org-roam-directory` 内的 `.org` 文件保存。
     - 在 `org-wiki-memory.el` 新增轻量钩子 `org-wiki-memory-after-mutate-hook`，于 `remember`、`update`、`forget` 原子落盘后触发，使 `org-wiki-memory.el` 无需硬依赖 `org-wiki-qmd.el`。
     - 周期定时器（按 `org-wiki-qmd-autosync-interval` 触发）。

3. **异步状态机与并发控制。**
   - 复用现有跨进程 `maintenance.lock`、进程组追踪（`org-wiki-qmd--record-process`）、输出字节上限（`org-wiki-qmd-output-limit`）与超时控制，新增基于进程 sentinel 的异步执行路径，避免阻塞 Emacs 主循环和 MCP 请求。
   - 扫描快照与上次提交的 `manifest.json` 无变化且当前索引已就绪时直接跳过，不启动外部 `qmd` 进程。
   - 发现待同步源存在未保存 buffer 时静默跳过本轮，将原因记录到 `org-wiki-qmd-last-error`，待用户保存后由 `after-save-hook` 再次触发。
   - **单任务串行**：后台任务运行期间收到新触发时仅置位 `pending`，当前轮成功后补跑一轮；任务失败时不自动无限重排，避免死循环。
   - 原有手动命令 `org-wiki-qmd-setup`、`org-wiki-qmd-sync`、`org-wiki-qmd-embed` 和 `org-wiki-qmd-status` 语义保持不变。

### 影响范围与验收

- **涉及文件**：`org-wiki-qmd.el`、`org-wiki-memory.el`（仅新增 `org-wiki-memory-after-mutate-hook` 及落盘后触发）、`org-wiki-qmd-test.el`、`org-wiki-memory-test.el`、`README.md`、`docs/qmd-cli-contract.md`。
- **运行与维护成本**：仅在用户显式启用 `org-wiki-qmd-autosync-mode` 时增加防抖/周期定时器及后台 `qmd` 子进程开销；未启用或未安装 `qmd` 时无新增运行时成本。
- **验收要点**：
  1. 未安装或未开启 `qmd` 时，启用/使用现有功能零报错、不启动进程。
  2. 保存 Wiki 笔记或通过记忆工具执行 `remember`/`update`/`forget` 后，经防抖自动触发异步 `sync`，期间 Emacs 主线程与搜索可立即响应（未就绪时自动回退内部检索）。
  3. 快照无变化或存在未保存源 buffer 时跳过外部进程启动，后者记录诊断信息。
  4. 向量模式（`vsearch`/`query`）且本地模型已配齐时，`sync` 成功后自动续跑异步 `embed`；关键词模式或缺少模型时不执行 `embed`。
  5. 运行中收到新写入仅补跑一轮，失败后不会无限重排。

---

## 二、弃用 `gptel`，统一通过 ACP（`agent-shell`）执行自动检索与返回

### 改动目标

落实项目已敲定的长期决策：不再使用 `gptel`，本项目所有模型交互统一使用 ACP（基于已有运行时依赖 `agent-shell`），并通过 ACP 返回结果。移除 `org-wiki-gptel.el` 及 `gptel` 相关依赖，新增 `org-wiki-acp.el` 提供问答与对话入口。

### 方案

1. **共享 ACP 代理配置。**
   - 复用或抽离 `org-wiki-digest.el` 中已验证的 `agent-shell` 配置解析逻辑。
   - 提供 `org-wiki-acp-agent-config-function` 自定义变量，默认为空时回退读取 `agent-shell-preferred-agent-config`（及 `agent-shell-agent-configs`）。
   - 提供 `org-wiki-acp-timeout`（超时控制）等必要参数。

2. **自动检索并通过 ACP 返回。**
   - **`M-x org-wiki-ask`**（由 `org-wiki-acp.el` 提供）：
     - 自动调用 `org-wiki--search`（`qmd` 就绪时走 `qmd`，否则自动回退内部检索），读取命中节点的完整正文及必要反链上下文。
     - 将问题、检索上下文与 Org 引用纪律（要求使用 `[[id:...][标题]]` 引用并如实报告覆盖缺口）一并提交给受限的临时 ACP 会话（`agent-shell-new-temp-shell` + `agent-shell-subscribe-to`）。
     - 流式接收 `agent-message-chunk` 并以 Org 格式写入 `*org-wiki-ask*` buffer，回合结束或出错后自动销毁临时会话。
     - 禁用文本文件写入能力，拒绝意外的权限请求，避免后台问答产生越权修改。
   - **`M-x org-wiki-chat`**（由 `org-wiki-acp.el` 提供）：
     - 打开持久化 `agent-shell` ACP 会话 buffer。
     - 通过在克隆的 agent config 上设置 `:mcp-servers`（复用 `agent-shell-mcp-servers` 协议结构）挂载本地 `org-wiki` 及检测到的 `org-wiki-memory` MCP 工具（经 `emacs-mcp-stdio.sh` 连接当前 Emacs socket 与 server ID），在对话中按需检索知识库并通过 ACP 返回结果。

3. **清理 `gptel`。**
   - 移除 `org-wiki-gptel.el` 和 `org-wiki-gptel-test.el`。
   - 清理 `Makefile`、`flake.nix`、`Eask`、`README.md`、`docs/wiki-digest-design.md` 以及覆盖率/基准脚本中的 `gptel` 条目。
   - 新增 `org-wiki-acp.el` 和 `org-wiki-acp-test.el`，复用类似 `tests/digest_acp.py` 与 `org-wiki-digest-test.el` 的可控本地假 ACP 脚本/mock 完成离线测试。

### 影响范围

- **涉及文件**：
  - 新增：`org-wiki-acp.el`、`org-wiki-acp-test.el`。
  - 移除：`org-wiki-gptel.el`、`org-wiki-gptel-test.el` 及 `Makefile`、`flake.nix`、`Eask`、`scripts/format.el`、`scripts/qmd-integration.el`、`org-wiki-qmd-test.el` 和文档中的 `gptel` 依赖与引用。
  - 修改：`tests/digest_acp.py`（增加 `ask` 与 `chat` 场景）、`scripts/coverage.el`、`README.md`、`docs/wiki-digest-design.md`。
