# Graph RAG 与 RAG 检索机制调研

状态：调研完成。范围：2023–2025 年主流 RAG 检索机制，重点回答两个问题——查询时到底如何检索，知识图谱如何参与。文中 `[推断]` 表示基于来源的判断而非原文陈述；`[码]` 表示结论直接来自本仓库代码。仓库落地方案见第 6 节。

调研方法：外部机制拆成四个独立子调研（Microsoft GraphRAG、轻量图 RAG、非图检索基线、KG 检索范式），另有一个只读子任务核对本仓库现状；关键数字回到一级来源（官方文档、论文、源码）核对，冲突处在文中标出。

## 0. 摘要

RAG 的检索不是一个算法，而是四个正交决策：

1. **检索单元**：token、chunk、heading 子树、实体、关系、路径、子图、社区报告。
2. **召回信号**：BM25 词项、dense 向量、图邻接、符号查询（Cypher/SPARQL）、LLM 判断。
3. **扩展方式**：不扩展、父子展开、1-hop 邻居、k-hop 子图、PPR 扩散、迭代式图搜索。
4. **失败回退**：换检索器、换查询形态（模板/结构化）、缩小范围、或明确回答"不知道"。

Graph RAG 的共同套路是：**索引期**用 LLM 从正文抽取实体与关系，建成图，并可选地做社区检测与摘要；**查询期**把自然语言锚定到图上的种子节点，再沿边取子图、路径或摘要放进上下文。各实现的差别主要在"如何锚定"与"如何扩展"：

```mermaid
flowchart LR
    Q["Query"] --> A["锚定：实体链接 / 关键词 / 向量匹配"]
    A --> S["图上的种子节点"]
    S --> E["扩展：1-hop / k-hop / PPR / 路径搜索"]
    E --> C["收集：实体描述 + 关系 + 原文 chunk + 社区报告"]
    C --> B["预算裁剪：token / 度数 / 边类型白名单"]
    B --> R["排序与生成"]
```

| 实现 | 查询锚定 | 扩展 | 查询期 LLM 调用 |
| --- | --- | --- | --- |
| Microsoft GraphRAG Local | query 与实体描述向量匹配 | 关系、claim、社区报告、原文 chunk | 1 次生成 |
| Microsoft GraphRAG Global | 按社区层级选报告 | 社区报告 map-reduce | N 次 map + 1 次 reduce |
| Microsoft GraphRAG DRIFT | HyDE 扩写后匹配全部社区 | primer → follow-up → local 下钻 | 多次 |
| LightRAG | LLM 生成 low/high 双层关键词 | 实体/关系两套向量库 + 1-hop | 1 次（关键词）+ 1 次生成 |
| HippoRAG | NER 或 query-to-triple | Personalized PageRank | 0–1 次 |
| Fast GraphRAG | 实体向量匹配 | Personalized PageRank + 矩阵投影 | 0 次 |
| nano-graphrag | query 向量直接匹配实体 | 1-hop + 社区报告（local）；报告 map-reduce（global） | 0–1 次 |

一句话结论：**先按问题类型选检索范式，再选实现**。实体事实型问题用 hybrid + rerank + 父子展开通常已经够用；只有跨节点多跳、比较聚合、全库综述才需要图。完整 GraphRAG 的索引成本约为向量 RAG 的 1000 倍量级（由 LazyGraphRAG 官方"0.1% 成本"反推），收益集中在 global 类问题。

## 1. 基线：非图 RAG 如何检索

### 1.1 召回：稀疏、稠密、混合

**BM25（稀疏词项）**。查询时分词，在倒排表上累加：

```text
score(D, Q) = Σ IDF(qi) · f(qi,D)·(k1+1) / ( f(qi,D) + k1·(1-b+b·|D|/avgdl) )
```

检索单元是 chunk 内的词项。零训练、零 GPU，对错误码、专名、代码、精确短语最可靠；弱点是词汇不匹配与跨语言。BEIR 的结论是 BM25 仍是稳健基线，稠密/稀疏神经模型零样本常不如重排与 late interaction（[BEIR](https://arxiv.org/abs/2104.08663)）。

**Dense embedding**。查询编码成单向量，在 HNSW/IVF 索引上做最大内积近邻。单元是整块 chunk 的一个向量。语义泛化强，但精确标识符、否定、长尾实体弱，且更新文档必须重编码。

**Hybrid + RRF**。两路各取 top-N，只按名次融合：

```text
score(d) = Σ_i 1 / (k + rank_i(d))     # k 默认 60
```

好处是不用对齐 BM25 分数与余弦分数的量纲（[RRF, SIGIR'09](https://plg.uwaterloo.ca/~gvcormac/cormacksigir09-rrf.pdf)；[Elasticsearch 文档](https://www.elastic.co/docs/reference/elasticsearch/rest-apis/reciprocal-rank-fusion)）。Anthropic 实测 embeddings + BM25 优于单用 embeddings，但这依赖语料：术语/代码/专名多的库收益大，纯语义问答收益小。

**Learned sparse（SPLADE）**。BERT MLM head + ReLU + max-pooling 产生词表维度的稀疏权重，含模型学出的扩展词；查询用同一编码器产出稀疏向量做点积。SPLADE-v3 在 MS MARCO dev 的 MRR@10 超过 40，BEIR 域外相对提升约 2%，接近 cross-encoder 重排（[SPLADE-v3](https://arxiv.org/abs/2403.06789)）。代价是索引膨胀与蒸馏训练。

### 1.2 精排

| 方式 | 查询时做什么 | 成本 | 适用 |
| --- | --- | --- | --- |
| Cross-encoder | 把 (query, chunk) 逐对送进 Transformer 打分 | O(N) 次前向，不能预计算 | 小候选集、要高精度 |
| LLM rerank | 候选列表进 prompt，输出次序（listwise/滑窗） | 1–多次 LLM 调用 | 无标注、候选 ≤ 数十 |
| ColBERT late interaction | 每 token 向量，查询时 MaxSim 求和 | doc 侧可预计算，存储放大 | 要接近 cross-encoder 的精度但延迟敏感 |

Anthropic 的典型配置是 top-150 → 重排 → top-20（[Contextual Retrieval](https://www.anthropic.com/news/contextual-retrieval)）。RankGPT 显示 LLM 排序在合适指令下可超过监督方法，也能蒸馏到小模型（[RankGPT](https://arxiv.org/abs/2304.09542)），但存在位置偏置与上下文上限。

### 1.3 查询侧：改 query，不改索引

- **HyDE**：先让 LLM 写一篇假想答案文档，再编码该文档去检索。编码器的瓶颈会过滤掉部分幻觉细节（[HyDE](https://arxiv.org/abs/2212.10496)）。代价是每查询一次生成。
- **Multi-query**：改写 N 个变体分别检索，并集后用 RRF 融合。提升召回，成本 N 倍。
- **Query decomposition**：把多跳/多约束问题拆成子问题逐个检索再组装；检索单元从"一段"变成"每个子问题的一组证据"。
- **Step-back**：先抽象出上位问题检索背景，再回答原问题；论文报告 MMLU 物理 +7%、化学 +11%、TimeQA +27%（[Step-Back](https://arxiv.org/abs/2310.06117)）。

这几类与索引正交，可叠加在任意检索器上；对简单事实查询是纯开销 `[推断]`。

### 1.4 上下文侧：索引单元 ≠ 生成单元

- **Parent-document retrieval**：索引小子块提高匹配精度，命中后返回父块或整节给生成器。
- **Sentence-window**：索引单句，命中后拼回前后各 w 句（[LlamaIndex](https://docs.llamaindex.ai/en/v0.10.17/examples/node_postprocessor/MetadataReplacementDemo.html)）。比单纯扩大 top-k 省 token。
- **Contextual retrieval（Anthropic）**：索引时给每个 chunk 生成 50–100 token 的定位前言，拼进 chunk 后再建向量和 BM25 索引；查询流程不变。top-20 失败率 5.7% → 3.7%（仅上下文嵌入）→ 2.9%（加 BM25）→ 1.9%（再加 rerank），索引成本约 $1.02/百万文档 token（[来源](https://www.anthropic.com/news/contextual-retrieval)）。
- **RAPTOR**：索引时递归"嵌入—聚类—摘要"建树，查询时在整棵树的所有节点上做向量检索（collapsed tree），一次取回不同抽象层级的证据；QuALITY 上绝对准确率 +20%（[RAPTOR](https://arxiv.org/abs/2401.18059)）。

RAPTOR 是"有层次、无显式边、无关系类型、无多跳遍历"的结构化检索，是与图检索最可比的一处：它证明**层次摘要本身**就能回答一部分全局问题，不必先建实体图。

### 1.5 自反思与自适应

- **Self-RAG**：训练 LM 生成 reflection token（是否需要检索、段落是否相关、是否被支持、是否有用），查询时按 token 触发检索，并用 critique 权重做 beam search（[Self-RAG](https://arxiv.org/abs/2310.11511)）。
- **CRAG**：轻量 evaluator 给检索结果打置信度，分三档动作：Correct 则精炼、Incorrect 则丢弃并转 web、Ambiguous 则合并（[CRAG](https://arxiv.org/abs/2401.15884)）。
- **Adaptive-RAG**：小分类器预测 query 复杂度，选"不检索 / 单步 / 迭代多步"。论文实测每 query 约 0.35s / 3.08s / 27.18s，迭代检索贵一个数量级（[Adaptive-RAG](https://arxiv.org/abs/2403.14403)）。
- **Agentic / iterative retrieval**：ReAct 式"思考→检索→读→再检索"，直到信息足够（[ReAct](https://arxiv.org/abs/2210.03629)）。多跳与自我验证强，但延迟不可预测、错误会累积、难评测。

### 1.6 基线的能力边界

| 问题形态 | 基线是否足够 | 说明 |
| --- | --- | --- |
| 精确查找（术语、错误码、人名） | 是 | BM25 往往优于向量 |
| 语义改写、跨语言 | 是 | dense + rerank |
| 单跳定义/解释 | 是 | 父子展开即可 |
| 需要原文引用的问答 | 是 | chunk 级 provenance 天然完整 |
| 跨章节综述 | 部分 | RAPTOR 层次摘要可覆盖 |
| 多跳关系（A 通过 B 影响 C） | 弱 | 需要路径/图或迭代检索 |
| 比较、聚合、计数 | 弱 | 适合结构化查询或 map-reduce |
| 全库主题归纳 | 弱 | 需要社区摘要或 RAPTOR 式摘要层 |

## 2. 知识图谱如何参与检索

### 2.1 建图：实体、关系、消歧

标准索引链路是：`chunk → LLM 抽取 (实体, 关系, 可选 claim) → 实体合并 → 图存储 → 可选社区检测/摘要 → 向量化`。检索质量的上限由这一步决定，查询算法只能在此之下优化。

- **实体合并**：Microsoft GraphRAG 用 `title + type` 精确匹配，描述合并成数组；论文承认更软的匹配可用，并依赖"重复实体通常落进同一社区"兜底（[论文](https://arxiv.org/abs/2404.16130)）。LightRAG 按 name 合并；Fast GraphRAG 在写入期用向量相似度 ≥0.9 加 identity 边；HippoRAG 用 cos>0.8 的 synonym 边。
- **实体解析**：工程上应把消歧前移到入库阶段。Neo4j GraphRAG 提供 `SpaCySemanticMatchResolver` / `FuzzyMatchResolver`；Graphiti 用 `identity_properties`（如 email）在抽取后、解析前做匹配（[Graphiti](https://github.com/getzep/graphiti)）。合并必须留 merge 记录与 provenance，否则错合并不可回滚。
- **每条边存 chunk id**：这是答案可溯源的前提；再叠加 `valid_from` / `valid_to` 就能把"旧事实失效"而不是"删除"作为默认语义。

### 2.2 五种查询范式

**（1）实体锚定 + 邻域扩展（最主流）**

```text
query
  → 实体链接（NER + 别名词典 + 向量匹配，取 top-k 种子）
  → k-hop 邻域（通常 hop ≤ 2）
  → 边类型白名单 / 度数截断 / 连通性约束
  → 子图序列化 + 原文 chunk
  → 生成
```

召回单位可以是节点、边或路径：节点最便宜但丢关系语义；边保留事实、可逐条引用，但边之间不连通；路径连通、可解释，但组合爆炸。LlamaIndex 的 `VectorContextRetriever` 就用 `similarity_top_k` + `path_depth` 两个旋钮控制这一层（[文档](https://developers.llamaindex.ai/python/framework/module_guides/indexing/lpg_index_guide/)）。G-Retriever 把子图选择建模为 Prize-Collecting Steiner Tree：高相似度节点给"奖金"、边设"成本"，求最小连通子图，以连通性抵抗噪声（[G-Retriever](https://arxiv.org/abs/2402.07630)）。

**（2）路径与迭代式多跳**

- **RoG**：planning–retrieval–reasoning 三段式，先让模型生成"由 KG 接地的关系路径"作为计划，再按计划检索有效路径，LLM 只在检索到的路径上推理（[RoG](https://arxiv.org/abs/2310.01061)）。便宜、解释性强，但 plan 错则整条链错，且需要离线训练。
- **ToG**：把 LLM 当 agent 在图上做 beam search；每轮先关系探索（LLM 打分剪枝），再实体探索，信息足够或到最大深度即停（[ToG](https://arxiv.org/abs/2307.07697)）。免训练、可纠正，但每个问题多次 LLM 调用。
- **HippoRAG / Fast GraphRAG**：不做显式路径枚举，用 Personalized PageRank 在全图上扩散，一次完成"多跳"（见第 3 节）。

**（3）结构化查询（text-to-Cypher / text-to-SPARQL）**

流程：`schema 抽取 → 注入 prompt → LLM 生成查询 → 静态校验 → 执行 → 失败回退`。LlamaIndex 用 `get_schema_str()` 注入 schema，提供 `cypher_validator` 回调；LangChain 的 `GraphCypherQAChain` 有 `validate_cypher` 开关与 `include_types`/`exclude_types` 做 schema 裁剪（[LlamaIndex](https://developers.llamaindex.ai/python/framework/module_guides/indexing/lpg_index_guide/)；[LangChain](https://reference.langchain.com/python/langchain-neo4j/chains/graph_qa/cypher/GraphCypherQAChain)）。两者都明确提示：执行任意 Cypher 有风险，必须只读角色/沙箱。

更稳的中间形态是**模板查询**：LLM 只填参数，不写 Cypher（LlamaIndex `CypherTemplateRetriever`），把幻觉空间压到参数层面。回退顺序建议：带错误重试一次 → 参数化模板 → 向量/子图检索。

**（4）社区摘要（global search）**

索引期做社区检测（通常 Leiden），对每个社区生成摘要报告；查询时只在这些报告上做 map-reduce。它回答的是"整个语料有哪些主题、趋势、冲突"，而不是具体实体事实。代表实现是 Microsoft GraphRAG；RAPTOR 是它的非图近似。

**（5）图向量（KG embedding）**

TransE 假设 `h + r ≈ t`，快但无法建模对称关系、1-N/N-N 与关系组合；RotatE 把关系定义为复空间旋转，显式建模 symmetry/antisymmetry、inversion、composition（[RotatE](https://arxiv.org/abs/1902.10197)）。在检索中通常只做间接工作：实体链接候选排序、路径先验打分、链接预测补边、schema 对齐。它只编码结构、不含文本语义，新实体冷启动需重训，且**不能与文本向量混进同一个索引比较分数**。

### 2.3 序列化与预算

子图进上下文常见四种形式：行式三元组 `(头, 关系, 尾)`；邻域文本化（"X 的邻居：…"）；查询结果 JSON；带 provenance 的片段（每条边附源 chunk id）。

比检索算法更容易翻车的是预算控制：

1. 种子限额：top-k 实体，而不是全部提及实体；
2. 深度上限：通常 `hop ≤ 2`，hub 节点先做度数截断；
3. 边类型白名单：只沿任务相关的关系展开；
4. 连通性约束：PCST 一类；
5. token 预算：先按节点数截断，再序列化。

Microsoft GraphRAG 的 local search 把 12000 token 显式切成 0.5 原文 / 0.15 社区报告 / 0.35 实体关系 claim，这个比例本身就是可评测的设计参数（[源码](https://github.com/microsoft/graphrag/blob/main/packages/graphrag/graphrag/query/structured_search/local_search/mixed_context.py)）。

### 2.4 工程栈与增量

| 方案 | 边界 |
| --- | --- |
| Neo4j | Cypher + 原生向量索引（ANN，非精确）+ 成熟生态；适合多用户服务，成本在运维/许可 |
| Kuzu | 嵌入式、列存、Cypher、WAL；适合单机分析与 CI，不是多写高并发服务（[文档](https://kuzudb.github.io/docs/get-started/)） |
| NetworkX | 内存图算法库，无持久化/事务/并发；适合原型与离线社区检测，生产需另设存储 |
| Postgres + pgvector | 一张库覆盖业务表 + 向量；图遍历需递归 CTE 或 Apache AGE，二者无原生融合（[pgvector](https://github.com/pgvector/pgvector)） |
| SQLite 类 | 单文件、零运维；图能力要自建邻接表 + 递归 CTE，边数上千万后需谨慎 `[推断]` |

增量更新的一般做法：doc hash 去重 → 只重抽变更文档 → 边级 `MERGE` upsert → 旧事实标记失效而非删除。Graphiti 的模型最完整：每个 fact 带 validity window，变更时 invalidate，不删除，且可回溯到 episode，无需全图重算。**社区摘要是最难增量的部分**：社区检测一重跑，摘要就过期；GraphRAG 的官方 update 是 append-only 近似，删除路径在 issue 中长期缺失（[incremental_index.py](https://github.com/microsoft/graphrag/blob/main/packages/graphrag/graphrag/index/update/incremental_index.py)）。

### 2.5 范式 → 基础设施 → 适用问题

| 检索范式 | 需要的基础设施 | 适用问题 | 不适用 |
| --- | --- | --- | --- |
| 节点向量 + 邻域扩展 | 图库/向量库 + 边表按节点 id 索引 | 实体中心问题，延迟敏感 | 3+ 跳推理链 |
| 路径召回（RoG 形态） | 关系类型枚举 + 路径枚举 + 可训练规划器 | schema 稳定、关系链清晰的多跳 | 长尾关系、schema 频繁变动 |
| 迭代图搜索（ToG 形态） | 低延迟邻居查询 + 多轮 LLM 预算 | 开放域多跳、要求可解释可纠正 | 高 QPS、成本敏感 |
| 子图检索（PCST） | 子图算法/GNN + 节点边 embedding | 图理解、需要高亮相关子图 | 超大稠密图 |
| text-to-Cypher/SPARQL | 强 schema 图库 + 只读凭证 + 校验/超时 | 精确聚合、计数、筛选、报表 | schema 混乱、写操作 |
| 社区摘要 | 社区检测 + 批量 LLM 摘要 + 版本管理 | 全局综述、主题归纳 | 局部事实问答 |
| 图向量近邻 | KG embedding 流水线 + 独立向量空间 | 结构相似、链接预测、实体对齐 | 语义匹配长文本 |

## 3. Graph RAG 家族逐一拆解

### 3.1 Microsoft GraphRAG

**索引管线**（默认 parquet 表）：

| 阶段 | 产物 | LLM 调用 | 关键默认值 |
| --- | --- | --- | --- |
| 切分 | `text_units` | 无 | chunk 1200 tokens、overlap 100（论文实验 600/100） |
| 文档登记 | `documents` | 无 | 按 title 关联 text unit，供溯源 |
| 图抽取 | `entities`、`relationships` | 每 text unit 1 次 + 1 次 gleaning | entity_types = organization/person/geo/event |
| 描述摘要 | 每实体/关系一条描述 | 每实体、每关系各一次摘要调用 | 输出 ≤500 tokens，输入 ≤4000 |
| claim（可选） | `covariates` | 每 text unit | 默认关闭 |
| 社区检测 | `communities` | 无（Leiden） | max_cluster_size=10、use_lcc、固定 seed |
| 图剪枝 | 过滤后图 | 无 | min_node_freq=2、min_edge_weight_pct=40、remove_ego_nodes |
| 社区报告 | `community_reports` | 每社区 1 次生成 + 1 次摘要 | 报告 ≤2000 tokens，输入 ≤8000 |
| 向量化 | 向量库 | embedding | 实体描述 / 社区全文 / text unit |

社区报告的结构是 TITLE / SUMMARY / IMPACT SEVERITY RATING / RATING EXPLANATION / DETAILED FINDINGS（5–10 条），引用不超过 5 个 record id。第 1 到第 3 阶段是成本主体：官方估计**图抽取约占索引成本的 75%**（[indexing methods](https://microsoft.github.io/graphrag/index/methods/)）。

**四种查询**：

- **Local Search**：query 与实体描述向量匹配取 `top_k_entities=10`，展开 `top_k_relationships=10`、covariates、所属社区报告、以及实体映射到的 text unit，全部塞进**单个** 12000 token 上下文。预算切分 0.5 原文 / 0.15 社区 / 0.35 实体关系 claim（[local search](https://microsoft.github.io/graphrag/query/local_search/)）。适合"某实体的性质/关系"这类需要原文证据的问题。
- **Global Search**：按指定 level 取社区报告 → `min_community_rank` 过滤 → 随机打散 → 按 `data_max_tokens=12000` 分批 → map 产出带 0–100 打分的要点 → reduce 按分数填充上下文出答。动态社区选择用便宜模型从根逐层评级、剪掉不相关子树：官方实验中 level-1 静态需处理约 1500 份报告，动态平均只选 470 份，token 成本 −77%，质量无统计显著差异（[动态社区选择](https://www.microsoft.com/en-us/research/blog/graphrag-improving-global-search-via-dynamic-community-selection/)）。
- **DRIFT Search**：HyDE 扩写 query → 与全部社区报告向量召回 top-K → primer 生成初答与 follow-up（`drift_k_followups=20`、`primer_folds=5`）→ 每个 follow-up 跑 local 变体（0.9 原文 / 0.1 社区）→ `n_depth=3` 层，输出相关性排序的问答树。面向"提问措辞与索引期 persona 不匹配"的多跳问题（[DRIFT](https://microsoft.github.io/graphrag/query/drift_search/)）。
- **Basic Search**：纯向量 top-10 chunk，官方定位为对照基线（[overview](https://microsoft.github.io/graphrag/query/overview/)）。

**成本与限制**：论文量级是 1M tokens 语料 → 1669 chunks → 8564 实体 / 20691 关系，索引耗时 281 分钟（16GB、8 vCPU、gpt-4-turbo 2M TPM）；global search 的 C0 层级比 C3 少用 97%+ token，质量下降不总是显著，**层级选择是主要成本旋钮**（[论文](https://arxiv.org/abs/2404.16130)）。LazyGraphRAG 官方称索引成本等同向量 RAG、为完整 GraphRAG 的 0.1%，即完整方案约为向量 RAG 的 1000 倍量级（[LazyGraphRAG](https://www.microsoft.com/en-us/research/blog/lazygraphrag-setting-a-new-standard-for-quality-and-cost/)）。

工程风险：实体匹配靠精确字符串；社区用固定 seed 可复现，但新增实体可能引发整体重划，下游报告全部失效；`use_lcc=True` 会丢弃非最大连通分量；官方 README 明确项目"largely in maintenance mode"，代码是演示而非官方支持产品。增量 update 按 title 求 delta，仅含删除的更新会因"没有新文档"报错。

### 3.2 LightRAG

**索引**：chunk（默认 1200 token）→ LLM 抽实体与关系；实体以 name 为唯一 key，关系额外生成一组 keywords；每节点/边生成 (key, value) 描述，按 name 去重合并。存储四类：KV（原文、抽取缓存）、Vector（chunk / 实体 / 关系三套）、Graph（NetworkX，可换 Neo4j/Memgraph）、DocStatus。

**查询**（核心是双层关键词）：

1. 1 次 LLM 调用把 query 拆成 **low-level keywords**（具体实体）与 **high-level keywords**（主题）；
2. ll_keywords 只查实体向量库（`_get_node_data`），hl_keywords 只查关系向量库（`_get_edge_data`）；
3. 命中后取 1-hop 邻居及其描述与原文 chunk；
4. 拼成 entities / relations / chunks 三段上下文交给生成模型。

向量库里存的是 chunk 文本、实体（name+描述）、关系（keywords+描述），**不是社区报告**。所以 LightRAG 没有 global search 式的全库综述能力，它的"高层"只是关系关键词。关键词生成为空时，源码对短 query 回退为把原 query 当 ll_keywords，长 query 直接返回失败（[operate.py](https://raw.githubusercontent.com/HKUDS/LightRAG/main/lightrag/operate.py)）。

**成本**：论文在 Legal 数据集测得单次检索 <100 token、1 次 API 调用；对比 GraphRAG 的 610 个 level-2 社区 ×1000 token ≈ 61 万 token。增量更新取节点/边并集、不重建社区；删除文档时用索引期 LLM cache 重建受影响实体（[论文](https://arxiv.org/html/2410.05779v3)）。

### 3.3 HippoRAG

**v1**：OpenIE 抽 `(主语, 谓词, 宾语)` 三元组构成 schemaless 图；名词短语两两比较，cos>0.8 加 synonym 边。**查询**：LLM 做 NER 得 query 实体 → encoder 映射为 query nodes → 以它们为 reset 分布跑 Personalized PageRank（damping 0.5）→ 用 |N|×|P| 出现矩阵把节点概率聚合到 passage 排序。图里只有短语节点，passage 是矩阵而非节点；node specificity（近似 IDF）压低高频枢纽。

**v2** 三处改动：① 每个 passage 也建成节点，用 "contains" 边连到抽出的短语；② query-to-triple 取代 NER——整句 query 向量直接检索 top-k 三元组；③ recognition memory——LLM 过滤 top-5 三元组作种子，种子含短语节点与全部 passage 节点，再跑 PPR，按 passage 分数取 top-5；无三元组通过则退回纯向量检索。新 passage 增量 OpenIE，靠 synonym 边挂到旧图，不重建索引（[HippoRAG](https://arxiv.org/html/2405.14831v3)；[HippoRAG 2](https://arxiv.org/html/2502.14802v2)）。

PPR 是"单步完成多跳"的关键：不枚举路径，让概率质量沿全图边扩散，再用 reset 分布把查询实体钉住。

### 3.4 Fast GraphRAG

**插入**：chunk 按 hash 去重 → 在 domain/entity_types 提示下抽实体与关系 → 实体描述入 hnswlib、图入 igraph；新实体与库内实体相似度 ≥0.9 时加 identity 边做消歧。

**查询**：LLM（或规则）从 query 抽 named/generic 实体 → 向量检索打分（named: top1、阈值 0.7；generic: top20、阈值 0.5，按列取最大）→ `personalized_pagerank(damping=0.85, reset=实体分数)` → 节点分数经 entity→relation 稀疏矩阵投影得关系分数，再经 relation→chunk 矩阵得 chunk 分数 → 在 4000/3000/9000 token 预算内截断。所谓多跳是 PPR 全图扩散，不是路径枚举；每次查询对全图跑一次 PPR（[源码](https://raw.githubusercontent.com/circlemind-ai/fast-graphrag/main/fast_graphrag/_services/_state_manager.py)）。

### 3.5 nano-graphrag 与 LazyGraphRAG 对照

- **nano-graphrag**：保留社区报告。local 模式直接对 query 做 embedding，在实体向量库 top-k 命中后取 1-hop 邻居的 text unit（按关系计数排序）、相关边、以及所属 `level ≤ query.level` 的社区报告，**没有 LLM 关键词抽取**；global 模式对报告做 map-reduce。增量插入在 chunk 层成立，但 README 明说每次插入都会重算社区并重生成全部报告（[repo](https://github.com/gusye1234/nano-graphrag)）。
- **LazyGraphRAG**：不在索引期做 LLM 抽取，把 LLM 调用推迟到查询时，用 NLP 名词短语 + 社区检测构建轻量图，再按需用 LLM 扩展。成本等同向量 RAG，是"先验证收益再付抽取费"的路线（[官方](https://www.microsoft.com/en-us/research/blog/lazygraphrag-setting-a-new-standard-for-quality-and-cost/)）。

### 3.6 横向对比

| 维度 | Microsoft GraphRAG | LightRAG | HippoRAG v1/v2 | Fast GraphRAG | nano-graphrag |
| --- | --- | --- | --- | --- | --- |
| 索引 LLM 成本 | 每 chunk 抽取 + 实体/关系描述 + 每社区报告（最高） | 每 chunk 抽取 + 描述摘要 | 每 passage OpenIE | 每 chunk 抽取 | 每 chunk 抽取 + 每社区报告 |
| 查询锚定 | 实体描述向量 / 社区向量 / HyDE | LLM 双层关键词 | NER 或 query-to-triple | 实体向量 | query 向量直接打实体 |
| 扩展 | 子图 + 社区；global map-reduce | 实体/关系两套向量 + 1-hop | PPR → passage 排序 | PPR → 关系/chunk 投影 | 1-hop + 社区报告 |
| 查询期 LLM | local 1 次；global N+1；DRIFT 多次 | 1 次关键词 + 1 次生成 | 0–1 次 | 0 次 | 0–1 次 |
| 增量 | append-only，社区不复算 | 节点/边并集，删除可重建 | 追加 OpenIE + synonym 边 | chunk hash upsert | chunk 增量，社区全量重算 |
| 外部依赖 | LanceDB 等；默认 parquet | 默认内存+文件；可选 Neo4j/PG/Milvus | 本地 + igraph | igraph + hnswlib | NetworkX + 向量库 |
| 多跳能力 | 中（局部子图）/ global 强 | 中（1-hop + 主题关键词） | 强（PPR） | 中（PPR 扩散） | 弱-中 |
| 典型规模 | 百万 token 级 | 60 万–500 万 token（论文） | 万级 passage | 单书/单域 | 小中型原型 |

规模与多跳两行是综合源码与论文实验的 `[推断]`，不是论文直接结论。

## 4. 按问题类型选型

| 问题类型 | 首选 | 次选 | 不建议 |
| --- | --- | --- | --- |
| 精确定位（术语、错误码、人名） | BM25 / hybrid | 向量 + rerank | 图检索 |
| 语义改写、跨语言 | dense + rerank | HyDE + hybrid | 纯 BM25 |
| 单跳定义/解释 | heading 子树 + Summary | hybrid + 父子展开 | 社区摘要 |
| 需要引用原文 | chunk/节点级 provenance | 子图 + 原文 chunk | 纯社区报告 |
| 多跳关系（A→B→C） | 图 + PPR/路径 | agentic 迭代检索 | 单次 top-k |
| 比较、聚合、计数 | text-to-Cypher/模板查询 | map-reduce | 向量 top-k |
| 全库主题归纳 | 社区摘要（global） | RAPTOR 层次摘要 | local search |
| 多约束复杂问题 | query decomposition + 多次检索 | DRIFT | 单次检索 |

成本-质量上的三个量级 `[推断，基于上述官方数字]`：

1. 向量 RAG：索引 ≈ 1×（仅 embedding），查询 1 次向量检索 + 1 次生成。
2. LightRAG 类：索引 ≈ 每 chunk 1 次抽取（比向量贵 1–2 个数量级），查询 1 次关键词生成 + 1 次回答。
3. 完整 GraphRAG：索引 ≈ 每 chunk 抽取 + 每实体/关系摘要 + 每社区报告（约为向量 RAG 的 1000 倍量级），global 查询 N 次 map + 1 次 reduce。

因此选型顺序应是：**先用基线拿到真实查询集上的 Recall/质量，再判断缺口是"召回不到"还是"关系推不出"**。前者加 hybrid/查询改写/父子展开；后者才建图。

## 5. 评测与失败模式

**检索层**：Recall@k（正确单元是否进候选）、MRR（第一个正确结果名次的倒数均值，适合答案少而唯一）、nDCG@k（分级相关性折扣）。KG 场景最大的坑是先定义"相关单元"——节点、三元组、路径三者不可比，k 的含义也不同。指标定义与计算方式见 [Elasticsearch ranking evaluation](https://www.elastic.co/guide/en/elasticsearch/reference/current/search-rank-eval.html)。

**生成层**：RAGAS `faithfulness` = 回答中能被给定上下文推出的主张数 / 总主张数；要配合 answer relevancy、context precision/recall 一起看，否则"答得少"也能拿高 faithfulness（[RAGAS](https://docs.ragas.io/en/v0.2.12/concepts/metrics/available_metrics/faithfulness/)）。

**多跳数据集**：HotpotQA（113k 条，句级支撑事实，可评可解释性）、MetaQA（电影域 1–3 跳）、WebQSP / CWQ（Freebase 系 KGQA）。

**常见失败**：

1. **抽取错误**：实体边界错、关系方向反、谓词过粗，下游全错；
2. **关系幻觉**：LLM 编造 schema 外的关系，或写 Cypher 时臆造属性名；
3. **实体重复/图碎片化**：同一实体多个节点，路径永远走不通；
4. **社区漂移**：增量更新后社区摘要过期，global 会答出旧结论；
5. **图过大**：hub 节点数千邻居，token 爆炸且中段信息被忽略；
6. **空上下文**：种子链接失败或两实体间无路径，模型转而裸答。

对应的硬性防线：strict schema + 模板查询 + `EXPLAIN` 预检；入库期 identity 约束 + merge 记录；度数截断 + 连通子图；每次抽取 prompt 变更后人工抽检三元组精度。

## 6. 对 org-wiki 的落地方案

### 6.1 现状

单一入口 `org-wiki--search`（`org-wiki.el:444`），被 MCP、gptel、命令层共用。路由由 `org-wiki-search-backend`（`org-wiki.el:119`，`auto|qmd|org-ql-semantic|text`）与 `org-wiki-qmd-enabled` 决定：`auto` = qmd → 语义 → 字面；显式 `qmd` 只回退字面；空 query 走字面；前缀参数绕过外部后端。[码]

| 环节 | 位置 | 行为 |
| --- | --- | --- |
| 候选集 | `org-wiki--candidate-files`（`:210`） | 根目录递归 ∪ org-roam DB 中带 `WIKI_KIND` 的文件 |
| qmd 适配 | `org-wiki-qmd--search`（`org-wiki-qmd.el:731`） | 过量召回 → 逐个复验 → 去重 → `seq-take k` |
| 语义 | `org-wiki--semantic-search`（`org-wiki.el:467`） | `org-ql-semantic-files` 打分，子标题命中上溯到所属节点 |
| 字面 | `org-wiki--text-search`（`:549`） | 在 `org-wiki--node-positions` 上做子串匹配 |
| 重排 | qmd `query` 模式 | 仅 qmd 内部有模型 rerank；Emacs 侧不融合不同后端分数 |
| 结果 | `org-wiki--summarize-entry`（`:341`） | `:id :title :kind :file :summary` |
| 索引粒度 | `org-wiki-qmd--snapshot`（`org-wiki-qmd.el:476`） | 一 wiki 节点一份 `sha256(id).md` |
| 摘要 | `org-wiki--extract-summary`（`:354`） | 只取直属普通 `Summary` 子标题，排除嵌套 wiki |

已有的图信号：[码]

| 信号 | 位置 | 形态 |
| --- | --- | --- |
| 节点 ID | `org-entry-get "ID"`、`org-wiki--goto-id`（`:288`） | 主键，含 file-ID 别名归一 |
| 节点类型 | `WIKI_KIND` + `org-wiki-kinds`（`:107`） | 封闭枚举 |
| 出边 | `org-wiki--id-links-in-node`（`org-wiki-health.el:26`） | `id:` 链接，按最近 wiki 祖先归属 |
| 入边 | `org-wiki--backlinks`（`org-wiki.el:613`） | 走 `org-roam-backlinks-get` |
| 层级 | `org-outline-level`、`org-wiki--owned-body` | 父子结构，当前只用于归属切分 |
| 度数 | health 的 `inbound` / `orphan_node` | 仅诊断 |

关键事实：链接入口只服务 health 与命令层，`org-wiki--search` 完全不用它们。[码]

### 6.2 映射与差距

可作节点：`ID`、`WIKI_KIND`、title、Summary、file。可作边：`id:` 链接（有向）、org-roam backlink（反向）、`SOURCE_IDS` 引用边、标题父子边。

缺失：

1. **实体类型 ≠ 节点类型**：`WIKI_KIND` 描述"这页是什么"，不描述页面提到的系统/论文/人物；同页多实体且无实体级 ID。
2. **关系谓词**：现有边只有"相关"，没有 depends-on / contradicts / part-of。
3. **社区与社区摘要**。
4. **实体消歧**：`org-wiki--resolve-id` 只处理 file-ID 别名。
5. **边权重**：`CONFIDENCE` 是节点属性，未参与排序。

必须区分两种图 `[推断]`：

- **org 链接图**：作者显式写下的超链接图。稀疏、人工维护、语义只有"相关"、节点=wiki 页。精度高，但召回受作者勤勉度限制，发现不了"两页讲同一实体却互不链接"。
- **GraphRAG 实体图**：对正文做信息抽取得到的实体—关系图。密度高、能覆盖未链接文本，但需要抽取模型、需要消歧、会引入幻觉边。

二者不可互替：前者高精度低召回，后者高召回低精度；社区摘要只能建在后者之上。

### 6.3 三个渐进方案

**A. 链接图扩展（最小改动）**

- 数据流：现有搜索取 top-N → 每个命中取 `id:` 出边 + backlink 1-hop 邻居 → 邻居取摘要 → 二次打分（原始分 × 边类型权重 × 度数衰减）→ `seq-take k`。
- 改动：新增 `org-wiki-graph.el`；在 `org-wiki--search` 的 `seq-take` 前插扩展钩子；把 `org-wiki-health.el:26` 的链接抽取上提到核心。qmd 适配器不动。
- 成本：索引零成本（复用 org-roam DB）；查询多一次 backlink 查询 + N×邻居解析，已有 tick 缓存。
- 收益：缓解"查询词只在邻居页出现"的漏召回；孤儿节点无收益。
- 风险：Index/relationship 类枢纽页导致上下文爆炸；需硬上限 + 分数惩罚。
- 验证：bench fixture 加带 `id:` 链接的成对节点，断言邻居可召回且原 top-1 不被挤出；用已有 5% 门槛守 `search`。

**B. 轻量实体图（sidecar）**

- 数据流：sync 时复用 `org-wiki-qmd--markdown` 产出的正文 → 抽取实体/关系 → 写 `entities.json`（`id → [{entity,type,span}]` 与 `(src,pred,dst)`）→ 查询时先用现有后端拿命中，并对 query 做实体锚定 → 取 1–2 hop 邻居节点，与命中并集后重排。
- 改动：`org-wiki-graph-extract-node`；在 `org-wiki-qmd--snapshot` 增加 sidecar 产出；manifest 加 `:graph-hash/:graph-generation`，`org-wiki-qmd--ready` 同步校验；`org-wiki--search` 加锚定分支。
- 成本：索引每节点一次抽取（比 embedding 贵一个量级），必须接入既有维护锁与代次提交。
- 收益：召回"正文提到但未链接"的节点；实体成为跨页稳定锚点。
- 风险：抽取幻觉；同名不同指会污染全图；sidecar 与正文的一致性是新失效面。
- 验证：标注 20–30 条"实体只在正文出现"的查询，比较 Recall@10；正文漂移时断言命中被丢弃。

**C. 完整 GraphRAG**

- 数据流：B 的实体图 → Leiden 社区检测 → 每社区 LLM 报告 → `communities.json` + `reports/`；查询分 local（实体锚定 + k-hop 子图 + 正文）与 global（报告 map-reduce）。
- 改动：新增 `org-wiki-graph-community` / `-report`；`org-wiki-search-backend` 增 `graph` 值；MCP 与 gptel 增加 `wiki_global_search`。
- 成本：抽取 + 多轮摘要，最贵；社区是全局量，难以节点级增量。
- 收益：唯一能回答"整个 wiki 有哪些主题簇"的路径。
- 风险：与仓库"只读定位、写侧留待后续"的设计哲学冲突；社区报告是派生知识断言，绕过"引用可回溯到 Org 节点"的纪律；小规模个人 wiki 性价比存疑。
- 验证：先积累只能由 C 回答的全局问题集；短期只做离线实验，不进 `make check`。

### 6.4 推荐路径与最小实验

推荐 **A → B**，C 保留为离线实验：

1. **A（1–2 天）**：新建 `org-wiki-graph.el`，`org-wiki--search` 加默认关闭的扩展钩子。先 `make bench` 建基线，再 `make bench-check` 守 `search`。
2. **B**：先只抽实体名（不上关系谓词），用离线脚本产 `entities.json`，在 bench fixture 上做 10 条"隐式相关"查询的 Recall@10 对照；有收益再接入 `org-wiki-qmd--snapshot` 的代次机制。
3. **C**：global 需求被真实查询集证实后，再评估。

建议配置项（命名待实现时定）：

```elisp
org-wiki-graph-expand         ; nil | links | entities，默认 nil
org-wiki-graph-max-neighbors  ; 每命中扩展上限，默认 8
org-wiki-graph-edge-weights   ; alist: id-link / backlink / source / parent
org-wiki-graph-decay          ; 邻居分数衰减因子
```

```text
M-x org-wiki-graph-status   ; 只读：图规模、孤儿数、平均度数
M-x org-wiki-graph-sync     ; 仅 B 需要，走既有维护锁与代次提交
```

复用资产：`scripts/bench.el`、`scripts/fuzz.el`、`scripts/qmd-integration.el`、`bench/current.tsv` 与 `scripts/bench-check.sh` 的 5% 门槛。

### 6.5 不应照搬的部分

- **不要先建实体图**：若真实查询集里多数是单跳定义/查找，hybrid + rerank + Summary 展开已接近上限；先量出多跳/全局问题的占比。
- **不要用 LLM 生成查询关键词作为必需路径**（LightRAG 式）：wiki 的标题、别名、双链本身就是高质量关键词；直接 name/alias 匹配更稳、更便宜，也消掉"关键词生成失败"故障。
- **不要做每插入一次就重算社区报告**（nano-graphrag 式）：个人 wiki 持续编辑，这是主要成本来源；若做 C，需先设计增量失效。
- **不要用 BM25 兜底中文而不分词**：中文语料上不分词的字面匹配几乎不生效，这是移植英文工具最常见的坑。
- **不要引入 text-to-Cypher 作为主链路**：个人 wiki 的 schema 不稳定；模板查询或图遍历更合适。

## 7. 参考来源

### 7.1 Microsoft GraphRAG

- Indexing Dataflow — https://microsoft.github.io/graphrag/index/default_dataflow/
- Indexing Methods（图抽取约占 75% 成本）— https://microsoft.github.io/graphrag/index/methods/
- Global Search — https://microsoft.github.io/graphrag/query/global_search/
- Local Search — https://microsoft.github.io/graphrag/query/local_search/
- DRIFT Search — https://microsoft.github.io/graphrag/query/drift_search/
- Query Overview（Basic Search）— https://microsoft.github.io/graphrag/query/overview/
- 论文 From Local to Global — https://arxiv.org/abs/2404.16130
- 默认配置 — https://github.com/microsoft/graphrag/blob/main/packages/graphrag/graphrag/config/defaults.py
- 社区上下文裁剪 — https://github.com/microsoft/graphrag/blob/main/packages/graphrag/graphrag/query/context_builder/community_context.py
- Local 预算切分 — https://github.com/microsoft/graphrag/blob/main/packages/graphrag/graphrag/query/structured_search/local_search/mixed_context.py
- 增量更新 — https://github.com/microsoft/graphrag/blob/main/packages/graphrag/graphrag/index/update/incremental_index.py
- 动态社区选择 — https://www.microsoft.com/en-us/research/blog/graphrag-improving-global-search-via-dynamic-community-selection/
- DRIFT 发布博客 — https://www.microsoft.com/en-us/research/blog/introducing-drift-search-combining-global-and-local-search-methods-to-improve-quality-and-efficiency/
- LazyGraphRAG — https://www.microsoft.com/en-us/research/blog/lazygraphrag-setting-a-new-standard-for-quality-and-cost/
- README（维护模式）— https://github.com/microsoft/graphrag/blob/main/README.md

### 7.2 轻量图 RAG

- LightRAG 论文 — https://arxiv.org/html/2410.05779v3
- LightRAG 仓库 — https://github.com/HKUDS/LightRAG
- LightRAG `operate.py` — https://raw.githubusercontent.com/HKUDS/LightRAG/main/lightrag/operate.py
- HippoRAG 论文 — https://arxiv.org/html/2405.14831v3
- HippoRAG 2 论文 — https://arxiv.org/html/2502.14802v2
- HippoRAG 仓库 — https://github.com/OSU-NLP-Group/HippoRAG
- Fast GraphRAG 仓库 — https://github.com/circlemind-ai/fast-graphrag
- Fast GraphRAG `_state_manager.py` — https://raw.githubusercontent.com/circlemind-ai/fast-graphrag/main/fast_graphrag/_services/_state_manager.py
- nano-graphrag — https://github.com/gusye1234/nano-graphrag

### 7.3 基线检索

- BEIR — https://arxiv.org/abs/2104.08663
- RRF（SIGIR'09）— https://plg.uwaterloo.ca/~gvcormac/cormacksigir09-rrf.pdf
- Elasticsearch RRF — https://www.elastic.co/docs/reference/elasticsearch/rest-apis/reciprocal-rank-fusion
- SPLADE-v3 — https://arxiv.org/abs/2403.06789
- ColBERTv2 — https://arxiv.org/abs/2112.01488
- Anthropic Contextual Retrieval — https://www.anthropic.com/news/contextual-retrieval
- HyDE — https://arxiv.org/abs/2212.10496
- Step-Back — https://arxiv.org/abs/2310.06117
- RAPTOR — https://arxiv.org/abs/2401.18059
- Dense X Retrieval — https://arxiv.org/abs/2312.06648
- Self-RAG — https://arxiv.org/abs/2310.11511
- CRAG — https://arxiv.org/abs/2401.15884
- Adaptive-RAG — https://arxiv.org/abs/2403.14403
- RankGPT — https://arxiv.org/abs/2304.09542
- ReAct — https://arxiv.org/abs/2210.03629
- LlamaIndex Sentence Window — https://docs.llamaindex.ai/en/v0.10.17/examples/node_postprocessor/MetadataReplacementDemo.html

### 7.4 KG 检索范式与工程栈

- G-Retriever（PCST 子图）— https://arxiv.org/abs/2402.07630
- RoG（planning–retrieval–reasoning）— https://arxiv.org/abs/2310.01061
- Think-on-Graph — https://arxiv.org/abs/2307.07697
- RotatE — https://arxiv.org/abs/1902.10197
- Kùzu 文档 — https://kuzudb.github.io/docs/get-started/
- LlamaIndex Property Graph Index — https://developers.llamaindex.ai/python/framework/module_guides/indexing/lpg_index_guide/
- Neo4j GraphRAG — https://github.com/neo4j/neo4j-graphrag-python
- LangChain GraphCypherQAChain — https://reference.langchain.com/python/langchain-neo4j/chains/graph_qa/cypher/GraphCypherQAChain
- Graphiti（双时态、invalidate）— https://github.com/getzep/graphiti
- pgvector — https://github.com/pgvector/pgvector

### 7.5 评测

- 检索评估指标（Precision/Recall/MRR/nDCG）— https://www.elastic.co/guide/en/elasticsearch/reference/current/search-rank-eval.html
- RAGAS Faithfulness — https://docs.ragas.io/en/v0.2.12/concepts/metrics/available_metrics/faithfulness/
- HotpotQA — https://arxiv.org/abs/1809.09600
- MetaQA — https://arxiv.org/abs/1709.04071
- WebQSP — https://aclanthology.org/P16-2033/
- ComplexWebQuestions（CWQ）— https://arxiv.org/abs/1803.06636

### 7.6 本仓库

- `README.md`
- `docs/qmd-search-plan.md`
- `docs/qmd-cli-contract.md`
- `org-wiki.el`
- `org-wiki-qmd.el`
- `org-wiki-health.el`
- `scripts/bench.el`、`scripts/bench-check.sh`

## 8. 证据边界

- 成本量级（1000 倍与 0.1%）互为反推，不是同语料同模型的端到端实测。
- LightRAG 的 <100 token 与 61 万 token 对比来自论文自报的 Legal 数据集，不可直接外推到中文 wiki。
- 多跳能力、典型规模两行是对源码与论文实验规模的综合判断，论文未直接给出。
- org-wiki 的度数分布、孤儿比例、实体抽取成本均未实测；第 6 节的实验顺序应在真实查询集上重排优先级。
- 行号基于当前工作区，代码变动后需重新核对。
