# mem.ranma

A plugin for [ranma](https://github.com/masshirodev/ranma), the terminal tiling window manager: guard the memory a tmpfs `/tmp` spends. A bar module with `/tmp`'s use and the RAM available, a warning when a heavy command starts on a box short of RAM, and a screen that takes back what dead test runs left in `/tmp`, removing only what no live process owns.

Needs ranma v0.5.0 or newer.

## Install

With [hako](https://github.com/masshirodev/hako.ranma), in `~/.config/ranma/lua/plugins/mem.lua`:

```lua
return { "masshirodev/mem.ranma" }
```

Or by hand, as ranma loads any package under `pack/*/start/`:

```sh
git clone https://github.com/masshirodev/mem.ranma ~/.config/ranma/pack/plugins/start/mem.ranma
```

Then put its module in the bar: `ranma.bar { right = { "memguard", "clock" } }`.

Needs: Linux (`/proc`), and `df`, `du`, `find` (GNU findutils, for `-printf`), `readlink`, `rm` from coreutils. The heavy-command warning needs a shell that marks its commands with their command line (OSC 133 `C;cmdline_url=`; ranma's CONFIG.md, "Hooks", has the zsh lines).

## What it does

```text
Where /tmp is a tmpfs, every file in it is RAM until it is deleted or the
box reboots, and a test suite killed before its cleanup leaves its scratch
there for good. This plugin watches both sides of that budget:

The bar module `memguard` shows /tmp's use and the RAM available
(MemAvailable, not MemFree, which leaves out the cache the kernel gives
back), `/tmp 2.2G · 37G free`, in the accent style past a warn threshold
and urgent past an urgent one (mem.tmp_warn, mem.tmp_urgent,
mem.avail_warn, mem.avail_urgent): `ranma.bar { right = { "memguard", "clock" } }`.
(Not `mem`: that is ranma's own module, the RAM in use alone.)
It reads /proc/meminfo and runs `df` every mem.interval seconds, and only
while it is on screen or the screen below is open.

A command starting that matches a heavy pattern (mem.heavy: `test:e2e`,
`yarn run test`, `docker build`, ...) while less than mem.heavy_below GB is
available gets a toast saying so; a click on it opens the screen. Needs a
shell that marks its commands with the command line (ranma's CONFIG.md,
"Hooks").

`mem` in the palette, or a click on the bar module, opens a screen of the
RAM and /tmp gauges and the leftovers: the directories in /tmp matching
mem.leftovers (`lattice-playwright-<pid>`, `hako-e2e.*`) whose owner is
gone, with their sizes. On it:
  d  remove the selected one     D  remove every one listed
  r  look again                  o  options
Both ask first (y to remove). Another key for it:
ranma.bind("x", function() ranma.emit("mem_open") end).

What may be removed, and nothing else: a directory (never a link to one)
directly in /tmp, owned by you, whose name matches a pattern that starts
with three plain characters. Its owner must be gone: the pid in its name
(`<pid>`), or the one in Kumiko's `.kumiko-run-root.json` marker (pid and
start time, so a reused pid is told apart), is not running; and no process
has its cwd, root or an open file inside it. With no owner to ask (a
pattern without `<pid>`), nothing inside may have changed for mem.min_age
minutes. A directory in use is never listed. Removing looks at all of it
again first and removes only what still passes, with
`rm -rf --one-file-system`, which follows no link inside.

It does not replace the fix at the source: a suite should clean up after
itself, and keep large scratch off /tmp.

ranma's plugin API: https://github.com/masshirodev/ranma/blob/main/doc/CONFIG.md
("The bar", "Screens", "Timers and processes", "Hooks").
```

## Options

In ranma's settings panel under `mem`, or with hako's `opts` (`{ "masshirodev/mem.ranma", opts = { ... } }`), or `ranma.set { mem = { ... } }`.

| Option | Default | |
| --- | --- | --- |
| `mem.interval` | `5` | Seconds between two readings of RAM and `/tmp`, while the bar module or the screen shows them. |
| `mem.tmp_warn` | `4` | GB in `/tmp` past which the module is drawn in the accent style. |
| `mem.tmp_urgent` | `10` | GB in `/tmp` past which it is drawn urgent. |
| `mem.avail_warn` | `16` | GB available under which the module is drawn in the accent style. |
| `mem.avail_urgent` | `8` | GB available under which it is drawn urgent (and the heavy-command toast is urgent). |
| `mem.heavy` | `test:e2e, yarn run test, playwright test, docker build, docker compose build, cargo build --release` | Comma-separated text; a command line holding one is heavy. Plain text, not patterns. |
| `mem.heavy_below` | `16` | GB available under which a heavy command starting gets a toast; `0` never. |
| `mem.leftovers` | `lattice-playwright-<pid>, kumiko-vitest-<pid>, hako-e2e.*, hako-rt.*` | Comma-separated names of directories in `/tmp` a dead run leaves. `<pid>` is its owner's pid (digits), `*` any text, `?` one character, the rest literal; matched against the whole name. A pattern must start with three plain characters and hold no `/`; one that does not is refused, and the screen says so. |
| `mem.min_age` | `60` | Minutes nothing inside a leftover with no owner pid to ask must have changed before it is listed. |

## Testing

`lua5.4 tests/core.lua` tests what it decides (patterns, the owner rules, parsing) with plain Lua. `tests/e2e.sh` runs a private, headless ranma server loading this checkout, makes leftovers of its own in `/tmp` (a dead owner's, a live one's, one held open, a young one, a link), and checks that the screen lists and removes exactly the ones it should.

## License

MIT or Apache-2.0, as ranma.
