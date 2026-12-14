# Agent memory 如何维护笔记总览

核对日期为 2026 年 12 月 9 日。按项目设计，“全库摘要”指一份可反复打开、生成时覆盖所有有效 wiki 节点的总览。“关联知识录入”指笔记 A 变更后，系统发现相关笔记 B，读取两者的证据并保存带来源的结论。以下依据官方文档与项目仓库，未部署实测。[org-wiki 总览设计](wiki-digest-design.md)

## 结论

**Hindsight 的 Obsidian 集成最接近这一流程。** 编辑笔记能触发同步，后台能把多篇笔记中的事实归并为有证据的观察，还能按指定问题维护一份持久摘要。仍有两个影响使用效果的差别：摘要可检索整个库，但文档没有保证逐节点覆盖；删除最后一个支持某项结论的来源时，观察会失效，摘要却可能继续显示旧结论。Obsidian 集成把同步方向限定为从笔记到服务端，插件内的持续摘要仍列在路线图上。[Obsidian 集成](https://hindsight.ai/oss/sdks/integrations/obsidian) · [观察的来源与失效](https://hindsight.ai/oss/developer/observations) · [摘要的范围与刷新](https://hindsight.ai/oss/developer/api/mental-models)

| 系统 | 谁发现外部笔记变化 | 保存什么摘要，何时刷新 | 怎样录入关联知识 | 删除来源后 |
| --- | --- | --- | --- | --- |
| Hindsight + Obsidian | 插件监听编辑，独立 CLI 可监听目录或由宿主 cron 定期对账 | 服务端持久保存指定问题的答案，可在归并后或按服务端 cron 刷新 | 自动把库内相关事实合并为带证据的观察 | 同步移除源文档，受影响观察失效。单纯删除不会把摘要标为过期。[集成](https://hindsight.ai/oss/sdks/integrations/obsidian) · [观察](https://hindsight.ai/oss/developer/observations) · [摘要](https://hindsight.ai/oss/developer/api/mental-models) |
| Letta Code | 内置通用定时任务可执行读目录指令，扫描规则由使用者指定 | MemFS 可存摘要文件。Dreaming 按对话活动整理记忆，固定周期需另配任务 | 后台代理能读写记忆，跨笔记取证取决于任务指令和文件访问权 | 未见针对外部笔记的派生内容撤回约定。[Dreaming](https://docs.letta.com/configuration/memory) · [MemFS](https://docs.letta.com/concepts/memfs) · [定时任务](https://docs.letta.com/configuration/schedules) |
| Mem0 Platform | 应用提交内容，所查接口未提供本地 Org 目录监听 | Profiles 按实体持久保存结构化摘要，随消息积累更新 | Dream 定期生成引用多条既有记忆的新条目 | 有删除记忆 API，未查到删除源记忆后自动撤回关联条目或画像字段的保证。[写入](https://docs.mem0.ai/core-concepts/memory-operations/add) · [Profiles](https://docs.mem0.ai/platform/features/user-profiles) · [Dream](https://docs.mem0.ai/platform/features/dream) · [删除](https://docs.mem0.ai/core-concepts/memory-operations/delete) |
| llm-wiki-compiler | 首次编译，随后监听增改删 | 按概念维护多来源页面 | 变更触发概念抽取与合并，写入段落引用及页面链接 | 全部来源消失时先标记孤立。[编译机制](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/docs/concepts/how-it-works.mdx) |
| archiver-rag | 首次建索引，随后监听保存 | 可选的文件夹说明，随成员变动刷新 | 对当前页做语义匹配，把相关页链接写回正文 | 项目提供软删除命令清理入链，未核实绕过命令删除时有相同效果。[项目说明](https://github.com/FernandoJRR/archiver-rag#features) |
| Basic Memory | 项目扫描及本地目录监听 | 可计算目录索引、日志 | 解析笔记中显式的观察和关系 | 删除目标后保留原链接文本，可报告断链。[本地同步](https://docs.basicmemory.com/local/user-guide#syncing-and-updates) · [删除测试](https://github.com/basicmachines-co/basic-memory/pull/1358) |
| mcp-memory-service | 文档通过导入命令进入数据库 | 定时任务可按记忆簇写入摘要 | 从一段时间内已入库的记忆发现关联 | 外部文件删除后的传播未核实。[整理实现](https://github.com/doobidoo/mcp-memory-service/blob/main/src/mcp_memory_service/consolidation/consolidator.py) |
| OpenClaw | 导入时编译，也支持来源同步 | wiki 快照含重点摘要；Dreaming 单独定时整理近期记忆 | wiki 生成已有关系的关联区，Dreaming 可写入长期记忆 | 删除来源后逐句撤回摘要未核实。[Memory Wiki](https://docs.openclaw.ai/plugins/memory-wiki) · [Dreaming](https://docs.openclaw.ai/concepts/dreaming) |
| Graphiti | 宿主提交 episode | 实体和社区各有摘要，重新分组需调用重建 | 录入时将事实和关系与已有图对齐 | 支持录入时处理矛盾，文件删除需由宿主识别。[录入阶段](https://help.getzep.com/graphiti/core-concepts/concurrent-ingestion) · [社区](https://help.getzep.com/graphiti/core-concepts/communities/) |

## 小项目如何处理一次保存

### llm-wiki-compiler 的跨来源概念页

这个小项目最贴近“相关知识一并录入”。先用 `compile` 处理已有 Markdown 来源，再用 `watch` 监听新增、编辑和删除。监听器本身跳过启动前已有的文件。编译先从有变更的原文抽取概念，待这一步结束，再把多个来源贡献的同一概念合成一页，保留段落引用与相关页链接。因此笔记 B 即使没改，也能作为共同来源参与笔记 A 触发的概念页修订。产物是概念页及索引，未见自动维护一篇覆盖每个节点的叙述性总览。[监听器源码](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/src/commands/watch.ts#L65-L82) · [编译流程](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/docs/concepts/how-it-works.mdx) · [增量更新与引用](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/docs/cli/compile.mdx)

它用来源文件的 SHA-256 判断变化。某页失去全部来源时，编译器先标记为孤立页，可用 `refresh --stale` 清理。对 org-wiki 的启发是把“来源文件还存在”和“其最新正文仍支持这条结论”都纳入检查。即使 A 和 B 都存在，只要 A 删除了关键段落，受影响的结论也需要重新核对。[来源状态](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/docs/concepts/how-it-works.mdx#source-freshness) · [概念归属变化](https://github.com/atomicstrata/llm-wiki-compiler/blob/main/docs/cli/compile.mdx#extraction-without-a-requested-page-count)

### archiver-rag 的相关笔记写回

初始化会索引本地 Markdown 库。监听器收到新增或修改事件后，会将当前笔记重新入索引，挑选语义相近的既有笔记，并把链接写入当前页的 `## Related`。计算相似度前会移除上轮生成的关联区，避免以前的推荐影响下一轮。可选的 `auto_describe` 在文件夹成员新增、移除或移动时更新 `_folder.md`。实际可见的产物是页面链接和目录说明；未查到该流程读取邻居正文、提取新事实并写出全库总览。[初始化及默认配置](https://github.com/FernandoJRR/archiver-rag#setup) · [链接选择和写回源码](https://github.com/FernandoJRR/archiver-rag/blob/main/archiver_rag/graph/linker.py) · [监听器源码](https://github.com/FernandoJRR/archiver-rag/blob/main/archiver_rag/watcher.py)

### mcp-memory-service 的定时整理

启用可选的定时整理后，周、月任务可以按时间窗取出已入库的记忆，发现关联，把符合条件的记忆簇压缩成摘要，并作为新记忆写回数据库。压缩器会过滤此前的压缩结果。它提供单文件或目录导入命令，但此次核对的定时器读取的是数据库中的记忆，未见它负责发现外部 wiki 的文件改动。每个记忆簇可以有自己的摘要。[整理配置](https://github.com/doobidoo/mcp-memory-service/blob/main/src/mcp_memory_service/config/consolidation.py) · [整理流程](https://github.com/doobidoo/mcp-memory-service/blob/main/src/mcp_memory_service/consolidation/consolidator.py) · [按簇压缩](https://github.com/doobidoo/mcp-memory-service/blob/main/src/mcp_memory_service/consolidation/compression.py) · [文档导入](https://github.com/doobidoo/mcp-memory-service/blob/main/docs/document-ingestion.md#usage-examples)

### Basic Memory 的本地 Markdown 同步

首次索引后，本地服务会监听项目目录。修改笔记时重新解析其中标记的观察、显式关系和 wiki 链接，并更新搜索索引。例如，A 写有 `depends_on [[B]]` 时，索引能记录依赖关系。删除 B 后，系统保留 A 中的目标文本并清空索引中的目标 ID，便于报告断链和后续重连。它给出了“保留作者原文”和“撤销已经失效的解析结果”可以同时成立的实例。[本地同步](https://docs.basicmemory.com/local/user-guide#syncing-and-updates) · [笔记格式](https://github.com/basicmachines-co/basic-memory/blob/main/NOTE-FORMAT.md#observations) · [删除行为与测试](https://github.com/basicmachines-co/basic-memory/pull/1358)

其 wiki 投影代码可以确定性地计算根目录和受影响目录的 `index.md` 与 `log.md`。这类产物覆盖目录和变更记录；此次未找到本地监听器会自动阅读全文、综合未显式写出的关联、持续重写全库叙述性摘要的依据。[Wiki 投影的实现与范围](https://github.com/basicmachines-co/basic-memory/pull/1381)

## 其他系统的编译和图更新

### OpenClaw 的知识库编译和定时记忆整理

`memory-wiki` 与需求最接近的部分是生成物管理。导入本地 Markdown 或文本时，来源页记录原路径，导入后重新编译。编译读取已有 wiki 页的摘要和论断，持久化整个库的快照；供提示词使用的短摘要只选重点页面和论断。关联区可由已保存的关系生成。文档还单独提供写入综合页正文和来源 ID 的命令。据此能确认自动编译和关系展示，无法确认每次编辑都会自动沿关系阅读全文、重写综合页。[Wiki CLI](https://docs.openclaw.ai/cli/wiki) · [Memory Wiki 的编译流程](https://docs.openclaw.ai/plugins/memory-wiki)

OpenClaw 另有内置定时任务 Dreaming，处理近期记忆、会话和召回证据，将满足条件的条目写入 `MEMORY.md`。这条任务的输入范围很重要：它证明了周期整理可以产出长期记忆，不能据此推断定时器会遍历用户的整个 wiki。项目还修过生成页被重复导入、重新导入时丢失手写笔记的问题，这两项可直接作为 Org 版的回归场景。[Dreaming](https://docs.openclaw.ai/concepts/dreaming) · [定时任务](https://docs.openclaw.ai/cli/memory) · [修复记录](https://docs.openclaw.ai/releases/2026.6.11)

### Graphiti 的变更入图和分组摘要

宿主通过 `add_episode` 提交文本或结构化记录，Graphiti 抽取实体和事实，与现有图中的记录匹配，处理重复或矛盾，并更新节点摘要。它提供了“新材料到来时把关联事实一起存下来”的实例。另有显式的 `build_communities()` 将关联紧密的实体分组，为每组保存摘要。后续录入可用 `update_communities=True` 让新实体加入已有组，官方建议周期性重建来重新计算分组。扫描外部文件、安排重建和发布单篇全库总览仍是调用方的工作。[录入](https://help.getzep.com/graphiti/core-concepts/adding-episodes) · [录入的处理阶段](https://help.getzep.com/graphiti/core-concepts/concurrent-ingestion) · [社区和摘要](https://help.getzep.com/graphiti/core-concepts/communities/)

## Hindsight 如何处理一次编辑和一次删除

1. **文件进入记忆库。** Obsidian 插件按内容哈希跳过未变笔记，修改时更新同一文档，完整对账时清除已删除笔记。无桌面环境也能运行官方 CLI，持续监听用 `--watch`，定期全量对账可由宿主 cron 调用 `reconcile`。这里的文件同步对象是 Obsidian 笔记，项目使用的 Org 标题节点和 ID 归属仍需 Emacs 识别。[官方集成](https://hindsight.ai/oss/sdks/integrations/obsidian)
2. **相关事实形成新记录。** Retain 从提交的正文抽取事实和实体。后台 consolidation 将多条相关事实归并为独立保存的 observation，记录证据和原文引句。因此，另一篇已入库笔记的内容能成为新结论的依据。文档未保证会沿特定的一跳外链、反链读取每篇邻居的完整正文。[Retain](https://hindsight.ai/oss/developer/api/retain) · [Observations](https://hindsight.ai/oss/developer/observations)
3. **摘要在读取前生成。** 用户给 mental model 指定一个长期问题，可以把范围设为整个 bank 或按标签限定到一个 vault。服务端通过 Reflect 检索和综合证据，可在归并后刷新，或在常规 cron 到期且范围内有新增写入时刷新。两种常规触发互斥，增量模型还可独立安排周期性全量重写。这里的“全量”指重新生成整份答案，输入仍由问题与检索预算决定。[Mental Models](https://hindsight.ai/oss/developer/api/mental-models)
4. **删除在两层产生不同效果。** 删除文档会使依赖其事实的观察失效，仍存的其他来源会在下次归并时重新参与推导。摘要的过期检测比较最近一次写入，只发生删除时不会触发。验收可单独覆盖“删除 B，此后没有任何新增写入”，直接检查总览是否撤回依赖 B 的句子。[观察失效](https://hindsight.ai/oss/developer/observations) · [摘要过期检测](https://hindsight.ai/oss/developer/api/mental-models)

## Letta 和 Mem0 的适用范围

**Letta** 的 sleep-time 实例演示了上传文档后，后台代理阅读内容并把发现写入主代理记忆。当前 Letta Code 的 dreaming 复查近期对话，可按完成的步骤数或上下文压缩触发；MemFS 根目录的 `MEMORY.md` 用于导航。要按天维护外部 wiki，可以给通用定时任务指定能访问目录的机器和扫描指令。云端定时器支持指定机器，本地定时器只在 CLI 或桌面会话运行时触发。扫描哪些节点、如何选关联笔记、删除后撤回哪条结论，都需要任务另行定义。[Sleep-time 文档分析示例](https://www.letta.com/blog/sleep-time-compute/) · [Dreaming](https://docs.letta.com/configuration/memory) · [MemFS](https://docs.letta.com/concepts/memfs) · [Schedules](https://docs.letta.com/configuration/schedules)

**Mem0 Platform** 有两种不同的产物。Profiles 按 JSON Schema 维护单个实体的画像，约每收到十条消息更新一次，也能主动请求生成，官方标为需申请开通的 Beta。Dream Synthesis 会把同一用户的多条记忆提炼为新的 pattern memory，并保留到具体来源记忆的链接。它需要启用后新建、仅带 `user_id` 的记忆；用户至少积累 20 条记忆才进入调度，Pro 默认每七天、Enterprise 默认每天且可配置。因而它可借鉴于跨条目录入，但其来源是已提交的记忆，首次开启也不会补做整库历史。文档描述了新内容到达时如何更新，源笔记删除后如何重算画像或模式仍待验证。[Profiles](https://docs.mem0.ai/platform/features/user-profiles) · [Dream](https://docs.mem0.ai/platform/features/dream) · [删除记忆](https://docs.mem0.ai/core-concepts/memory-operations/delete)

## 对 org-wiki 的启示

最值得用来验收的是同一对笔记的连续变化。先让 A 引用 B，检查总览是否写出了有两篇正文支持的结论，并能跳回原文。接着只改 B 中的关键数字，检查总览里的旧数字是否消失。最后删掉 B，不新增其他笔记，再检查失去依据的句子是否撤回。这个例子能同时检验相关页发现、知识录入、来源追踪和定期补扫。以上是调研得出的验收建议，具体实施仍以确认后的设计为准。
