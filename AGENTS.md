# Agent Guidelines for llama-runtime-builder

- **Scope**: Keep changes strictly aligned with LRB-001 functional requirements and mandatory engineering rules.
- **Language**: Bash 3.2+ compatible syntax.
- **Dependencies**: No external Python, Go, databases, or container runtimes. Stdlib and native utilities only.
- **Style**: Follow Ponytail, KISS, YAGNI, and DRY principles.
- **Testing**: Maintain Bats test coverage and strict MkDocs buildability.

## Agent policy
Agents execute sequentially. Load only relevant skills. Avoid recursive delegation, repeated reads, parallel inference, broad scans, and retry loops. Stop when acceptance criteria pass and wait for human approval.

## Skills and MCP
Use project skills from `.agents/skills/`. Never install skills globally. Use only Playwright MCP, project-scoped, headless, isolated, disabled by default. Do not add WhatsApp or other MCP servers. Use CLI for routine browser work and MCP only for exploratory work.

## Skill Policy

### Ponytail — Always Active

- Apply Ponytail to every coding task.
- Default intensity: full.
- Load the `ponytail` skill if not already available in the current context.
- If injected by a plugin, do not load it again.
- Preserve its principles after context compaction.
- Prefer the simplest correct implementation.
- Follow KISS, YAGNI and DRY.
- Reuse existing components and dependencies.
- Avoid unnecessary abstractions and architectural complexity.
- Never sacrifice correctness, security or required functionality.

### Caveman — Always Active

- Apply the `caveman` skill in full mode to every chat and agent.
- Default intensity: full.
- Load the `caveman` skill if not already available in the current context.
- If injected by a plugin, do not load it again.
- Preserve technical accuracy and essential information.
- Do not omit errors, warnings, risks or validation results.
- Do not compress source code, documentation, API contracts or structured artifacts.
