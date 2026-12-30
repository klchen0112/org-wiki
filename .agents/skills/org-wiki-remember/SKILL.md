---
name: org-wiki-remember
description: 用户敲定长期项目决策、明确持续适用的项目偏好、工作中验证了可复用经验，或用户要求保存或修订长期记忆时使用。
---

# 记录 Org 记忆

使用绑定目标工作区的记忆 MCP 服务。项目由服务绑定决定。服务不可用时，向用户说明连接问题。

## 判断与检索

对已确定的项目结论，在当轮答复前主动写入项目范围。跳过尚待确认的建议和一次性进度。用户明确要求保存时，以其指定的结论和范围为准。

先用 `org_memory_search(query)` 按主题查找，核对候选记录的 `scope`，摘要不足时用 `org_memory_read(id)` 确认。同一范围已有相同结论时，返回原链接；结论明确修订时，按下节修订流程更新原记录。只有新结论才创建。用户指定 ID 修订时直接读回。

## 新建

每条新结论调用 `org_memory_remember`。用 `title` 标识主题，`summary` 写一句结论，`body` 保留用户给出的细节、条件或原话。按内容填写 `category`，事实用 `fact`，决定用 `decision`，经验用 `lesson`，偏好用 `preference`。

默认使用 `project`。用户明确要求保存个人或跨项目记忆时，使用 `personal`。例如：

- “记住这个决定，本项目的离线索引用 SQLite。” → `scope=project`，`category=decision`。
- “记住，我在所有项目里都偏好中文回复。” → `scope=personal`，`category=preference`。

## 修订

用户给了 Org ID 或 `id:` 链接时，取出 ID，直接调用 `org_memory_read(id)`。只有描述时，先用 `org_memory_search(query)` 查找，再读回匹配的记录。若仍有多个可能的目标，列出候选的标题和范围供用户选择。未找到时，向用户索取 ID 或其他线索。

在读回的记录上应用用户指定的修改。调用 `org_memory_update` 时传入 `id`、以当前 `revision` 填写的 `expected_revision`，以及修订后的完整 `title`、`summary`、`body`、`category`。可选的 `kind` 和 `script_path` 省略即可沿用原值。遇到版本冲突时重读记录，再将修改合入最新内容；若两处修改的意图冲突，请用户决定。

## 重试与回执

每次独立写入都生成新的 `request_key`，在首次调用时传入。若超时后结果未知，在同一服务上用原键和完全相同的参数重试一次。若结果仍未知，告知用户写入状态待核实。

成功后，按工具返回的 `scope` 说明已保存或已更新到项目或个人记忆，用返回的 `id` 和 `title` 给出 Org 链接 `[[id:ID][标题]]`。
