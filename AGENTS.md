# Working on Kosmos

Read [TigerStyle for Kosmos](docs/tiger-style.md) before changing Zig code.
Preserve the execution, ownership and publication laws in [verification](docs/verification.md)
and [executable semantics](docs/executable-semantics.md).

Use exact Zig 0.17.1. Run the affected native qualification roots and the TigerStyle
full-source gate (`zig run tools/tiger_style.zig -- audit --head HEAD`) against the
committed candidate. Every required check must finish successfully; an interrupted,
skipped or inconclusive run leaves verification outstanding.

Use `camelCase` for functions, `snake_case` for files, variables and constants, and
big-endian qualifiers last (`*_max`, `*_ms`, `*_bytes`). Express ordinary mechanics
through names, types, ownership and operations rather than redundant *what* comments;
write concise *why* comments for non-obvious invariants, ABI and publication laws,
and `tiger: event-loop` bounds. Record change rationale in commit messages so it
remains durable in `git blame`, not only in ephemeral pull request descriptions.
