-- mem: guard the memory /tmp spends, and take back what dead runs left there.
--
-- Where /tmp is a tmpfs, every file in it is RAM until it is deleted or the
-- box reboots, and a test suite killed before its cleanup leaves its scratch
-- there for good. This plugin watches both sides of that budget:
--
-- The bar module `memguard` shows /tmp's use and the RAM available
-- (MemAvailable, not MemFree, which leaves out the cache the kernel gives
-- back), `/tmp 2.2G · 37G free`, in the accent style past a warn threshold
-- and urgent past an urgent one (mem.tmp_warn, mem.tmp_urgent,
-- mem.avail_warn, mem.avail_urgent): `ranma.bar { right = { "memguard", "clock" } }`.
-- (Not `mem`: that is ranma's own module, the RAM in use alone.)
-- It reads /proc/meminfo and runs `df` every mem.interval seconds, and only
-- while it is on screen or the screen below is open.
--
-- A command starting that matches a heavy pattern (mem.heavy: `test:e2e`,
-- `yarn run test`, `docker build`, ...) while less than mem.heavy_below GB is
-- available gets a toast saying so; a click on it opens the screen. Needs a
-- shell that marks its commands with the command line (ranma's CONFIG.md,
-- "Hooks").
--
-- `mem` in the palette, or a click on the bar module, opens a screen of the
-- RAM and /tmp gauges and the leftovers: the directories in /tmp matching
-- mem.leftovers (`lattice-playwright-<pid>`, `hako-e2e.*`) whose owner is
-- gone, with their sizes. On it:
--   d  remove the selected one     D  remove every one listed
--   r  look again                  o  options
-- Both ask first (y to remove). Another key for it:
-- ranma.bind("x", function() ranma.emit("mem_open") end).
--
-- What may be removed, and nothing else: a directory (never a link to one)
-- directly in /tmp, owned by you, whose name matches a pattern that starts
-- with three plain characters. Its owner must be gone: the pid in its name
-- (`<pid>`), or the one in Kumiko's `.kumiko-run-root.json` marker (pid and
-- start time, so a reused pid is told apart), is not running; and no process
-- has its cwd, root or an open file inside it. With no owner to ask (a
-- pattern without `<pid>`), nothing inside may have changed for mem.min_age
-- minutes. A directory in use is never listed. Removing looks at all of it
-- again first and removes only what still passes, with
-- `rm -rf --one-file-system`, which follows no link inside.
--
-- It does not replace the fix at the source: a suite should clean up after
-- itself, and keep large scratch off /tmp.
--
-- ranma's plugin API: https://github.com/masshirodev/ranma/blob/main/doc/CONFIG.md
-- ("The bar", "Screens", "Timers and processes", "Hooks").

local core = require("mem.core")

ranma.option("mem.interval", {
  type = "int", min = 2, max = 120, default = 5, slider = false,
  name = "Look every", desc = "Seconds between two readings of RAM and /tmp, while the bar module or the screen shows them.",
})
ranma.option("mem.tmp_warn", {
  type = "float", min = 0, max = 1024, step = 1, default = 4, slider = false,
  name = "/tmp warn (GB)", desc = "/tmp holding more than this is drawn in the accent style.",
})
ranma.option("mem.tmp_urgent", {
  type = "float", min = 0, max = 1024, step = 1, default = 10, slider = false,
  name = "/tmp urgent (GB)", desc = "/tmp holding more than this is drawn urgent.",
})
ranma.option("mem.avail_warn", {
  type = "float", min = 0, max = 1024, step = 1, default = 16, slider = false,
  name = "Available warn (GB)", desc = "Less RAM available than this is drawn in the accent style.",
})
ranma.option("mem.avail_urgent", {
  type = "float", min = 0, max = 1024, step = 1, default = 8, slider = false,
  name = "Available urgent (GB)", desc = "Less RAM available than this is drawn urgent.",
})
ranma.option("mem.heavy", {
  type = "string",
  default = "test:e2e, yarn run test, playwright test, docker build, docker compose build, cargo build --release",
  name = "Heavy commands",
  desc = "Comma-separated text; a command line holding one is heavy, and warned about when RAM is short.",
})
ranma.option("mem.heavy_below", {
  type = "float", min = 0, max = 1024, step = 1, default = 16, slider = false,
  name = "Warn below (GB)", desc = "A heavy command starting with less RAM available than this gets a toast; 0 never.",
})
ranma.option("mem.leftovers", {
  type = "string",
  default = "lattice-playwright-<pid>, kumiko-vitest-<pid>, hako-e2e.*, hako-rt.*",
  name = "Leftovers",
  desc = "Comma-separated names in /tmp a dead run leaves: <pid> is its owner's pid, * any text, ? one character.",
})
ranma.option("mem.min_age", {
  type = "int", min = 5, max = 10080, default = 60, slider = false,
  name = "Quiet for (minutes)",
  desc = "A leftover with no owner pid to ask is listed once nothing inside changed for this long.",
})

local GB = core.GB
local MODULE = "memguard"
local TMP = "/tmp"

local state = {
  mem = nil,      -- core.meminfo
  tmp = nil,      -- core.df
  df_job = nil,
  timer = nil,
  shown = false,  -- the bar module is on screen
  screen = nil,
  scanning = false,
  scan = nil,     -- the last scan: { listed, in_use, bad, error, at }
  removing = false,
  last_toast = 0,
}

local function read_file(path, max)
  local f = io.open(path, "r")
  if not f then return nil end
  local text = f:read(max or "a")
  f:close()
  return text
end

local function meminfo()
  return core.meminfo(read_file("/proc/meminfo"))
end

-- Who we are, from /proc: find's -user takes it, so only our own directories
-- are ever candidates (another user's we could not remove anyway).
local UID = (read_file("/proc/self/status") or ""):match("\nUid:%s+(%d+)")

local function started(pid)
  local stat = read_file("/proc/" .. pid .. "/stat")
  local rest = stat and stat:match("%)%s(.*)$")
  if not rest then return nil end
  local fields = {}
  for w in rest:gmatch("%S+") do fields[#fields + 1] = w end
  return fields[20]
end

local function alive(pid)
  local f = io.open("/proc/" .. pid .. "/stat", "r")
  if f then f:close() return true end
  return false
end

-- Kumiko's run marker, as the scan read it (a regular file only, never a
-- link or a pipe that would block).
local function marker(text)
  if not text then return nil end
  local ok, m = pcall(ranma.json.decode, text)
  -- A marker that does not parse still says "a run made this": its owner is
  -- unknown, not absent, so it waits out min_age like a name with no pid.
  return ok and type(m) == "table" and m or {}
end

-- --- the bar module ---------------------------------------------------------

local function worst(a, b)
  local rank = { dim = 0, normal = 1, accent = 2, urgent = 3 }
  return (rank[a] or 0) >= (rank[b] or 0) and a or b
end

local function levels()
  local m, t = state.mem, state.tmp
  local avail = m and core.level(m.available / GB, ranma.get("mem.avail_warn"), ranma.get("mem.avail_urgent"), true) or "dim"
  local tmp = t and core.level(t.used / GB, ranma.get("mem.tmp_warn"), ranma.get("mem.tmp_urgent")) or "dim"
  return avail, tmp
end

ranma.module(MODULE, {
  render = function()
    local m, t = state.mem, state.tmp
    if not m then return nil end
    local avail, tmp = levels()
    local narrow = (ranma.client().cols or 80) < 80
    local text
    if narrow then
      text = (t and core.human(t.used) .. "·" or "") .. core.human(m.available)
    else
      text = (t and ("/tmp " .. core.human(t.used) .. " · ") or "") .. core.human(m.available) .. " free"
    end
    local style = worst(avail, tmp)
    return { text = text, style = style == "dim" and "normal" or style }
  end,
  on_click = function() ranma.emit("mem_open") end,
})

-- --- readings ---------------------------------------------------------------

local refresh_screen

local function poll()
  state.mem = meminfo()
  if not state.df_job then
    state.df_job = ranma.spawn({ "df", "-B1", "--output=used,size", TMP }, { timeout = 5, on_exit = function(r)
      state.df_job = nil
      if r.code == 0 then state.tmp = core.df(r.stdout) end
      ranma.refresh_module(MODULE)
      refresh_screen()
    end })
  end
  ranma.refresh_module(MODULE)
  refresh_screen()
end

-- Polls only while something shows what they read: none, no wakeups.
local function keep_timer()
  local want = state.shown or state.screen ~= nil
  if want and not state.timer then
    state.timer = ranma.every(ranma.get("mem.interval") * 1000, poll)
    poll()
  elseif not want and state.timer then
    ranma.cancel(state.timer)
    state.timer = nil
  end
end

ranma.on("module_shown", function(e)
  if e.name ~= MODULE then return end
  state.shown = true
  keep_timer()
end)
ranma.on("module_hidden", function(e)
  if e.name ~= MODULE then return end
  state.shown = false
  keep_timer()
end)

-- --- leftovers --------------------------------------------------------------

-- Sizes, the newest change inside each candidate, this pid namespace, and every
-- path under /tmp a process holds (cwd, root, open files). The candidates come
-- as arguments, never inside the script's text.
local SCAN = [=[
printf 'N\t%s\n' "$(readlink /proc/self/ns/pid)"
for d; do
  s=$(du -sxb -- "$d" 2>/dev/null | cut -f1)
  n=$(find "$d" -xdev -printf '%T@\n' 2>/dev/null | sort -n | tail -n 1)
  printf 'D\t%s\t%s\t%s\n' "$s" "$n" "$d"
  m="$d/.kumiko-run-root.json"
  if [ -f "$m" ] && [ ! -L "$m" ]; then printf 'M\t%s\n' "$(head -c 4096 -- "$m" | tr -d '\n\t')"; fi
done
find /proc/[0-9]*/cwd /proc/[0-9]*/root /proc/[0-9]*/fd -maxdepth 1 -type l -printf 'H\t%l\n' 2>/dev/null | grep '^H	/tmp/'
exit 0
]=]

-- Every candidate, judged: calls done({ listed, in_use, bad, error }).
-- listed holds { name, path, size, reason, pattern }, biggest first.
local function scan(done)
  local patterns, bad = core.patterns(ranma.get("mem.leftovers"))
  local function finish(res)
    res.bad, res.at = bad, os.time()
    done(res)
  end
  if not UID then return finish({ listed = {}, in_use = 0, error = "could not read this process's uid" }) end
  if #patterns == 0 then return finish({ listed = {}, in_use = 0 }) end
  -- -type d without -L: a link to a directory is a link, and never a candidate.
  ranma.spawn({ "find", TMP, "-mindepth", "1", "-maxdepth", "1", "-type", "d", "-user", UID, "-printf", "%f\\0" },
    { timeout = 20, on_exit = function(r)
      if r.error or r.code ~= 0 and (r.stdout or "") == "" then
        return finish({ listed = {}, in_use = 0, error = "find: " .. (r.error or r.stderr or "failed") })
      end
      local cands = {}
      for name in (r.stdout or ""):gmatch("([^%z]+)%z") do
        local p, pid = core.match(name, patterns)
        if p then cands[#cands + 1] = { name = name, path = TMP .. "/" .. name, pattern = p, pid = pid } end
      end
      if #cands == 0 then return finish({ listed = {}, in_use = 0 }) end
      local cmd = { "sh", "-c", SCAN, "mem-scan" }
      for _, c in ipairs(cands) do cmd[#cmd + 1] = c.path end
      ranma.spawn(cmd, { timeout = 120, on_exit = function(s)
        if s.error or s.code ~= 0 then
          return finish({ listed = {}, in_use = 0, error = "scan: " .. (s.error or s.stderr or "failed") })
        end
        local out = core.scan_output(s.stdout)
        if not out.pidns or out.pidns == "" then
          return finish({ listed = {}, in_use = 0, error = "scan: no pid namespace from /proc" })
        end
        local env = { now = os.time(), own_pidns = out.pidns, min_age = ranma.get("mem.min_age") * 60,
                      alive = alive, started = started }
        local listed, in_use = {}, 0
        for _, c in ipairs(cands) do
          local d = out.dirs[c.path]
          -- Gone since find saw it, or du/find could not read it: not listed.
          if d then
            local ok, why = core.verdict({ name = c.name, pid = c.pid, marker = marker(d.marker),
              held = core.held(c.path, out.held), newest = d.newest }, env)
            if ok then
              listed[#listed + 1] = { name = c.name, path = c.path, size = d.size, reason = why, pattern = c.pattern.text }
            else
              in_use = in_use + 1
            end
          end
        end
        table.sort(listed, function(a, b) return a.size > b.size end)
        finish({ listed = listed, in_use = in_use })
      end })
    end })
end

local function rescan()
  -- Asked again while looking: what changed since the look began (a
  -- directory made a moment ago) is in a second look, right after.
  if state.scanning then state.again = true return end
  state.scanning = true
  refresh_screen()
  scan(function(res)
    state.scanning = false
    state.scan = res
    refresh_screen()
    if state.again then
      state.again = false
      rescan()
    end
  end)
end

-- Look at everything again, then remove those of `names` that still pass:
-- an owner may have started, or a process opened something, since the list
-- was drawn.
local function remove(names)
  if state.removing then return end
  state.removing = true
  refresh_screen()
  scan(function(res)
    local todo = {}
    for _, e in ipairs(res.listed) do
      if names[e.name] then todo[#todo + 1] = e end
    end
    local removed, freed, failed = 0, 0, {}
    local function step(i)
      local e = todo[i]
      if not e then
        state.removing = false
        local skipped = 0
        for _ in pairs(names) do skipped = skipped + 1 end
        skipped = skipped - #todo
        local msg = "mem: removed " .. removed .. " from /tmp, " .. core.human(freed)
        if skipped > 0 then msg = msg .. "; kept " .. skipped .. " now in use or gone" end
        if #failed > 0 then msg = msg .. "; failed: " .. table.concat(failed, ", ") end
        ranma.toast(msg, { urgent = #failed > 0 })
        state.scan = nil
        rescan()
        poll()
        return
      end
      ranma.spawn({ "rm", "-rf", "--one-file-system", "--", e.path }, { timeout = 120, on_exit = function(r)
        if r.code == 0 then removed, freed = removed + 1, freed + e.size
        else failed[#failed + 1] = e.name end
        step(i + 1)
      end })
    end
    step(1)
  end)
end

-- --- the screen -------------------------------------------------------------

local function gauges()
  local out = { { "heading", "Memory" } }
  local m, t = state.mem, state.tmp
  if m then
    out[#out + 1] = { "progress", label = "RAM in use", frac = 1 - m.available / m.total,
                      num = core.human(m.available) .. " free" }
  end
  if t and t.size > 0 then
    out[#out + 1] = { "progress", label = "/tmp", frac = t.used / t.size, num = core.human(t.used) }
  end
  return out
end

local function size_of(list)
  local n = 0
  for _, e in ipairs(list) do n = n + e.size end
  return n
end

local function ask_remove(entries)
  local s = state.screen
  if not s or #entries == 0 then return end
  local lines, names = {}, {}
  for i, e in ipairs(entries) do
    names[e.name] = true
    if i <= 12 then lines[#lines + 1] = e.name .. "  " .. core.human(e.size) end
  end
  if #entries > 12 then lines[#lines + 1] = "… and " .. (#entries - 12) .. " more" end
  local what = #entries == 1 and entries[1].path or (#entries .. " directories")
  s:ask {
    blocks = {
      { "text", "Remove " .. what .. " (" .. core.human(size_of(entries)) .. ")? Each is looked at again first.",
        role = "urgent", strong = true },
      { "log", lines = lines },
    },
    keys = { { "y", "remove", function() remove(names) end, role = "urgent" }, { "esc", "keep" } },
  }
end

local function body()
  local out = gauges()
  local res = state.scan
  if not res then return out end
  out[#out + 1] = { "heading", "Leftovers in /tmp", tag = "owner gone", count = #res.listed }
  for _, e in ipairs(res.listed) do
    out[#out + 1] = {
      "row", id = e.name, name = e.name, note = e.reason, value = { core.human(e.size), "accent" },
      keys = { { "d", "remove", function() ask_remove({ e }) end,
                 all = { "D", function() ask_remove(state.scan and state.scan.listed or {}) end } } },
      detail = { { "facts", { "path", e.path }, { "pattern", e.pattern } }, { "text", e.reason, role = "dim" } },
    }
  end
  if res.in_use > 0 then
    out[#out + 1] = { "text", res.in_use .. " more match but are in use or changed lately: never listed.", role = "dim" }
  end
  for _, b in ipairs(res.bad or {}) do
    out[#out + 1] = { "text", "mem.leftovers refuses " .. b, role = "urgent" }
  end
  return out
end

local function status()
  if state.removing then return { "removing…", "accent" } end
  if state.scanning then return { "looking…", "dim" } end
  local res = state.scan
  if res and res.error then return { res.error, "urgent" } end
  if res and #res.listed > 0 then return { core.human(size_of(res.listed)) .. " to take back", "accent" } end
  return { "nothing to take back", "dim" }
end

refresh_screen = function()
  local s = state.screen
  if not s then return end
  local res = state.scan
  s:set { body = body(), status = status(),
          count = res and (#res.listed == 1 and "1 leftover" or #res.listed .. " leftovers") or false }
end

local function open()
  -- Already up: look again rather than open a second over it.
  if state.screen then
    poll()
    return rescan()
  end
  local this
  this = ranma.screen {
    title = "mem", filter = "names", detail = 4, options = true,
    status = status(),
    empty = "nothing to show yet",
    body = body(),
    keys = {
      { "r", "look again", function() rescan(); poll() end },
    },
    card = {
      { "d", "remove the selected leftover (asks first)" },
      { "D", "remove every leftover listed (asks first)" },
      { "r", "look at RAM, /tmp and the leftovers again" },
      { "o", "mem's options" },
    },
    -- Only this screen's own closing: another plugin's screen replacing it
    -- may tell us after a new one of ours is up.
    on_close = function()
      if state.screen == this then state.screen = nil end
      keep_timer()
    end,
  }
  state.screen = this
  keep_timer()
  poll()
  rescan()
end

ranma.on("user:mem_open", function() open() end)
ranma.command("mem", open, { desc = "RAM, /tmp, and the leftovers dead runs left there" })

-- --- heavy commands ---------------------------------------------------------

ranma.on("command_started", function(e)
  local below = ranma.get("mem.heavy_below")
  if below <= 0 or not e.command then return end
  local hit = core.heavy(e.command, core.list(ranma.get("mem.heavy")))
  if not hit then return end
  local m = meminfo()
  if not m or m.available >= below * GB then return end
  -- One toast for a burst of runs (a script starting several).
  local now = os.time()
  if now - state.last_toast < 30 then return end
  state.last_toast = now
  local text = "low on RAM for " .. hit .. ": " .. core.human(m.available) .. " available"
  local detail = state.tmp and ("/tmp holds " .. core.human(state.tmp.used) .. " · click for leftovers")
    or "click for /tmp's leftovers"
  local has = ranma.has and ranma.has("toast.detail")
  ranma.toast(has and text or (text .. " (" .. detail .. ")"), {
    urgent = m.available < ranma.get("mem.avail_urgent") * GB,
    detail = has and detail or nil,
    on_click = function() ranma.emit("mem_open") end,
  })
end)

-- An edit in the settings panel takes effect as it is made; saving reloads.
ranma.on("option_change", function(e)
  local key = tostring(e.key)
  if not key:match("^mem%.") then return end
  if key == "mem.interval" and state.timer then
    ranma.cancel(state.timer)
    state.timer = nil
    keep_timer()
  end
  if (key == "mem.leftovers" or key == "mem.min_age") and state.screen then rescan() end
  ranma.refresh_module(MODULE)
  refresh_screen()
end)
