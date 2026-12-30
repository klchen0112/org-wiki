# Org-wiki 共享记忆设计

## 接入与项目绑定

客户端启动 `mcp-server-lib` 提供的 `emacs-mcp-stdio.sh --server-id=<服务名>`，通过本地 Emacs socket 调用五个公开工具：`org_memory_remember`、`org_memory_search`、`org_memory_read`、`org_memory_update` 和 `org_memory_forget`。Pi 和 DSH 使用各自的通用 MCP 客户端按需检索。

在 Emacs 配置中调用 `(org-wiki-memory-enable 服务名 工作区)`。注册时固定工作区及规范项目路径。上游 JSON-RPC 入口接收服务名，工具执行期间用动态绑定取得对应的项目上下文。同一个 Emacs 能同时处理多个项目的连接。

写入来源为 `mcp/<服务名>`。客户端可以提供 `request_key` 重试同一请求，省略时由 Emacs 生成 UUID。重放需沿用同一服务名，独立写入应使用不同的键。[接入与迁移指南](agent-memory.md)

### 纯终端接入（拟议）

目标是在 SSH 或无桌面的机器上使用现有五个 MCP 工具。项目固定的 stdio 脚本对每条 JSON-RPC 消息都调用 `emacsclient -e`，把请求交给已注册工作区的 Emacs 进程。读和写共用这条路径。进入 Emacs 后，记忆模块检查文件锁、未保存编辑和内容版本，再用同目录临时文件和重命名完成写入。[上游脚本](https://github.com/laurynas-biveinis/mcp-server-lib.el/blob/e93ef3a2c0b9d4e965321608f2b1c19ea655bb52/emacs-mcp-stdio.sh#L148-L155) · [写入实现](../org-wiki-memory.el)

建议在接入指南中补充无桌面的部署示例。已有 Emacs server 的用户可直接复用该实例及其工作区绑定。首次部署时，可在加载 org-wiki 的初始化配置中调用 `org-wiki-memory-enable`，然后在终端启动 `emacs --daemon=org-wiki`。客户端配置使用上游脚本，加上 `--socket=org-wiki --server-id=memory-wiki`。前者选择 Emacs 实例，后者选择该实例中已注册的工作区。运行脚本的环境需要能在 `PATH` 中找到 `emacsclient`，并能访问该实例的 socket。[GNU Emacs 服务说明](https://www.gnu.org/software/emacs/manual/html_node/emacs/Emacs-Server.html)

可分两步排查部署问题。在客户端的运行环境中执行 `command -v emacsclient` 确认程序路径，再用 `emacsclient -s org-wiki -e '(emacs-pid)'` 确认 socket 可达。验收时从同一环境通过 MCP 创建一条临时项目记忆，并按返回的 ID 读回。仓库已有使用无界面 Emacs 和上游脚本的集成测试。[stdio 集成测试](../tests/memory_stdio.py)

本方案的实施范围是接入指南。若部署环境只有 Emacs、允许启动短进程，但无法提供 `emacsclient` 或共享 socket，可另行设计一次性 `emacs --batch` 命令，从标准输入读取 JSON，显式提供工作区、Wiki 根目录和稳定的写入来源，复用现有 Elisp 存储函数。这适合 shell 调用。每次执行都会加载依赖，独立进程也无法查看其他 Emacs 的未保存缓冲区，需要验证跨进程文件锁、重试和索引一致性。需要现有 MCP 工具的客户端仍须满足上游 stdio 脚本的连接条件。

## 显式保存和修订记忆

用户可以点名 `$org-wiki-remember`，也可以说“记住这个决定”或“把上次那条记忆改为……”。[记忆技能](../.agents/skills/org-wiki-remember/SKILL.md) 直接使用客户端已连接、绑定目标工作区的记忆 MCP 服务。

- **新建。** 从用户指定的内容提取一条结论，填写 `title`、`summary`、`body` 和 `category`，调用 `org_memory_remember`。例如，“记住本项目的离线索引用 SQLite”对应 `project` 和 `decision`，“记住我在所有项目里都偏好中文回复”对应 `personal` 和 `preference`。默认范围沿用 `project`。
- **修订。** 有 Org ID 时直接调用 `org_memory_read`，只有描述时先用 `org_memory_search` 定位。目标有歧义时让用户选择。根据读回的完整记录应用所请求的修改，将当前 `revision` 作为 `expected_revision` 调用 `org_memory_update`。遇到版本冲突时重新读取，保留并发编辑。
- **重试和回执。** 每次独立写入生成一个 `request_key`。超时后重试同一次写入时复用服务、键和全部参数。收到成功结果后，用返回的范围、标题和 Org ID 链接向用户确认；结果仍未知时如实说明。

## Codex 和 Pi 的项目记忆自动写入

Codex 和 Pi 在 `~/open/org-wiki` 工作区通过本机 `http://127.0.0.1:8808/mcp` 共用项目记忆。Emacs 将五个工具注册在 `org-wiki` 下。此前代理使用了 `--server-id=org-wiki-memory`，导致握手成功后调用 `tools/list` 返回 `-32601 Method not found`。

1. 在本机 dotfiles 的 `modules/llm/org-wiki-mcp.nix` 将上游参数改为 `--server-id=org-wiki`，应用到当前用户服务并重启代理，使它重新读取 Emacs 的工具能力。客户端继续使用当前地址。
2. 在本仓库的 `AGENTS.md` 写明共同触发条件：用户敲定长期项目决策、明确持续适用的项目偏好，或本次工作验证了一条可复用的项目经验时，客户端在当轮结束前主动保存。候选方案和一次性进度跳过。自动记录使用项目范围，个人记忆沿用用户显式指定的流程。
3. 将上节手动 skill 扩展为两种入口共用的写入流程。自动保存前先按主题检索，已有相同结论则复用，结论有明确修订则读取当前版本后更新，新结论调用 `org_memory_remember`。项目指令明确要调用的 MCP 工具，使两端即使只加载项目指令也能执行。成功后给出 Org ID 链接。

验收先检查原 HTTP 端点列出的工具名称，再从项目目录各开一个新的 Codex 和 Pi 会话，以明确标识为验收数据的项目决定触发写入，输入不含“记住”等保存指令。检查两端的实际工具调用，用另一端按 ID 读回，并验证重复结论复用已有记录。完成后用 `org_memory_forget` 清理本次产生的验收记录。

### 验收发现：读取关联节点时关闭临时缓冲区

两端已经能够发现五个工具，并在项目决策定稿时主动调用写工具。Pi 的一条写入在客户端超时后落盘，另一个 Pi 会话复用了其 ID。Codex 通过 MCP 读回了这条记录。Codex 自己的写入获得单次批准后也发生超时。对相同文本只读重跑关联匹配，捕获到调用链 `org-wiki-memory--link-target → kill-buffer → kill-buffer--possibly-save → read-from-minibuffer`。Emacs 询问是否关闭已修改的临时缓冲区，后台 MCP 请求随之等待。

已实施以下修复：

1. 在 `org-wiki-memory--link-target` 读取候选 Org 文件的临时缓冲区中，先执行 `(delay-mode-hooks (org-mode))` 和 `(set-buffer-modified-p nil)`，再用 `let` 动态绑定 `buffer-file-name`。正常返回或异常退出时都会自动恢复 `buffer-file-name` 为 `nil`，然后再由 `with-temp-buffer` 释放缓冲区，避免触发 `kill-buffer--possibly-save` 提示以及 `recentf` / `save-place` 等 `kill-buffer-hook` 污染。用户正在编辑的缓冲区及文件内容继续由现有锁和版本检查保护。
2. 在 `org-wiki-memory--link-matches` 中增加 `org-wiki-memory--name-mentioned-p` 预先校验 ASCII 标识符边界，避免像 `on` 这样的短标题因出现在 `Sonarr`、`Python`、`config`、`version` 等词内部而反复打开并解析无关文件。
3. 在 `org-wiki-memory--invoke` 中处理 `request_key` 为 JSON `null`（`:null`）的情况，回退生成 UUID，避免报错 `invalid_field: request`。

在 `org-wiki-memory-test.el` 中新增 `org-wiki-memory-link-target-no-save-prompt` 回归测试，拦截 `kill-buffer--possibly-save` 与 minibuffer 提示，并在 `kill-buffer-hook` 中断言临时缓冲区的 `buffer-file-name` 和 `buffer-modified-p` 均为 `nil`，同时覆盖短词边界过滤与 `:null` `request_key`；在 `tests/memory_stdio.py` 中补充 `request_key=None` 的集成断言。

## Antigravity MCP 接入

目标是为 Antigravity 接入 `org-wiki-memory` 的五个项目/个人记忆工具（`org_memory_*`），使 Antigravity 与同一工作区的其他 MCP 客户端共用 Emacs 记忆后端以及本仓库的 `AGENTS.md` / `org-wiki-remember` 记忆规则。

### 方案

1. **仓库通用文档走直接 stdio。** 在 [接入与迁移指南](agent-memory.md) 的「标准 MCP 接入」小节补充 Antigravity 的 `mcp_config.json` 示例（复用 `mcp-server-lib` 自带的 `emacs-mcp-stdio.sh --server-id=<服务名>`），并说明全局 `~/.gemini/config/mcp_config.json` 与工作区插件 `.agents/plugins/<插件名>/mcp_config.json` 的作用域差异。
2. **本机 dotfiles 统一复用常驻 Streamable HTTP 端点。** 本机已通过 dotfiles 的 `modules/llm/org-wiki-mcp.nix` 常驻暴露 `http://127.0.0.1:8808/mcp`（底层仍通过 `emacs-mcp-stdio.sh --server-id=org-wiki` 连接 Emacs）。在 `~/dotfiles/modules/llm/google.nix` 中引用 `lib/org-wiki-mcp.nix`，通过 Home Manager `home.activation.antigravityOrgWikiMemory` 用 `jq` 将 `mcpServers.org_wiki_memory`（`url: "http://127.0.0.1:8808/mcp"`）原子合并写入 `~/.gemini/config/mcp_config.json`，保留手工添加的其他 MCP 条目，与 Codex / DSH / Pi 保持一致。

### 影响范围与验收

- **仓库内改动**：仅更新 `docs/agent-memory-design.md` 与 `docs/agent-memory.md`，不改动 Elisp 代码、测试或构建配置。
- **本机 dotfiles 改动**：更新 `~/dotfiles/modules/llm/google.nix`；不再需要手工在 `~/.local/share/emacs/` 单独保留 `emacs-mcp-stdio.sh`。
- **验收**：检查 dotfiles 配置求值与 Home Manager 激活后的 `~/.gemini/config/mcp_config.json` 内容为合法 JSON 且指向 `http://127.0.0.1:8808/mcp`；向 `http://127.0.0.1:8808/mcp` 执行一次 MCP `initialize` + `tools/list` 握手，确认返回 5 个 `org_memory_*` 工具。新开或刷新 Antigravity 会话后即可加载该 MCP 服务。
- **回退**：从 `~/dotfiles/modules/llm/google.nix` 移除 `antigravityOrgWikiMemory` 并从 `~/.gemini/config/mcp_config.json` 删除 `org_wiki_memory` 条目即可断开，不影响已有 Org 记忆文件及其他客户端。

## 存储、召回与纠正

- **存储范围。** 每条记忆有稳定的 Org ID。总结直接以 `WIKI_KIND` 标记为道、法或术，原始观察使用 `Memory`。项目记忆位于 `org-wiki-root/agent-memory/<项目键>/`，可跨项目使用的个人记忆位于同级 `personal/`。项目键取自规范化路径的哈希，同一 Git 仓库的多个 worktree 共用 Git 公共目录，普通目录各自独立。搜索和按 ID 操作都限定在当前项目与个人目录。
- **文件名。** 新记忆使用 `YYYYMMDDTHHMMSSZ-<12 位哈希>-<ID 后缀>.org`。时间戳为 UTC，短哈希包含记忆内容、服务来源和请求标识，以区分同一秒内的独立写入。重试和更新沿用已有文件名，旧格式 `<Org ID>.org` 也可以继续使用。
- **召回。** Emacs 统一选择检索后端。启用 qmd 后，记忆搜索与普通 Wiki 搜索共用索引和后端设置。Emacs 只接受当前项目及个人目录中的记忆，验证原始 Org 记录后按 qmd 排名返回。qmd 关闭、失败或没有可用结果时，Emacs 在同一范围内做文字匹配。
- **并发修改。** 读取结果带内容版本。纠正和遗忘都要提交 `expected_revision`。若用户已在 Emacs 保存了新内容，旧版本会触发冲突，调用方应重读后再修改。未保存编辑也会阻止覆盖。后端在文件锁内原子替换文件，纠正时保留原始来源并记录最后编辑者。
- **遗忘与故障。** 遗忘采用属性软遗忘：保留原 Org 正文、`:ID:`、`:WIKI_KIND:` 和创建键，在属性抽屉写入 `:MEMORY_FORGOTTEN:`（操作指纹）与 `:ROAM_EXCLUDE: t`，在记忆工具、普通 Wiki、Org-roam 反链、Digest 和 qmd 中统一排除，并继续兼容历史 `Forgotten ...` 墓碑文件。此前注入宿主会话的摘要和用户备份按各自的保留策略处理。Emacs 离线时，客户端需待其恢复后重连。

### 由 Org 生成记忆文件 ID

`org_memory_remember` 在首次创建时让 Emacs 生成文件级 `:ID:`。工具返回的 `id` 和指向该记忆的 `[[id:…]]` 使用这个值。文件头另存 `MEMORY_CREATE_KEY`，用于识别同一创建请求。[写入实现](../org-wiki-memory.el)

1. **生成和登记。** Emacs 在准备写入的 Org 缓冲区移到文件开头，调用 `(org-id-get-create)`。该函数遵循 `org-id-method` 和 `org-id-prefix`，默认生成 UUID。文件原子写入成功后，Emacs 才向 Org 登记最终路径，并在 Org-roam 索引可用时刷新反链。修订沿用原 ID。[Org 函数定义](https://github.com/bzg/org-mode/blob/main/lisp/org-id.el)
2. **识别重试。** Emacs 用项目、范围、服务来源和请求标识计算创建键，先按键加锁，再在目标目录查找已有记录或遗忘标记。当前版本仍对应原请求时，重试直接返回已保存的 ID 和版本。同一个创建键提交了不同内容，或原记录已经修订时，返回 `request_conflict`。已遗忘的记忆返回 `unknown_id`。修订保留创建键，遗忘标记同时保留创建键和遗忘操作指纹。
3. **处理 ID 碰撞。** 新建时，Emacs 按生成的 ID 加锁，在各记忆目录中检查文件名，并核对 Org 或 Org-roam 已登记的节点。若 ID 已被占用，返回 `id_conflict`。这也适用于两个项目同时使用只精确到秒的自定义时间戳。锁正被占用时，重试方会收到 `busy`。
4. **确定文件名。** UUID 直接用作后缀。后端也保留可直接用于文件名的自定义 ID。对于包含路径分隔符等特殊字符或超过 200 字节的 ID，文件名使用 `!` 加该 ID 的 SHA-256，文件内和链接中仍使用完整的 Org ID。读取、更新和遗忘按 ID 在当前项目和个人目录内核对记录。

早期版本使用 `mem-` 加创建键作为公开 ID。读取和重试仍识别带时间戳和只含 ID 的两种旧文件名，以及仅含操作指纹的旧遗忘标记。修订旧记录会保留原 ID 和文件名，原链接可以继续打开。

## 写入时的节点匹配

`org_memory_remember` 和 `org_memory_update` 按记忆中实际出现的名称或 ID 建立链接。例如，“弃用 SQLite”会连到 SQLite，摘录中的“弃用”说明了两者的关系。匹配独立于 qmd 的召回设置。Emacs 依次拼接 `title`、`summary`、`body`，从本地 Org-roam 数据库的 `nodes` 和 `aliases` 表读取 ID、文件路径、标题和别名，然后按以下规则处理。

1. **识别显式 ID。** Emacs 记下每个 `id:` 链接的目标和第一次出现的位置，然后在用于名称匹配的文本中用等长空格遮住所有 Org 链接。如果输入是 `[[id:missing][SQLite]]`，失效的 ID 和它的显示文字会一起跳过。
2. **查找标题和别名。** 至少两个字符的标题或 `ROAM_ALIASES` 别名才参与名称匹配。匹配要求名称的字符连续出现，忽略大小写。连续的 ASCII 字母、数字和下划线视为一个标识符，所以“使用sqlite验证”可以命中 `SQLite`，而 `NoSQL`、`SQLite` 和 `SQL_plan` 中的 `SQL` 都会被跳过。
3. **限定可见范围。** Emacs 按文件的真实路径筛选目标。项目记忆可链接普通 Org-roam 笔记、本项目记忆和个人记忆。个人记忆可链接普通笔记和个人记忆。两种范围都会跳过自引用。
4. **核对源文件。** Emacs 在已保存的本地文件中定位 `:ID:`，确认条目仍符合 Org-roam 的收录条件。按名称命中时还要核对文件里的标题或别名，因此旧名和已删除的节点会被过滤。旧格式文件若以文件 ID 代指首个 Wiki 标题，则使用该标题在同一文件中已索引的规范 ID。
5. **消歧、排序并限制数量。** 在通过核对的候选中，一个名称必须唯一对应一个规范 ID。同一起点有长短两个名称时先匹配较长的名称。显式 ID 按首次出现的位置排在前面，其余名称按在标题、摘要、正文中的出现顺序排列。最后按规范 ID 去重，再应用 `org-wiki-memory-max-links` 的上限。同一目标既有显式链接又有别名命中时，保留显式链接所在处的摘录。

每个保留目标在记忆文件的 `* Relations` 下占一个列表项，格式为 `[[id:规范ID][目标标题]]`。下一行以 Org 固定宽度文本保存原文片段。摘录从命中起点向前最多取 120 个字符，从起点向后最多取 160 个字符，遇到换行或中英文句号、问号、叹号即截断。健康检查通过 Org-roam 和目标文件核对普通笔记的链接。核对 `SOURCE_IDS` 时，只统计生成列表以外的来源引用。[匹配与写入实现](../org-wiki-memory.el) · [健康检查](../org-wiki-health.el) · [输入与保存结果示例](agent-memory.md#写入时关联-org-roam-节点)

### 更新、遗忘与索引故障

关系和记忆正文在同一次原子写入中保存。只要记忆文件属于 Org-roam 的索引范围且数据库可用，写入后 Emacs 就调用 `org-roam-db-update-file` 刷新该文件。

| 情况 | 文件和反链的结果 |
| --- | --- |
| 更新内容，候选检索成功 | 用新匹配替换 `* Relations`。刷新索引后，被删去的链接也从目标的反链中消失。零命中时省略该段，`related_ids` 返回 `[]`。 |
| 已启用匹配，但候选索引不可用或查询失败 | 新记忆仍可保存，`related_ids` 为 `[]`。修订已有记忆时保留原关系，等索引可用后再次更新才按新文本匹配。 |
| 文件已保存，反链索引刷新失败 | 已保存的链接和内容版本仍可读取。重放同一写入请求会复用已有记录，并重试刷新索引。 |
| 遗忘记忆 | 在属性抽屉写入 `:MEMORY_FORGOTTEN:` 与 `:ROAM_EXCLUDE: t` 并保留正文。索引刷新后，节点及其反链一并从 Org-roam 移出。 |

## 记忆属性软遗忘

### 改动目标

将 `org_memory_forget` 从覆写非 Org 墓碑文件（`Forgotten ...`）改为**保留原 Org 文件正文与结构、仅在文件头属性抽屉添加软遗忘标记**：

- 已遗忘记忆在 Emacs 中仍为合法 Org 文件，可读、可审计、误忘后可由用户人工恢复。
- 对记忆工具、普通 Wiki 检索/健康检查/Digest、`org-roam` 反链与 `qmd` 索引统一排除，避免已遗忘内容重新参与召回或建链。
- 保留幂等重试、防旧创建请求复活与防 ID 冲突能力，并继续兼容读取历史上已生成的 `Forgotten ...` 墓碑文件。

### 方案

1. **属性标记。** 遗忘时保留 `:ID:`、`:MEMORY_CREATE_KEY:`、`:WIKI_KIND:`、`:MEMORY_SCOPE:`、`:CATEGORY:`、`:MEMORY_SOURCE:`、`#+title:`、`* Summary`、`* Body` 和 `* Relations` 原文，仅在文件头属性抽屉写入以下标记并更新元数据：
   - `:MEMORY_FORGOTTEN: <request-hash>`（本次遗忘操作指纹，用于幂等重试校验）。
   - `:ROAM_EXCLUDE: t`（由 Org-roam 原生识别，从数据库节点与反链索引中移出）。
   - 更新 `:UPDATED:`、`:UPDATED_BY:` 和 `:LAST_REQUEST:`。
   - 保留 `:WIKI_KIND:` 便于用户人工删除上述两个属性后无损恢复。

2. **统一排除链路。**
   - **`org-wiki.el`**：新增 `org-wiki--forgotten-p`，在 `org-wiki-node-p`、`org-wiki--file-node-p` 和 `org-wiki--node-positions` 中排除带 `:MEMORY_FORGOTTEN:` 的节点。普通 Wiki 搜索、`org-wiki-read-node`、`org-wiki-node-metadata`（报 `:not_a_wiki_node`）、`org-wiki-health` 健康检查和交互命令随之自动排除。
   - **`org-wiki-qmd.el`**：`org-wiki-qmd--snapshot` 依赖 `org-wiki--node-positions`，下次同步时不再导出该节点，并由 `org-wiki-qmd--sync` 自动删除对应 `nodes/<hash>.md` 缓存与索引条目。同步前 `org-wiki-qmd--validate-node` 因 `(org-wiki-node-p)` 返回 `nil` 会立即过滤旧命中；`org-wiki-qmd-status` 通过原文件字节哈希变化提示需要重新同步。
   - **`org-wiki-memory.el`**：`org-wiki-memory--record` 在解析 `:PROPERTIES:` 时遇到 `:MEMORY_FORGOTTEN:` 返回 `(:forgotten <fingerprint>)`（与旧墓碑结构一致，并继续兼容读取历史 `Forgotten ...` 墓碑）；`org-wiki-memory--stored-key` 正常从属性抽屉读取 `:MEMORY_CREATE_KEY:`。遗忘继续沿用文件锁、未保存编辑检查、`expected_revision` 乐观锁、同目录临时文件原子替换和已打开 buffer 的自动 `revert-buffer`。落盘后调用 `org-roam-db-update-file`，借助 `:ROAM_EXCLUDE: t` 移出 Org-roam 节点和反链，后续写入记忆的自动建链也不再匹配该记忆。遗忘后 `org_memory_read`、`org_memory_update`、不同参数的 `org_memory_forget` 以及旧 `org_memory_remember` 重放均返回 `:unknown_id`；同服务同 `request_key` 同参数的 `org_memory_forget` 重放保持幂等返回 `{:id ..., :forgotten t}`。
   - **`org-wiki-digest.el`**：`org-wiki-digest--parse-file` 跳过带 `:MEMORY_FORGOTTEN:` 的文件节点，确保已遗忘记忆不进入总览摘要与实体提取。

3. **语义边界与人工恢复。**
   - 软遗忘不再物理擦除磁盘正文。若误存了敏感信息或需要彻底删除，用户需手工删除对应 `.org` 文件（并按需清理备份与 Git 历史）。
   - 人工恢复只需在 Emacs 中打开该文件，删去 `:MEMORY_FORGOTTEN:` 和 `:ROAM_EXCLUDE:` 属性并保存，随后刷新 Org-roam 与 qmd 索引即可恢复可见。

### 影响范围与验收

- **涉及文件**：`org-wiki.el`、`org-wiki-memory.el`、`org-wiki-digest.el`、`org-wiki-memory-test.el`（及按需调整 `tests/memory_stdio.py`）、`docs/agent-memory.md`。无需改动 `org-wiki-qmd.el` 的排除逻辑。
- **验收要点**：
  1. 遗忘后文件正文、`* Summary`、`* Body`、`* Relations` 与 `:ID:`、`:WIKI_KIND:`、`:MEMORY_CREATE_KEY:` 均完整保留，属性抽屉写入 `:MEMORY_FORGOTTEN:` 和 `:ROAM_EXCLUDE: t`。
  2. 记忆检索（本地与 qmd 同步前后）、`org_memory_read`/`update`、普通 Wiki 搜索/读取/元数据/健康检查及 Digest 均排除该记忆。
  3. Org-roam 索引更新后，该记忆节点及其对其他节点的反链被移除，新建其他记忆时不会自动链接到它。
  4. `org_memory_forget` 重试保持幂等，旧 `org_memory_remember` 重放返回 `:unknown_id`，历史 `Forgotten ...` 墓碑文件仍可正确识别。
  5. 运行 `org-wiki-qmd-sync` 后对应 `nodes/<hash>.md` 被移除；手工删除 `:MEMORY_FORGOTTEN:` 与 `:ROAM_EXCLUDE:` 后节点恢复参与搜索与同步。

## 实现验证

ERT 测试在临时库中验证 UUID 与自定义时间戳、长 ID 和文件名编码、请求重试、跨项目 ID 碰撞、写入失败后的重试，以及修订后打开旧链接。测试也覆盖项目隔离、个人共享、版本冲突、未保存编辑和遗忘。自动建链用临时 Org-roam 数据库验证显式 ID 与别名的顺序、同名消歧、过期索引、旧文件 ID、离线保留关系和反链刷新重试。[后端测试](../org-wiki-memory-test.el)

集成测试用上游脚本连接临时 Emacs，验证三个并存项目服务的工具发现、五项操作、worktree 对旧记忆的访问、项目隔离、个人共享、重试、版本冲突和显式清空字段。[stdio 测试](../tests/memory_stdio.py) · [验证命令](agent-memory.md#验证与回退)

## 历史部署与个人配置迁移

以下提交记录旧 Node 客户端的部署。切换到 Elisp 入口时，个人 Emacs 配置需显式注册项目，dotfiles 中的客户端启动命令需改为上游脚本。

个人 Emacs 的 Twist 锁和 dotfiles 的 MCP 客户端都使用 `org-wiki` 提交 `92484d1`。更新这组版本时，按依赖顺序推送，每一步都从 GitHub 核对源码哈希，再发布引用它的配置。

1. **先发布 org-wiki。** 将实现推送到 `feat/qmd-search`，用 `nix flake prefetch --json github:klchen0112/org-wiki/<提交>` 读取该提交的 `rev`、`lastModified` 和 NAR 哈希。[本次固定的 org-wiki 源码](https://github.com/klchen0112/org-wiki/commit/92484d1d4fbfb410756f6c31bf10928bf482992b)
2. **再发布 Emacs 配置。** 在 `~/my/.emacs.d/nix/twist/lock/flake.lock` 更新 `org-wiki` 节点。Emacs 启动时仍由 `org-wiki-memory-enable` 注册服务，文件 ID 遵循用户的 Org 设置。推送配置提交，再用同一命令从 `github:klchen0112/.emacs.d/<提交>` 核对哈希。[本次 Emacs 配置提交](https://github.com/klchen0112/.emacs.d/commit/17ff99c1f5cecafa2d36a0c9f182d4f0c467eff0)
3. **最后更新 dotfiles。** `pkgs/by-name/org-wiki-memory/package.nix` 固定与 Twist 相同的 org-wiki 提交和哈希。`flake.lock` 的 `emacs-config` 节点固定包含新 Twist 锁的 Emacs 配置。本次对应的 dotfiles 提交为 `63053d0b`。可在临时 Org 库中用打包后的客户端保存记忆、重试同一请求，再通过 MCP 按返回的 ID 读回。
