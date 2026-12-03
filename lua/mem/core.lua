-- mem.core: what mem.ranma decides, without ranma, so plain Lua can test it
-- (`lua5.4 tests/core.lua`). Reading /proc and running processes is the
-- plugin's; this file only parses what they said and judges it.

local M = {}

M.GB = 1024 * 1024 * 1024

-- /proc/meminfo, in bytes. MemAvailable, not MemFree: free leaves out the page
-- cache the kernel hands back on demand, so it reads low on a healthy box.
function M.meminfo(text)
  local out = {}
  for key, kb in (text or ""):gmatch("(%w+):%s+(%d+) kB") do
    out[key] = tonumber(kb) * 1024
  end
  if not out.MemTotal or not out.MemAvailable then return nil end
  return { total = out.MemTotal, available = out.MemAvailable, shmem = out.Shmem }
end

-- `df -B1 --output=used,size /tmp`: a header, then the two numbers.
function M.df(text)
  local used, size = (text or ""):match("\n%s*(%d+)%s+(%d+)")
  if not used then return nil end
  return { used = tonumber(used), size = tonumber(size) }
end

function M.human(bytes)
  if not bytes then return "?" end
  local units = { "B", "K", "M", "G", "T" }
  local v, i = bytes, 1
  while v >= 1024 and i < #units do v, i = v / 1024, i + 1 end
  if i == 1 then return string.format("%dB", v) end
  if v >= 100 then return string.format("%.0f%s", v, units[i]) end
  return string.format("%.1f%s", v, units[i])
end

-- "a, b ,c" -> { "a", "b", "c" }; empty items dropped.
function M.list(s)
  local out = {}
  for item in (s or ""):gmatch("[^,]+") do
    item = item:match("^%s*(.-)%s*$")
    if item ~= "" then out[#out + 1] = item end
  end
  return out
end

-- The first heavy pattern the command line holds, as plain text (no Lua
-- pattern: `test:e2e` and `--release` would be magic otherwise).
function M.heavy(command, patterns)
  if not command then return nil end
  for _, p in ipairs(patterns) do
    if command:find(p, 1, true) then return p end
  end
  return nil
end

-- The colour a reading earns: `warn` and `urgent` are thresholds, crossed
-- upwards (`/tmp` used) or, with `below`, downwards (RAM available).
function M.level(value, warn, urgent, below)
  if not value then return "dim" end
  local over = below and function(t) return value < t end or function(t) return value > t end
  if over(urgent) then return "urgent" end
  if over(warn) then return "accent" end
  return "normal"
end

-- How many literal characters a leftover pattern must start with. A pattern
-- such as `*` or `t*` would offer half of /tmp for removal.
M.PREFIX = 3

-- A leftover pattern (`lattice-playwright-<pid>`, `hako-e2e.*`) as an anchored
-- Lua pattern. `<pid>` is the owner's pid (digits), `*` any run of characters,
-- `?` one; everything else is literal. Returns the pattern and whether it
-- names a pid, or nil and why it is refused.
function M.glob(p)
  if p:find("/", 1, true) then return nil, "has a /: patterns name entries of /tmp itself" end
  local literal = p:match("^([^*?<]*)")
  if #literal < M.PREFIX then
    return nil, "starts with fewer than " .. M.PREFIX .. " plain characters"
  end
  local out, has_pid, i = { "^" }, false, 1
  while i <= #p do
    if p:sub(i, i + 4) == "<pid>" then
      if has_pid then return nil, "names <pid> twice" end
      out[#out + 1], has_pid, i = "(%d+)", true, i + 5
    else
      local c = p:sub(i, i)
      if c == "*" then out[#out + 1] = ".*"
      elseif c == "?" then out[#out + 1] = "."
      elseif c:match("%p") then out[#out + 1] = "%" .. c
      else out[#out + 1] = c end
      i = i + 1
    end
  end
  out[#out + 1] = "$"
  return table.concat(out), has_pid
end

-- The compiled patterns of an option's value, and the ones refused (with why).
function M.patterns(s)
  local ok, bad = {}, {}
  for _, p in ipairs(M.list(s)) do
    local lua, pid = M.glob(p)
    if lua then ok[#ok + 1] = { text = p, lua = lua, pid = pid }
    else bad[#bad + 1] = p .. ": " .. pid end
  end
  return ok, bad
end

-- Whether a name in /tmp is a leftover's: the pattern it matched and the pid
-- in it (or nil). Names that could step out of /tmp never match.
function M.match(name, patterns)
  if name == "" or name == "." or name == ".." or name:find("[/\n%z]") then return nil end
  for _, p in ipairs(patterns) do
    local cap = name:match(p.lua)
    if cap then
      return p, p.pid and tonumber(cap) or nil
    end
  end
  return nil
end

-- Whether one of the paths processes hold (their cwd, root or an open file:
-- readlink of /proc/*/{cwd,root,fd/*}) is the directory or under it.
function M.held(dir, targets)
  for _, t in ipairs(targets) do
    if t == dir or t:sub(1, #dir + 1) == dir .. "/" then return true end
  end
  return false
end

-- A directory whose owner died a moment ago may still be half-written by a
-- child that has not noticed: wait this long after its last change anyway.
M.GRACE = 60

-- Whether a leftover may be listed (and removed), and why.
--
-- e = { name, pid (from its name), marker (Kumiko's `.kumiko-run-root.json`
-- decoded, or nil), held (a process holds it), newest (its newest mtime,
-- seconds) }; env = { now, own_pidns, min_age (seconds), alive(pid),
-- started(pid) }.
--
-- The owner is alive -> never. It is known dead -> listed once quiet for
-- GRACE. Unknown (no pid, or a pid of another pid namespace) -> listed only
-- when nothing has changed inside for min_age. A pid that is reused reads as
-- alive, which keeps the directory: the safe way to be wrong.
function M.verdict(e, env)
  if e.held then return false, "in use: a process holds it open" end
  local age = env.now - (e.newest or env.now)
  local m = e.marker
  local owner, state
  local mpid = type(m) == "table" and tonumber(m.pid)
  if mpid and mpid == math.floor(mpid) and m.pidns and m.pidns == env.own_pidns then
    owner = math.tointeger(mpid)
    local start = env.started(owner)
    state = (start ~= nil and tostring(start) == tostring(m.start)) and "alive" or "dead"
    if state == "dead" and m.kept then state = "kept" end
  elseif type(m) == "table" then
    state = "unknown"
  elseif e.pid then
    owner = e.pid
    state = env.alive(owner) and "alive" or "dead"
  else
    state = "unknown"
  end
  if state == "alive" then return false, "in use: pid " .. owner .. " is running" end
  if state == "dead" then
    if age < M.GRACE then return false, "changed " .. age .. "s ago" end
    return true, "pid " .. owner .. " is gone"
  end
  -- Kept on purpose (KEEP_PLAYWRIGHT_DATA=1): a day, as Kumiko's own sweep.
  local need = state == "kept" and math.max(env.min_age, 24 * 3600) or env.min_age
  if age < need then return false, "no owner known, changed " .. M.ago(age) .. " ago" end
  return true, (state == "kept" and "kept, " or "no owner known, ") .. "quiet " .. M.ago(age)
end

function M.ago(s)
  s = math.max(0, math.floor(s))
  if s < 60 then return s .. "s" end
  if s < 3600 then return math.floor(s / 60) .. "m" end
  if s < 86400 then return math.floor(s / 3600) .. "h" end
  return math.floor(s / 86400) .. "d"
end

-- What the scan's shell prints: `N\t<pidns>`, `D\t<size>\t<newest>\t<path>`
-- per candidate, then `M\t<json>` when it holds a Kumiko run marker,
-- and `H\t<path>` per path a process holds under /tmp.
function M.scan_output(text)
  local out = { dirs = {}, held = {} }
  local last
  for line in (text or ""):gmatch("[^\n]+") do
    local tag, rest = line:match("^(%u)\t(.*)$")
    if tag == "N" then
      out.pidns = rest
    elseif tag == "D" then
      local size, newest, path = rest:match("^(%d*)\t([%d.]*)\t(.+)$")
      if path then
        -- No newest time (find could read nothing) stays nil, which the
        -- verdict takes for "changed just now": unknown is never old.
        local n = tonumber(newest)
        last = { size = tonumber(size) or 0, newest = n and n > 0 and math.floor(n) or nil }
        out.dirs[path] = last
      else
        last = nil
      end
    elseif tag == "M" then
      if last then last.marker = rest end
    elseif tag == "H" then
      out.held[#out.held + 1] = rest
    end
  end
  return out
end

return M
