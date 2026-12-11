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
--   lysten_hq_pick   the same, and put focus on the fleet monitor pane, where
--                    one key (1-9, a-z) jumps to that worker's session
--
-- Both only navigate. They find HQ by its pane labels (hq-monitor, hq-shell,
-- hq-orchestrator — set by bin/hq.sh open), never by a session name, and they
-- do nothing when HQ is not open or is found twice.

local HQ_LABELS = { ["hq-monitor"] = true, ["hq-shell"] = true, ["hq-orchestrator"] = true }

-- find_hq() -> { session_id, window_id, monitor_id } | nil, reason
local function find_hq()
  local listed = rex.call("session.list", {})
  local found = {}
  for _, s in ipairs(listed.sessions or {}) do
    local ok, res = pcall(rex.call, "session.list_blocks", { session_id = s.session_id })
    if ok and res then
      local hit
      for _, b in ipairs(res.blocks or {}) do
        if HQ_LABELS[b.label] and b.placement == "placed" then
          hit = hit or { session_id = s.session_id, window_id = b.window_id }
          if b.label == "hq-monitor" then
            hit.monitor_id = b.block_id
            hit.window_id = b.window_id
          end
        end
      end
      if hit then found[#found + 1] = hit end
    end
  end
  if #found == 0 then return nil, "Lysten HQ is not open (run bin/hq.sh open)" end
  if #found > 1 then return nil, "more than one session holds HQ panes; nothing was changed" end
  return found[1]
end

local function show(hq)
  local ok, err = pcall(rex.client.queue, "session.select",
    { session_id = hq.session_id, window_id = hq.window_id })
  return { session_id = hq.session_id, window_id = hq.window_id, monitor_id = hq.monitor_id,
           shown = ok, error = (not ok) and tostring(err) or nil }
end

rex.action({
  name = "lysten_hq_home",
  title = "Lysten HQ: Return to HQ",
  run = function()
    local hq, why = find_hq()
    if not hq then return { shown = false, error = why } end
    return show(hq)
  end,
})

rex.action({
  name = "lysten_hq_pick",
  title = "Lysten HQ: Pick a Worker",
  run = function()
    local hq, why = find_hq()
    if not hq then return { shown = false, error = why } end
    if hq.monitor_id then
      pcall(rex.call, "session.focus_block", { session_id = hq.session_id, block_id = hq.monitor_id })
    end
    return show(hq)
  end,
})

-- Keys are yours to choose; uncomment and adjust in your own init.lua:
-- rex.bind("ctrl+shift+h", "lysten_hq_home")
-- rex.bind("ctrl+shift+j", "lysten_hq_pick")
