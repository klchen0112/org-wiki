# org-wiki: an Org-native LLM Wiki

`org-wiki` is an Emacs Lisp implementation of the read side of an
Org-native LLM Wiki: a curated, interlinked knowledge layer inside an
existing Org-roam corpus that LLMs can search, read, and cite through
structured tools.

The larger LLM Wiki idea is simple: do not make the model rediscover
the same structure from raw documents on every query. Ingest sources
once, synthesize them into stable wiki nodes, connect those nodes with
links and metadata, and answer later questions from the accumulated
wiki. The wiki becomes a durable memory of prior synthesis rather than
another transient retrieval result.

The optional agent memory module lets Pi and DeepSeek Harness remember, recall, correct, and forget project decisions and personal preferences in the same Org corpus. Memory writes link mentions of existing Org-roam nodes by ID, including matches on node aliases. See the [setup guide and linking rules](docs/agent-memory.md#写入时关联-org-roam-节点).

The general wiki interface provides read-only search, reads, metadata, and backlinks for three callers:

- MCP clients, through `mcp-server-lib`
- Emacs users, through minibuffer commands
- ACP conversations, through `agent-shell` (`org-wiki-ask` and
  `org-wiki-chat`)

The full architecture, including planned ingest and mutation workflows,
lives in [`../docs/org-llm-wiki.md`](../docs/org-llm-wiki.md). This
package is the implementation-backed core that validates the read model
and is already useful against a real Org-roam corpus.

## The Concept

A conventional RAG system searches raw source material at query time and
asks the model to synthesize an answer on the spot. That works, but the
synthesis is ephemeral. The next question pays the same cost again, and
the system has no durable place to record concepts, disagreements,
cross-source links, or open questions.

An LLM Wiki moves synthesis into the knowledge base itself:

1. Sources are read and integrated into wiki nodes.
2. Nodes are organized by kind, linked by stable IDs, and cited back to
   sources.
3. Query-time answers are composed from wiki nodes, not from raw source
   documents.
4. Coverage gaps become explicit: if the wiki does not know enough, the
   answer should say what is missing and suggest a source to ingest.

In Org-wiki, the storage layer is plain Org. A wiki node is an Org
file or heading with an `:ID:` and a `:WIKI_KIND:` property. Org-roam supplies
stable IDs, backlinks, and graph structure. The optional
`org-ql-semantic` backend ranks heading matches through org-ql. LLM access is mediated through tools rather than arbitrary file
edits.

## Current Scope

The general wiki API implements reads. The dedicated agent memory API can
create, update and forget managed memory records. General source ingest,
arbitrary node creation and mutation, lint
repair, transaction logging, raw artifact registration, source embedding pipelines,
and recovery are outside the general wiki API.

What is implemented here:

- wiki-node identity and discovery
- semantic-first search with literal fallback
- optional, default-off qmd search with node caches and explicit index maintenance
- node body reads by ID
- metadata reads with tool-maintained hash properties stripped
- backlink reads through org-roam
- deterministic structural health diagnostics
- MCP tool registration
- interactive Emacs commands
- ACP one-shot ask command and persistent chat command with local MCP servers
- tests, fuzzing, coverage gates, benchmarks, formatting, linting, and
  Nix/CI integration

The general wiki tools read the curated corpus. Agent memory writes are limited to plugin-managed files under `agent-memory/`.

## Data Model

Wiki identity is property-based. A `:WIKI_KIND:` property marks a file or
heading as a wiki node, regardless of its path. For a heading node, put
the drawer directly below the heading.

```org
* Content-Addressed Storage
:PROPERTIES:
:ID:            4f1c3b8e-9ad2-4b7e-9d04-1a5e6f7c8b91
:WIKI_KIND:     Concept
:CONFIDENCE:    high
:END:

** Summary
Content-addressed storage names data by the hash of its content.
```

`org-wiki-root` defaults to `~/org/wiki/`. That directory is the
canonical home for new wiki files, but it is not the read identity
predicate. Reads can find any Org-roam node whose properties mark it as
part of the wiki. Path boundaries matter later for writes: a future
mutation tool can refuse to edit a drifted node outside `org-wiki-root`
while read tools continue to see it.

Supported `:WIKI_KIND:` values are:

- `Concept`
- `Entity`
- `Topic`
- `relationship` for comparisons, questions linking related nodes, and indexes
- `Source-Record`
- `Frozen`
- `道` for a general regularity distilled from experience
- `法` for a design criterion
- `术` for a concrete implementation
- `Memory` for a raw observation

Search, metadata, and qmd export report the old `Comparison`, `Question`,
and `Index` kinds as `relationship`.

For a file node, put the drawer at the start of the file. Use `#+title`
for its display title and a top-level `* Summary` for its summary.
The filename without its extension supplies the title when the file has
no title keyword. A file can also have a body without any headings.

```org
:PROPERTIES:
:ID:        d87ae4a1-cd2d-4667-9e59-b4fd22408b9e
:WIKI_KIND: Topic
:END:
#+title: Storage systems

* Summary
Notes on how storage systems organize data.
```

A file node and wiki headings within it each have their own canonical
ID. In older two-ID files, the file drawer carries only an ID and the
heading carries `:WIKI_KIND:`. That file ID still resolves to the first
wiki heading.

## Implementation

The package is split into eight modules.

| File | Role |
| --- | --- |
| `org-wiki.el` | Data core: node predicates, candidate discovery, search, reads, metadata, backlinks, ID normalization, and structured errors. |
| `org-wiki-memory.el` | Scoped durable memory and the dedicated agent MCP endpoint. |
| `org-wiki-health.el` | Deterministic, read-only structural health diagnostics. |
| `org-wiki-index.el` | Deterministic Luhmann-inspired index (entry points, hub ranking, keyword/alias register, 1-hop local overview, and optional `wiki-index.org`). |
| `org-wiki-mcp.el` | Read-only MCP tool registration around the data core. |
| `org-wiki-commands.el` | Interactive Emacs commands with optional consult previews and embark actions. |
| `org-wiki-acp.el` | ACP-backed `org-wiki-ask` (automatic retrieval) and `org-wiki-chat` (attached local MCP servers) via `agent-shell`. |
| `org-wiki-qmd.el` | Optional qmd CLI adapter, node caches, index maintenance, and recovery. |
| `org-wiki-digest.el` | Scheduled overview of saved notes, with source links and supporting excerpts. |

### Search

`org-wiki--search` returns node summaries with `:id`, `:title`,
`:kind`, `:file`, and `:summary`.

When `org-ql-semantic` is available, search is semantic-first and ranks
matches by score. If the semantic backend is absent, misconfigured,
errors, or returns no results, Org-wiki falls back to literal text
search over headings and body text. This keeps the tools useful when an
embedding service is down and keeps literal hits from disappearing
behind a failed semantic path.

Set `org-wiki-search-backend` to `auto` (the default), `qmd`,
`org-ql-semantic`, or `text`. In `auto`, enabling qmd adds it before the
existing semantic/literal chain. Explicit `qmd` falls back directly to
literal search. Empty queries use literal discovery.

Candidate discovery unions files under `org-wiki-root` with org-roam DB
entries whose properties include `WIKI_KIND`, so property-based identity
is honored across the corpus.

### Optional qmd search

qmd is an optional external program. Search is disabled by default and
ordinary installation and tests do not need it. The adapter supports the
verified qmd **2.8.3** and **2.9.0** CLI versions. Install either version.
For an npm installation, include Node.js on the Emacs process's `PATH` so
that qmd can start. Load the integration and choose a dedicated collection:

```elisp
(require 'org-wiki-qmd)
(setq org-wiki-qmd-collection "wiki")
```

The default sync scope requires a working org-roam database as well as
`org-wiki-root`. If you only want files under the root, explicitly set
`org-wiki-qmd-discovery-scope` to `root-only` before syncing.

1. Save your Org buffers, then run `M-x org-wiki-qmd-setup`.
2. Run `M-x org-wiki-qmd-sync` to index saved wiki nodes.
3. Enable search with the following configuration:

```elisp
(setq org-wiki-search-backend 'auto
      org-wiki-qmd-enabled t)
```

Run `M-x org-wiki-qmd-status` to check readiness, then use the existing
Emacs command, MCP tool, or ACP `org-wiki-ask`. Keyword mode (`search`) needs no
models. Results point to original Org nodes and return canonical IDs.
Summary extraction respects each node's heading level and excludes
nested wiki nodes.

To disable qmd search immediately for subsequent queries, use:

```elisp
(setq org-wiki-qmd-enabled nil)
```

Disabled searches never start qmd, including when the selected backend is
`qmd`. Existing caches remain available for later use. Explicit setup,
sync, and embed commands still work while search is disabled; they do
not enable search themselves. A prefix argument to `org-wiki-search`
always bypasses external backends.

Indexes are derived data in a cache isolated by knowledge-base identity.
Sync never changes Org source files and rejects unsaved candidate buffers.
Discovery failures preserve existing caches. Interrupted updates remain
unready across restarts; run sync again to recover. Maintenance is locked
across Emacs instances. If a lock belongs to another host or its owner
cannot be verified, inspect the reported lock directory before removing
it; do not remove a lock while its owner or qmd children are running.
If the launcher exits while its children are still running, maintenance
keeps the lock. Retry after those children finish; the lock can then be
reclaimed without restarting Emacs.

Sync is manual by default: stale hits are filtered, but new or externally edited
content may not be recalled until you sync again. Run sync after adding,
moving, deleting, or changing wiki nodes. To sync automatically in the
background after saves, memory mutations, and periodic checks (and
optionally run `embed` in vector modes when local models are configured),
enable `org-wiki-qmd-autosync-mode`:

```elisp
(org-wiki-qmd-autosync-mode 1)
```

With `org-wiki-search-backend` set to `auto`, searches automatically use
`qmd` whenever the background index is ready and fall back to internal
Emacs search while syncing or when unconfigured. Node-level diagnostics
report missing and duplicate IDs rather than editing them.

For `vsearch`, set `org-wiki-qmd-models` to a plist containing `:embed`
and `:generate`, both absolute paths to predownloaded local GGUF models.
qmd uses the generation model to expand vector queries. For hybrid
`query`, also provide a `:rerank` local path. Then run
`M-x org-wiki-qmd-embed` and set `org-wiki-qmd-search-mode` to the desired
mode. Searches never download models; missing or changed model files
cause fallback. Embedding maintenance itself only requires `:embed`.
Replacing a configured model, even at the same path, makes the next
embed rebuild vectors. Interrupted embedding also requires a rebuild.
Sync conservatively invalidates vector readiness, so run embed again
after syncing; unchanged models allow incremental embedding.
The search timeout defaults to 10 seconds;
CPU-only hybrid queries may need a higher
`org-wiki-qmd-search-timeout`.

The CLI contract and real output fixture are recorded in
[`docs/qmd-cli-contract.md`](docs/qmd-cli-contract.md).

### Reads

`org-wiki-read-node` returns the entire Org file for a file node and the full
subtree for a heading node, including any nested wiki headings.
`org-wiki-node-metadata` returns a plist of property values and removes
hash-maintenance properties such as `HASH_*`.
`org-wiki--backlinks` returns backlink plists with source ID, title, and
file, using org-roam when available.

Errors use the `org-wiki-error` condition with stable payloads such as
`:unknown_id`, `:id_not_in_file`, and `:not_a_wiki_node`. The MCP layer
converts these into JSON-shaped tool results.

### Health

`org-wiki--health` performs deterministic, read-only checks over every wiki
node: missing or duplicate IDs, invalid kinds, missing summaries, broken or
non-canonical wiki ID links, source provenance, `SOURCE_IDS` citation parity,
and type-aware orphan/source connectivity. It makes no LLM calls. Results
include stable issue codes and are exposed through Emacs and MCP.

### MCP Tools

`org-wiki-mcp-enable` registers six read-only tools:

| Tool | Arguments | Result |
| --- | --- | --- |
| `wiki_search` | `query`, `k` | Matching node summaries. |
| `wiki_index` | `mode`, `kind`, `focus_id`, `compact`, `include_memory`, `limit`, `offset` | Deterministic Luhmann-inspired entry index, keyword/alias register, disconnected islands, or 1-hop local overview. |
| `wiki_read_node` | `id` | Full Org body plus canonical ID. |
| `wiki_node_metadata` | `id` | Property drawer as JSON, hash properties omitted. |
| `wiki_backlinks` | `id` | Nodes that link to the target node. |
| `wiki_health` | none | Deterministic structural health report. |

The default MCP `server-id` is `"default"` and can be customized with
`org-wiki-mcp-server-id`. Tool names are prefixed with `wiki_` to avoid
generic names on a shared endpoint. Registration is guarded so
double-enable fails clearly instead of silently keeping stale handlers.

The MCP wrapper preserves structured tool errors. This matters because
`mcp-server-lib-tool-error` is a subtype of `error`; a generic
`condition-case` clause placed first would accidentally catch and
rewrite it.

### Emacs Commands

`org-wiki-commands.el` adds user-facing commands for the same read-only
operations:

| Command | Behavior |
| --- | --- |
| `org-wiki-search` | Search wiki nodes and visit a selected result. With a prefix argument, force literal search. |
| `org-wiki-find` | Pick a wiki node by title and visit it. |
| `org-wiki-backlinks` | Show nodes linking to the node at point or a chosen node. |
| `org-wiki-show-metadata` | Display node metadata in a transient buffer. |
| `org-wiki-index` | Display the deterministic Luhmann-inspired wiki index in `*org-wiki-index*`. |
| `org-wiki-health` | Display deterministic structural health diagnostics. |

The commands work with plain `completing-read`. If `consult` is loaded,
candidates get live previews. If `embark` is loaded, wiki candidates and
`id:` links at point get actions for visiting, copying/inserting links,
showing backlinks, and showing metadata.

The package provides an unbound prefix keymap:

```elisp
(keymap-set global-map "C-c w" 'org-wiki-command-map)
```

This gives `C-c w s`, `C-c w f`, `C-c w b`, `C-c w m`, `C-c w i`, and `C-c w h` for
search, find, backlinks, metadata, index, and health.

To persist a zero-pollution `wiki-index.org` under `org-wiki-root` (omitting
`:WIKI_KIND:` and `:ID:` so search, health checks, Org-roam backlinks, and
digest graphs ignore it), run `M-x org-wiki-index-refresh` or enable
`org-wiki-index-autosync-mode`.  See [docs/wiki-index-design.md](docs/wiki-index-design.md).

### ACP Integration

`org-wiki-acp.el` uses `agent-shell` to replace the retired gptel
integration.

User-facing entry points:

- `M-x org-wiki-ask` automatically searches the wiki (using `qmd` when
  ready, otherwise internal fallback), falls back to Stage 1 routing
  against the compact entry index on zero search hits (when
  `org-wiki-acp-index-routing` is enabled), reads matched node bodies
  and backlinks within `org-wiki-acp-context-budget`, and streams an
  Org-formatted answer from a restricted temporary ACP session into
  `*org-wiki-ask*`.
- `M-x org-wiki-chat` opens a persistent `agent-shell` ACP session with
  the local `org-wiki` (and detected `org-wiki-memory`) MCP server
  attached via `emacs-mcp-stdio.sh`.

Configure `org-wiki-acp-agent-config-function` or leave it nil to use
`agent-shell-preferred-agent-config`.

The prompt enforces the query discipline: rely only on wiki nodes, cite
claims with Org `[[id:...][title]]` links, and report coverage gaps
instead of answering from general knowledge.

## Installation

The package is developed inside the dot-emacs tree, but it can be loaded
directly from this directory:

```elisp
(use-package org-wiki
  :load-path "~/src/dot-emacs/lisp/org-wiki"
  :commands (org-wiki-read-node
             org-wiki-node-metadata
             org-wiki-canonical-id))

(use-package org-wiki-commands
  :load-path "~/src/dot-emacs/lisp/org-wiki"
  :after org-wiki
  :commands (org-wiki-search
             org-wiki-find
             org-wiki-backlinks
             org-wiki-show-metadata
             org-wiki-health)
  :config
  (keymap-set global-map "C-c w" 'org-wiki-command-map))
```

To expose the read tools to MCP clients:

```elisp
(use-package org-wiki-mcp
  :load-path "~/src/dot-emacs/lisp/org-wiki"
  :after (org-wiki mcp-server-lib)
  :config
  (org-wiki-mcp-enable))
```

To use the ACP integration:

```elisp
(use-package org-wiki-acp
  :load-path "~/src/dot-emacs/lisp/org-wiki"
  :after (org-wiki agent-shell)
  :commands (org-wiki-ask org-wiki-chat))
```

Create `~/org/wiki/`, add Org nodes with `:ID:` and `:WIKI_KIND:`, and
ensure org-roam has indexed them. The read tools will then operate over
the wiki subset of the corpus.

### Maintain a wiki overview

With a local Org-roam database and an authenticated ACP agent, run
`M-x org-wiki-digest-refresh` for one refresh. Open
`wiki-digest.org` under `org-wiki-root` to read the topic overview and
its supporting excerpts. Each conclusion links to the saved notes it cites.
Enabling refresh sends selected saved text, including related ordinary
Org-roam notes, to the selected agent. The package installs the Emacs
dependency `agent-shell`; install and authenticate the corresponding
agent executable separately. The overview uses a dedicated background
session in a temporary directory. Each refresh releases this session.

Refresh links a verified mention in the original wiki note to its entity.
For example, `Use ACP` becomes `Use [[id:ENTITY-ID][ACP]]`. Open the
link to visit the entity, then use Org-roam backlinks to see which notes
mention it. New entities have stable IDs under **实体** in the overview.
Existing Entity pages can serve as targets. Refresh edits saved prose
inside `org-wiki-root` and skips modified buffers, existing links and
code. Ordinary notes outside the wiki root can still supply evidence.
The next refresh migrates an older overview to this link direction.

To refresh on startup, after local saves, and every 24 hours while Emacs runs:

```elisp
(require 'org-wiki-digest)
(setq org-wiki-digest-agent-config-function #'agent-shell-pi-make-agent-config
      org-wiki-digest-interval (* 24 3600)
      org-wiki-digest-related-limit 5)
(org-wiki-digest-mode 1)
```

For Codex, set the config function to `agent-shell-openai-make-codex-config`.
Leaving it nil uses the agent selected for automatic startup by
`agent-shell-preferred-agent-config`. A turn that requests permission,
ends early, or exceeds `org-wiki-digest-agent-timeout` (180 seconds by
default) leaves the last published overview available.

The next scan also detects external edits and deletions. Unchanged sources
reuse cached conclusions. Keep handwritten notes outside the marked region.
If a refresh fails, inspect `org-wiki-digest-last-error` or `*Messages*`.
The adjacent `.wiki-digest-cache` stores derived evidence and can be
rebuilt from the saved notes. [Design and examples](docs/wiki-digest-design.md)

## What This Proves

The test suite is not just regression coverage; it records empirical
answers to design questions from the architecture document:

- `(property "WIKI_KIND")` is a sound org-ql identity predicate.
- Read identity can be property-only while future write permission can
  remain path-bounded.
- Semantic search can degrade cleanly to literal search.
- Hits on child headings can surface the enclosing wiki node.
- File-level IDs can be accepted as aliases while canonical heading IDs
  remain the citation target.
- `mcp-server-lib` parses `MCP Parameters:` docstrings into schemas for
  positional handlers.
- Structured MCP tool errors must be caught before generic `error`
  clauses.

## Not Yet Implemented

The following are intentionally outside this repository's current
surface:

- source ingest and raw artifact management
- general creation, patching, merging, or deletion of curated wiki nodes
- semantic lint and lint-repair tools
- write-ahead logging, crash recovery, file locks, and transaction
  replay
- hash refresh and tamper-evidence on mutation
- source embedding queues and automatic synchronization
- privacy/read filtering beyond the `:WIKI_KIND:` read predicate
- publication workflows

Those features require a mutation discipline. The current package keeps
the useful, safe read path small and well tested before that complexity
is added.

## Development

The Nix dev shell provides Emacs and the package dependencies:

```sh
nix develop
make check
```

Common targets:

| Target | Purpose |
| --- | --- |
| `make build` | Byte-compile package and tests with warnings as errors. |
| `make test` | Run the ERT suite. |
| `make test-qmd-integration` | Check the installed qmd CLI in isolated temporary indexes, without models. |
| `make test-qmd-semantic` | Also check real vector and hybrid search using predownloaded models. |
| `make lint` | Run checkdoc, package-lint, relint, and check-declare. |
| `make format` | Format Elisp, shell scripts, and Nix files. |
| `make format-check` | Verify formatting without modifying files. |
| `make coverage-check` | Run coverage and compare against the baseline. |
| `make bench-check` | Run benchmarks and compare against the baseline. |
| `make fuzz` | Run the seeded random-input harness. |
| `make check` | Run the aggregate local gate. |

Pre-commit hooks run the same gates in parallel through lefthook:

```sh
nix develop --command lefthook install
```

GitHub Actions runs `nix flake check`, `nix build`, and report
generation for coverage and benchmarks.

The optional semantic check reads absolute model paths from
`ORG_WIKI_QMD_EMBED_MODEL`, `ORG_WIKI_QMD_GENERATE_MODEL`, and
`ORG_WIKI_QMD_RERANK_MODEL`. Neither real qmd target runs as part of
`make check`; the regular suite uses a controlled CLI adapter and small
local process fixtures.

## License

BSD 3-clause; see [LICENSE.md](LICENSE.md).
