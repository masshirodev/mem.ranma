-- What mem.core decides, with plain Lua: `lua5.4 tests/core.lua` from the
-- checkout (no ranma needed). Exits 1 on a failure.

package.path = "lua/?.lua;" .. package.path
local C = require("mem.core")

local fails = 0
local function eq(got, want, what)
  if got ~= want then
    fails = fails + 1
    print(("FAIL %s: got %s, want %s"):format(what, tostring(got), tostring(want)))
  end
end

-- meminfo: MemAvailable, in bytes.
local mi = C.meminfo("MemTotal:       65000000 kB\nMemFree:  1000 kB\nMemAvailable:   38000000 kB\nShmem: 2000 kB\n")
eq(mi.available, 38000000 * 1024, "available")
eq(mi.total, 65000000 * 1024, "total")
eq(C.meminfo("MemFree: 12 kB\n"), nil, "meminfo without MemAvailable")

local df = C.df("     Used       1B-blocks\n2361393152 33554432000\n")
eq(df.used, 2361393152, "df used")
eq(df.size, 33554432000, "df size")
eq(C.df("garbage"), nil, "df garbage")

eq(C.human(512), "512B", "human B")
eq(C.human(2361393152), "2.2G", "human G")
eq(C.human(150 * 1024 * 1024), "150M", "human 150M")

local l = C.list(" a, b ,, c ")
eq(#l, 3, "list length")
eq(l[2], "b", "list trims")

local heavy = C.list("test:e2e, yarn run test, cargo build --release")
eq(C.heavy("yarn run test:e2e --project x", heavy), "test:e2e", "heavy e2e")
eq(C.heavy("cargo build --release -p x", heavy), "cargo build --release", "heavy magic chars stay plain")
eq(C.heavy("yarn run lint", heavy), nil, "not heavy")
eq(C.heavy(nil, heavy), nil, "no command line")

eq(C.level(20, 4, 10), "urgent", "over urgent")
eq(C.level(5, 4, 10), "accent", "over warn")
eq(C.level(1, 4, 10), "normal", "calm")
eq(C.level(5, 16, 8, true), "urgent", "below urgent")
eq(C.level(12, 16, 8, true), "accent", "below warn")
eq(C.level(30, 16, 8, true), "normal", "plenty")

-- Patterns: anchored, <pid> captured, magic characters literal.
local pats, bad = C.patterns("lattice-playwright-<pid>, hako-e2e.*, *, t*, a/b*, x<pid><pid>, kum?ko-run")
eq(#pats, 3, "patterns accepted")
eq(#bad, 4, "patterns refused (*, t*, a/b*, two pids)")
local p, pid = C.match("lattice-playwright-1234", pats)
eq(p and p.text, "lattice-playwright-<pid>", "match pid pattern")
eq(pid, 1234, "pid captured")
eq(C.match("lattice-playwright-12a", pats), nil, "pid must be digits")
eq(C.match("xlattice-playwright-1", pats), nil, "anchored at the start")
eq(C.match("lattice-playwright-1.bak", pats), nil, "anchored at the end")
p, pid = C.match("hako-e2e.Ab3x", pats)
eq(p and p.text, "hako-e2e.*", "match glob")
eq(pid, nil, "glob has no pid")
eq(C.match("hako-e2eXAb3x", pats), nil, "dot is literal")
eq(C.match("kumiko-run", pats) ~= nil, true, "? is one character")
eq(C.match("..", C.patterns("..*")), nil, ".. never matches")
eq(C.match("hako-e2e.a\nb", pats), nil, "newline never matches")

-- held: the directory itself or anything under it, not a sibling prefix.
local held = { "/tmp/lattice-playwright-9/lattice.sqlite", "/tmp/other" }
eq(C.held("/tmp/lattice-playwright-9", held), true, "held by a file inside")
eq(C.held("/tmp/lattice-playwright-", held), false, "a prefix is not inside")
eq(C.held("/tmp/other", held), true, "held as cwd")

-- verdict
local now = 1000000
local function env(alive_pids, starts)
  return { now = now, own_pidns = "pid:[1]", min_age = 3600,
    alive = function(pid) return alive_pids[pid] == true end,
    started = function(pid) return starts and starts[pid] end }
end
local ok, why = C.verdict({ pid = 42, newest = now - 600 }, env({ [42] = true }))
eq(ok, false, "owner alive: kept")
ok = C.verdict({ pid = 42, newest = now - 600 }, env({}))
eq(ok, true, "owner dead: listed")
ok = C.verdict({ pid = 42, newest = now - 10 }, env({}))
eq(ok, false, "owner dead but changed seconds ago: grace")
ok = C.verdict({ pid = 42, newest = now - 600, held = true }, env({}))
eq(ok, false, "held: kept even with the owner dead")
ok = C.verdict({ newest = now - 600 }, env({}))
eq(ok, false, "no owner, young: kept")
ok = C.verdict({ newest = now - 7200 }, env({}))
eq(ok, true, "no owner, quiet past min_age: listed")
ok = C.verdict({ newest = nil }, env({}))
eq(ok, false, "unknown newest is never old")
-- Marker: pid and start time; a reused pid (other start) is dead.
local mk = { pid = 7, pidns = "pid:[1]", start = "555" }
ok = C.verdict({ pid = 7, marker = mk, newest = now - 600 }, env({ [7] = true }, { [7] = "555" }))
eq(ok, false, "marker owner alive")
ok, why = C.verdict({ pid = 7, marker = mk, newest = now - 600 }, env({ [7] = true }, { [7] = "999" }))
eq(ok, true, "marker pid reused: dead")
ok = C.verdict({ marker = { pid = 7, pidns = "pid:[2]", start = "555" }, newest = now - 600 }, env({}))
eq(ok, false, "marker of another namespace: unknown, young")
ok = C.verdict({ marker = { pid = 7, pidns = "pid:[1]", start = "1", kept = true }, newest = now - 7200 }, env({}))
eq(ok, false, "kept marker waits a day")
ok = C.verdict({ marker = { pid = 7, pidns = "pid:[1]", start = "1", kept = true }, newest = now - 90000 }, env({}))
eq(ok, true, "kept marker after a day")
ok = C.verdict({ pid = 7, marker = {}, newest = now - 600 }, env({}))
eq(ok, false, "an unreadable marker makes the owner unknown")

-- scan output
local out = C.scan_output("N\tpid:[1]\nD\t4096\t999.5\t/tmp/a\nM\t{\"pid\":1}\nD\t\t\t/tmp/b\nH\t/tmp/a/x\n")
eq(out.pidns, "pid:[1]", "pidns")
eq(out.dirs["/tmp/a"].size, 4096, "size")
eq(out.dirs["/tmp/a"].newest, 999, "newest")
eq(out.dirs["/tmp/a"].marker, "{\"pid\":1}", "marker follows its dir")
eq(out.dirs["/tmp/b"].newest, nil, "empty newest stays nil")
eq(out.dirs["/tmp/b"].marker, nil, "no marker")
eq(out.held[1], "/tmp/a/x", "held")

if fails > 0 then
  print(fails .. " failed")
  os.exit(1)
end
print("ok")
