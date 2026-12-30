# llm-wiki 中 `index.md` 的作用调研

- **核对日期**：2026-12-29
- **调研范围**：回答“llm-wiki 写 `index.md` 的作用是什么”，覆盖 Andrej Karpathy 原始 `LLM Wiki` 模式文本、代表性开源实现（`atomicstrata/llm-wiki-compiler`、`basicmachines-co/basic-memory` PR #1381、`openclaw/openclaw` 的 `memory-wiki`、`tobi/qmd`），以及与本仓库 `org-wiki` 当前设计的对照。
- **一手来源核验说明**：全部外部结论均直接核对原始 Gist 原文、GitHub 仓库源码、Merged PR 元数据及官方文档（无二手博客转述）。GitHub Gist API 元数据请求返回 `502`，未影响原文读取；Gist 页面时间戳显示为 `2026-04-04T16:25:13Z`，Raw 原文已完整获取。GitHub unauthenticated code search 返回 `401`，改为通过 `git/trees` 与 `raw.githubusercontent.com` 直接读取对应源码文件。未部署实测上述外部系统。
- **标记约定**：`[码]` 表示结论直接来自本仓库当前工作区代码或设计文档；`[推断]` 表示基于一手来源做出的工程判断而非原文直接陈述。

---

## 0. 摘要 / 核心结论

**在 `llm-wiki` 模式中，写 `index.md` 的核心作用是用一份低维护成本、人类与 LLM 共享的“面向内容的持久化目录”，把零散的 Markdown 页面组织成可导航、可渐进披露、可去重、可校验的知识入口。**

具体拆解为五项职责：

1. **内容维度的目录**：按类别组织全库页面（链接 + 一行摘要 + 可选元数据），与按时间只追加的 `log.md` 形成正交分工。
2. **查询时的轻量导航地图**：让 LLM 在回答问题时先读目录定位候选页面、再下钻读取正文，在中小规模（约百级来源、数百页面）下避免或延迟引入向量数据库 / embedding RAG 基础设施。
3. **摄入 / 编译时的去重与链接锚点**：为新增或变更来源提供“已有页面清单”，防止 LLM 重复造页、命名漂移，并辅助跨页面链接发现（这一职责在 Karpathy 原文中隐含于 `ingest` 更新流程，在 `llm-wiki-compiler` 中被显式工程化）。
4. **巡检（Lint）与治理基线**：为检查孤立页、缺失链接、覆盖缺口、过期或矛盾页面提供参照清单或仪表盘入口。
5. **人机共享入口与渐进式披露**：只暴露“标题 + 链接 + 一行摘要/计数/ID”，在不塞爆上下文窗口的前提下同时服务人类浏览与 LLM 路由。

**关键演进分化**：Karpathy 原文设想由 **LLM 在每次 ingest 时直接维护 `index.md`**；但主流工程实现几乎都转向 **确定性程序从 frontmatter / 数据库 / 快照生成 `index.md`**，把 LLM 留给概念抽取、正文综合与重排。这样既消除了“模型忘记更新索引”和并发写冲突，也让索引具备可重放、原子替换、防注入等工程保障 `[推断]`。

---

## 1. `index.md` 的五项作用详解

### 1.1 面向内容的目录 vs `log.md` 面向时间的只追加记录

Karpathy 在原始 Gist 的 `Indexing and logging` 一节把两个特殊文件明确拆开：

> "**index.md** is content-oriented. It's a catalog of everything in the wiki — each page listed with a link, a one-line summary, and optionally metadata like date or source count. Organized by category (entities, concepts, sources, etc.)."
> — [LLM Wiki Gist](https://gist.github.com/karpathy/442a6bf555914893e9891c11519de94f)

> "**log.md** is chronological. It's an append-only record of what happened and when — ingests, queries, lint passes. ... The log gives you a timeline of the wiki's evolution and helps the LLM understand what's been done recently."
> — [LLM Wiki Gist](https://gist.github.com/karpathy/442a6bf555914893e9891c11519de94f)

- **`index.md` 回答“库里现在有什么”**：它是当前知识库状态的可变快照（state snapshot），按实体/概念/来源等类别分组。
- **`log.md` 回答“什么时候发生了什么”**：它是只追加的时间线审计日志（append-only journal），例如用统一前缀 `## [2026-04-02] ingest | Article Title` 配合 `grep "^## \[" log.md | tail -5` 提取最近操作。

下游实现普遍保留了这一二分法：

- `llm-wiki-compiler` 官方文档原话：`"`log.md` tracks temporal progression - when things were compiled and in what order. `wiki/index.md` organizes content for discovery. Both are human-readable and machine-parseable."`（[`wiki-model.mdx`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/docs/concepts/wiki-model.mdx)）
- `basic-memory` PR #1381（OKF `0.2` / `wiki/1`）同样将 `index.md` 与 `log.md` 并列为保留文件名 `RESERVED_WIKI_FILENAMES = frozenset({"index.md", "log.md"})`，前者渲染当前 `## Sections` 与 `## Notes`，后者倒序渲染已物化的 `created`/`updated`/`moved`/`deleted` 变更事件。（[`wiki_projector.py`](https://github.com/basicmachines-co/basic-memory/blob/05b4801fb29dc68ae4542437361755aeed7852f5/src/basic_memory/indexing/wiki_projector.py)）
- `openclaw` 在导入 Open Knowledge Format（OKF）包时也将 `index.md` 和 `log.md` 设为保留文件，禁止作为普通概念页导入。（[`memory-wiki` 文档](https://docs.openclaw.ai/plugins/memory-wiki)）

### 1.2 查询时的导航地图（延迟引入向量 RAG 基础设施）

Karpathy 原文给出了写 `index.md` 最直接的动机：

> "When answering a query, the LLM reads the index first to find relevant pages, then drills into them. This works surprisingly well at moderate scale (~100 sources, ~hundreds of pages) and avoids the need for embedding-based RAG infrastructure."
> — [LLM Wiki Gist](https://gist.github.com/karpathy/442a6bf555914893e9891c11519de94f)

本质上，这是一种**用预编译目录替代在线向量召回**的两阶段读取模式：

```mermaid
flowchart LR
    Q["Query"] --> I["读取 index.md（目录 + 一行摘要）"]
    I --> S["LLM 语义筛选相关页面链接"]
    S --> P["按需读取目标 Markdown 正文"]
    P --> A["综合回答 + 引用"]
```

- 在中小规模知识库中，整份 `index.md` 能直接放进单次上下文窗口，LLM 利用自身语义理解完成“路由”，省去了分块、embedding 模型、向量库和同步管道的运维成本。
- 一旦语料增长到超出单次上下文或出现明显漏召回，则需在 `index.md` 之外补充专用检索（如 `qmd`）。见第 2 节。

### 1.3 摄入（Ingest）时的去重、命名一致性与跨页面链接目标发现

在这一职责上，需要区分**原文直接表述**与**工程实现的显式化**：

- **Karpathy 原文**：明确要求在 `ingest` 时 `"updates the index, updates relevant entity and concept pages across the wiki"`（一次摄入可能触及 10–15 个 wiki 页），但**没有明文写**“把 `index.md` 当作去重 prompt 注入”的工程协议；要求 LLM 维护既有页面和交叉引用，本身隐含了先查目录避免新建重复页面的语义 `[推断]`。（[LLM Wiki Gist](https://gist.github.com/karpathy/442a6bf555914893e9891c11519de94f)）
- **`llm-wiki-compiler`（显式工程化）**：源码直接把 `wiki/index.md` 作为**去重上下文（dedup context）**喂给 Phase 1 概念抽取模型：
  - 文件头注释：`sending it (with the confined wiki index as dedup context) to the extraction model`（[`extraction-phase.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/extraction-phase.ts)）
  - 提示词构造（`buildExtractionPrompt`）：
    > `"Here is the existing wiki index — avoid duplicating concepts already covered:\n\n${existingIndex}"`
    > — [`prompts.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/prompts.ts)
  - 更精细的一点：在会删除或重建页面的运行中（`reuse.rebuildsPages`），`knownPages()` 会先调用 `withoutSummaries(index)` 剥离摘要，只保留标题与 slug 行，避免过期摘要污染新一轮抽取。（[`extraction-phase.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/extraction-phase.ts)、[`indexgen.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/indexgen.ts)）
  - **跨页链接目标发现**：在 Phase 2 并行生成正文页时，`llm-wiki-compiler` **并不直接塞整份 `index.md`**，而是单独由 `buildLinkTargets()` 生成受 `LINK_TARGET_BUDGET_CHARS = 8_000` 字符上限约束的标题/slug 列表，让并行生成的页面能够正确链接彼此而不会挤占来源正文预算。（[`link-targets.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/link-targets.ts)）
- **`openclaw` 的 `wiki-maintainer` skill**：明确叮嘱维护代理 `"Keep page identity stable. Favor updating existing entities and concepts over spawning duplicates with slightly different names."`（[`SKILL.md`](https://github.com/openclaw/openclaw/blob/main/extensions/memory-wiki/skills/wiki-maintainer/SKILL.md)）

### 1.4 维护 / 巡检（Lint）基线

Karpathy 原文在 `Lint` 中列举的健康检查项包括：

> "Look for: contradictions between pages, stale claims that newer sources have superseded, orphan pages with no inbound links, important concepts mentioned but lacking their own page, missing cross-references, data gaps that could be filled with a web search."
> — [LLM Wiki Gist](https://gist.github.com/karpathy/442a6bf555914893e9891c11519de94f)

在这一层面，各实现把“目录”与“健康检查/覆盖基线”拆成互补部件：

- **`llm-wiki-compiler`**：`indexgen.ts` 的 `summariesOf()` 在生成 `wiki/index.md` 时**主动过滤掉 `orphaned` 与无标题页面**，因此 `wiki/index.md` 只代表当前有效的非孤立页集合，底部的 `_${total} pages | Generated <timestamp>_` 给出数量基线；孤立页与过期页（stale/orphaned）则由 `llmwiki lint`、`llmwiki status` 和 MCP `wiki_status` 基于 `.llmwiki/state.json` 的来源 SHA-256 哈希独立报告。（[`indexgen.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/indexgen.ts)、[`how-it-works.mdx`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/docs/concepts/how-it-works.mdx)）
- **`openclaw` `memory-wiki`**：将**导航索引**（根 `index.md` 及各分组 `<dir>/index.md`，带页面总数、claims 总数与分类计数）与 **9 份健康仪表盘报告**（如 `reports/open-questions.md`、`reports/contradictions.md`、`reports/low-confidence.md`、`reports/claim-health.md`、`reports/stale-pages.md`、`reports/provenance-coverage.md` 等）分开维护；`openclaw wiki okf import` 还会以根 `index.md` 为可读性守卫，若根 `index.md` 不可读则中止导入。（[`memory-wiki` 文档](https://docs.openclaw.ai/plugins/memory-wiki)、[`cli/wiki` 文档](https://docs.openclaw.ai/cli/wiki)、[`compile.ts`](https://github.com/openclaw/openclaw/blob/main/extensions/memory-wiki/src/compile.ts)）
- **`basic-memory` PR #1381**：通过 `source_watermark` 与 `expected_checksum` 确保生成的 `index.md` 与底层存储已物化状态严格一致——存在未物化变更时延迟写入（返回 `partial`），保留路径被用户占用时全有或全无地报错（返回 `conflicted`），禁止发布混合水位的虚假目录。（[`wiki_projector.py`](https://github.com/basicmachines-co/basic-memory/blob/05b4801fb29dc68ae4542437361755aeed7852f5/src/basic_memory/indexing/wiki_projector.py)）

### 1.5 人类与 LLM 共享入口 / 渐进式披露

- Karpathy 原文把 `index.md` 定义为 `"help the LLM (and you) navigate the wiki as it grows"` 的共享文件，并给出极简信息密度：**链接 + 一行摘要 + 可选元数据（日期 / 来源数）**。（[LLM Wiki Gist](https://gist.github.com/karpathy/442a6bf555914893e9891c11519de94f)）
- **`llm-wiki-compiler`** 的实际输出示例（[`examples/basic/wiki/index.md`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/examples/basic/wiki/index.md)）直观展示了这一“渐进式披露”格式：

  ```markdown
  - **[[Change Detection]]** — Using SHA-256 hashes to identify which sources have been modified since the last compilation run
  - **[[Compilation Pipeline]]** — A multi-stage process including ingestion, change detection, concept extraction, page generation, interlink resolution, and index generation
  ```

  在生成条目时，`stripWikilinks()` 会剥离摘要内部的双链方括号，防止破坏单行列表结构；而在自定义 profile 下，实体类型条目采用相对链接 + ID 的更紧凑形态：`- **[Title](dir/slug.md)** — \`id\``。同时 CLI 和本地 Viewer 均将其作为主入口。（[`indexgen.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/indexgen.ts)、[`wiki-model.mdx`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/docs/concepts/wiki-model.mdx)）
- **`openclaw` `memory-wiki`** 在根 `index.md` 中使用受管标记块（`<!-- openclaw:wiki:index:start -->` ... end）保护手写区域，输出 `Render mode`、`Total pages`、`Claims` 与分组计数及链接列表；而真正注入 Agent system prompt 的短快照是另一项独立开关 `context.includeCompiledDigestPrompt`（默认关闭，仅选重点页与 claims）。（[`compile.ts`](https://github.com/openclaw/openclaw/blob/main/extensions/memory-wiki/src/compile.ts)、[`memory-wiki` 文档](https://docs.openclaw.ai/plugins/memory-wiki)）
- **`basic-memory` PR #1381** 则只做最克制的结构化披露：层级目录的 `## Sections`（子目录 `[[subdir/index|Name]]`）与 `## Notes`（`[[permalink|Title]]`），并对动态标题转义 `[` `]` `|` `\n` 等字符以防止 Markdown / wikilink 注入。（[`wiki_projector.py`](https://github.com/basicmachines-co/basic-memory/blob/05b4801fb29dc68ae4542437361755aeed7852f5/src/basic_memory/indexing/wiki_projector.py)）

---

## 2. 已知局限与规模边界

仅靠单份扁平 `index.md` 会在以下几类边界失效：

1. **规模与上下文窗口上限**
   - Karpathy 给出的经验边界是 **`~100 sources, ~hundreds of pages`**。原文在 `Optional: CLI tools` 明确指出：
     > "at small scale the index file is enough, but as the wiki grows you want proper search."
     > — [LLM Wiki Gist](https://gist.github.com/karpathy/442a6bf555914893e9891c11519de94f)
   - `llm-wiki-compiler` 给出了具体的工程硬上限：
     - 批量编译模式下，单份 `wiki/index.md` 上限 **`MAX_INDEX_BYTES = 16 MiB`**——同时约束发布和下次抽取读回（注释：“so an index one batch compile publishes is always one the next can read”），超限直接拒绝发布。（[`pages.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/batch/pages.ts)、[`residual-index.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/batch/residual-index.ts)）
     - 单次页面生成 prompt 的 wikilink 候选列表预算仅 **`LINK_TARGET_BUDGET_CHARS = 8_000`** 字符，避免大库挤占来源正文。（[`link-targets.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/link-targets.ts)）
     - 规划档位将 `local-standard` 设为 ≤400 文档 / 25 MiB，`local-large` ≤3,000 / 187.5 MiB，`local-indexed` ≤10,000 / 625 MiB；官方强调这些是策略上限而非实测容量。（[`scale.mdx`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/docs/cli/scale.mdx)）
   - `openclaw` Control UI 中单个仪表盘最多展示最新 2,500 张卡片。（[`memory-wiki` 文档](https://docs.openclaw.ai/plugins/memory-wiki)）
2. **摘要漂移与 LLM 维护失真** `[推断]`
   - 若完全依赖 LLM 手工更新 `index.md`，页面增删改后容易遗漏条目、计数不准或摘要过期；若再把过期摘要塞回抽取 prompt，会把旧错误放大。这正是 `llm-wiki-compiler` 在重建模式下剥离摘要（`withoutSummaries`）、以及各大实现改用确定性代码生成 `index.md` 的原因。
3. **语义召回与细粒度证据盲区**
   - 单行摘要丢掉了正文里的具体数字、引句、反例、边关系和低频术语；如果问题词只出现在正文深处而非标题/摘要里，先读 `index.md` 会直接漏召回 `[推断]`。
4. **扁平单文件争用与自引用风险**
   - 每次写入都改同一份根 `index.md`，在多 Agent/并发写入或目录监听场景下极易触发写冲突和监听死循环。`basic-memory` PR #1381 专门为此设计了自抑制（`_is_projector_change`）与 checksum 冲突检测。（[`wiki_projector.py`](https://github.com/basicmachines-co/basic-memory/blob/05b4801fb29dc68ae4542437361755aeed7852f5/src/basic_memory/indexing/wiki_projector.py)）
5. **不可信标题的结构注入风险**
   - 若笔记标题含 `]]`、换行或 `[[evil` 等字符，直接拼接进 `index.md` 会伪造链接或关系。`basic-memory` 的 `_escape_generated_markdown_text()` 与 `llm-wiki-compiler` 的 `renderTarget()` 过滤都专门防范了这一点。

### 一手来源给出的演进路径

| 演进方向 | 代表来源 | 解决的问题 |
| --- | --- | --- |
| **本地混合搜索 CLI / MCP** | [`tobi/qmd`](https://github.com/tobi/qmd)（Karpathy 原文点名推荐） | 用 SQLite FTS5 BM25（`qmd search`）+ 本地 GGUF 向量检索（`qmd vsearch`）+ `lex`/`vec`/`hyde` 扩展 + RRF + LLM 重排（`qmd query`）替代通读全量 `index.md`；并可用 `qmd context add qmd://...` 提供目录树级描述，补足失去整份 `index.md` 后的上下文定位。 |
| **分层目录索引** | `basic-memory` PR #1381、`openclaw` `memory-wiki` | 不再把全库压进一个单文件，而是按目录（`affected_wiki_scopes`）或页面类型分组（`entities/index.md`、`concepts/index.md` 等）分片生成 `index.md`，根索引只放汇总与子索引链接。 |
| **确定性投影 + 分页目录** | `llm-wiki-compiler`（`local-indexed` + `catalog pages`）、`basic-memory` `wiki_projector.py` | 将 `index.md` 彻底降级为从权威存储/frontmatter 可重放计算的派生物；超大规模下改用外部排序流式写出 + 游标分页查询（`--limit` 上限 1,000）。 |
| **索引与检索/摘要解耦** | `openclaw` `memory-wiki`、`llm-wiki-compiler` | 把人类目录（`index.md`）、健康报告（`reports/*.md` / `lint`）、模型注入短摘要（`includeCompiledDigestPrompt`）和机器检索（`wiki_search` / 向量+BM25+图扩展）拆成独立视图。 |

---

## 3. 主流开源实现如何处理 `index.md`

| 项目 / 模式 | 生成与维护方式 | 文件布局与内容 | 查询 / 消费方式 | 写入去重与规模边界 | 一手来源 |
| --- | --- | --- | --- | --- | --- |
| **Karpathy LLM Wiki**（原始模式） | LLM 在每次 `ingest` 时直接更新（可选 `CLAUDE.md`/`AGENTS.md` 约束） | 单个 `index.md`（按类别：链接 + 一行摘要 + 可选日期/来源数）+ `log.md` | LLM 回答问题时先读 `index.md` 再下钻正文 | 隐含去重；约 `~100 sources / ~hundreds of pages`，更大规模推荐接入 `qmd` | [Gist](https://gist.github.com/karpathy/442a6bf555914893e9891c11519de94f) |
| **`atomicstrata/llm-wiki-compiler`** | 确定性扫描 frontmatter，原子替换（排除 `orphaned` 与无标题页）；批量模式流式外排写出 | `wiki/index.md`（Concepts / Saved Queries / 可选自定义实体类型 + 页数与时间戳）；另产 `wiki/MOC.md`（按 tag 分组）与根 `log.md` | CLI、本地 Viewer 主入口；检索本身走向量余弦 + BM25 + wikilink 图扩展（无向量时回退词法） | Phase 1 抽取显式注入 `index.md` 去重（重建时剥离摘要）；Phase 2 独立 8,000 字符链接目标预算；批量 `MAX_INDEX_BYTES = 16 MiB`；`local-indexed` 档位提供分页 `catalog` | [`indexgen.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/indexgen.ts) · [`extraction-phase.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/extraction-phase.ts) · [`prompts.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/prompts.ts) · [`link-targets.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/link-targets.ts) · [`residual-index.ts`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/batch/residual-index.ts) · [`scale.mdx`](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/docs/cli/scale.mdx) |
| **`basicmachines-co/basic-memory` PR #1381** | 纯函数、零 I/O 的确定性规划器（OKF `0.2` / `wiki/1`），由本地/云端适配器按 checksum 执行 | 根目录与所有受影响祖先目录均生成 `index.md`（`## Sections` + `## Notes`，无摘要）与倒序 `log.md` | 人类与工具浏览的分层目录视图；重放字节等价（`generated.at` 取源水位时间） | 保留文件名与 permalink 防碰撞；自抑制防死循环；未物化延迟写入（`partial`）；保留路径冲突全有或全无（`conflicted`）；动态标题防 Markdown 注入 | [PR #1381](https://github.com/basicmachines-co/basic-memory/pull/1381) · [`wiki_projector.py`](https://github.com/basicmachines-co/basic-memory/blob/05b4801fb29dc68ae4542437361755aeed7852f5/src/basic_memory/indexing/wiki_projector.py) |
| **`openclaw` `memory-wiki`** | `compile` 确定性生成并写入受管注释块（保留手写块） | 根 `index.md`（Render mode、总数、claims 数、分类链接）+ 各组 `<dir>/index.md`；另有 9 份 `reports/*.md` 仪表盘 | 人类/Control UI 浏览；Agent 检索走 `wiki_search`（5 种 mode），可选 `context.includeCompiledDigestPrompt` 注入短快照 | OKF 导入时 `index.md`/`log.md` 为保留文件，根 `index.md` 不可读则中止导入；Control UI 单仪表盘最多 2,500 张卡片 | [`memory-wiki` 文档](https://docs.openclaw.ai/plugins/memory-wiki) · [`cli/wiki` 文档](https://docs.openclaw.ai/cli/wiki) · [`compile.ts`](https://github.com/openclaw/openclaw/blob/main/extensions/memory-wiki/src/compile.ts) · [`SKILL.md`](https://github.com/openclaw/openclaw/blob/main/extensions/memory-wiki/skills/wiki-maintainer/SKILL.md) |
| **`tobi/qmd`**（搜索升级组件） | 本地 SQLite FTS5 + `node-llama-cpp` 本地 GGUF（可选远程 `typesafe:` rerank） | 不生成 `index.md`；维护集合与树形 `qmd context` 描述 | CLI（`search` / `vsearch` / `query` / `get` / `multi-get`）与 MCP server（stdio / HTTP） | 面向超出单份 `index.md` 容量的 Markdown 集合，按需返回匹配片段与路径级 context | [`tobi/qmd` README](https://github.com/tobi/qmd/blob/main/README.md) |

---

## 4. 与 `org-wiki` 当前设计的对照

`org-wiki` **没有**采用“维护一份全库扁平 `index.md` 作为必经入口”的设计，而是把 `index.md` 的五项职责拆解到既有 Org/Emacs 基础设施与可选模块中：

| `index.md` 职责 | `org-wiki` 对应机制 | 覆盖差异 |
| --- | --- | --- |
| **内容目录 / 分类索引** | 属性驱动的节点发现（`org-wiki-node-p` 检查 `:WIKI_KIND:` 并排除 `:MEMORY_FORGOTTEN:`，合并 `org-wiki-root` 递归枚举与 `org-roam` DB 查询，`org-wiki.el:157-170`、`:210-231`）`[码]`；`:WIKI_KIND: relationship` 合并了旧 `Comparison` / `Question` / `Index` 类型（`org-wiki.el:104-106`）`[码]`；`org-wiki-digest.el` 可选维护 `wiki-digest.org` 总览页（带主题摘要、证据引句与新实体条目，并排除自身防循环引用，`docs/wiki-digest-design.md`）`[码]`。 | 无需一份覆盖全库每个节点的平铺 `index.md`；`wiki-digest.org` 侧重叙述性总览与跨笔记录入，而不是全量字母序目录 `[推断]`。 |
| **查询时导航（延迟重型 RAG）** | 统一入口 `org-wiki--search`（`org-wiki.el:487-508`），`org-wiki-search-backend` 支持 `auto` / `qmd` / `org-ql-semantic` / `text`；`auto` 顺序为已启用的 `org-wiki-qmd` → `org-ql-semantic` → 字面匹配（空 query 走字面发现）`[码]`。`qmd` 适配器默认关闭，支持已验证的 `2.8.3` 与 `2.9.0` 版本（`README.md`）`[码]`。 | 直接跳过了 Karpathy 原文“先读整份 `index.md` 再升级到 `qmd`”的中间态，在需要时按节点快照直接对接 `qmd`（`sha256(id).md`），无须先把全库目录塞进上下文 `[推断]`。 |
| **写入去重与跨页链接发现** | 通用 wiki API 目前只读（`README.md`）`[码]`。写入侧由两个专有路径承担部分职能：① `org-wiki-memory.el` 在写入记忆时按名称/别名匹配并链接现有 Org-roam 节点（`README.md`）`[码]`；② `org-wiki-digest.el` 优先复用名称或别名唯一匹配的已有 `Entity` 节点，新实体在 `wiki-digest.org` 下分配稳定 `:ID:`，并在 `org-wiki-root` 内可写正文将明确提及改写为 `[[id:ENTITY-ID][名称]]`（`docs/wiki-digest-design.md`）`[码]`。 | 通用概念摄入（source ingest）与任意节点变更尚未实现（`README.md`），因此暂时没有像 `llm-wiki-compiler` 那样把目录清单喂给 Phase 1 概念抽取的流程 `[码]`。 |
| **巡检（Lint）基线** | 确定性、只读、零 LLM 调用的 `org-wiki--health`（`org-wiki-health.el:81-206`），检查 `missing_id`、`duplicate_id`、`invalid_kind`、`missing_summary`、`broken_id_link`、`orphan_node`、`missing_roam_refs`、`source_ids_mismatch`、`unreferenced_source` 等 `[码]`。 | 用数据库/文件全扫描的确定性诊断替代了靠人或 LLM 对照 `index.md` 查孤儿页与断链，但语义级巡检（如跨页事实矛盾）仍不在通用 health 范围内（`README.md`）`[码]`。 |
| **人机共享入口 / 渐进式披露** | 搜索结果通过 `org-wiki--summarize-entry`（`org-wiki.el:380-387`）只返回精简五元组 `:id :title :kind :file :summary`（摘要仅取直属普通 `Summary` 子标题，排除嵌套 wiki 节点，`org-wiki.el:393-414`）；MCP 工具（`wiki_search` → `wiki_read_node` / `wiki_node_metadata` / `wiki_backlinks`）、Emacs 命令（`org-wiki-search` / `org-wiki-find`）与 ACP（`org-wiki-ask` / `org-wiki-chat`）共享该模型 `[码]`。 | 与 `index.md` 的“链接 + 一行摘要”信息粒度高度一致，只是从静态文件变成了按需返回的查询结果；`wiki-digest.org` 则补充了类似“人类可通读首页”的视图 `[推断]`。 |

**尚未对应的部分**：`org-wiki` 通用 API 明确未实现类似 `log.md` 的事务日志（`README.md` 列为 `Not Yet Implemented`）`[码]`。如果未来 `org-wiki` 落地通用 `ingest` / `mutation` 写流程，比起强制维护一份单文件 `index.md`，更值得借鉴的是两项做法 `[推断]`：

1. 将**目录/导航视图**保持为从 Org-roam DB 与 `:WIKI_KIND:` 确定性派生，避免让 LLM 手工维护全库清单；
2. 仅在需要**跨来源去重或批量生成互链**时，按预算（类似 `llm-wiki-compiler` 的 `withoutSummaries` 或 `LINK_TARGET_BUDGET_CHARS`）向模型提供精简的标题/别名/ID 集合。

---

## 5. 一手参考资料

### 5.1 原始模式与搜索工具

- Andrej Karpathy, *LLM Wiki* (GitHub Gist 页面) — https://gist.github.com/karpathy/442a6bf555914893e9891c11519de94f
- Andrej Karpathy, *LLM Wiki* (Raw Markdown) — https://gist.githubusercontent.com/karpathy/442a6bf555914893e9891c11519de94f/raw
- `tobi/qmd` README — https://github.com/tobi/qmd/blob/main/README.md

### 5.2 代表性开源实现

- `atomicstrata/llm-wiki-compiler` 仓库与 README — https://github.com/atomicstrata/llm-wiki-compiler
- `llm-wiki-compiler` `docs/concepts/karpathy-pattern.mdx` — https://github.com/atomicstrata/llm-wiki-compiler/blob/main/docs/concepts/karpathy-pattern.mdx
- `llm-wiki-compiler` `docs/concepts/how-it-works.mdx` — https://github.com/atomicstrata/llm-wiki-compiler/blob/main/docs/concepts/how-it-works.mdx
- `llm-wiki-compiler` `docs/concepts/wiki-model.mdx` — https://github.com/atomicstrata/llm-wiki-compiler/blob/main/docs/concepts/wiki-model.mdx
- `llm-wiki-compiler` `docs/cli/scale.mdx` — https://github.com/atomicstrata/llm-wiki-compiler/blob/main/docs/cli/scale.mdx
- `llm-wiki-compiler` `src/compiler/indexgen.ts` — https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/indexgen.ts
- `llm-wiki-compiler` `src/compiler/extraction-phase.ts` — https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/extraction-phase.ts
- `llm-wiki-compiler` `src/compiler/prompts.ts` — https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/prompts.ts
- `llm-wiki-compiler` `src/compiler/link-targets.ts` — https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/link-targets.ts
- `llm-wiki-compiler` `src/compiler/batch/pages.ts` — https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/batch/pages.ts
- `llm-wiki-compiler` `src/compiler/batch/residual-index.ts` — https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/compiler/batch/residual-index.ts
- `llm-wiki-compiler` `examples/basic/wiki/index.md` — https://github.com/atomicstrata/llm-wiki-compiler/blob/main/examples/basic/wiki/index.md
- `basicmachines-co/basic-memory` PR #1381 (*feat(core): add deterministic wiki projector*) — https://github.com/basicmachines-co/basic-memory/pull/1381
- `basic-memory` `src/basic_memory/indexing/wiki_projector.py` (commit `05b4801fb29dc68ae4542437361755aeed7852f5`) — https://github.com/basicmachines-co/basic-memory/blob/05b4801fb29dc68ae4542437361755aeed7852f5/src/basic_memory/indexing/wiki_projector.py
- OpenClaw `memory-wiki` 官方文档 — https://docs.openclaw.ai/plugins/memory-wiki
- OpenClaw `openclaw wiki` CLI 文档 — https://docs.openclaw.ai/cli/wiki
- OpenClaw `extensions/memory-wiki/src/compile.ts` — https://github.com/openclaw/openclaw/blob/main/extensions/memory-wiki/src/compile.ts
- OpenClaw `extensions/memory-wiki/skills/wiki-maintainer/SKILL.md` — https://github.com/openclaw/openclaw/blob/main/extensions/memory-wiki/skills/wiki-maintainer/SKILL.md

### 5.3 本仓库对照文件

- [README.md](../README.md)
- [docs/wiki-digest-design.md](wiki-digest-design.md)
- [docs/agent-memory-maintenance-survey.md](agent-memory-maintenance-survey.md)
- [org-wiki.el](../org-wiki.el)
- [org-wiki-health.el](../org-wiki-health.el)
- [org-wiki-digest.el](../org-wiki-digest.el)
- [org-wiki-acp.el](../org-wiki-acp.el)
