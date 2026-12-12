-- hq/init.lua — Lysten HQ actions for Rex (LYS-805).
--
-- Install: add ONE line to your Rex config (~/.config/rex/init.lua, or the
-- file REX_CONFIG names), then reload the config (rex config reload):
--
--     dofile(os.getenv("HOME") .. "/code/agent-workflow/hq/init.lua")
--
-- Rollback: remove that line and reload. This file defines two actions and
-- binds no key by itself (see the commented lines at the end).
--
--   lysten_hq_home   show the HQ session in the app that ran the action
--   lysten_hq_pick   a native list of the fleet in the command palette
--                    (rex.ui.pick), attention-first; choosing a row focuses
--                    that worker's existing session and pane
--
-- Both only navigate, with one exception: lysten_hq_home opens HQ when it is
-- not open (bin/hq.sh home --open: the layout of bin/hq.sh open, a plain shell
-- and the monitor — no orchestrator is started). The list and every check come
-- from bin/hq.sh (the same read-only adapter the monitor uses); nothing here
-- dispatches, prompts, kills or writes. When the palette cannot show a list (an older app, no app,
-- `rex do` from a shell) lysten_hq_pick falls back to the terminal picker:
-- it shows HQ with focus on the monitor pane, where one key picks a worker.
--
-- HQ is found by its pane labels (hq-monitor, hq-shell, hq-orchestrator — set
-- by bin/hq.sh open), never by a session name.

-- The kit this file belongs to: LYSTEN_HQ_KIT, else the directory above hq/.
local function kit_root()
  local v = os.getenv("LYSTEN_HQ_KIT")
  if v and v:sub(1, 1) == "/" then return v end
  local src = (debug and debug.getinfo and debug.getinfo(1, "S").source) or ""
  local dir = src:match("^@?(/.*)/hq/[^/]+$")
  if dir then return dir end
  return (os.getenv("HOME") or "") .. "/code/agent-workflow"
end
local KIT = kit_root()

local POSIX_SHELLS = { zsh = true, bash = true, sh = true, dash = true, ksh = true }

-- hq(args, seconds, env) -> table | nil, message
-- Runs bin/hq.sh through a login shell (an action starts from the Rex
-- server's environment, which may lack python3 on PATH) and reads the one
-- JSON line that starts with {"hq": — anything a profile prints is skipped.
local function hq(args, seconds, env)
  local shell = os.getenv("SHELL") or ""
  if not POSIX_SHELLS[shell:match("([^/]+)$") or ""] then shell = "/bin/sh" end
  local argv = { shell, "-l", "-c", 'exec "$@"', "hq", KIT .. "/bin/hq.sh" }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  -- LYSTEN_HQ_ENV: an optional global table of environment variables for bin/hq.sh,
  -- set in the Rex config BEFORE the dofile line (e.g. FLEET_TASK_DIR for a scratch
  -- ledger). Unset in normal use: HQ then reads what the kit reads.
  local merged = {}
  if type(LYSTEN_HQ_ENV) == "table" then
    for k, v in pairs(LYSTEN_HQ_ENV) do
      if type(k) == "string" and type(v) == "string" then merged[k] = v end
    end
  end
  for k, v in pairs(env or {}) do merged[k] = v end
  local r, err = rex.exec(argv, { timeout = seconds, env = merged, stderr = false })
  if r == nil then return nil, "cannot run bin/hq.sh: " .. tostring(err) end
  if r.timed_out then return nil, "bin/hq.sh did not answer within " .. seconds .. "s" end
  for line in (r.stdout or ""):gmatch("[^\r\n]+") do
    if line:sub(1, 6) == '{"hq":' then
      local data = rex.json.decode(line)
      if type(data) == "table" then return data end
    end
  end
  return nil, "bin/hq.sh gave no answer (exit " .. tostring(r.code) .. "); try: " .. KIT .. "/bin/hq.sh doctor"
end

-- Ask the app that ran the action to show a session. Never raises: with no
-- app (rex do from a shell) the result says shown = false and why.
local function select_session(session_id, window_id)
  local a = { session_id = session_id }
  if type(window_id) == "string" and window_id ~= "" then a.window_id = window_id end
  local ok, err = pcall(rex.client.queue, "session.select", a)
  return ok, (not ok) and tostring(err) or nil
end

-- Find HQ (by its pane labels, through bin/hq.sh — an action can only call
-- into its own session, so the search is the CLI's) and show it. monitor =
-- true also focuses the monitor pane: that is the terminal picker. open =
-- true opens HQ first when it is not open (creating can wait on the open
-- lock, hence the longer limit).
local function go_home(monitor, open)
  local args = { "home", "--json", "--no-app" }
  if monitor then args[#args + 1] = "--monitor" end
  if open then args[#args + 1] = "--open" end
  local at, err = hq(args, open and 45 or 12)
  if not at then error("Lysten HQ: " .. err, 0) end
  if not at.ok then error("Lysten HQ: " .. tostring(at.error), 0) end
  local ok, qerr = select_session(at.session_id, at.window_id)
  return { session_id = at.session_id, window_id = at.window_id, monitor_id = at.monitor_id,
           opened = at.opened, shown = ok, error = qerr }
end

local function terminal_pick(reason)
  local res = go_home(true, false)
  res.picker = "terminal"
  res.fallback = reason
  return res
end

rex.action({
  name = "lysten_hq_home",
  title = "Lysten HQ: Return to HQ",
  category = "Lysten HQ",
  keywords = "fleet home orchestrator",
  description = "Show the HQ session; open it first if it is not open.",
  run = function()
    return go_home(false, true)
  end,
})

rex.action({
  name = "lysten_hq_pick",
  title = "Lysten HQ: Pick a Worker…",
  description = "List the fleet, attention first, and go to a worker's existing session. Read-only.",
  category = "Lysten HQ",
  keywords = "fleet worker task blocked review",
  -- task: skip the list and go to this client/slug.  terminal: use the monitor pane's picker.
  args = { task = "string?", terminal = "boolean?" },
  run = function(ctx, args)
    if args.terminal then return terminal_pick("asked") end
    local task = args.task
    if task == nil then
      if not (rex.ui and rex.ui.pick) then return terminal_pick("unsupported") end
      local data, err = hq({ "pick", "--json" }, 22)
      if not data then error("Lysten HQ: " .. err, 0) end
      if not data.ok then error("Lysten HQ: the ledger could not be read: " .. tostring(data.error), 0) end
      local items, nowhere, labels = {}, {}, {}
      for _, it in ipairs(data.items or {}) do
        items[#items + 1] = { id = it.id, title = it.title, subtitle = it.subtitle, detail = it.detail, icon = it.icon }
        if it.focusable == false then nowhere[it.id] = true end
        labels[it.id] = it.title
      end
      if #items == 0 then
        -- An empty fleet is a normal state, not a failure: the list says so and
        -- there is nothing to go to. Whatever is answered, nothing happens.
        local sub = "The fleet ledger has no open task. Return or Esc closes this."
        if type(data.note) == "string" and data.note ~= "" then sub = sub .. " [" .. data.note .. "]" end
        local _, why = rex.ui.pick({
          title = "Lysten HQ: no open tasks",
          placeholder = "Nothing to go to",
          items = { { id = "none", title = "No open tasks", subtitle = sub } },
        })
        return { picker = "native", tasks = 0, answer = why }
      end
      -- A row with no Rex session is listed (nothing is hidden) but is not a
      -- place to go: choosing one asks again, saying so, instead of failing.
      local title = data.title or "Lysten HQ: go to a worker"
      for _ = 1, 5 do
        -- Called directly (not through pcall): a prompt can only pause run itself.
        local choice, why = rex.ui.pick({
          title = title,
          placeholder = "Filter by task, issue, state…",
          items = items,
        })
        if choice == nil then
          if why == "cancelled" or why == "timeout" then return end
          return terminal_pick(why or "failed")   -- no_client, unsupported, busy, failed
        end
        if not nowhere[choice] then task = choice break end
        title = tostring(labels[choice] or choice) .. " has no Rex session to go to. Pick another, or Esc"
        -- the adapter's warning (rows cut at the display limit, odd lines) stays on screen
        if type(data.note) == "string" and data.note ~= "" then title = title .. " [" .. data.note .. "]" end
      end
      if task == nil then return end
    end
    -- The checks (still in the ledger, exact session and pane still exist) and
    -- the pane focus are bin/hq.sh's; the app step is this action's own client.
    local went, err = hq({ "goto", "--json", "--no-app", task }, 12, { HQ_REX_CLIENT = "none" })
    if not went then error("Lysten HQ: " .. err, 0) end
    if not went.ok then error("Lysten HQ: " .. tostring(went.error), 0) end
    local ok, qerr = select_session(went.session_id, went.window_id)
    return { picker = "native", task = went.label, session_id = went.session_id, block_id = went.block_id,
             window_id = went.window_id, shown = ok, error = qerr }
  end,
})

-- Keys are yours to choose; uncomment and adjust in your own init.lua:
-- rex.bind("ctrl+shift+h", "lysten_hq_home")
-- rex.bind("ctrl+shift+j", "lysten_hq_pick")
-- rex.bind("ctrl+shift+k", "lysten_hq_pick", { terminal = true })
