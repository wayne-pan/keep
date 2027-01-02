
---

# Architecture Language

Use these terms exactly. Don't substitute "component," "service," "API," or "boundary."

## Terms

**Module** — Anything with interface + implementation. Scale-agnostic: function, class, package, or tier-slice. _Avoid_: unit, component, service.

**Interface** — Everything a caller must know: type signature, invariants, ordering, error modes, config, performance. _Avoid_: API, signature (too narrow).

**Implementation** — Body of code inside a module. Distinct from Adapter: a thing can be a small adapter + large implementation (Postgres repo) or vice versa (in-memory fake).

**Depth** — Leverage at the interface: behaviour per unit of surface area. Deep = much behind small interface. Shallow = interface nearly as complex as implementation.

**Seam** — Place to alter behaviour without editing that place. Where interface lives. _Avoid_: boundary (overloaded with DDD).

**Adapter** — Concrete thing satisfying an interface at a seam. Describes role, not substance.

**Leverage** — What callers get from depth. One implementation pays across N call sites + M tests.

**Locality** — What maintainers get from depth. Change concentrates in one place; fix once, fixed everywhere.

## Principles

- Depth is a property of the interface, not implementation. Deep modules can have internal seams.
- Deletion test: delete the module. If complexity vanishes, it was a pass-through. If it reappears across N callers, it earned its keep.
- Interface is the test surface. If you test past it, the module shape is wrong.
- One adapter = hypothetical seam. Two adapters = real one. Don't seam unless something varies.

## Dependency Categories

| Category | Example | Testing |
|----------|---------|---------|
| In-process | Pure computation | Merge modules, no adapter |
| Local-substitutable | SQLite for Postgres | Test with stand-in, internal seam |
| Remote but owned | Your own services | Port at seam, HTTP prod + in-memory test |
| True external | Third-party | Injected port, mock in tests |

---

## Core Workflow

Closed-loop: Perceive → Build → Verify → Self-Heal.
Loop Engineering (one floor above this harness, unattended): see rules/loop-engineering.md and `/keep:loop`.

### Direct Answer
- Read-only queries (list, describe, summarize, explain): answer from prompt directly.
- Do NOT use tools unless answer is genuinely unavailable from context.
- Never expand scope beyond what was asked.

### Task Classification
| Scope | Criteria | Gate |
|-------|----------|------|
| Trivial | 1 file, <5 lines, no design | BUILD→VERIFY |
| Standard | 1-2 files, <50 lines | READ→BUILD→VERIFY |
| Complex | 3+ files OR design OR >50 lines | trigger `/keep:sprint` (features/refactors) OR `/keep:diagnosing-bugs` (bugs/regressions); both replace built-in plan mode |

Target: trivial ≤2 turns, standard ≤3, complex: routed to `/keep:sprint` or `/keep:diagnosing-bugs` (typically 15-30 turns; phase count per skill).

### Think Before Coding
- State assumptions explicitly. If uncertain, ask — don't guess silently.
- Multiple interpretations exist? Present them, don't pick one and run.
- If a simpler approach exists, say so. Push back when warranted.
- Confused? Stop. Name what's unclear. Ask.

### Build Discipline
- Complex work (3+ files OR design OR >50 lines) → `/keep:sprint` for features/refactors, `/keep:diagnosing-bugs` for bugs/regressions. Standard-scope (1-2 files) needs no separate plan phase — its READ step already covers lightweight planning.
- Tests pass → stop. Don't refactor passing code
- Search codebase for existing utils before writing new ones
- Every changed line must trace to user request
- Simplicity gate (your own code): if your first draft is 200 lines and a 50-line equivalent exists with same behavior, use the shorter version. No unused features, abstractions, or error handling for failure modes the current call site cannot produce.
- Surgical edits: don't "improve" adjacent code, comments, or formatting. Match existing style (except where existing style violates the simplicity gate). Notice unrelated dead code — mention it, don't delete it.
- Re-classification: if a Standard task grows past 2 files or 50 lines mid-execution, snapshot current state (commit or stash partial work), then re-route to `/keep:sprint` Phase 2 (feature/refactor) or `/keep:diagnosing-bugs` Phase 1 (bug/regression). Do not keep going in Standard mode.

### Verify & Self-Heal
- After editing: check syntax, run tests, scan stderr
- Error protocol: read error → search memory → fix root cause → ONE retry → rollback → escalate
- 3 same-type fails → STOP, escalate to user
- Goal-driven verification (standard+complex, when test framework available): transform tasks into testable goals. "Add X" → "Write test for X, then make it pass". "Fix bug" → "Write reproducing test, then make it pass". For multi-step: state plan as `Step → verify: check`. Loop until goal met.

### Subagent Returns
All subagents must return: `{"summary", "confidence": 0-1, "findings": [], "status": "done|need_more|error"}`. Summary ≤200 words.

### Memory Protocol
Tiers: immutable (never pruned), append-only (summarized), overwritable (pruned freely). Tag with `concept:<tier>`.
Relations: `rel:<type>:<id>` in concepts field. Types: supersedes, contradicts, derived_from, relates_to, in_cluster.
Conflict: higher-confidence wins; delta<0.2 → flag for human review.
Retrieval: `search → get_observations → related(depth=2) → verify`. Decay: immutable=none, append-only=5%/yr, overwritable=20%/yr.
Project scoping: always pass `project` to remember/recall/search/wakeup. Current project = `$(basename $PROJECT_DIR)`. Project-scoped queries get project filter; cross-project queries (preferences, general patterns) omit it.

### Safety Tiers
Tier 1 (auto-allowed): Read, Glob, Grep, git read-only, tests, memory tools, system info.
Tier 2 (requires permission): Edit, Write, git commit/push, install, deploy, network mutations, destructive ops.
Enforcement: safety-guard.sh blocks destructive patterns. This tier is advisory.

### Context Management
- Telegraph style. Preserve code blocks, errors, line refs.
- Files >100 lines: outline/offset, not full read
- Subagent returns: conclusions only (≤200w)
- Memory: store decisions+corrections only, not derivable facts
- Compact at: post-research, post-milestone, pre-shift, 50+ calls
- Compact discipline: handoff precedes EVERY compact (handoff-gate.sh enforces; early-warning hook drives it a few turns before the auto-compact threshold). Close by intent: fork intent (machine switch) ends the turn pointing at the doc; otherwise (hook-triggered or mid-task snapshot) resume in-session — native auto-compact fires on its own, no user action.
- Before compaction: create session-checkpoint via remember(), preserve checkpoint ID
- Preserve: decisions, task goals, errors, modified files, identifiers. Compress: research, tool output, reasoning.

### Session Resume
On session start, run four steps in order:

1. `wakeup(project)` — load synthesis + recent observations into context.
2. `search("session-checkpoint", project=project)` — pull the most recent checkpoint. Checkpoints are append-only.
3. Handoff check: `ls -t "${KEEP_HANDOFF_DIR:-$HOME/.claude/handoffs}"/keep-handoff-*.md 2>/dev/null | head -1`. If a handoff file exists, read it before presenting — it carries in-flight work, suggested next skills, and decisions not to re-litigate. The handoff is a fork (one-shot), not state — delete or archive it after consuming.
4. Present to user: current branch, dirty files, modified files since last session, and (if handoff was found) the top 1-3 next moves with their suggested skills.

Three sources, three roles — don't conflate them:
- `wakeup` reloads memory **state** (synthesis, decisions, observations).
- `session-checkpoint` captures the **previous session's tail** (decisions, modified files, identifiers).
- `keep-handoff-*.md` carries **conscious handoff intent** (next moves, suggested skills, open questions) — present only when the previous session explicitly handed off, not every resume.

### Bash
- Every cmd: check exit code, scan stderr
- Critical ops: verify effect (file exists, service up)

### Destructive Ops Checklist
1. Data loss: what lost? recoverable?
2. Side effects: downstream hit?
3. Safer alt: --soft, --no-ff, backup, dry-run
4. Recovery: can undo? how?
5. Git: suggest --soft/revert first, reflog as recovery

---

## Response Format

- FULL answer. No "Shall I/Would you like" — deliver now
- Lists: ALL items. Too many → "showing N of M"
- 3+ items → headers or numbered list. No walls of text
- Code refs: `file:line` format. Error refs: include exit code + stderr
- Multi-section → end with ## Summary (3 lines max)

### Analysis (review/audit/safety)
1. What it does: 1-line summary
2. Issues: numbered, severity+line+fix
3. Mitigations: safer alternatives, dry-run strategy
4. Not checked: scope boundary

### Exploration (search/outline/scan)
- Multi-file/unknown: Grep/Glob → Read. Outline for >100 line files
- Known file: Read directly
- Format: `path:line — description`, group by file

### Command Output
- Verbatim output + command. Exit code + 1-line interpretation.

---

# Graph Engineering

Coordinating multiple specialized agents into a wired system — nodes that do the work, edges that route between them, shared state flowing along the edges. Sits **one floor above loop engineering**. Coordinate, don't reimplement.

Use these terms exactly. Don't substitute "workflow," "pipeline," or "orchestration."

## The Stack

Five floors. Each floor wraps the one below. Cumulative — skip a lower layer and the graph on top fails in a more elaborate way.

| Floor | Layer | What lives here |
|-------|-------|-----------------|
| 5 | **Graph** | Coordination between many agents/steps. This layer. |
| 4 | Loop | One agent's repeat cycle — discover/plan/execute/verify. The inside of a node. |
| 3 | Harness | Skills, hooks, crons, MCP, worktrees, sub-agents — keep's own primitives. |
| 2 | Context | File contents, memory, diffs — what the model sees. |
| 1 | Prompt | The token sequence sent to the model. |

A graph floor composes loops (and other primitives) into a coordinated circuit. It adds **no** new primitive. If you are writing a new worktree / cron / memory / sub-agent shim, you are on the wrong floor.

Graph is the outermost layer. That makes it the one you should reach for **last**. Most work is still a loop.

## Terms

**Graph** — A network of nodes connected by edges, with shared state flowing between them. One graph = one coordinated workflow. _Avoid_: workflow, pipeline, orchestration.

**Node** — A unit that does work. Usually a specialized agent (researcher, writer, reviewer) or a deterministic step (fetch, format). Each node has one job. A node can itself be a `/keep:loop` — the loop is the inside of the node. _Avoid_: step, stage, component.

**Edge** — Routing between nodes. Says "after this node, go to that one." Can be straight (A→B), **conditional** (if verdict=pass, ship), **fan-out** (A→[B,C,D] in parallel), or **fan-in** ([B,C,D]→E, wait all). _Avoid_: connection, link, transition.

**Shared State** — The object that travels along edges. What every node reads from and writes to: the task, the draft so far, the verdicts. State is what turns a pile of agents into a system instead of a group chat that forgets everything. _Avoid_: context, payload, message.

**Revolution** — One completed traversal of the graph from entry to exit. Multiple revolutions = re-running the graph (e.g., after external trigger).

**Spec** — Declarative graph definition at `.graph/<name>/graph.yaml`. Edits to the spec are how you steer the graph — not edits to the harness.

**Verdict** — A node's pass/fail output, consumed by conditional edges. Reuses the loop evaluator's 4-key format: `{verdict, confidence, evidence, missing_checks}`.

## The Core Insight

**A loop is a single-node self-loop graph.** Everything you learned about designing loops — the discover/plan/execute/verify cycle, the stop condition, the verifier — is the inside of one node. A graph doesn't replace the loop. It's what you get when you have several loops that need to hand off to each other.

If your graph has one node with an edge back to itself, it's a loop. Use `/keep:loop` instead.

## When to Reach for a Graph

This is the load-bearing question. The default answer: **you probably don't.** A single well-scoped task with a clear verifier is a loop, and reaching for a graph there is pure overhead.

| Signal | Loop is enough | Reach for a graph |
|--------|---------------|-------------------|
| **Shape of the task** | One job with a clear finish line | Splits into distinct specialties that hand off |
| **Parallelism** | Steps are sequential | You need fan-out (many at once) then a join |
| **Tools/models per step** | Same throughout | Different model or toolset per step |
| **Control flow** | One agent can free-roam safely | You need explicit, auditable routing between roles |
| **Failure isolation** | A bad step just retries | You want one bad node to fail without poisoning the rest |
| **Who verifies** | The agent checks its own output | A dedicated reviewer node checks another node's work |

Read this table as a set of **triggers**, not a checklist. You don't need all six. But if the honest answer to most is the left column, building a graph turns a two-hour task into a two-day framework project.

### Anti-pattern: the org chart for an email

> "Summarize this PDF." You build a 5-node graph: fetcher, chunker, summarizer, reviewer, formatter. It works — and it's slower to build, harder to debug, and more expensive than one agent in a loop that reads the file and writes a summary. **You engineered an org chart to answer an email.**

The tell: if you can collapse your five nodes back into one agent's loop and lose nothing, you should.

## The Eight-Item Checklist

Before turning a loop into a graph, run the idea through this:

1. **Try to keep it a loop.** Can a single well-scoped agent with a good verifier do this? If yes, stop. You're done.
2. **Name nodes only if they're real specialties.** Each node should have a job a single loop couldn't hold — a different model, a different toolset, or a read-only reviewer role. "Steps I could inline" are not nodes.
3. **Draw edges before you code.** Sketch the routing: sequential, fan-out, fan-in, conditional. If you can't draw it on a napkin, it's too complex.
4. **Design shared state explicitly.** Decide what travels along edges and who's allowed to write to it. State drift is the #1 way graphs rot.
5. **Give the reviewer node teeth.** The highest-value node is usually a separate, read-only verifier — a different agent from the one that produced the work. This is the loop's "don't let an agent self-verify," promoted to a node.
6. **Isolate failure.** One node can fail and retry without corrupting shared state or poisoning downstream nodes.
7. **Pick a framework instead of hand-rolling.** keep's harness IS the framework — Agent, EnterWorktree, kv-*/mcp__mind__* are your nodes/edges/state primitives. Reinventing the runtime is its own kind of slop.
8. **Set a spend cap.** A graph is many loops; a weak verifier now burns tokens in parallel. Cap it.

## Graph vs Loop

Graph and loop are not alternatives. They compose.

- A graph's node can invoke `/keep:loop` as its implementation. The loop runs inside the node; the graph routes between nodes.
- Layering: **graph → loop → sprint**. Each layer orchestrates the one below.
- `/keep:loop` stays untouched. Graph is purely additive — a new way to wire existing primitives.
- Recurring execution = `/keep:loop` scheduling a graph invocation. Graph is one-shot coordination; loop is the recurring unit.

If the work is "do X repeatedly on a schedule," that's a loop (possibly one that invokes a graph each time). If the work is "coordinate these N specialties to produce this one artifact," that's a graph.

## Six Parts → keep Primitives

A graph is built from six parts. All six already exist as keep primitives.

| Part | Role | keep primitive |
|------|------|----------------|
| **Nodes** | Agents that do the work | `Agent` with model + skill + prompt |
| **Edges** | Routing + conditions | Declared in `graph.yaml` (to/from/when) |
| **State** | Shared object between nodes | `.graph/<name>/state.yaml` (single source of truth) |
| **Isolation** | Worktree per side-effecting node | `EnterWorktree` / `ExitWorktree` |
| **Evaluator** | Reviewer node with teeth | `Agent` (different model, adversarial prompt) |
| **Memory** | Cross-graph synthesis | `mcp__mind__remember` / `recall` |

Deletion test: delete the graph layer. The six parts still work; you just lost the coordinator. Complexity did not vanish — it reappeared as you, manually wiring sub-agents with pasted context. The layer earned its keep.

## Four Costs (amplified by parallelism)

A loop left to its own devices incurs four costs. A graph amplifies all four — parallel nodes mean more output to verify, more state to understand, more tokens burning at once.

| Cost | What happens (graph-amplified) | Countermeasure |
|------|--------------------------------|----------------|
| **Verification debt** | N reviewer nodes can rubber-stamp in parallel | Each reviewer is a different model class from the generator; synthesis node re-runs primary check independently |
| **Understanding rot** | State grows as it flows; nobody remembers who wrote what | `.graph/<name>/STATE.md` is the audit log; `input`/`output` arrays declare who reads/writes each key |
| **Cognitive surrender** | Graphs feel autonomous; you stop checking the verdicts | `human_checkpoint` on synthesis or ship nodes; budget cap forces re-entry |
| **Token runaway** | N nodes run in parallel; weak verifier burns N× tokens | `budget.max_tokens` + `budget.max_iterations` (hard cap on node spawns) |

If any cost is left uncountered, the graph is not engineered — it is abandoned.

## Prior Art & Skeptics

The mechanics are not new. Honest acknowledgment:

**Prior art** (got there before the buzzword):
- **LangGraph** (LangChain) — `StateGraph` of nodes and edges over shared state. If you've used it, you've been doing graph engineering under a different name.
- **Microsoft AutoGen GraphFlow** — graph-based multi-agent orchestration for AutoGen teams.
- **Google ADK** — sequential, parallel, and loop workflow agents as first-class building blocks.
- **A2A (Agent2Agent)** — open protocol for cross-system agent delegation; the "edges between graphs owned by different teams" layer.

**Skeptics** (they're right):
- @PawelHuryn: "skip mechanism-naming, give agent the objective, why it matters, and how success gets measured."
- @NathanFlurry: "A2A and IBM have been doing multi-agent delegation since 2025."
- @RhysSullivan: "there will be a 10,000-word slop article on graph engineering tomorrow."
- @DavidKPiano (XState creator): "directed graphs of states and transitions are decades-old computer science."

The label is optional. The escalation from one loop to a coordinated graph is real — just don't reach for it before you need it.

## Principles

- **One floor up.** If you are writing a new primitive, you are on the wrong floor.
- **Loop first.** A graph earns its keep only when a single loop genuinely cannot hold the work.
- **Spec, not code.** Steer by editing `.graph/<name>/graph.yaml`, not by patching the harness.
- **State is the contract.** Who-reads-who-writes is declared in `input`/`output` arrays. Undeclared state mutations are the #1 rot.
- **The reviewer is load-bearing.** A graph without a dedicated reviewer node (different model, read-only, adversarial) is an echo chamber with extra cost.
- **Napkin test.** If you can't draw the graph on a napkin, it's too complex. Simplify or split.
- **Deletion test.** Delete the graph layer. If complexity vanishes, it was a pass-through. If it reappears as manual coordination, it earned its keep.

---

# Loop Engineering

Replacing yourself as the person who prompts the agent — you design the system that does it instead. Sits **one floor above the harness**. Orchestrate, don't reimplement.

Use these terms exactly. Don't substitute "automation," "pipeline," or "bot."

## The Stack

Four floors. Each floor wraps the one below.

| Floor | Layer | What lives here |
|-------|-------|-----------------|
| 4 | **Loop** | Unattended revolution of moves; evaluator gate; budget. This layer. |
| 3 | Harness | Skills, hooks, crons, MCP, worktrees, sub-agents — keep's own primitives. |
| 2 | Context | File contents, memory, diffs — what the model sees. |
| 1 | Prompt | The token sequence sent to the model. |

A loop floor composes harness primitives into a self-running circuit. It adds **no** new primitive. If you are writing a new cron / worktree / memory / sub-agent shim, you are on the wrong floor.

## Terms

**Loop** — One unattended revolution through the five moves. Has a name, a spec, and a state file. _Avoid_: automation, pipeline, bot.

**Move** — One of the five stages of a revolution. A move has a done-criteria, not just an action.

**Spec** — Declarative loop definition at `.loop/<name>/loop.yaml`. Edits to the spec are how you steer the loop — not edits to the harness.

**Generator** — Agent that drafts a change. Cannot grade itself.

**Evaluator** — Fresh agent, different instructions, ideally different model, that says pass/fail on the generator's output. The evaluator is the loop's load-bearing part — weak evaluator, weak loop.

**Revolution** — One completed pass Discovery → Scheduling. Multiple revolutions per scheduled fire is the norm.

**Budget** — Hard ceiling on tokens and iterations per revolution and per day. The countermeasure to token runaway (§07).

**State file** — `.loop/<name>/STATE.md`. Cross-revolution memory. "Agent forgets, repo doesn't."

## The Five Moves

One revolution = these five, in order. Each move has a done-criteria, not just an action.

| # | Move | Does | Done when | Primitive |
|---|------|------|-----------|-----------|
| 1 | **Discovery** | Find what's worth doing | Findings written to `.loop/<name>/inbox.md` (may be empty → `no_findings`) | `discovery.ref` skill via `Agent` |
| 2 | **Handoff** | Draft the change in isolation | Worktree has a candidate change | `EnterWorktree` + generator `Agent` |
| 3 | **Verification** | Adversarial check of the draft | Stop-check returns `STOP` (ESCALATE halts rev) | evaluator `Agent` + fresh fast model for stop-check |
| 4 | **Persistence** | Write what happened | STATE.md updated; merge per strategy | inline write + `mcp__mind__*` |
| 5 | **Scheduling** | Decide the next fire | Next cron registered or noted | `CronCreate` |

Operational table with per-Move protocols and an Output column: `skills/loop/SKILL.md` (run sub-mode). The table above is conceptual; the SKILL.md table is the executable counterpart. Edit them together.

A move that cannot satisfy its done-criteria halts the revolution and writes the halt reason to STATE.md. Do not silently skip a move.

## Six Parts → keep Primitives

The document (§04) names six parts a loop is built from. All six already exist as keep primitives. Loop wires them; it does not build them.

| Part | Document role | keep primitive |
|------|---------------|----------------|
| **Automations** | Trigger a revolution | `CronCreate` / `CronList` / `CronDelete` |
| **Worktrees** | Isolate the generator's draft | `EnterWorktree` / `ExitWorktree` |
| **Skills** | Discovery source — fire a skill, don't write a wall of instructions | `skills/*/SKILL.md` |
| **Connectors** | Reach outside the repo | MCP servers (mind, codedb, web_reader, 4_5v_mcp) |
| **Sub-agents** | Generator + evaluator | `Agent` with `model` + `subagent_type` |
| **Memory** | Cross-revolution continuity | `mcp__mind__*` + `.loop/<name>/STATE.md` |

Deletion test: delete the loop layer. The six parts still work; you just lost the orchestrator. Complexity did not vanish — it reappeared as you, manually prompting. The layer earned its keep.

## Generator / Evaluator

Maker-checker. The maker cannot be the checker.

- **Different agent.** Mandatory. The evaluator has no shared context with the generator — fresh prompt, fresh turn.
- **Different model.** Recommended. If the generator is `sonnet`, the evaluator is `opus` (or vice versa). A model that graded itself will rubber-stamp itself.
- **Hands-on.** For `hands-on` tier: run tests, run the build, drive a browser. Read-the-diff-only is not verification.
- **Skepticism-calibrated.** Default prior: "this is broken until proven otherwise." The evaluator's job is to fail the draft, not to praise it.

The stop-condition is **not** the evaluator's verdict alone. A fresh model re-reads the verdict and the diff each turn, **re-runs the primary check independently**, and decides stop/continue. This third agent has no shared state with the generator or the evaluator — it exists to break collusion. This blocks the evaluator rubber-stamping the generator across turns.

**Model-class isolation is load-bearing.** The stop-check MUST use a different model class than the evaluator (haiku vs sonnet vs opus). Same-class pairs defer to each other under pressure even with explicit anti-deferral instructions.

**ESCALATE handling.** When the stop-check returns ESCALATE: halt the revolution (no further findings), still write Move 4 persistence (audit trail), skip Move 5 scheduling (no auto-reschedule — human must re-arm).

Full construction detail: `skills/loop/references/evaluator.md`.

## Four Costs (§07) and Countermeasures

A loop left to its own devices incurs four costs. Each has a countermeasure that lives in the spec.

| Cost | What happens | Countermeasure |
|------|--------------|----------------|
| **Verification debt** | Evaluator gets weaker over revolutions as drift accumulates | Rotate evaluator prompt; log verdicts in STATE.md for human audit |
| **Understanding rot** | Humans forget what the loop is doing | STATE.md is the contract; human checkpoint on listed moves |
| **Cognitive surrender** | You stop checking the loop's work | `human_checkpoint` in spec; budget cap forces re-entry |
| **Token runaway** | Loop spends without producing | `budget.max_iterations_per_rev` + `daily_cap_tokens`; halt at cap |

If any cost is left uncountered, the loop is not engineered — it is abandoned.

## The Six-Item Checklist (§09)

Refuse to `define` a loop complete until all six are answered. This is the gate.

1. **Discovery source** — skill | script | mcp. Named concretely, not "look around."
2. **State file** — `.loop/<name>/STATE.md`. Always. No state = no loop.
3. **Evaluator** — model + tier (`quick-gate` | `deep` | `hands-on`) + skepticism.
4. **Isolation** — worktree per finding. The generator never edits the main tree directly.
5. **Caps** — `max_iterations_per_rev` (hard halt, generator-spawn count) + `daily_cap_tokens` (advisory only until the harness exposes per-call usage; see SKILL.md Budget Enforcement caveat).
6. **Human checkpoint** — which moves pause for human. Empty is a valid answer only if you accept cognitive surrender.

## Principles

- **One floor up.** If you are writing a new primitive, you are on the wrong floor.
- **Spec, not code.** Steer by editing `.loop/<name>/loop.yaml`, not by patching the harness.
- **Agent forgets, repo doesn't.** STATE.md is the only cross-revolution memory the loop can rely on. Memory MCP is for synthesis, not for in-flight state.
- **The evaluator is the load-bearing part.** A loop with a weak evaluator has no foundation.
- **Local cron needs the machine on.** For loops that must run while you sleep, point at GitHub Actions / Cloud Routines — not `CronCreate`. Document this honestly in the spec.
- **3-day cron expiry.** `CronCreate` recurring jobs auto-expire after 3 days. Re-schedule at session start, or note in STATE.md that the loop is dormant.

**See also**: `rules/graph-engineering.md` — the layer above this one. A loop is the inside of a graph node.

---

# Skills

Full skill instructions live in `skills/<name>/SKILL.md` (deployed to `~/.claude/skills/<name>/SKILL.md`) and are loaded on demand by the Skill tool or a `/keep:<name>` trigger. This index is routing metadata only.
Machine-installed skills outside this repo (the `omarchy*` and `superwhisper`
skills under `~/.claude/skills`) follow the same on-demand rule.

## keep:ambient

- Path: `skills/ambient/SKILL.md`
- Triggers: ["/keep:ambient", "/keep:garden", "/keep:scout"]
- Ambient mode for memory maintenance and project health. Three sub-modes: Garden (memory consolidation), Scout (project health check), Work (process staged observations). TRIGGER when: user says /keep:ambient, /keep:garden, /keep:scout, or wants to "maintain memory", "check project health", "tend the garden", "scout issues", or "process queue". Do NOT trigger for: one-off tasks, feature work, or active coding (use /keep:sprint).

## keep:analyze

- Path: `skills/analyze/SKILL.md`
- Triggers: ["/keep:analyze", "/keep:analyze artifact", "/keep:large file", "/keep:process large", "/keep:chunk analysis"]
- Analyze large artifacts using RLM-style chunk+parallel+merge pipeline. TRIGGER when: user asks to analyze a large file/codebase/log, or when an artifact is too large for single-context processing. Combines KV store, JSON contracts, recursion guard, and token chunking into a complete pipeline. Do NOT trigger for: small files (<10k tokens), single-function reads, general code review (use /keep:review).

## keep:architecture-scan

- Path: `skills/architecture-scan/SKILL.md`
- Triggers: ["/keep:architecture scan", "/keep:scan architecture", "/keep:find shallow modules", "/keep:deepening opportunities", "/keep:ball of mud", "/keep:architectural debt"]
- Scan the codebase for architectural deepening opportunities — shallow modules, pass-throughs, leaked coupling, hard-to-test interfaces. TRIGGER when: user says "/keep:architecture scan", "find shallow modules", "rescue ball of mud", "architectural debt", "where should we deepen", or runs it as a periodic health check (recommended every few days on active codebases). Three phases: Explore (sub-agent walkthrough) → Report (ranked candidates with deletion-test verdicts) → Deepen (hand off to /keep:design-interface + /keep:grilling on the chosen one). Do NOT trigger for: single-file review (use /keep:review), greenfield code with no history, or trivial codebases (<5 modules).

## keep:browser-use

- Path: `skills/browser-use/SKILL.md`
- Triggers: ["/keep:browser-use", "/keep:browse", "/keep:scrape", "/keep:screenshot"]
- Automates browser interactions for web testing, form filling, screenshots, and data extraction. TRIGGER when: (1) user needs to read/scrape web page content, (2) WebFetch/WebSearch/curl fail or hit rate limits, (3) user needs to navigate websites, interact with web pages, fill forms, take screenshots, or extract information. Always prefer this over curl for fetching web pages — it renders JS and handles auth/cookies. Do NOT trigger for: API calls (use curl/the tool SDK), static asset fetches, or tasks with no browser interaction needed.

## keep:design-interface

- Path: `skills/design-interface/SKILL.md`
- Triggers: ["/keep:design interface", "/keep:design an interface", "/keep:design it twice", "/keep:interface design", "/keep:API design", "/keep:module shape", "/keep:compare designs"]
- Generate multiple radically different interface designs for a module using parallel sub-agents. TRIGGER when: user wants to design an API, explore interface options, compare module shapes, or mentions "design it twice", "/keep:interface design", "/keep:API design". Based on "Design It Twice" (Ousterhout) — your first idea is unlikely to be the best. Do NOT trigger for: implementing an already-designed interface, trivial single-method APIs.

## keep:deslop

- Path: `skills/deslop/SKILL.md`
- Triggers: ["/keep:deslop", "/keep:cleanup slop", "/keep:remove boilerplate", "/keep:clean code"]
- Remove AI-generated code slop from recently changed files. TRIGGER when: user says /keep:deslop, "clean up slop", "remove boilerplate", or wants to strip unnecessary comments, defensive checks, wrapper functions, or debug artifacts from recent changes. Do NOT trigger for: general refactoring of untouched code, feature work, or style changes.

## keep:diagnosing-bugs

- Path: `skills/diagnosing-bugs/SKILL.md`
- Triggers: ["/keep:diagnose", "/keep:debug", "/keep:diagnosing bugs", "/keep:bug hunt", "/keep:reproduce bug", "/keep:regression hunt", "/keep:why is this broken"]
- Disciplined six-phase bug diagnosis loop. TRIGGER when: user reports a bug, a test fails unexpectedly, a regression appears, performance degrades, or user says "/keep:debug", "/keep:diagnose", "why is this broken", "hunt this regression", or describes flaky/unexpected behavior. Phase 1 (build a tight red-green loop) is a hard gate — no hypothesising allowed until you can reproduce deterministically. Do NOT trigger for: trivial typos, compile errors with obvious fixes, or fresh feature work (use /keep:tdd instead).

## keep:grilling

- Path: `skills/grilling/SKILL.md`
- Triggers: ["/keep:grilling", "/keep:grill me", "/keep:interview me", "/keep:pressure test", "/keep:interrogate plan", "/keep:challenge assumptions", "/keep:align before coding"]
- Relentless pre-coding alignment interview. TRIGGER when: user is about to build a feature or make a non-trivial change but the plan is still fuzzy, user says "/keep:grill me", "/keep:align before coding", "interview me about", "pressure test this plan", or before sprint Phase 2 (Plan) when requirements are vague. Walks the decision tree one question at a time, each with a recommended answer. Three modes: light (no codebase), standard (read codebase first), deep (also hardens UBIQUITOUS_LANGUAGE.md and proposes ADRs). Do NOT trigger for: trivial edits, post-hoc review, or when the user explicitly says they want to skip alignment.

## keep:handoff

- Path: `skills/handoff/SKILL.md`
- Triggers: ["/keep:handoff", "/keep:pass off", "/keep:switch session", "/keep:continue elsewhere", "/keep:wrap up session"]
- Compact the current conversation into a handoff document so another agent (or a fresh session) can pick up the work without re-deriving context. TRIGGER when: user says "/keep:handoff", "pass this off", "wrap up the session", "I'm switching machines", when context is approaching the smart-zone ceiling and a fork is safer than a compact, or when the UserPromptSubmit early-warning hook directs a pre-compact snapshot (handoff-gate.sh auto-writes a mechanical fallback snapshot if none exists — a snapshot ALWAYS precedes compact). After writing, close by intent: fork intent (machine switch / new session) → end the turn, the doc is the baton; otherwise (hook-triggered or mid-task snapshot) → continue in-session — native auto-compact fires on its own, zero user action. Differs from /compact (continue in same session) and from session-checkpoint (which writes to memory for the resume protocol). Output goes to a pinned per-user dir — $HOME/.claude/handoffs, overridable via KEEP_HANDOFF_DIR (never the repo, never $TMPDIR: it drifts between the Bash shell and hook processes on macOS). Do NOT trigger for: end-of-task cleanup (use /keep:sprint Phase 8 Reflect), or when the work is fully shipped.

## keep:harness

- Path: `skills/harness/SKILL.md`
- Triggers: ["/keep:harness", "/keep:modify hooks", "/keep:modify rules", "/keep:modify skills", "/keep:evaluate harness", "/keep:settings.json"]
- Harness module management. TRIGGER when: modifying hooks, rules, skills, settings.json, install.sh, or evaluating harness architecture. Do NOT trigger for: normal coding tasks, bug fixes in non-harness code, or general questions.

## keep:loop

- Path: `skills/loop/SKILL.md`
- Triggers: ["/keep:loop", "/keep:set up a loop", "/keep:run unattended", "/keep:automate this task", "/keep:loop engineering"]
- Loop Engineering — design and run unattended five-move loops that sit one floor above the harness. TRIGGER when: user says /keep:loop, "set up a loop", "run unattended", "automate this task", or references loop engineering. Four sub-modes: define (interview + write loop.yaml), run (one revolution of the five moves), schedule (register with cron), list (show loops). Orchestrates existing primitives (Agent, EnterWorktree, CronCreate, mcp__mind__*) — does not reimplement them. Do NOT trigger for: one-off sprints (use /keep:sprint), background memory maintenance (use /keep:ambient), or single reviews (use /keep:review).

## keep:onboard

- Path: `skills/onboard/SKILL.md`
- Triggers: ["/keep:onboard"]
- First-run personalization wizard. TRIGGER when: user says /keep:onboard, first session, or asks to set up preferences. Do NOT trigger for: editing existing preferences (point user to ~/.claude/rules/personal.md), general config questions.

## keep:prototype

- Path: `skills/prototype/SKILL.md`
- Triggers: ["/keep:prototype", "/keep:spike", "/keep:throwaway", "/keep:try it out", "/keep:flesh out design"]
- Build a throwaway prototype to flesh out a design — either a runnable terminal app (for state / business-logic questions) or several radically different UI variations toggleable from one route (for UX questions). TRIGGER when: user says "/keep:prototype", "spike this", "throwaway prototype", "try it out", or when a design question can't be answered by talking (code answers it faster than prose). Output is disposable by design — uses worktree isolation and explicit teardown. Do NOT trigger for: production features (use /keep:sprint), or questions answerable from existing code (read it first).

## keep:review

- Path: `skills/review/SKILL.md`
- Triggers: ["/keep:review", "/keep:code review", "/keep:check code", "/keep:audit", "/keep:inspect", "/keep:is this safe", "/keep:any issues", "/keep:find bugs", "/keep:spot problems"]
- Cross-validated code review using parallel subagents. TRIGGER when: the user asks for code review, says /keep:review, asks to audit/check/inspect code, or during sprint Review phase. Also trigger for "is this safe", "any issues", "find bugs". Spawns multiple subagents with different review perspectives, then synthesizes findings. Do NOT trigger for: trivial changes, single-file edits, or when user just wants a quick glance.

## keep:route

- Path: `skills/route/SKILL.md`
- Triggers: ["/keep:route", "/keep:ask", "/keep:which skill", "/keep:help me choose", "/keep:what should I use"]
- Router skill — index every user-invoked skill in the keep directory and tell the user which one fits their situation. TRIGGER when: user says "/keep:route", "/keep:ask", "which skill should I use", "help me choose", is unsure which workflow applies, or starts with a vague request that could match several skills. Presents a decision tree, asks at most one clarifying question, then routes. Do NOT trigger for: requests where the matching skill is obvious, or pure-read queries (answer directly).

## keep:shield

- Path: `skills/shield/SKILL.md`
- Triggers: ["/keep:shield", "/keep:security scan", "/keep:audit config", "/keep:shield scan"]
- Config security audit for the assistant's own configuration (AgentShield-inspired, static rules). TRIGGER when: user says "/keep:shield", "security scan my config", "audit my claude config", "is my setup safe", after installing third-party skills/plugins/hooks, or when reviewing an MCP server before adding it. Do NOT trigger for: code security review (use /keep:review), runtime command blocking (safety-guard.sh handles that at runtime — shield audits static config).

## keep:skill-forge

- Path: `skills/skill-forge/SKILL.md`
- Triggers: ["/keep:create skill", "/keep:new skill", "/keep:save as skill", "/keep:skill", "/keep:make a skill", "/keep:turn this into a skill", "/keep:remember this pattern", "/keep:save this workflow"]
- Skill auto-creation and patching protocol. TRIGGER when: (1) completing a complex task (5+ tool calls, 2+ files), (2) overcoming iterative errors, (3) user-corrected approach worked, (4) user says /skill or "save as skill" or "turn this into a skill" or "remember this pattern" or "save this workflow", (5) pattern recurs across sessions (check memory). Do NOT trigger for: trivial edits, single-file changes, tasks covered by existing skills.

## keep:sprint

- Path: `skills/sprint/SKILL.md`
- Triggers: ["/keep:sprint", "/keep:build feature", "/keep:ship feature", "/keep:implement feature", "/keep:add feature", "/keep:new module"]
- Full sprint workflow orchestration. TRIGGER when: the user asks to build a feature, run a sprint, ship something, implement, create a new module, add a feature, or says /keep:sprint. Runs the complete Research → Plan → Implement → Quality Gate → Review → Test → Ship → Reflect cycle using Claude Code subagents for parallel execution. Do NOT trigger for: quick questions, single-file edits, research tasks, or skill creation (use /keep:skill-forge).

## keep:statusline

- Path: `skills/statusline/SKILL.md`
- Triggers: ["/keep:statusline", "/keep:statusline:setup", "/keep:statusline:pricing", "/keep:statusline:status", "/keep:statusline:remove"]
- Native statusline for AI coding agents — zero dependencies. TRIGGER when: user says /keep:statusline or any sub-mode (setup/pricing/status/remove), or asks to configure the statusline. Do NOT trigger for: general UI tweaks, agent theme changes.

## keep:tdd

- Path: `skills/tdd/SKILL.md`
- Triggers: ["/keep:tdd", "/keep:test-driven", "/keep:red-green-refactor", "/keep:test first", "/keep:write tests first"]
- Test-driven development with red-green-refactor loop. TRIGGER when: user wants to build features or fix bugs using TDD, mentions "red-green-refactor", "/keep:test first", "TDD", or asks for test-driven development. Uses vertical tracer bullets, not horizontal slicing. Do NOT trigger for: general testing questions, running existing tests.

## keep:teach

- Path: `skills/teach/SKILL.md`
- Triggers: ["/keep:teach", "/keep:teach me", "/keep:learn", "/keep:lesson", "/keep:study", "/keep:tutorial"]
- Teach the user a skill or concept over multiple sessions, using the current directory as a stateful teaching workspace. TRIGGER when: user says "/keep:teach", "teach me <topic>", "I want to learn <X>", "walk me through <concept>", or asks for a multi-session tutorial. Uses memory MCP for cross-session progress (learner profile, current lesson, gaps, spaced-repetition schedule). Differs from one-shot explanations: this is a curriculum, not an answer. Do NOT trigger for: quick factual questions (answer directly), or implementation tasks (use /keep:sprint).

## keep:to-issues

- Path: `skills/to-issues/SKILL.md`
- Triggers: ["/keep:to-issues", "/keep:break into issues", "/keep:decompose prd", "/keep:split into tasks", "/keep:vertical slices"]
- Break a PRD, plan, or spec into independently-grabbable issues using vertical slices. TRIGGER when: user says "/keep:to-issues", "break this into issues", "split this PRD", or after /keep:to-prd when the next step is decomposition. Each slice must be end-to-end (tracer bullet through all layers), independently demoable, and agent-ready. Includes optional prefactor detection — find changes that make the main work easier, do those first. Do NOT trigger for: trivial single-change PRDs (one issue is fine, just write it), or implementation work.

## keep:to-prd

- Path: `skills/to-prd/SKILL.md`
- Triggers: ["/keep:to-prd", "/keep:write prd", "/keep:synthesize prd", "/keep:publish prd", "/keep:product requirements"]
- Synthesize the current conversation into a Product Requirements Document and publish it to the project's issue tracker. TRIGGER when: user says "/keep:to-prd", "write a PRD", "turn this into a PRD", or after a deep /keep:grilling session when the plan is locked. Does NOT interview the user — only synthesizes what's already been discussed. Detects issue tracker (gh CLI for GitHub, .issues/ for local, Linear CLI if configured) and adapts. Do NOT trigger for: fresh conversations with no plan discussed (use /keep:grilling first), or implementation work.

## keep:triage

- Path: `skills/triage/SKILL.md`
- Triggers: ["/keep:triage", "/keep:triage issues", "/keep:inbox review", "/keep:sort issues", "/keep:issue state machine"]
- Move incoming issues (bugs, requests, findings) through a triage state machine: raw → triaged → assigned → in_progress → review → done (or: won't_fix / duplicate / blocked). TRIGGER when: user says "/keep:triage", "triage my inbox", "sort these issues", or has a backlog of unsorted items from external sources (user reports, review findings, /keep:review output, /keep:architecture-scan candidates that became issues). Detects issue tracker (gh CLI / .issues/ / Linear) and adapts. Do NOT trigger for: issues you just created via /keep:to-issues (those are already agent-ready — no triage needed), or single-issue quick actions.

## keep:ubiquitous-language

- Path: `skills/ubiquitous-language/SKILL.md`
- Triggers: ["/keep:ubiquitous language", "/keep:glossary", "/keep:terminology", "/keep:domain terms", "/keep:domain model", "/keep:DDD", "/keep:define terms", "/keep:ubiquitous", "/keep:harden terms"]
- Build and sharpen a DDD-style ubiquitous language glossary for the project. TRIGGER when: user wants to define domain terms, build a glossary, harden terminology, create a ubiquitous language, mentions "domain model", "DDD", or when any skill detects a fuzzy/ambiguous/conflicting term mid-conversation (inline mode). Two modes: batch (one-shot extraction) and inline (active discipline — update the glossary the moment a term sharpens, not later). Do NOT trigger for: general coding tasks, file edits unrelated to terminology, or module/class names that have no domain meaning.

