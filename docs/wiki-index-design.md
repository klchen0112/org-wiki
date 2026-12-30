# 卢曼式确定性 Wiki 索引设计

本文记录在 `org-wiki` 中实现卢曼式确定性索引（`org-wiki-index.el`）的整体设计方案，融合 [llm-wiki `index.md` 调研](llm-wiki-index-survey.md) 的目录定位与尼克拉斯·卢曼卡片盒的三层导航思想（*Schlagwortregister* 稀疏入口点、*Sammelverweise* 枢纽排序、*Übersicht* 局部邻域总览），覆盖只读核心与 MCP/Emacs 视图（Layer 1）、可选落盘 `wiki-index.org` 与自动同步（Layer 2），以及 ACP 导航提示词与 `org-wiki-ask` 两阶段入口点路由（Layer 3）。

## 一、改动目标与设计原则

1. **改动目标**
   - 为 MCP 客户端、`org-wiki-chat` 和人类用户提供零 LLM 成本、完全确定性的 Wiki 导航目录与 1-hop 局部总览（*Übersicht*）。
   - 在中小库下通过紧凑目录直接路由，在大库下通过“枢纽入口 + 别名词条表（每词至多 4 个入口）”避免上下文随节点数 $O(N)$ 膨胀。
   - 为未启用 `qmd` / `org-ql-semantic` 时 `org-wiki-ask` 字面检索 0 命中场景提供两阶段入口点路由回退。
   - 支持可选落盘 `wiki-index.org` 供静态浏览、Git 追踪或外部无 MCP Agent 使用，同时保证对搜索、反链、健康检查与摘要图零污染。

2. **设计原则（优先直接接入）**
   - 纯 Emacs Lisp 实现，直接复用现有 `org-wiki.el`、`org-roam`、`mcp-server-lib` 和 `agent-shell`，**零新增外部依赖、零 LLM 索引维护成本**。
   - **不模仿纸质时代的 *Folgezettel*（字母数字树形编号）**：`org-wiki` 已有稳定 UUID `:ID:` 与 Org-roam 多对多双向链接，仅取卢曼索引在数字图上依然有效的精髓——稀疏入口点、别名词条表、枢纽排序、局部邻域总览。

## 二、模块划分与依赖方向

为避免 `org-wiki-mcp` → `org-wiki-index` → `org-wiki-memory` → `org-wiki-mcp` 循环依赖，依赖关系保持单向无环：

- 新增独立模块 `org-wiki-index.el`，仅硬依赖 `org-wiki` 及 Emacs 内置库（`cl-lib`、`org`、`org-element`、`seq`、`subr-x`），**不依赖** `org-wiki-memory.el` 或 `org-wiki-mcp.el`。
- 将 `org-wiki--id-links-in-node` 从 `org-wiki-health.el` 抽离至 `org-wiki.el`，供 `org-wiki-health.el` 与 `org-wiki-index.el` 复用同一套规范出链提取口径。
- 在 `org-wiki-index.el` 中通过 `defvar` 软声明 `org-wiki-memory-after-mutate-hook`（沿用 `org-wiki-qmd.el` 模式），不硬依赖 `org-wiki-memory.el`。
- 写盘锁与原子替换在 `org-wiki-index.el` 内直接使用标准 `lock-file` / `unlock-file` + 同目录临时文件 `rename-file` 实现，不引入额外依赖。

## 三、核心算法与数据模型（`org-wiki-index.el`）

### 1. 默认范围与过滤

- 复用 `org-wiki--candidate-files`、`org-wiki--select-nodes`、`org-wiki--node-at-point-summary`（保留 buffer modification tick 缓存，跳过 `:MEMORY_FORGOTTEN:`）。
- 默认排除 `org-wiki-memory-kinds`（`道`/`法`/`术`/`Memory`），聚焦精选 Wiki 节点；通过参数 `include-memory` 或自定义变量 `org-wiki-index-include-memory`（默认 `nil`）按需包含。

### 2. 图拓扑计算（确定性、零 LLM）

- 预构建旧双 ID 文件别名表（文件级无 `:WIKI_KIND:` 的 `:ID:` → 首个 Wiki 子标题 `:ID:`），避免对每条链接调用 `org-wiki--resolve-id` 重复扫盘。
- 调用抽离后的 `org-wiki--id-links-in-node` 提取各节点出链，归一化为规范 ID 后计算：
  - `in_degree`、`out_degree`（仅统计在当前索引集合内的边，保留外部链接统计口径说明）；
  - 无向连通分量（`component_id`、`component_size`）；
  - `orphan_count`（`in_degree = 0` 且非记忆/非特殊类型）与 `island_count`（非最大连通分量的独立子图数）。
- **确定性中心度排序**：
  1. 带 `:WIKI_ENTRY:` 属性的显式置顶节点优先；
  2. 总度数 `(+ in_degree out_degree)` 降序；
  3. `in_degree` 降序；
  4. 标题 `string<`；
  5. 规范 `:ID:` `string<`。

### 3. 三种查询模式（`mode`：`auto` / `entry` / `full`）

| 模式 | 触发条件与行为 | 输出内容 |
| --- | --- | --- |
| `auto`（默认） | 精选节点数 `<= org-wiki-index-entry-threshold`（默认 `80`）时输出全部精选条目（按枢纽度与 `org-wiki-kinds` 排序）+ 词条别名入口表；超出阈值自动切换为 `entry` 模式 | 汇总统计 + 条目 + Register + 孤立子图提示 |
| `entry`（卢曼入口点） | 必选集合：① 带 `:WIKI_ENTRY:` 节点；② `Topic` / `relationship` 类型节点；③ **每个连通分量中中心度最高的代表节点**（保证 100% 图可达，孤立小岛不会隐身）；剩余配额按中心度填充高连接度节点（如高入度 `Entity` / 核心 `Concept`），软上限 `org-wiki-index-max-entries`（默认 `40`；若连通分量数超限则仍保留分量代表并在摘要中标注） | Hubs & Entry Points + Keyword & Alias Register + Disconnected Islands |
| `full`（分页全量） | 支持 `kind` 过滤、`compact`（省略 `:summary`，供去重/互链）、`limit`（默认 `100`，上限 `500`）、`offset`（默认 `0`） | 汇总统计 + 分页条目 |

- 摘要统一做单行空白规范化并按 `org-wiki-index-summary-max-chars`（默认 `160`）截断。
- 条目字段：`:id :title :kind :in_degree :out_degree :component_size :summary`（`compact` 非空时省略 `:summary`）。
- **Keyword & Alias Register（*Schlagwortregister*）**：
  - 汇总节点标题、`:ROAM_ALIASES:`（使用 `ignore-errors` + `split-string-and-unquote` 容错畸形属性，同 `org-wiki-digest.el`）与 Org tags（filetags + 标题 tags），大小写折叠归并；
  - 每个词条按目标节点中心度降序仅保留至多 `org-wiki-index-register-max-targets`（默认 `4`）个规范 ID；
  - 总词条受 `org-wiki-index-register-max-terms`（默认 `200`）预算约束，按词条关联的最高节点中心度截断。
- **Disconnected Islands**：列出非最大连通分量的代表入口 ID 与规模，便于发现互链但与主网断开的子图。

### 4. 局部总览下钻（*Übersicht*，`focus_id`）

传入 `focus_id` 时经 `org-wiki-canonical-id` 归一化（未知 ID 沿用 `org-wiki-error` 结构化报错），返回：

- 目标节点自身摘要与度数（`in_degree`、`out_degree`、`component_size`）；
- `outlinks`：出链指向的 Wiki 节点精简摘要列表；
- `backlinks`：入链节点摘要列表（合并 Wiki 内部入链摘要与 `org-wiki--backlinks` 发现的 Wiki 外普通 Org-roam 节点）；
- 使 LLM 遵循“读入口表 → 看局部总览 → 按需读全文”的三步游走。

## 四、Layer 1：MCP 工具与交互视图

1. **`org-wiki-mcp.el`**
   - 注册只读工具 `wiki_index`（`org-wiki-mcp--tools` 从 5 个增至 6 个）。
   - 参数（全部为可选字符串，沿用 `mcp-server-lib` 字符串参数规范及 `org-wiki-mcp--parse-k` 风格校验，错误处理走 `org-wiki-mcp--with-error-handling`）：
     - `mode`：`auto` / `entry` / `full`（默认 `auto`）
     - `kind`：按规范 `:WIKI_KIND:` 过滤（主要用于 `full`）
     - `focus_id`：进入局部 *Übersicht* 视图的目标 `:ID:`
     - `compact`：非空且非 `"false"` / `"0"` 时省略摘要
     - `include_memory`：非空且非 `"false"` / `"0"` 时纳入记忆节点
     - `limit` / `offset`：`full` 模式分页（`limit` 默认 `100`、上限 `500`，`offset` 默认 `0`）

2. **`org-wiki-commands.el`**
   - 新增交互命令 `M-x org-wiki-index`，绑定到 `org-wiki-command-map` 的 `i`（即 `C-c w i`）。
   - 在只读 `*org-wiki-index*` buffer（`org-mode` + 局部只读按键 `g` 刷新、`q` 退出）中渲染分类枢纽、词条入口表与孤立子图统计，点击 `[[id:...]]` 直接跳转目标节点。

## 五、Layer 2：可选落盘 `wiki-index.org` 与自动同步

1. **落盘文件与零污染不变量**
   - 默认路径：`org-wiki-root/wiki-index.org`（由 `org-wiki-index-file` 控制）。
   - **核心不变量**：生成文件**不写 `:WIKI_KIND:`、不写 `:ID:`**。
     - 无 `:WIKI_KIND:` → `org-wiki--search`、`org-wiki--health`（`orphan_node`、`unreferenced_source`、`source_ids_mismatch`）和 `org-wiki-qmd` 天然不将其视为 Wiki 节点；
     - 无 `:ID:` → `org-roam` DB 不会以 `wiki-index.org` 为 source 建立反向链接，`org-wiki-digest--parse-file` 也不会把它解析成星形中心节点；Emacs 中 `[[id:...][标题]]` 链接仍可直接点击跳转。
   - **双重防线**：在 `org-wiki-digest--saved`、`org-wiki-digest--nodes` 以及 `org-wiki-qmd` 的 `after-save-hook` 路径显式跳过 `wiki-index.org`。

2. **受管区域、转义与原子写盘**
   - 标记格式：`# BEGIN org-wiki-index <body-sha256>` ... `# END org-wiki-index`，保留标记外用户手写前言与注释。
   - 安全边界：拒绝覆盖符号链接、存在未保存修改的 buffer、无受管标记的既有普通文件，或受管区域 SHA-256 校验失败（被手工改动）的文件；失败原因记入 `org-wiki-index-last-error`。
   - 结构转义：链接显示文本与单行摘要中的 `[`、`]` 和换行符统一转义，防止破坏 Org 链接语法或结构注入。
   - 幂等快路径：新渲染正文 SHA-256 与文件内记录一致时跳过写盘，避免触发保存循环与无效 Git diff。

3. **命令与自动同步模式**
   - `M-x org-wiki-index-refresh`：同步确定性刷新 `wiki-index.org`（小中型个人库毫秒级，零 LLM）。
   - `org-wiki-index-autosync-mode`（默认关闭）：防抖（`org-wiki-index-autosync-debounce`，默认 `2` 秒）监听：
     - `after-save-hook`（仅限本地 `org-wiki-root` / `org-roam-directory` 内的 `.org` 文件，排除 `wiki-index.org` 自身）；
     - `org-wiki-memory-after-mutate-hook`（仅当 `org-wiki-index-include-memory` 为非 `nil` 时触发）。
   - 失败仅记录 `org-wiki-index-last-error` 并提示消息，不自动无限重排。

## 六、Layer 3：ACP 集成（`org-wiki-acp.el`）

1. **`org-wiki-chat` 提示词更新**
   - 更新 `org-wiki-acp--chat-system-prompt`：引导 Agent 在全局/探索性问题或 `wiki_search` 漏召回时先调用 `wiki_index`，需要邻域上下文时调用 `wiki_index(focus_id=...)`，最后调用 `wiki_read_node` 核对原文并引用。

2. **`org-wiki-ask` 两阶段入口点路由**
   - 新增配置项：`org-wiki-acp-index-routing`（默认 `t`）与 `org-wiki-acp-index-budget`（默认 `12000` 字符）。
   - **快速路径**：`org-wiki--search`（`qmd` / `org-ql-semantic` / `text`）已有命中时，直接进入现有单轮问答流程，零额外延迟。
   - **路由回退路径**：当 `org-wiki--search` 返回空结果、开启 `org-wiki-acp-index-routing` 且 Wiki 非空时：
     - **Stage 1（路由）**：启动受限临时 ACP 会话（与现有 `org-wiki-ask` 相同权限隔离），发送受 `org-wiki-acp-index-budget` 裁剪的紧凑入口索引（Hubs + Register）与问题，要求仅返回 JSON `{"ids": [...]}`（最多 `org-wiki-acp-search-limit` 个规范 ID；容错可选 Markdown 代码围栏）。完成后立即销毁 Stage 1 会话。
     - **校验与 1-hop 邻域补充**：Elisp 校验返回的 ID 均属于当前 Wiki（归一化别名、过滤幻觉 ID）；读取主入口正文与反链后，若 `org-wiki-acp-context-budget` 仍有剩余预算且选中节点数少于 `org-wiki-acp-search-limit`，补充最多若干个 1-hop 高中心度 Wiki 邻居正文。
     - **Stage 2（回答）**：启动回答会话并流式输出 Org 回答到 `*org-wiki-ask*`（沿用现有引用纪律与 `COVERAGE GAP` 格式）。
     - **取消、超时与容错**：`org-wiki-ask` 返回的 `run` 句柄在 Stage 1 与 Stage 2 均支持取消、关闭答案 buffer 时清理及总超时约束；若 Stage 1 JSON 解析失败或未选出有效 ID，则以空上下文进入 Stage 2（诚实报告覆盖缺口）而非卡死。

## 七、影响范围与运行维护成本

- **新增文件**：`org-wiki-index.el`、`org-wiki-index-test.el`
- **修改文件**：
  - 核心与工具：`org-wiki.el`（抽离 `org-wiki--id-links-in-node`）、`org-wiki-health.el`、`org-wiki-mcp.el`、`org-wiki-commands.el`、`org-wiki-acp.el`、`org-wiki-digest.el`、`org-wiki-qmd.el`
  - 测试与构建：`org-wiki-test.el`、`org-wiki-commands-test.el`、`org-wiki-acp-test.el`、`org-wiki-digest-test.el`、`tests/digest_acp.py`、`Makefile`、`Eask`、`flake.nix`、`scripts/coverage.el`
  - 文档：`README.md`（若覆盖率/基准基线受新模块影响，按现有脚本同步评估）
- **运行与维护成本**：纯 Elisp、无新增外部包或代理进程；小中型个人库确定性构图在毫秒级；仅在显式启用 `org-wiki-index-autosync-mode` 时有防抖写盘开销，仅在 `org-wiki-ask` 检索 0 命中时增加一次受限 Stage 1 路由回合。

## 八、验收标准

1. **核心与拓扑（`org-wiki-index-test.el`）**
   - 确定性排序、小库/大库 `auto` 模式切换（跨 `org-wiki-index-entry-threshold`）；
   - 每个连通分量至少保留 1 个代表入口点，孤立子图计数与列表准确；
   - `:WIKI_ENTRY:` 显式置顶生效；词条别名表兼容畸形 `:ROAM_ALIASES:` 且严格遵守每词 `≤ 4` 个目标上限与总词条预算；
   - `focus_id` 局部 *Übersicht* 包含自身摘要、出链、Wiki 内/外反链，未知 ID 返回结构化 `org-wiki-error`；
   - 默认排除记忆节点，`include-memory` 可按需开启。
2. **MCP 与交互命令**
   - `wiki_index` schema 解析、字符串参数校验、`compact`/`kind`/`limit`/`offset`/`focus_id` JSON 输出正确；
   - `M-x org-wiki-index` 缓冲渲染、刷新与 `C-c w i` 键位绑定可用。
3. **落盘与零污染**
   - 生成 `wiki-index.org` 不含 `:WIKI_KIND:` 与 `:ID:`；
   - `org-wiki--health` 仍准确报出 `orphan_node` / `unreferenced_source` 且无 `source_ids_mismatch`；
   - `org-wiki--search` 不命中 `wiki-index.org`，`org-roam` 反链与 `org-wiki-digest` 邻接图零污染；
   - 保留标记外手写前言；篡改受管区、符号链接、未保存 buffer、非受管既有文件均拒绝覆盖；内容未变跳过写盘；
   - 标题/摘要中的 `[`、`]` 和换行符安全转义；`org-wiki-index-autosync-mode` 防抖且不自触发循环。
4. **ACP 集成（`org-wiki-acp-test.el` + `tests/digest_acp.py`）**
   - `org-wiki-ask` 检索有命中时保持单轮；字面检索 0 命中时走 Stage 1 路由 → 校验/1-hop 补充 → Stage 2 流式回答；
   - 覆盖 Stage 1 非法 JSON、幻觉 ID 过滤、代码围栏剥离、取消与总超时清理。
5. **门禁验证**
   - 运行 `make check`（`build`、`test`、`test-memory-stdio`、`lint`、`format-check`、`coverage-check`、`bench-check`、`fuzz`）全部通过。
