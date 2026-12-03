# AGENTS.md

mem.ranma is a ranma plugin in Lua: `plugin/mem.lua` wires it into ranma, and
`lua/mem/core.lua` holds what it decides, free of ranma so plain Lua tests it.
The plugin file's header comment is the reference that `README.md` repeats. ranma's API is
https://github.com/masshirodev/ranma/blob/main/doc/CONFIG.md (`ranma --dump-types` prints it as LuaLS annotations).

- Push to `main`.
- A change to what it does changes the header comment and `README.md` in the
  same commit, and an option goes in the README's table.
- Use only what the latest ranma release has: CI loads the plugin into it. A
  newer feature goes behind `ranma.has(...)` with a fallback.
- Before a commit: `lua5.4 tests/core.lua` (the decisions) and `tests/e2e.sh`
  (a private, headless ranma server in a tmux of its own, loading this
  checkout; `RANMA_BIN=<a build> tests/e2e.sh` for another ranma).
- Test behaviour on a private server, never the one your terminal runs in:
  unset `RANMA_SOCKET RANMA RANMA_PANE TMUX`, point `RANMA_CONFIG_DIR` and
  the `XDG_*` directories at a temp dir, as `tests/e2e.sh` does.
- Lua never runs while ranma draws: work that waits (a process, a scan) goes
  through `ranma.spawn`, and nothing polls while nothing shows its result.
- `AGENTS.local.md` (gitignored) carries what is true of one checkout on one
  machine. Never commit it.
- Removal is the dangerous part. A change to what may be listed or removed
  keeps every rule in the header comment's "What may be removed", adds a case
  to `tests/core.lua`, and `tests/e2e.sh` still removes only directories it
  made itself. Never test removal on a real leftover.
