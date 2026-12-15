-- Dungeon Route: step-by-step dungeon quest leveling route for WoW: Forever.
local ADDON, ns = ...

local DR = CreateFrame("Frame")
ns.DR = DR

local quests, legs = {}, {}
local route = {}          -- flat list of {leg=, s=, key=}
local current             -- index into route
local lastWaypointKey, tomtomUid
local playerClass, playerLevel
local db, cdb

-- XP needed for each level (WoW: Forever uses the original curve)
local XP_FOR = { 400, 900, 1400, 2100, 2800, 3600, 4500, 5400, 6500, 7600, 8800, 10100, 11400, 12900, 14400,
  15900, 17400, 18900, 20400, 22100, 23700, 25400, 27100, 28900, 30700, 32700, 34600, 36600, 38700, 40800,
  43000, 45300, 47600, 49900, 52300, 54800, 57300, 59800, 62400, 65100, 67800, 70600, 73400, 76200, 79100,
  82000, 85000, 88000, 91100, 94200, 97400, 100600, 103800, 107100, 110500, 113900, 117300, 120800, 124300 }

local activeRun          -- {name=, start=, xp=, level=} while inside a dungeon
local lastXP, lastMax, lastLevel

local function msg(text)
  DEFAULT_CHAT_FRAME:AddMessage("|cffffcc00Dungeon Route:|r " .. tostring(text))
end

-- short feedback for button presses: shown briefly in the middle of the screen (like the game's
-- "not enough mana" text) instead of the chat, so pressing a button many times does not fill the chat.
-- Without that frame it goes to the chat, but the same line only once in 10 seconds.
local lastNotice, lastNoticeAt
local function notice(text)
  if UIErrorsFrame and UIErrorsFrame.AddMessage then
    UIErrorsFrame:AddMessage("Dungeon Route: " .. tostring(text), 1, 0.82, 0)
    return
  end
  local now = GetTime and GetTime() or 0
  if text == lastNotice and lastNoticeAt and now - lastNoticeAt < 10 then return end
  lastNotice, lastNoticeAt = text, now
  msg(text)
end

----------------------------------------------------------------------
-- Quest state helpers (modern C_QuestLog first, classic API as fallback)
----------------------------------------------------------------------
local function TurnedIn(id)
  if cdb and cdb.turnedIn[id] then return true end
  if C_QuestLog and C_QuestLog.IsQuestFlaggedCompleted then
    return C_QuestLog.IsQuestFlaggedCompleted(id) and true or false
  end
  if IsQuestFlaggedCompleted then return IsQuestFlaggedCompleted(id) and true or false end
  return false
end

local function LogIndex(id)
  if C_QuestLog and C_QuestLog.GetLogIndexForQuestID then
    local i = C_QuestLog.GetLogIndexForQuestID(id)
    if i and i > 0 then return i end
    return nil
  end
  if GetNumQuestLogEntries and GetQuestLogTitle then
    for i = 1, GetNumQuestLogEntries() do
      local qid = select(8, GetQuestLogTitle(i))
      if qid == id then return i end
    end
  end
  return nil
end

local function ObjectivesDone(id)
  local i = LogIndex(id)
  if not i then return false end
  if C_QuestLog and C_QuestLog.IsComplete then return C_QuestLog.IsComplete(id) and true or false end
  if IsQuestComplete then return IsQuestComplete(id) and true or false end
  if GetQuestLogTitle then
    local complete = select(6, GetQuestLogTitle(i))
    return complete == 1 or complete == true
  end
  return false
end

local function Accepted(id) return TurnedIn(id) or LogIndex(id) ~= nil end
local function Finished(id) return TurnedIn(id) or ObjectivesDone(id) end

local function ClassOk(id)
  local q = quests[id]
  if not q then return false end
  if q.race then   -- race-only class quests (Elune's Grace, Arcane Feedback...): checked with the client's race name
    local me, ok = select(2, UnitRace("player")), false
    for _, r in ipairs(q.race) do if r == me then ok = true break end end
    if not ok then return false end
  end
  if not q.cls then return true end
  for _, c in ipairs(q.cls) do
    if c:upper() == playerClass then return true end
  end
  return false
end

local function QName(id) return quests[id] and quests[id].n or ("Quest " .. id) end

-- objective lines of a quest in your log: { {text, done}, ... }, or nil when it is not in the log
local function Objectives(id)
  local out = {}
  if C_QuestLog and C_QuestLog.GetQuestObjectives then
    local ok, objs = pcall(C_QuestLog.GetQuestObjectives, id)
    if ok and type(objs) == "table" and #objs > 0 then
      for _, o in ipairs(objs) do out[#out + 1] = { o.text or "", o.finished } end
      return out
    end
  end
  local li = LogIndex(id)
  if li and GetNumQuestLeaderBoards and GetQuestLogLeaderBoard then
    for j = 1, GetNumQuestLeaderBoards(li) or 0 do
      local t, _, fin = GetQuestLogLeaderBoard(j, li)
      out[#out + 1] = { t or "", fin }
    end
  end
  return out
end

----------------------------------------------------------------------
-- Route building
----------------------------------------------------------------------
local function StepIds(s)
  local out = {}
  for _, id in ipairs(s.ids) do
    if ClassOk(id) then out[#out + 1] = id end
  end
  return out
end

----------------------------------------------------------------------
-- Dungeon prep quests: a dungeon's own quests and their lead-up chains.
-- These are never skipped for being outleveled while the dungeon is still
-- "live" (see DungeonLive).
----------------------------------------------------------------------
local prepOf = {}      -- quest id -> dungeon key
local prepIds = {}     -- dungeon key -> { ids }
local prepTop = {}     -- dungeon key -> highest level it stays on the route
local liveCache        -- dungeon key -> true/false, cleared on each refresh

local function DungeonKey(leg)
  if leg.dungeon then return leg.dungeon end
  for _, s in ipairs(leg.steps) do
    if s.k == "run" then return leg.name end
  end
  return nil
end

-- runOnly: take only the dungeon's own quests (questing plans also hold other turn-ins
-- in their dungeon legs); the faction route's dungeon legs list exactly the prep quests
local function IndexPrep(sourceLegs, runOnly)
  for _, leg in ipairs(sourceLegs) do
    local key = DungeonKey(leg)
    if key then
      prepIds[key] = prepIds[key] or {}
      -- highest level the dungeon stays on the route: its level range, or 3 levels past the
      -- level the route plans it for, so a player ahead of the plan keeps its prep quests
      local top = math.max(leg.lv and leg.lv[2] or 0, (leg.target or 0) + 3)
      if top > (prepTop[key] or 0) then prepTop[key] = top end
      for _, s in ipairs(leg.steps) do
        for _, id in ipairs((not runOnly or s.k == "run") and s.ids or {}) do
          if not prepOf[id] then
            prepOf[id] = key
            table.insert(prepIds[key], id)
          end
        end
      end
    end
  end
end

-- A dungeon is live (on the route, prep quests protected) while you are not above its
-- level range, or at most 6 above while one of its quests is in your log right now.
-- Above its range, a dungeon you have nothing picked up for is dropped, even if you did
-- some of its quests before. Quests turned in long ago do not keep it.
local function DungeonLive(key)
  -- you jumped back to this dungeon from the Route list: keep it on the route whatever your level
  if cdb and cdb.forced and cdb.forced[key] then return true end
  liveCache = liveCache or {}
  if liveCache[key] ~= nil then return liveCache[key] end
  local level, top = UnitLevel("player") or 1, prepTop[key] or 0
  local live = level <= top
  if not live and level <= top + 6 then
    for _, id in ipairs(prepIds[key] or {}) do
      if ClassOk(id) and LogIndex(id) and not TurnedIn(id) then live = true break end
    end
  end
  liveCache[key] = live
  return live
end

-- true for a quest the route must not skip: prep for a live dungeon and not turned in yet
local function MustDo(id)
  local key = prepOf[id]
  return key ~= nil and not TurnedIn(id) and DungeonLive(key)
end

local function BuildRoute()
  route = {}
  liveCache = nil
  for _, leg in ipairs(legs) do
    for _, s in ipairs(leg.steps) do s.ids = s.ids or {} end
  end
  local level = UnitLevel("player") or 1
  for _, leg in ipairs(legs) do
    local key = DungeonKey(leg)
    local tooLow
    if key then
      -- dungeon legs follow the dungeon: dropped once you are above its range with nothing in your log
      tooLow = not DungeonLive(key) and not db.showAll
    else
      tooLow = leg.lv and (leg.lv[2] + 3 < level) and not db.showAll
    end
    -- never drop a questing leg that still holds prep quests for a live dungeon
    if tooLow and not key then
      for _, s in ipairs(leg.steps) do
        for _, id in ipairs(s.ids) do
          if ClassOk(id) and MustDo(id) then tooLow = false break end
        end
        if not tooLow then break end
      end
    end
    -- a dungeon stop where none of the quests fit this class (e.g. a Warlock-only visit) is left out
    local hasRun, anyOk = false, false
    for _, s in ipairs(leg.steps) do
      if s.k == "run" then
        hasRun = true
        for _, id in ipairs(s.ids) do if ClassOk(id) then anyOk = true end end
      end
    end
    if hasRun and not anyOk then tooLow = true end
    -- class legs (e.g. Paladin: Verigan's Fist) only for that class
    if leg.clsq and not ClassOk(leg.clsq) then tooLow = true end
    if not tooLow then
      -- pick one quest per alternative group: one already started/done, else the first that fits the class
      local chosen = {}
      for _, s in ipairs(leg.steps) do
        if s.grp and s.k == "accept" and ClassOk(s.ids[1]) then
          local id = s.ids[1]
          if chosen[s.grp] == nil or (Accepted(id) and not Accepted(chosen[s.grp])) then
            chosen[s.grp] = id
          end
        end
      end
      for i, s in ipairs(leg.steps) do
        local keep = true
        if s.grp then keep = chosen[s.grp] == s.ids[1] end
        local noIds = s.k == "go" or s.k == "grind"
        local ids = noIds and {} or StepIds(s)
        if keep and (noIds or #ids > 0) then
          route[#route + 1] = {
            leg = leg, s = s, ids = ids,
            key = leg.name .. "|" .. s.k .. "|" .. table.concat(s.ids, ",") .. "|" .. i,
          }
        end
      end
    end
  end
end

----------------------------------------------------------------------
-- Step completion
----------------------------------------------------------------------
local function InDungeonName(inst, name)
  local a = (inst or ""):lower():gsub("^the ", "")
  local b = (name or ""):lower():gsub("^the ", ""):gsub(":.*$", "")
  if a == "" or b == "" then return false end
  return a:find(b, 1, true) ~= nil or b:find(a, 1, true) ~= nil
end

local function InDungeon(name)
  if not IsInInstance or not IsInInstance() then return false end
  return InDungeonName(GetInstanceInfo and GetInstanceInfo() or "", name)
end

local function LegQuestsDone(leg)
  for _, s in ipairs(leg.steps) do
    if s.k == "run" then
      for _, id in ipairs(s.ids) do
        if ClassOk(id) and not Finished(id) then return false end
      end
      return true
    end
  end
  return false
end

-- quest ids of a step that still count. Plain questing you have clearly outleveled
-- (3+ levels) drops out unless it is in your log; dungeon prep quests never do.
local function LiveIds(r)
  local k = r.s.k
  if not (r.s.lvl and k ~= "go" and k ~= "run" and (UnitLevel("player") or 1) >= r.s.lvl + 3) then
    return r.ids
  end
  local out = {}
  for _, id in ipairs(r.ids) do
    if LogIndex(id) or MustDo(id) then out[#out + 1] = id end
  end
  return out
end

-- your level with the fraction of the bar: 14.5 = halfway through level 14
local function LevelNow()
  local level = UnitLevel("player") or 1
  local max = UnitXPMax and UnitXPMax("player") or 0
  if max and max > 0 then return level + (UnitXP("player") or 0) / max end
  return level
end

-- dev52: a repeat target within a tenth of a whole level is that level ("until level 15", not
-- "until 98% into level 14"); the difference is a few hundred XP
local function UntilLv(s)
  local u = s["until"] or 0
  local w = math.floor(u + 0.5)
  if math.abs(u - w) <= 0.1 then return w end
  return u
end

local function StepDone(r)
  if cdb.done[r.key] then return true end
  local k = r.s.k
  local ids = LiveIds(r)
  if #ids == 0 and #r.ids > 0 then return true end
  if k == "accept" or k == "inside" then
    for _, id in ipairs(ids) do if not Accepted(id) then return false end end
    return true
  elseif k == "do" or k == "run" then
    for _, id in ipairs(ids) do if not Finished(id) then return false end end
    return true
  elseif k == "turnin" then
    for _, id in ipairs(ids) do if not TurnedIn(id) then return false end end
    return true
  elseif k == "go" then
    return InDungeon(r.s.who ~= "" and r.s.who or r.leg.name) or LegQuestsDone(r.leg)
  elseif k == "loot" then
    for _, id in ipairs(ids) do
      if Finished(id) or TurnedIn(id) then return true end
    end
    return r.s.item ~= nil and GetItemCount ~= nil and GetItemCount(r.s.item) >= (r.s.count or 1)
  elseif k == "grind" then
    -- "until" may be a fraction (dev30: 14.72 = 72% into level 14)
    return LevelNow() >= UntilLv(r.s) - 0.001
  end
  return false
end

-- XP from level 1 to a level with a fraction (14.5 = halfway through 14)
local function XPAt(lf)
  local l = math.floor(lf)
  local x = 0
  for i = 1, l - 1 do x = x + (XP_FOR[i] or 0) end
  return x + (lf - l) * (XP_FOR[l] or 0)
end
ns.XPAt = XPAt

local function FindCurrent()
  current = nil
  liveCache = nil
  -- at the level cap (60) the leveling route is finished
  if (ns.maxLevel or 40) >= 60 and (UnitLevel("player") or 1) >= ns.maxLevel then return end
  for i, r in ipairs(route) do
    if not StepDone(r) then current = i; return end
  end
end

----------------------------------------------------------------------
-- Text for a step
----------------------------------------------------------------------
local function Names(ids)
  local t = {}
  for _, id in ipairs(ids) do t[#t + 1] = QName(id) end
  return table.concat(t, ", ")
end

local function Where(s)
  if not s.who or s.who == "" then return "" end
  local w = s.who
  if s.z and s.z ~= "" then w = w .. " - " .. s.z end
  if s.x then w = w .. string.format(" (%.1f, %.1f)", s.x, s.y) end
  return w
end

----------------------------------------------------------------------
-- Repeat steps: pick the dungeon with the most XP per hour for you
----------------------------------------------------------------------
-- XP per hour and XP per run from your measured runs within 2 levels of your level
local function Rate(name, level)
  local runs = db.runs and db.runs[name]
  if not runs then return nil end
  local xp, mins, n = 0, 0, 0
  for _, r in ipairs(runs) do
    if math.abs((r.lvl or level) - level) <= 2 and (r.min or 0) > 0 then
      xp, mins, n = xp + r.xp, mins + r.min, n + 1
    end
  end
  if n == 0 then return nil end
  return xp / mins * 60, xp / n, n
end

-- dev53: until a dungeon is measured, guess what one run gives: kills per full run (elites and trash, a
-- rough pug clear) x2 for elites x1.4 group bonus / 5 players, mob level = middle of the dungeon's range,
-- x0.6 (Forever pays 60% of Classic kill XP in dungeons since 8 Nov). Same model as tools/dev18/route_sim.py.
local RUN_KILLS = { ["Alcaz Prison"] = 150, ["Blackfathom Deeps"] = 150, ["Blackmaw Hold"] = 180, ["Blackrock Depths"] = 440, ["Blackrock Spire"] = 240, ["City of Dalaran"] = 140, ["Dire Maul"] = 360, ["Excavation Site: Wetlands"] = 130, ["Gnomeregan"] = 220, ["Krol'dok Stronghold"] = 150, ["Maraudon"] = 280, ["Razorfen Downs"] = 170, ["Razorfen Kraul"] = 170, ["Scarlet Monastery"] = 440, ["Scholomance"] = 280, ["Shadowfang Keep"] = 140, ["Stratholme"] = 340, ["Sunken Temple"] = 260, ["The Deadmines"] = 140, ["The Drowned City"] = 140, ["The Hall of Thanes"] = 90, ["The Shaper's Terrace"] = 160, ["The Stockade"] = 120, ["Uldaman"] = 220, ["Zul'Farrak"] = 240 }
local function MobXP(p, m)
  local base = 45 + 5 * p
  if m >= p then return base * (1 + 0.05 * math.min(m - p, 4)) end
  local zd = 17
  for _, t in ipairs({ { 7, 5 }, { 9, 6 }, { 11, 7 }, { 15, 8 }, { 19, 9 }, { 29, 11 }, { 39, 12 }, { 44, 13 }, { 49, 14 }, { 54, 15 }, { 59, 16 } }) do
    if p <= t[1] then zd = t[2] break end
  end
  return math.max(0, base * (1 - (p - m) / zd))
end
local function EstRunXP(o, level)
  if not (o and o.lo and o.hi) then return nil end
  -- minus 20% on purpose (user): better to plan a run too many than to come up short
  return (RUN_KILLS[o.n] or 100) * 2 * 1.4 / 5 * MobXP(level, (o.lo + o.hi) / 2) * 0.6 * 0.8
end
ns.EstRunXP = EstRunXP

local LegTitle
local function Pick(s, atLevel)
  if not s.opts or #s.opts == 0 then return { n = s.who, z = s.z, m = s.m, x = s.x, y = s.y } end
  local level = atLevel or UnitLevel("player") or 1
  local cands = {}
  for _, o in ipairs(s.opts) do
    -- fits your level, or you have already run it near your level (then it is clearly doable)
    if (o.lo <= level + 1 and level + 1 <= o.hi) or Rate(o.n, level) then cands[#cands + 1] = o end
  end
  if #cands == 0 then cands = s.opts end
  local best, bestRate
  for _, o in ipairs(cands) do
    local rate = Rate(o.n, level)
    if rate and (not bestRate or rate > bestRate) then best, bestRate = o, rate end
  end
  if not best then
    -- nothing measured yet: the dungeon whose mobs sit a few levels above you gives the most XP per kill
    for _, o in ipairs(cands) do
      local d = math.abs((o.lo + o.hi) / 2 - (level + 3))
      if not best or d < math.abs((best.lo + best.hi) / 2 - (level + 3)) then best = o end
    end
  end
  return best, cands
end

local inList = false -- true while writing the "Next" list: plain text, no live status

local function StepText(r)
  local s, ids = r.s, LiveIds(r)
  if #ids == 0 then ids = r.ids end
  if s.k == "accept" then return "Accept: " .. Names(ids), Where(s)
  elseif s.k == "do" then
    -- live progress from your quest log; the quest text when there is nothing to count
    local objs = {}
    for _, id in ipairs(ids) do
      local live = Objectives(id)
      if #live > 0 then
        if #ids > 1 then objs[#objs + 1] = "|cffffffff" .. QName(id) .. "|r" end
        for _, o in ipairs(live) do
          objs[#objs + 1] = (o[2] and "|cff00ff00" or "|cffffffff") .. "  " .. o[1] .. "|r"
        end
      else
        local q = quests[id]
        if Finished(id) then objs[#objs + 1] = "|cff00ff00" .. QName(id) .. ": done|r"
        elseif q and q.o then objs[#objs + 1] = q.o end
      end
    end
    local where = s.z and s.z ~= "" and s.x and string.format("Around %s (%.1f, %.1f)\n", s.z, s.x, s.y) or ""
    return "Complete: " .. Names(ids), where .. table.concat(objs, "\n")
  elseif s.k == "turnin" and inList then
    return "Turn in: " .. Names(ids), Where(s)
  elseif s.k == "turnin" then
    -- safety net: never send you to hand in a quest whose objectives are not done yet
    local open = {}
    for _, id in ipairs(ids) do
      if Accepted(id) and not Finished(id) then
        local live = Objectives(id)
        local left = false
        for _, o in ipairs(live) do if not o[2] then left = true end end
        if left then
          open[#open + 1] = "|cffffffff" .. QName(id) .. "|r"
          for _, o in ipairs(live) do
            open[#open + 1] = (o[2] and "|cff00ff00" or "|cffffffff") .. "  " .. o[1] .. "|r"
          end
        end
      end
    end
    if #open > 0 then
      return "Finish first, then turn in: " .. Names(ids), table.concat(open, "\n")
    end
    local ready = true
    for _, id in ipairs(ids) do if not Finished(id) then ready = false end end
    return "Turn in: " .. Names(ids) .. (ready and "  |cff00ff00(ready)|r" or ""), Where(s)
  elseif s.k == "go" then
    local where = s.z ~= "" and ("Entrance: " .. Where({who = s.z, x = s.x, y = s.y})) or ""
    if inList then return "Go to " .. r.leg.name, where end
    -- check: every quest of this dungeon in your log or done (inside pickups come later)
    local inside, missing, n = {}, {}, 0
    for _, x in ipairs(r.leg.steps) do
      if x.k == "inside" then for _, id in ipairs(x.ids) do inside[id] = true end end
    end
    for _, x in ipairs(r.leg.steps) do
      if x.k == "run" then
        for _, id in ipairs(x.ids) do
          if ClassOk(id) and not inside[id] then
            n = n + 1
            if not Accepted(id) then missing[#missing + 1] = QName(id) end
          end
        end
      end
    end
    local check
    if #missing > 0 then
      check = "|cffff8000Not in your log yet: " .. table.concat(missing, ", ") .. " (press Back to go get them)|r"
    elseif n > 0 then
      check = string.format("|cff00ff00All %d quests to bring are in your log.|r", n)
    end
    return "Go to " .. r.leg.name, where .. (check and ((where ~= "" and "\n" or "") .. check) or "")
  elseif s.k == "loot" then
    local have = GetItemCount and s.item and GetItemCount(s.item) or 0
    local n = s.count or 1
    return string.format("Loot: %s%s", s.who, n > 1 and string.format(" (%d/%d)", have, n) or ""),
      string.format("In %s, for %s. %s", s.z or "?", Names(ids), s.note or "")
  elseif s.k == "inside" then return "Inside, pick up: " .. Names(ids), "Starts from an NPC or a dropped item in the dungeon"
  elseif s.k == "grind" then
    local target = UntilLv(s)
    local level = UnitLevel("player") or 1
    local need = math.max(0, math.floor(XPAt(target) - XPAt(LevelNow()) + 0.5))
    local best, cands = Pick(s)
    local rate, perRun = Rate(best.n, level)
    local info
    if rate then
      info = string.format("Best XP for you: %d XP/hour, about %d more runs.", rate, math.ceil(need / math.max(perRun, 1)))
    else
      local est = EstRunXP(best, level)
      if est and est > 0 and need > 0 then
        local runs = math.max(1, math.ceil(need / est))
        info = string.format("Not measured yet; picked by mob level. Estimate: about %d run%s (~%d XP each).",
          runs, runs == 1 and "" or "s", math.floor(est / 50 + 0.5) * 50)
      else
        info = "Not measured yet; picked by mob level."
      end
    end
    local others = {}
    for _, o in ipairs(cands or {}) do
      if o ~= best and o.n ~= best.n then
        local r2 = Rate(o.n, level)
        others[#others + 1] = o.n .. (r2 and string.format(" %d XP/hour", r2) or " (not measured, try one run)")
      end
    end
    if #others > 0 then info = info .. "\nOther options: " .. table.concat(others, ", ") end
    local untilText = (target == math.floor(target)) and string.format("level %d", target)
      or string.format("%d%% into level %d", math.floor((target - math.floor(target)) * 100 + 0.5), math.floor(target))
    return string.format("Repeat %s until %s", best.n, untilText),
      string.format("%d XP to go. %s", need, info)
  elseif s.k == "run" then
    local lines = {}
    for _, id in ipairs(ids) do
      lines[#lines + 1] = (Finished(id) and "|cff00ff00" or "|cffffffff") .. QName(id) .. "|r"
    end
    return "Finish the quests in " .. r.leg.name, table.concat(lines, "\n")
  end
  return s.k, ""
end

----------------------------------------------------------------------
-- Built-in arrow: points to the current step, no other addon needed
----------------------------------------------------------------------
local arrow = CreateFrame("Frame", "DungeonRouteArrow", UIParent)
arrow:SetSize(84, 84)
arrow:SetPoint("TOP", UIParent, "TOP", 0, -140)
arrow:SetMovable(true)
arrow:EnableMouse(true)
arrow:RegisterForDrag("LeftButton")
arrow:SetClampedToScreen(true)
arrow:SetScript("OnDragStart", arrow.StartMoving)
arrow:SetScript("OnDragStop", function(self)
  self:StopMovingOrSizing()
  local p, _, rp, x, y = self:GetPoint()
  db.arrowPos = { p, rp, x, y }
end)
local arrowTex = arrow:CreateTexture(nil, "ARTWORK")
arrowTex:SetAllPoints()
-- our own sharp arrow (Arrow.tga, 256x256, white so it can be tinted); the minimap arrow if it is missing
-- glass arrow: a white body we tint green to red, plus an untinted shine layer on top
local arrowShine = arrow:CreateTexture(nil, "OVERLAY")
arrowShine:SetAllPoints()
-- dev32/dev33: a 3D crystal-glass arrow pre-rendered at 64 angles (8x8 sheet of 128px cells): body we tint + untinted shine,
-- outline and shadow. The flat Arrow.tga is the fallback.
local SHEET_N, SHEET_COLS = 64, 8
local arrowSheet = arrowTex:SetTexture("Interface\\AddOns\\DungeonRoute\\ArrowSheet") ~= false
  and arrowShine:SetTexture("Interface\\AddOns\\DungeonRoute\\ArrowSheetShine") ~= false
if arrowSheet then
  arrowTex:SetTexCoord(0, 1 / SHEET_COLS, 0, 1 / SHEET_COLS)
  arrowShine:SetTexCoord(0, 1 / SHEET_COLS, 0, 1 / SHEET_COLS)
elseif arrowTex:SetTexture("Interface\\AddOns\\DungeonRoute\\Arrow") == false then
  arrowTex:SetTexture("Interface\\Minimap\\MinimapArrow")
  arrowShine:Hide()
elseif arrowShine:SetTexture("Interface\\AddOns\\DungeonRoute\\ArrowShine") == false then
  arrowShine:Hide()
end
arrowShine.ok = arrowShine:IsShown()
-- point the arrow: rel = radians counter-clockwise from straight ahead
local function TurnArrow(rel)
  if arrowSheet then
    local i = math.floor(((rel % (2 * math.pi)) / (2 * math.pi)) * SHEET_N + 0.5) % SHEET_N
    local c, r = i % SHEET_COLS, math.floor(i / SHEET_COLS)
    local l, t = c / SHEET_COLS, r / SHEET_COLS
    arrowTex:SetTexCoord(l, l + 1 / SHEET_COLS, t, t + 1 / SHEET_COLS)
    arrowShine:SetTexCoord(l, l + 1 / SHEET_COLS, t, t + 1 / SHEET_COLS)
  else
    arrowTex:SetRotation(rel)
    arrowShine:SetRotation(rel)
  end
end

local function ShowArrowTex(on)
  if on then arrowTex:Show() else arrowTex:Hide() end
  if on and arrowShine.ok then arrowShine:Show() else arrowShine:Hide() end
end
local arrowTitle = arrow:CreateFontString(nil, "OVERLAY", "GameFontNormal")
arrowTitle:SetPoint("BOTTOM", arrow, "TOP", 0, 2)
arrowTitle:SetWidth(260)
local arrowDist = arrow:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
arrowDist:SetPoint("TOP", arrow, "BOTTOM", 0, -2)
arrow:Hide()
local target -- { m, x, y, title }

-- world position of a point on a map (yards), plus the map's east and north directions in world space
local function World(m, x, y)
  if not (C_Map and C_Map.GetWorldPosFromMapPos and CreateVector2D) then return nil end
  local cont, w = C_Map.GetWorldPosFromMapPos(m, CreateVector2D(x, y))
  if not cont or not w then return nil end
  return cont, w.x, w.y
end

local function PlayerWorld()
  if not (C_Map and C_Map.GetBestMapForUnit and C_Map.GetPlayerMapPosition) then return nil end
  local m = C_Map.GetBestMapForUnit("player")
  if not m then return nil end
  local pos = C_Map.GetPlayerMapPosition(m, "player")
  if not pos then return nil end
  local px, py = pos:GetXY()
  local cont, wx, wy = World(m, px, py)
  if not cont then return nil end
  -- directions on this map: east = map x up, north = map y down
  local _, ex, ey = World(m, px + 0.01, py)
  local _, nx, ny = World(m, px, py - 0.01)
  if not ex or not nx then return nil end
  return cont, wx, wy, ex - wx, ey - wy, nx - wx, ny - wy
end

----------------------------------------------------------------------
-- dev38: travel planner. With the flight paths you know, boats, the tram and portals, the arrow points at
-- the first stop of the fastest way to the step ("Fly from Stormwind to Sentinel Hill", "Take the boat to
-- Auberdine"). Flight paths you know are read when you open a flight master's map.
----------------------------------------------------------------------
local RUN_SPEED, FLY_SPEED = 7, 30
local travelNodes
local function BuildTravel()
  if travelNodes ~= nil then return travelNodes end
  travelNodes = false
  local T = ns.travel
  if not T or not (C_Map and C_Map.GetWorldPosFromMapPos) then return travelNodes end
  local nodes = {}
  for _, f in ipairs(T.fp) do
    local c, wx, wy = World(f.m, f.x / 100, f.y / 100)
    if c then nodes[#nodes + 1] = { kind = "fp", n = f.n, npc = f.npc, c = c, wx = wx, wy = wy } end
  end
  for _, l in ipairs(T.links) do
    local ca, ax, ay = World(l.a.m, l.a.x / 100, l.a.y / 100)
    local cb, bx, by = World(l.b.m, l.b.x / 100, l.b.y / 100)
    if ca and cb then
      local A = { kind = l.kind, n = l.a.n, c = ca, wx = ax, wy = ay, secs = l.secs }
      local B = { kind = l.kind, n = l.b.n, c = cb, wx = bx, wy = by, secs = l.secs }
      A.to, B.to = B, A
      nodes[#nodes + 1] = A; nodes[#nodes + 1] = B
    end
  end
  travelNodes = nodes
  return nodes
end

-- flight paths you start with, until you have opened a flight master's map once
local HOME_FP = { Human = "Stormwind", Dwarf = "Ironforge", Gnome = "Ironforge", NightElf = "Rut'theran Village" }
local function KnownFP(name)
  if cdb.taxi and next(cdb.taxi) then return cdb.taxi[name] == true end
  return HOME_FP[select(2, UnitRace("player")) or ""] == name
end

-- read which flight paths you know from the open flight map
local function LearnTaxi()
  local nodes = BuildTravel()
  if not nodes then return end
  cdb.taxi = cdb.taxi or {}
  local list = {}
  local mapID = GetTaxiMapID and GetTaxiMapID()
  if C_TaxiMap and C_TaxiMap.GetAllTaxiNodes and mapID then
    local unreach = Enum and Enum.FlightPathState and Enum.FlightPathState.Unreachable or 2
    for _, t in ipairs(C_TaxiMap.GetAllTaxiNodes(mapID) or {}) do
      list[#list + 1] = { name = t.name or "", known = t.state ~= unreach }
    end
  elseif NumTaxiNodes and TaxiNodeName then
    for i = 1, NumTaxiNodes() do
      local tp = TaxiNodeGetType and TaxiNodeGetType(i)
      list[#list + 1] = { name = TaxiNodeName(i) or "", known = tp == "CURRENT" or tp == "REACHABLE" }
    end
  end
  local learned = 0
  for _, t in ipairs(list) do
    local tn = t.name:match("^([^,]+)") or t.name
    for _, n in ipairs(nodes) do
      if n.kind == "fp" and (n.n == tn or n.n:find(tn, 1, true) or tn:find(n.n, 1, true)) then
        if t.known and not cdb.taxi[n.n] then learned = learned + 1 end
        cdb.taxi[n.n] = t.known or nil
      end
    end
  end
  return learned
end
ns.LearnTaxi = LearnTaxi

local function Dist(a, b) return math.sqrt((a.wx - b.wx) ^ 2 + (a.wy - b.wy) ^ 2) end

-- fastest way from (pc, px, py) to (tc, tx, ty); nil when walking straight there is about as fast
local function PlanTravel(pc, px, py, tc, tx, ty)
  local nodes = BuildTravel()
  if not nodes then return nil end
  local run = RUN_SPEED * (((UnitLevel("player") or 1) >= 40) and 1.6 or 1)
  local start, goal = { c = pc, wx = px, wy = py }, { c = tc, wx = tx, wy = ty }
  local direct = (pc == tc) and Dist(start, goal) / run or math.huge
  local use = {}
  for _, n in ipairs(nodes) do
    if n.kind ~= "fp" or KnownFP(n.n) then use[#use + 1] = n end
  end
  local dist, prev, via, done = {}, {}, {}, {}
  for _, n in ipairs(use) do dist[n] = (n.c == pc) and Dist(start, n) / run or math.huge end
  local best, last = direct, nil
  while true do
    local u, du = nil, math.huge
    for _, n in ipairs(use) do
      if not done[n] and dist[n] < du then u, du = n, dist[n] end
    end
    if not u then break end
    done[u] = true
    if u.c == tc then
      local t = du + Dist(u, goal) / run
      if t < best then best, last = t, u end
    end
    local function relax(v, t, how)
      if not done[v] and du + t < dist[v] then dist[v], prev[v], via[v] = du + t, u, how end
    end
    if u.to then relax(u.to, u.secs, u.kind) end
    for _, v in ipairs(use) do
      if v ~= u and v.c == u.c then
        relax(v, Dist(u, v) / run, "walk")
        if u.kind == "fp" and v.kind == "fp" then relax(v, Dist(u, v) * 1.3 / FLY_SPEED + 20, "fly") end
      end
    end
  end
  -- dev43: take it when it is at all faster (a tenth); a flight is also less running for you
  ns.travelDebug = { direct = direct, best = best, last = last and last.n, known = 0 }
  for _, n in ipairs(use) do if n.kind == "fp" then ns.travelDebug.known = ns.travelDebug.known + 1 end end
  if not last or (direct < math.huge and best > direct * 0.9) then return nil end
  local path, n = {}, last
  while n do table.insert(path, 1, n); n = prev[n] end
  for i = 2, #path do
    local how = via[path[i]]
    if how ~= "walk" then
      local to, j = path[i], i
      while how == "fly" and path[j + 1] and via[path[j + 1]] == "fly" do j = j + 1; to = path[j] end
      return { from = path[i - 1], to = to, how = how, secs = best, direct = direct }
    end
  end
  return nil
end
ns.PlanTravel = PlanTravel

local function TravelText(p, near)
  local from, to = p.from.n, p.to.n
  if p.how == "fly" then
    return near and string.format("Talk to %s: fly to %s", p.from.npc or "the flight master", to)
      or string.format("Fly from %s to %s", from, to)
  elseif p.how == "boat" then
    return near and string.format("Wait here for the boat to %s", to) or string.format("Take the boat from %s to %s", from, to)
  elseif p.how == "tram" then
    return string.format("Take the Deeprun Tram to %s", to)
  elseif p.how == "portal" then
    return string.format("Take the portal to %s", to)
  end
  return ""
end

local travelCache = { t = 0 }
local function TravelFor(pc, px, py, tc, tx, ty)
  local now = GetTime and GetTime() or 0
  if travelCache.target == target and now - travelCache.t < 3 and travelCache.pc == pc then return travelCache.plan end
  travelCache.t, travelCache.target, travelCache.pc = now, target, pc
  local ok, plan = pcall(PlanTravel, pc, px, py, tc, tx, ty)
  travelCache.plan = ok and plan or nil
  return travelCache.plan
end

local elapsedArrow = 0
arrow:SetScript("OnUpdate", function(self, el)
  elapsedArrow = elapsedArrow + el
  if elapsedArrow < 0.05 then return end
  elapsedArrow = 0
  if not target then self:Hide() return end
  local pc, px, py, ex, ey, nx, ny = PlayerWorld()
  local tc, tx, ty = World(target.m, target.x, target.y)
  if not pc or not tc then
    ShowArrowTex(false)
    arrowDist:SetText(IsInInstance and IsInInstance() and "" or "No direction here")
    return
  end
  if UnitOnTaxi and UnitOnTaxi("player") then
    ShowArrowTex(false)
    arrowDist:SetText("Flying...")
    return
  end
  -- dev38: point at the flight master, dock, tram or portal when that is the faster way
  local plan = TravelFor(pc, px, py, tc, tx, ty)
  local gx, gy, hint = tx, ty, nil
  if plan then gx, gy = plan.from.wx, plan.from.wy end
  if pc ~= tc and not plan then
    ShowArrowTex(false)
    arrowDist:SetText("On another continent: take a boat, portal or tram")
    return
  end
  ShowArrowTex(true)
  local dx, dy = gx - px, gy - py
  local dist = math.sqrt(dx * dx + dy * dy)
  if plan then hint = "|cff7fd4ff" .. TravelText(plan, dist < 25) .. "|r" end
  local el2 = math.sqrt(ex * ex + ey * ey)
  local nl2 = math.sqrt(nx * nx + ny * ny)
  local east = (dx * ex + dy * ey) / math.max(el2, 1e-6)
  local north = (dx * nx + dy * ny) / math.max(nl2, 1e-6)
  if dist < 8 then
    arrowTex:SetVertexColor(0.2, 1, 0.2)
    TurnArrow(0)
    arrowDist:SetText(hint or "You are here")
    return
  end
  -- facing: 0 is north, counter-clockwise; the arrow texture points up (straight ahead)
  local bearing = math.atan2(-east, north)
  local facing = GetPlayerFacing and GetPlayerFacing() or 0
  local rel = bearing - facing
  TurnArrow(rel)
  -- green when straight ahead, red when behind you
  local off = math.abs(((rel + math.pi) % (2 * math.pi)) - math.pi) / math.pi
  arrowTex:SetVertexColor(math.min(1, off * 2), math.min(1, 2 - off * 2), 0.2)
  arrowDist:SetText(hint and (hint .. string.format("\n%d yards", dist)) or string.format("%d yards", dist))
end)

local function SetArrowTarget(t)
  target = t
  if not t or db.arrowHidden then arrow:Hide() return end
  arrowTitle:SetText(t.title or "")
  arrow:Show()
end

----------------------------------------------------------------------
-- Waypoint: our own arrow, the game's map pin, and TomTom only if you turn it on
----------------------------------------------------------------------
local function SetWaypoint(r)
  if not r then SetArrowTarget(nil) return end
  local p = r.s
  if r.s.k == "grind" then p = Pick(r.s) end
  if not p.m or not p.x then return end
  local key = r.key .. "|" .. (p.n or "")
  if lastWaypointKey == key then return end
  lastWaypointKey = key
  local title = (StepText(r))
  local x, y = p.x / 100, p.y / 100
  SetArrowTarget({ m = p.m, x = x, y = y, title = title })
  if db.useTomTom and TomTom and TomTom.AddWaypoint then
    if tomtomUid and TomTom.RemoveWaypoint then pcall(TomTom.RemoveWaypoint, TomTom, tomtomUid) end
    local ok, uid = pcall(TomTom.AddWaypoint, TomTom, p.m, x, y,
      { title = title, persistent = false, minimap = true, world = true, crazy = true, from = "Dungeon Route" })
    if ok then tomtomUid = uid end
  end
  if C_Map and C_Map.SetUserWaypoint and UiMapPoint and UiMapPoint.CreateFromCoordinates then
    pcall(function()
      C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(p.m, x, y))
      if C_SuperTrack and C_SuperTrack.SetSuperTrackedUserWaypoint then
        C_SuperTrack.SetSuperTrackedUserWaypoint(true)
      end
    end)
  end
end

----------------------------------------------------------------------
-- XP measurement per dungeon run
----------------------------------------------------------------------
local function TrackXP()
  local cur, max, lvl = UnitXP("player") or 0, UnitXPMax("player") or 0, UnitLevel("player") or 1
  if lastXP and activeRun then
    local gained = (lvl > lastLevel) and ((lastMax - lastXP) + cur) or (cur - lastXP)
    if gained > 0 then activeRun.xp = activeRun.xp + gained end
  end
  lastXP, lastMax, lastLevel = cur, max, lvl
end

local function CheckInstance()
  local inside, kind = false, nil
  if IsInInstance then inside, kind = IsInInstance() end
  local name = inside and kind == "party" and GetInstanceInfo and GetInstanceInfo() or nil
  if name and not activeRun then
    TrackXP()
    activeRun = { name = name, start = GetTime and GetTime() or 0, xp = 0, level = UnitLevel("player") }
  elseif activeRun and name ~= activeRun.name then
    local minutes = ((GetTime and GetTime() or 0) - activeRun.start) / 60
    if minutes >= 5 and activeRun.xp > 0 then
      -- store under the route's dungeon name when it matches
      local key = activeRun.name
      for _, leg in ipairs(legs) do
        if leg.dungeon and InDungeonName(activeRun.name, leg.dungeon) then key = leg.dungeon break end
      end
      db.runs = db.runs or {}
      db.runs[key] = db.runs[key] or {}
      table.insert(db.runs[key], { xp = activeRun.xp, min = math.floor(minutes + 0.5), lvl = activeRun.level })
      msg(string.format("%s run: %d XP in %d minutes.", key, activeRun.xp, minutes))
    end
    activeRun = nil
    if name then CheckInstance() end
  end
end

----------------------------------------------------------------------
-- Window: looks like the game's objective tracker and takes its place
----------------------------------------------------------------------
local WIDTH = 280
local ui = CreateFrame("Frame", "DungeonRouteFrame", UIParent)
ui:SetSize(WIDTH, 100)
ui:SetPoint("TOPRIGHT", UIParent, "TOPRIGHT", -60, -220)
ui:SetFrameStrata("LOW")
ui:SetMovable(true)
ui:SetClampedToScreen(true)
ui:Hide()

local function HasAtlas(name)
  return C_Texture and C_Texture.GetAtlasInfo and C_Texture.GetAtlasInfo(name) ~= nil
end

-- the first atlas or file of the list that exists in this client
local function SetArt(tex, list)
  for _, a in ipairs(list) do
    if a:find("\\") then
      if tex:SetTexture(a) ~= false then return a end
    elseif HasAtlas(a) then
      tex:SetAtlas(a)
      return a
    end
  end
  return nil
end

local function Font(fs, names)
  for _, n in ipairs(names) do
    if _G[n] then fs:SetFontObject(_G[n]) return end
  end
end

local function StartDrag() if not db.locked and not (InCombatLockdown and InCombatLockdown()) then ui:StartMoving() end end
-- dev50: always hold the window by its top edge. After a drag the game re-anchors a frame to the nearest
-- screen corner; low on the screen that is the bottom, so the window grew upward and the header moved
-- every time the list changed length. Now the header stays put and the window grows downward.
local function AnchorTop()
  local top, right = ui:GetTop(), ui:GetRight()
  if not (top and right) then return false end
  local k = (ui:GetEffectiveScale() or 1) / (UIParent:GetEffectiveScale() or 1)
  ui:ClearAllPoints()
  ui:SetPoint("TOPRIGHT", UIParent, "BOTTOMLEFT", right * k, top * k)
  db.trackerPos = { "TOPRIGHT", "BOTTOMLEFT", right * k, top * k }
  return true
end
ns.AnchorTop = AnchorTop
local function StopDrag()
  ui:StopMovingOrSizing()
  if not AnchorTop() then
    local p, _, rp, x, y = ui:GetPoint()
    db.trackerPos = { p, rp, x, y }
  end
  if ns.Refresh then ns.Refresh() end
end

-- a header bar: the big one ("All Objectives") or a section one ("Quests"), with a -/+ button
local function MakeHeader(primary)
  local h = CreateFrame("Button", nil, ui)
  h:SetSize(WIDTH, primary and 30 or 26)
  h:RegisterForDrag("LeftButton")
  h:SetScript("OnDragStart", StartDrag)
  h:SetScript("OnDragStop", StopDrag)
  local bg = h:CreateTexture(nil, "BACKGROUND")
  bg:SetPoint("LEFT", -8, 0)
  bg:SetPoint("RIGHT", 8, 0)
  bg:SetHeight(primary and 36 or 30)
  if not SetArt(bg, primary and { "UI-QuestTracker-Primary-Objective-Header", "ui-questtracker-primary-objective-header" }
      or { "UI-QuestTracker-Secondary-Objective-Header", "ui-questtracker-secondary-objective-header",
        "Objective-Header" }) then
    -- fallback: a dark bar with a gold line under it
    bg:SetColorTexture(0, 0, 0, primary and 0.55 or 0.35)
    bg:SetHeight(primary and 24 or 20)
    local line = h:CreateTexture(nil, "BORDER")
    line:SetColorTexture(0.85, 0.65, 0.15, 0.9)
    line:SetHeight(1)
    line:SetPoint("BOTTOMLEFT", bg, "BOTTOMLEFT")
    line:SetPoint("BOTTOMRIGHT", bg, "BOTTOMRIGHT")
  end
  h.text = h:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  Font(h.text, primary and { "ObjectiveTrackerHeaderFont", "GameFontNormalMed3", "GameFontNormalLarge" }
    or { "ObjectiveTrackerHeaderFont", "GameFontNormalMed2", "GameFontNormal" })
  -- right side of the bar: level range and step count, so a long name never pushes them out (dev28)
  h.info = h:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  Font(h.info, { "ObjectiveTrackerLineFont", "GameFontHighlightSmall", "GameFontNormalSmall" })
  h.info:SetPoint("RIGHT", -24, 0)
  h.info:SetJustifyH("RIGHT")
  h.info:SetWordWrap(false)
  h.text:SetPoint("LEFT", 6, 0)
  h.text:SetPoint("RIGHT", h.info, "LEFT", -6, 0)
  h.text:SetJustifyH("LEFT")
  h.text:SetWordWrap(false)
  h.toggle = CreateFrame("Button", nil, h)
  h.toggle:SetSize(18, 18)
  h.toggle:SetPoint("RIGHT", -2, 0)
  h.toggle.t = h.toggle:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  h.toggle.t:SetPoint("CENTER")
  h.toggle:SetScript("OnEnter", function(self) self.t:SetTextColor(1, 1, 1) end)
  h.toggle:SetScript("OnLeave", function(self) self.t:SetTextColor(1, 0.82, 0) end)
  h:Hide()
  return h
end

-- one entry: icon, gold "[level] title" line, and the objective lines under it
local entryPool, usedEntries = {}, 0
local function GetEntry()
  usedEntries = usedEntries + 1
  local e = entryPool[usedEntries]
  if not e then
    e = CreateFrame("Button", nil, ui)
    e:SetWidth(WIDTH)
    e.icon = e:CreateTexture(nil, "ARTWORK")
    e.icon:SetSize(20, 20)
    e.icon:SetPoint("TOPLEFT", 2, 1)
    e.title = e:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    Font(e.title, { "ObjectiveTrackerLineFont", "ObjectiveFont", "GameFontNormal" })
    e.title:SetPoint("TOPLEFT", 28, -2)
    e.title:SetWidth(WIDTH - 32)
    e.title:SetJustifyH("LEFT")
    e.body = e:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    Font(e.body, { "ObjectiveTrackerLineFont", "ObjectiveFont", "GameFontHighlight" })
    e.body:SetPoint("TOPLEFT", e.title, "BOTTOMLEFT", 0, -2)
    e.body:SetWidth(WIDTH - 32)
    e.body:SetJustifyH("LEFT")
    e.body:SetSpacing(2)
    e:SetScript("OnEnter", function(self)
      if self.titleColor then self.title:SetTextColor(1, 1, 1) end
      if self.tip then
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:SetText(self.tip, 1, 1, 1, 1, true)
        GameTooltip:Show()
      end
    end)
    e:SetScript("OnLeave", function(self)
      if self.titleColor then self.title:SetTextColor(unpack(self.titleColor)) end
      GameTooltip:Hide()
    end)
    e:SetScript("OnClick", function(self) if self.onClick then self.onClick() end end)
    entryPool[usedEntries] = e
  end
  return e
end

-- quest icons like the tracker's: ! to pick up, ? to hand in, grey while in progress
local ICONS = {
  accept = { "QuestNormal", "Interface\\GossipFrame\\AvailableQuestIcon" },
  turnin = { "QuestTurnin", "Interface\\GossipFrame\\ActiveQuestIcon" },
  progress = { "Interface\\GossipFrame\\IncompleteQuestIcon", "Interface\\GossipFrame\\ActiveQuestIcon" },
  go = { "Dungeon", "Interface\\Icons\\INV_Misc_Key_03" },
  grind = { "Interface\\Icons\\INV_Misc_PocketWatch_01" },
  loot = { "Interface\\Icons\\INV_Misc_Bag_08" },
  done = { "Interface\\RaidFrame\\ReadyCheck-Ready", "QuestTurnin", "Interface\\GossipFrame\\ActiveQuestIcon" },
}

local function SetIcon(e, kind)
  e.icon:SetDesaturated(false)
  e.icon:SetVertexColor(1, 1, 1)
  e.icon:SetTexCoord(0, 1, 0, 1)
  if not kind then e.icon:Hide() return end
  e.icon:Show()
  local art = SetArt(e.icon, ICONS[kind] or ICONS.progress)
  if kind == "progress" and art and art:find("ActiveQuestIcon") then
    e.icon:SetDesaturated(true) -- fallback: grey ? while the quest is not done
  end
  if kind == "grind" or kind == "loot" or (kind == "go" and not HasAtlas("Dungeon")) then
    e.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
  end
end

local mainHeader = MakeHeader(true)
mainHeader:SetPoint("TOPLEFT", ui, "TOPLEFT", 0, 0)
mainHeader.text:SetText("Dungeon Route")

local headerPool, usedHeaders = {}, 0
local function GetHeader()
  usedHeaders = usedHeaders + 1
  local h = headerPool[usedHeaders]
  if not h then h = MakeHeader(false); headerPool[usedHeaders] = h end
  return h
end

-- small buttons under the main header: Done / Route / Arrow (dev29)
-- The old Back, < Dungeon and Dungeon > buttons are gone: the Route list jumps anywhere on the route,
-- and right-click on Done (or "Undo last jump" in the list, or /dr back) undoes.
local btnRow = CreateFrame("Frame", nil, ui)
btnRow:SetSize(WIDTH, 20)
local function Button(label, x, w, onClick, tip, parent)
  local b = CreateFrame("Button", nil, parent or btnRow, "UIPanelButtonTemplate")
  b:SetSize(w, 18)
  b:SetPoint("LEFT", x, 0)
  b:SetText(label)
  if b:GetFontString() then Font(b:GetFontString(), { "GameFontNormalSmall" }) end
  b:SetScript("OnClick", onClick)
  if tip then
    b:SetScript("OnEnter", function(self)
      GameTooltip:SetOwner(self, "ANCHOR_TOP")
      GameTooltip:SetText(type(tip) == "function" and tip() or tip, 1, 1, 1, 1, true)
      GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
  end
  return b
end

local Refresh

-- undo the last thing you did: a step marked done, or a jump
local function Undo()
  local last = table.remove(cdb.stack)
  if not last then notice("nothing to undo.") return end
  if type(last) == "table" and last.mark then
    for _, k in ipairs(last) do cdb.done[k] = true end -- undo a jump back
    if last.force then cdb.forced[last.force] = nil; BuildRoute() end
  elseif type(last) == "table" then
    for _, k in ipairs(last) do cdb.done[k] = nil end
  else
    cdb.done[last] = nil
  end
  lastWaypointKey = nil
  Refresh()
  notice("undone.")
end
ns.Undo = Undo

-- dev48: skip the starting-zone questing (the first questing part, about 1-12) for players who got there
-- another way. Only that part: Hall of Thanes and Deadmines quests in it are kept (prep quests are never
-- skipped), and the Hall of Thanes, its repeat and Westfall stay. Undo takes it back.
local function StartLeg()
  local first = legs[1]
  if first and first.plan and first.name:find("^Questing") then return first end
end
local function SkippableStart()
  local leg, n = StartLeg(), 0
  if not leg then return nil, 0 end
  for _, r in ipairs(route) do
    if r.leg == leg and not StepDone(r) then
      local keep = false
      for _, id in ipairs(r.ids or {}) do
        if prepOf[id] or (quests[id] and quests[id].cls) then keep = true end   -- dungeon and class quests stay
      end
      if not keep then n = n + 1 end
    end
  end
  return leg, n
end
local function SkipStart()
  local leg, n = SkippableStart()
  if not leg or n == 0 then notice("nothing to skip: the starting-zone questing is done or not on your route.") return end
  local batch = {}
  for _, r in ipairs(route) do
    if r.leg == leg and not StepDone(r) then
      local keep = false
      for _, id in ipairs(r.ids or {}) do
        if prepOf[id] or (quests[id] and quests[id].cls) then keep = true end
      end
      if not keep then cdb.done[r.key] = true; batch[#batch + 1] = r.key end
    end
  end
  table.insert(cdb.stack, batch)
  lastWaypointKey = nil
  Refresh()
  notice("skipped the starting-zone questing (" .. #batch .. " steps); dungeon and class quests kept. Right-click Done to undo.")
end
ns.SkipStart = SkipStart

local doneBtn = Button("Done", 0, 70, function(_, mouse)
  if mouse == "RightButton" then Undo() return end
  if current then
    cdb.done[route[current].key] = true
    table.insert(cdb.stack, { route[current].key })
  end
  Refresh()
end, "Mark this step done (steps also complete by themselves when you accept, finish or hand in quests)"
  .. "\n|cffaaaaaaRight-click: undo the last step you marked done or the last jump|r")
doneBtn:RegisterForClicks("LeftButtonUp", "RightButtonUp")

----------------------------------------------------------------------
-- The route list: every part of the route in order (questing zones, each dungeon visit,
-- repeat stops). Click one to jump there.
----------------------------------------------------------------------
local function IsDungeonLeg(leg)
  for _, s in ipairs(leg.steps) do
    if s.k == "run" then return true end
  end
  return false
end

-- a leg this character can do at all (class legs, dungeon stops with a quest for this class)
local function LegForClass(leg)
  if leg.clsq and not ClassOk(leg.clsq) then return false end
  if not IsDungeonLeg(leg) then return true end
  for _, s in ipairs(leg.steps) do
    if s.k == "run" then
      for _, id in ipairs(s.ids) do if ClassOk(id) then return true end end
    end
  end
  return false
end

-- the dungeon quests of a dungeon leg that fit this class
local function RunIds(leg)
  local out = {}
  for _, s in ipairs(leg.steps) do
    if s.k == "run" then
      for _, id in ipairs(s.ids) do if ClassOk(id) then out[#out + 1] = id end end
    end
  end
  return out
end

local function Ordinal(n)
  return n == 1 and "1st" or n == 2 and "2nd" or n == 3 and "3rd" or (n .. "th")
end

local function LevelText(leg)
  if leg.lv then
    return leg.lv[1] == leg.lv[2] and ("L" .. leg.lv[1]) or ("L" .. leg.lv[1] .. "-" .. leg.lv[2])
  end
  return leg.target and ("L" .. leg.target) or ""
end

-- dev48: a card's levels walk the route: it starts where the card before it ended (its lead-up quests
-- included) and ends after its XP (xp= from tools/dev48/leg_xp.py), so the cards chain with no gaps.
-- The old lv was the dungeon's own quest levels (Blackfathom 24-25), not when you do it (21-23).
local function LevelOfXP(x)
  local l = 1
  while l < 60 and x >= (XP_FOR[l] or math.huge) do x = x - XP_FOR[l]; l = l + 1 end
  if l >= 60 then return 60 end
  return l + x / XP_FOR[l]
end
ns.LevelOfXP = LevelOfXP

local function LegRange(leg, cur)
  local untilLv, a, b
  for _, st in ipairs(leg.steps or {}) do
    if st.k == "grind" then untilLv = UntilLv(st) end
    if st.lvl then a = a or st.lvl; b = math.max(b or 0, st.lvl) end
  end
  if untilLv then
    local from = cur or (leg.lv and leg.lv[1]) or leg.target or 1
    return from, math.max(from, untilLv)
  end
  if a then                                   -- 1-16 plan: every step has its expected level
    local from = cur or a
    return from, math.max(from, b)
  end
  if leg.xp then
    local from = cur or leg.target or (leg.lv and leg.lv[1]) or 1
    return from, LevelOfXP(XPAt(from) + leg.xp)
  end
  if leg.lv then return cur or leg.lv[1], math.max(cur or 0, leg.lv[2]) end
  return cur, cur
end

-- dev51: the name a stop is shown with: a repeat stop after the dungeon it picks ("Repeat The Deadmines"),
-- like in the Route list, so the header is not cut off at "Level up: repeat the be..."
function LegTitle(leg)
  if leg.name:find("^Level up") then
    for _, st in ipairs(leg.steps or {}) do
      if st.k == "grind" then
        local pick = Pick(st)
        if pick and pick.n then return "Repeat " .. pick.n end
      end
    end
    return "Repeat a dungeon"
  end
  return (leg.name:gsub(" %(second visit%)", " (2nd)"):gsub("^Questing: ", ""))
end

-- the chained levels of every stop for this character (same walk as the Route list)
local function AllRanges()
  local out, cur = {}, nil
  for _, leg in ipairs(legs) do
    if LegForClass(leg) then
      local a, b = LegRange(leg, cur)
      cur = b or cur
      out[leg] = { a, b }
    end
  end
  return out
end

local function RangeText(a, b)
  if not a then return "" end
  local fa, fb = math.floor(a + 1e-6), math.floor((b or a) + 1e-6)
  return fa == fb and ("L" .. fa) or ("L" .. fa .. "-" .. fb)
end

-- one row per leg, in route order, with what the list shows about it
local function ListItems()
  local items = {}
  local inRoute, stepsOf, doneOf = {}, {}, {}
  for _, r in ipairs(route) do
    inRoute[r.leg] = true
    stepsOf[r.leg] = (stepsOf[r.leg] or 0) + 1
    if StepDone(r) then doneOf[r.leg] = (doneOf[r.leg] or 0) + 1 end
  end
  local curLeg = current and route[current].leg
  -- visits per dungeon, so "Blackfathom Deeps" shows 1st visit / 2nd visit
  local visits, seen = {}, {}
  for _, leg in ipairs(legs) do
    local key = IsDungeonLeg(leg) and DungeonKey(leg)
    if key and LegForClass(leg) then visits[key] = (visits[key] or 0) + 1 end
  end
  local cur
  for _, leg in ipairs(legs) do
    if LegForClass(leg) then
      local a, b = LegRange(leg, cur)
      cur = b or cur
      local it = { leg = leg, level = a and RangeText(a, b) or LevelText(leg), from = a, to = b, inRoute = inRoute[leg] }
      local key = IsDungeonLeg(leg) and DungeonKey(leg)
      if key then
        seen[key] = (seen[key] or 0) + 1
        it.kind = "dungeon"
        it.name = key
        if visits[key] > 1 then it.visit = Ordinal(seen[key]) .. " visit" end
        local ids, fin = RunIds(leg), 0
        for _, id in ipairs(ids) do if Finished(id) then fin = fin + 1 end end
        it.quests, it.questsDone = #ids, fin
        it.done = #ids > 0 and fin == #ids
      elseif leg.clsq then
        it.kind, it.name = "class", leg.name
      elseif leg.name:find("^Level up") then
        it.kind, it.name = "repeat", (leg.name:gsub("^Level up: r", "R"))
        -- dev39: name the dungeon it will pick at that point of the route (your level, or the stop's own level)
        for _, st in ipairs(leg.steps) do
          if st.k == "grind" then
            local lvl = math.max(UnitLevel("player") or 1, leg.lv and leg.lv[1] or 1)
            local pick = Pick(st, lvl)
            if pick and pick.n then it.name, it.repeatOf = "Repeat " .. pick.n, pick.n end
            break
          end
        end
      else
        it.kind, it.name = "questing", (leg.name:gsub("^Questing: ", ""))
      end
      if it.kind ~= "dungeon" then
        local n, d = stepsOf[leg] or 0, doneOf[leg] or 0
        it.steps, it.stepsDone = n, d
        it.done = inRoute[leg] and n > 0 and d == n
      end
      it.current = leg == curLeg
      -- dev49: a repeat stop the route reaches already at its target level (Krol'dok "42") is no stop at all
      it.hide = it.kind == "repeat" and a and b and b - a < 0.05 and not it.current
      -- a questing part you are well above is not on your route any more; dungeons can always be jumped to
      it.canJump = it.kind == "dungeon" or inRoute[leg]
      if not it.hide then items[#items + 1] = it end
      -- dev49: class quests done in the middle of a questing part or a dungeon stop (Hunter pet taming
      -- inside Elwynn Forest) get a row of their own right after it, so they don't hide in there.
      -- The steps stay where they are in the route (batched with the zone's quests); the row counts
      -- them and jumps to the first open one.
      if not leg.clsq then
        local chains, order = {}, {}
        for _, r in ipairs(route) do
          if r.leg == leg then
            for _, id in ipairs(r.ids or {}) do
              local q = quests[id]
              if q and q.cls and ClassOk(id) then
                local c = q.chain or q.n
                local ch = chains[c]
                if not ch then
                  ch = { name = q.cls[1] .. ": " .. c, n = 0, d = 0 }
                  chains[c] = ch; order[#order + 1] = ch
                end
                if not ch[r] then
                  ch[r] = true
                  ch.n = ch.n + 1
                  local done = StepDone(r)
                  if done then ch.d = ch.d + 1 elseif not ch.key then ch.key = r.key end
                  ch.first = ch.first or r.key
                  if r.s.lvl then
                    ch.lo = math.min(ch.lo or 99, r.s.lvl); ch.hi = math.max(ch.hi or 0, r.s.lvl)
                  end
                  if r == route[current or 0] then ch.current = true end
                end
              end
            end
          end
        end
        -- dev54 (user): not rows of their own (their levels looked out of order under "Elwynn Forest 1-12"),
        -- a note on the card instead: "Including Hunter quests", the chains listed in the tooltip
        if #order > 0 and not it.hide then
          local cls = order[1].name:match("^(%a+):")
          it.classNote = "Including " .. (cls or "class") .. " quests"
          it.classChains = order
        end
      end
    end
  end
  return items
end

-- jump to the first step of a leg. Back in the route: everything you marked done from there up to
-- here comes back (a dungeon above your level is put back on the route). Ahead: the steps in
-- between are marked done. Undo takes it back.
local function JumpToLeg(target, atKey)
  local oldKey = current and route[current].key
  local key = IsDungeonLeg(target) and DungeonKey(target)
  liveCache = nil
  local newForce = key and not db.showAll and not DungeonLive(key)
  if newForce then cdb.forced[key] = true; BuildRoute() end
  local first, before
  for i, r in ipairs(route) do
    if not first and r.leg == target and (not atKey or r.key == atKey) then first = i end
    if r.key == oldKey then before = i end
  end
  local name = key or target.name
  if not first then
    if newForce then cdb.forced[key] = nil; BuildRoute() end
    FindCurrent()
    notice(name .. " is not on your route: you are above its level.")
    return false
  end
  before = before or (#route + 1)
  if first == before then
    notice("you are already on " .. name .. ".")
    return true
  end
  if first < before then
    local batch = { mark = true, force = newForce and key or nil }
    for j = first, before - 1 do
      if cdb.done[route[j].key] then
        cdb.done[route[j].key] = nil
        batch[#batch + 1] = route[j].key
      end
    end
    FindCurrent()
    if current and current < before then
      table.insert(cdb.stack, batch)
      lastWaypointKey = nil
      Refresh()
      if route[current].leg == target then
        notice("back to " .. name .. ".")
      else
        notice("nothing left to do in " .. name .. ". Next open step: " .. route[current].leg.name .. ".")
      end
      return true
    end
    -- nothing open there or after it: put everything back as it was
    for _, k in ipairs(batch) do cdb.done[k] = true end
    if newForce then cdb.forced[key] = nil; BuildRoute() end
    FindCurrent()
    notice("nothing left to do in " .. name .. ": all its quests are done.")
    return false
  end
  -- ahead: mark the steps in between done
  local batch = {}
  for j = current or 1, first - 1 do
    if not StepDone(route[j]) then
      cdb.done[route[j].key] = true
      batch[#batch + 1] = route[j].key
    end
  end
  if #batch > 0 then table.insert(cdb.stack, batch) end
  lastWaypointKey = nil
  Refresh()
  notice("jumped to " .. name .. (target.name:find("second visit") and " (2nd visit)" or "") .. ".")
  return true
end
ns.JumpToLeg = JumpToLeg

-- the list window, in the style of the game's dark panels
local LIST_W, ROW_H = 372, 74   -- dev41: bigger cards, like the game's dungeon journal
local KIND_COLOR = {
  dungeon = { 0.25, 0.55, 0.85 }, questing = { 0.35, 0.7, 0.3 },
  class = { 0.7, 0.45, 0.9 }, ["repeat"] = { 0.55, 0.55, 0.55 },
}
local KIND_ICON = {
  dungeon = "Interface\\Icons\\INV_Misc_Key_03", questing = "Interface\\Icons\\INV_Misc_Map_01",
  class = "Interface\\Icons\\INV_Misc_Book_09", ["repeat"] = "Interface\\Icons\\INV_Misc_PocketWatch_01",
}

local list = CreateFrame("Frame", "DungeonRouteList", UIParent)
list:SetSize(LIST_W + 24, 540)
list:SetFrameStrata("DIALOG")
list:SetClampedToScreen(true)
list:SetMovable(true)
list:EnableMouse(true)
list:Hide()
if UISpecialFrames then table.insert(UISpecialFrames, "DungeonRouteList") end -- Esc closes it
do
  local bg = list:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints()
  bg:SetColorTexture(0.07, 0.05, 0.03, 0.96)
  -- thin gold frame
  for _, side in ipairs({ { "TOPLEFT", "TOPRIGHT", nil, 1 }, { "BOTTOMLEFT", "BOTTOMRIGHT", nil, 1 },
    { "TOPLEFT", "BOTTOMLEFT", 1, nil }, { "TOPRIGHT", "BOTTOMRIGHT", 1, nil } }) do
    local t = list:CreateTexture(nil, "BORDER")
    t:SetColorTexture(0.62, 0.48, 0.2, 0.9)
    t:SetPoint(side[1]); t:SetPoint(side[2])
    if side[3] then t:SetWidth(side[3]) else t:SetHeight(side[4]) end
  end
end
local listTitle = list:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
listTitle:SetPoint("TOPLEFT", 12, -10)
listTitle:SetText("Route")
local listSub = list:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
listSub:SetPoint("TOPLEFT", listTitle, "BOTTOMLEFT", 0, -3)
listSub:SetTextColor(0.7, 0.7, 0.7)
listSub:SetText("Click a part of the route to jump there.")
local closeBtn = CreateFrame("Button", nil, list, "UIPanelCloseButton")
closeBtn:SetPoint("TOPRIGHT", 2, 2)
closeBtn:SetScript("OnClick", function() list:Hide() end)
list:RegisterForDrag("LeftButton")
list:SetScript("OnDragStart", function(self) self:StartMoving() end)
list:SetScript("OnDragStop", function(self) self:StopMovingOrSizing() end)

local scroll = CreateFrame("ScrollFrame", "DungeonRouteListScroll", list, "UIPanelScrollFrameTemplate")
scroll:SetPoint("TOPLEFT", 8, -46)
scroll:SetPoint("BOTTOMRIGHT", -28, 36)
local content = CreateFrame("Frame", nil, scroll)
content:SetSize(LIST_W - 12, 10)
scroll:SetScrollChild(content)

local undoBtn = Button("Undo last jump", 10, 120, function() Undo() end,
  "Take back the last jump, or the last step you marked done", list)
undoBtn:ClearAllPoints()
undoBtn:SetPoint("BOTTOMLEFT", 10, 10)
local skipBtn = Button("Skip starting zone", 0, 150, function() SkipStart() end,
  function()
    local leg = StartLeg()
    return "Already levelled another way? Skip " .. (leg and leg.name:gsub("^Questing: ", "") or "the starting zones")
      .. " (the questing to about 12). Class quests and the Hall of Thanes with its quests stay on the route. Undo takes it back."
  end, list)
skipBtn:ClearAllPoints()
skipBtn:SetPoint("BOTTOMRIGHT", -10, 10)
skipBtn:Hide()

local rows = {}
local function GetRow(i)
  local row = rows[i]
  if row then return row end
  row = CreateFrame("Button", "DungeonRouteListRow" .. i, content)
  row:SetSize(LIST_W - 12, ROW_H)
  row.bg = row:CreateTexture(nil, "BACKGROUND")
  row.bg:SetAllPoints()
  row.shade = row:CreateTexture(nil, "BORDER") -- lighter top half, like a card
  row.shade:SetPoint("TOPLEFT"); row.shade:SetPoint("TOPRIGHT")
  row.shade:SetHeight(ROW_H / 2)
  row.shade:SetColorTexture(1, 1, 1, 0.04)
  row.art = row:CreateTexture(nil, "BACKGROUND", nil, 1) -- dev35: our own picture for the place
  row.art:SetAllPoints()
  row.accent = row:CreateTexture(nil, "ARTWORK")
  row.accent:SetPoint("TOPLEFT"); row.accent:SetPoint("BOTTOMLEFT")
  row.accent:SetWidth(3)
  row.edge = {}
  for _, side in ipairs({ { "TOPLEFT", "TOPRIGHT", nil, 1 }, { "BOTTOMLEFT", "BOTTOMRIGHT", nil, 1 },
    { "TOPLEFT", "BOTTOMLEFT", 1, nil }, { "TOPRIGHT", "BOTTOMRIGHT", 1, nil } }) do
    local t = row:CreateTexture(nil, "OVERLAY")
    t:SetPoint(side[1]); t:SetPoint(side[2])
    if side[3] then t:SetWidth(side[3]) else t:SetHeight(side[4]) end
    row.edge[#row.edge + 1] = t
  end
  row.hl = row:CreateTexture(nil, "HIGHLIGHT")
  row.hl:SetAllPoints()
  row.hl:SetColorTexture(1, 0.85, 0.4, 0.08)
  -- dev41: laid out like the journal's dungeon cards: big gold name on a dark band at the top, quests and a
  -- check at the top right, level range at the bottom left, visit / "You are here" at the bottom right
  row.band = row:CreateTexture(nil, "ARTWORK")
  row.band:SetPoint("TOPLEFT"); row.band:SetPoint("TOPRIGHT"); row.band:SetHeight(26)
  row.band:SetColorTexture(0, 0, 0, 0.45)
  row.foot = row:CreateTexture(nil, "ARTWORK")
  row.foot:SetPoint("BOTTOMLEFT"); row.foot:SetPoint("BOTTOMRIGHT"); row.foot:SetHeight(20)
  row.foot:SetColorTexture(0, 0, 0, 0.35)
  row.icon = row:CreateTexture(nil, "ARTWORK")   -- kept for the fallback look, hidden on pictures
  row.icon:SetSize(1, 1)
  row.icon:SetPoint("LEFT", 0, 0)
  row.icon:Hide()
  row.quests = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  row.quests:SetPoint("TOPRIGHT", -8, -7)
  row.quests:SetJustifyH("RIGHT")
  row.name = row:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  row.name:SetPoint("TOPLEFT", 10, -5)
  row.name:SetPoint("RIGHT", row.quests, "LEFT", -24, 0)
  row.name:SetJustifyH("LEFT")
  row.name:SetWordWrap(false)
  row.name:SetShadowOffset(1, -1)
  row.note = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  row.note:SetPoint("TOPLEFT", row.name, "BOTTOMLEFT", 0, -2)
  row.note:SetJustifyH("LEFT")
  row.note:SetTextColor(0.55, 0.85, 1)
  row.level = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  row.level:SetPoint("BOTTOMLEFT", 10, 5)
  row.level:SetJustifyH("LEFT")
  row.sub = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  row.sub:SetPoint("BOTTOMRIGHT", -8, 5)
  row.sub:SetPoint("LEFT", row.level, "RIGHT", 12, 0)
  row.sub:SetJustifyH("RIGHT")
  row.sub:SetWordWrap(false)
  row.check = row:CreateTexture(nil, "OVERLAY")
  row.check:SetSize(16, 16)
  row.check:SetPoint("RIGHT", row.quests, "LEFT", -3, 0)
  row.check:SetTexture("Interface\\RaidFrame\\ReadyCheck-Ready")
  row:SetScript("OnClick", function(self)
    if not self.item or not self.item.canJump then return end
    if JumpToLeg(self.item.leg, self.item.jumpKey) then list:Hide() end
  end)
  row:SetScript("OnEnter", function(self)
    local it = self.item
    if not it then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetText(it.name .. (it.visit and (" (" .. it.visit .. ")") or ""), 1, 0.82, 0)
    if it.kind == "dungeon" then
      for _, id in ipairs(RunIds(it.leg)) do
        local ok = Finished(id)
        GameTooltip:AddLine((ok and "|cff00ff00done|r  " or "") .. QName(id), ok and 0.6 or 1, ok and 0.6 or 1, ok and 0.6 or 1)
      end
    end
    for _, ch in ipairs(it.classChains or {}) do
      local ok = ch.n > 0 and ch.d == ch.n
      GameTooltip:AddLine(string.format("%s%s  %d/%d steps", ok and "|cff00ff00done|r  " or "", ch.name, ch.d, ch.n),
        0.55, 0.85, 1)
    end
    GameTooltip:AddLine(it.canJump and "Click to jump here" or "You are above this part of the route",
      0.6, 0.6, 0.6)
    GameTooltip:Show()
  end)
  row:SetScript("OnLeave", function() GameTooltip:Hide() end)
  rows[i] = row
  return row
end

-- picture for a row (RouteArt.tga: 2 columns x 17 rows of 512x60 cells, picture in the left 396x60)
local ZONE_ART = { { "Elwynn", "elwynn" }, { "Northshire", "elwynn" }, { "Westfall", "westfall" },
  { "Dun Morogh", "dunmorogh" }, { "Coldridge", "dunmorogh" }, { "Ironforge", "dunmorogh" },
  { "Loch Modan", "lochmodan" }, { "Teldrassil", "teldrassil" }, { "Shadowglen", "teldrassil" },
  { "Darkshore", "teldrassil" }, { "Darnassus", "teldrassil" } }
local function ArtCell(it)
  local art = ns.routeArt
  if not art then return nil end
  if it.kind == "dungeon" then return art[it.name] end
  if it.kind == "repeat" then return (it.repeatOf and art[it.repeatOf]) or art["repeat"] end
  if it.kind == "class" then return art["class"] end
  local best, at
  for _, z in ipairs(ZONE_ART) do
    local p = it.leg.name:find(z[1], 1, true)
    if p and (not at or p < at) then best, at = z[2], p end
  end
  return art[best or "barrens"]
end

-- dev41: the game's own dungeon pictures (the Encounter Journal's dungeon buttons), looked up by name through
-- the journal API, so nothing is copied into the addon. Our own RouteArt is the fallback.
local ejArt
local function Norm(n) return (n or ""):lower():gsub("^the ", ""):gsub("[^%a]", "") end
local function EJArt(name)
  if ejArt == nil then
    ejArt = {}
    if EJ_GetNumTiers and EJ_SelectTier and EJ_GetInstanceByIndex then
      local ok = pcall(function()
        local cur = EJ_GetCurrentTier and EJ_GetCurrentTier()
        for tier = 1, EJ_GetNumTiers() do
          EJ_SelectTier(tier)
          for _, raid in ipairs({ false, true }) do
            local i = 1
            while true do
              local id, iname, _, _, button = EJ_GetInstanceByIndex(i, raid)
              if not id then break end
              if iname and button and not ejArt[Norm(iname)] then ejArt[Norm(iname)] = button end
              i = i + 1
            end
          end
        end
        if cur then EJ_SelectTier(cur) end
      end)
      if not ok then ejArt = {} end
    end
  end
  local key = Norm(name)
  if ejArt[key] then return ejArt[key] end
  -- wings ("Scarlet Monastery: Graveyard", "Lower Blackrock Spire"): first one whose name holds ours
  for k, v in pairs(ejArt) do
    if k:find(key, 1, true) then return v end
  end
  return nil
end
ns.EJArt = EJArt

-- dev42: the game's own loading-screen paintings. They are files in the WoW client, so the addon only names
-- them; each is used only when the client really has it (GetFileIDFromPath).
local LS = "Interface\\Glues\\LoadingScreens\\LoadScreen"
local LOADSCREENS = {
  -- the game's paintings that show in WoW: Forever (checked in game, 2026-12-15); a second name only where the
  -- client has used two spellings
  ["The Deadmines"] = { "Deadmines" }, ["Blackfathom Deeps"] = { "BlackFathomDeeps" }, ["Gnomeregan"] = { "Gnomeregan" },
  ["The Stockade"] = { "StormwindStockade", "Stockade" }, ["Razorfen Kraul"] = { "RazorfenKraul" },
  ["Razorfen Downs"] = { "RazorfenDowns", "RazorfenDown" }, ["Scarlet Monastery"] = { "ScarletMonastery2", "ScarletMonastery" },
  ["Uldaman"] = { "Uldaman" }, ["Zul'Farrak"] = { "ZulFarrak", "Zulfarrak" }, ["Maraudon"] = { "Maraudon" },
  ["Sunken Temple"] = { "SunkenTemple" }, ["Blackrock Depths"] = { "BlackrockDepths" }, ["Blackrock Spire"] = { "BlackrockSpire" },
  ["Dire Maul"] = { "DireMaul" },
  -- Horde side and later dungeons (not on the Alliance route, kept for Horde)
  ["Shadowfang Keep"] = { "ShadowFangKeep" }, ["Ragefire Chasm"] = { "RagefireChasm" }, ["Wailing Caverns"] = { "WailingCaverns" },
  ["Stratholme"] = { "Stratholme" }, ["Scholomance"] = { "Scholomance" },
  -- continents: questing rows, class quests and Forever's new dungeons (the game has no painting of their own)
  ["@EK"] = { "EasternKingdom", "EasternKingdoms" }, ["@KAL"] = { "Kalimdor" },
}
local KALIMDOR_ZONES = { "Teldrassil", "Darkshore", "Darnassus", "Shadowglen", "Ashenvale", "Barrens", "Durotar", "Mulgore" }
local lsFound = {}
local function LoadScreenArt(name)
  if lsFound[name] ~= nil then return lsFound[name] or nil end
  lsFound[name] = false
  local list = LOADSCREENS[name]
  if list and GetFileIDFromPath then
    for _, f in ipairs(list) do
      local ok, id = pcall(GetFileIDFromPath, LS .. f)
      if ok and id then lsFound[name] = LS .. f break end
    end
  end
  return lsFound[name] or nil
end
ns.LoadScreenArt = LoadScreenArt

local function FillList()
  local items = ListItems()
  local _, nSkip = SkippableStart()
  if nSkip > 0 then skipBtn:Show() else skipBtn:Hide() end
  local curRow
  for i, it in ipairs(items) do
    local row = GetRow(i)
    row.item = it
    row:ClearAllPoints()
    row:SetPoint("TOPLEFT", content, "TOPLEFT", 0, -(i - 1) * (ROW_H + 4))
    local c = KIND_COLOR[it.kind]
    row.accent:SetColorTexture(c[1], c[2], c[3], 1)
    row.bg:SetColorTexture(c[1] * 0.25, c[2] * 0.25, c[3] * 0.25, it.current and 0.9 or 0.6)
    for _, t in ipairs(row.edge) do
      if it.current then t:SetColorTexture(1, 0.82, 0, 1) else t:SetColorTexture(0.35, 0.28, 0.15, 0.8) end
    end
    local cell = ArtCell(it)
    local place = (it.kind == "dungeon" and it.name) or it.repeatOf
    local ls = place and LoadScreenArt(place)
    if not ls then
      -- dev45: no painting of its own (Forever's new dungeons, questing, class quests): the game's painting of the
      -- continent it is on, found from where the stop's steps are
      local cont
      for _, st in ipairs(it.leg.steps) do
        if st.m then
          local c = World(st.m, 0.5, 0.5)
          if c then cont = c break end
        end
      end
      if cont == nil and it.kind == "questing" then
        cont = 0
        for _, z in ipairs(KALIMDOR_ZONES) do if it.leg.name:find(z, 1, true) then cont = 1 end end
      end
      if cont ~= nil then ls = LoadScreenArt(cont == 1 and "@KAL" or "@EK") end
    end
    local ej = (not ls) and place and EJArt(place) or nil
    if ls then
      -- a loading screen painting: show a wide band through its middle
      row.art:SetTexture(ls)
      local band = 0.96 * 1.86 / ((LIST_W - 12) / ROW_H)
      local mid = 0.535
      row.art:SetTexCoord(0.02, 0.98, mid - band / 2, mid + band / 2)
      row.art:Show()
      row.shade:Hide()
    elseif ej then
      -- journal button pictures use the top-left 174x96 of a 256x128 file; show its middle band
      row.art:SetTexture(ej)
      local h = 0.7421875 * math.min(1, (174 / 96) / ((LIST_W - 12) / ROW_H))
      local top = (0.7421875 - h) * 0.45
      row.art:SetTexCoord(0, 0.68359375, top, top + h)
      row.art:Show()
      row.shade:Hide()
    elseif cell then
      local col, rw = cell % 2, math.floor(cell / 2)
      row.art:SetTexture("Interface\\AddOns\\DungeonRoute\\RouteArt")
      row.art:SetTexCoord(col * 0.5, col * 0.5 + 396 / 1024, rw * 60 / 1024, (rw + 1) * 60 / 1024)
      row.art:Show()
      row.shade:Hide()
    else
      row.art:Hide()
      row.shade:Show()
    end
    row.icon:SetTexture(KIND_ICON[it.kind])
    row.name:SetText(it.name)
    row.note:SetText(it.classNote or "")
    row.level:SetText((it.level or ""):gsub("^L", "LV "))
    row.quests:SetText(it.kind == "dungeon" and (it.questsDone == it.quests and it.quests > 0
      and string.format("%d/%d quests", it.questsDone, it.quests) or string.format("%d/%d quests", it.questsDone, it.quests)) or "")
    local parts = {}
    if it.current then parts[#parts + 1] = "|cffffd100You are here|r" end
    if it.visit then parts[#parts + 1] = it.visit end
    if it.kind == "questing" then parts[#parts + 1] = "Questing" end
    if it.kind == "class" then parts[#parts + 1] = it.inside and ("Class quest in " .. it.inside) or "Class quest" end
    if it.steps and it.steps > 0 then parts[#parts + 1] = string.format("%d/%d steps", it.stepsDone, it.steps) end
    if not it.canJump then parts[#parts + 1] = "above your level" end
    row.sub:SetText(table.concat(parts, "  ·  "))
    row.sub:SetTextColor(0.75, 0.75, 0.75)
    row.check:SetShown(it.done and not it.current)
    row:SetAlpha((it.done or not it.canJump) and not it.current and 0.55 or 1)
    row:Show()
    if it.current then curRow = i end
  end
  for i = #items + 1, #rows do rows[i]:Hide() end
  content:SetHeight(math.max(10, #items * (ROW_H + 4)))
  -- scroll so the part you are on is in view
  if curRow then
    local range = scroll.GetVerticalScrollRange and scroll:GetVerticalScrollRange()
    if type(range) == "number" then
      scroll:SetVerticalScroll(math.min(range, math.max(0, (curRow - 3) * (ROW_H + 4))))
    end
  end
end
ns.FillList = FillList

local function ToggleList()
  if list:IsShown() then list:Hide() return end
  list:ClearAllPoints()
  list:SetPoint("TOPRIGHT", ui, "TOPLEFT", -12, 0)
  FillList()
  list:Show()
end

Button("Route", 74, 132, function() ToggleList() end,
  "Show the whole route: questing zones, every dungeon visit and repeat stops. Click one to jump there.")

Button("Arrow", 210, 70, function()
  lastWaypointKey = nil
  if current then SetWaypoint(route[current]) end
end, "Set the arrow to this step again")

local NEXT_STEPS = 6

local function Lv(id)
  local q = quests[id]
  return q and q.l and ("[" .. q.l .. "] ") or ""
end

local function SplitLines(s)
  local out = {}
  if not s or s == "" then return out end
  for l in (s .. "\n"):gmatch("(.-)\n") do
    if l ~= "" then out[#out + 1] = l end
  end
  return out
end

----------------------------------------------------------------------
-- Quest item buttons (like the game's tracker) and "show on map"
----------------------------------------------------------------------
local function InCombat() return InCombatLockdown and InCombatLockdown() end

local function ItemSpell(id)
  if C_Item and C_Item.GetItemSpell then return C_Item.GetItemSpell(id) end
  if GetItemSpell then return GetItemSpell(id) end
end

local function ItemName(id)
  if C_Item and C_Item.GetItemNameByID then
    local n = C_Item.GetItemNameByID(id)
    if n then return n end
  end
  return GetItemInfo and GetItemInfo(id) or nil
end

local function ItemIcon(id)
  if C_Item and C_Item.GetItemIconByID then return C_Item.GetItemIconByID(id) end
  return GetItemIcon and GetItemIcon(id) or select(10, GetItemInfo(id))
end

local function ItemCooldown(id)
  if C_Container and C_Container.GetItemCooldown then return C_Container.GetItemCooldown(id) end
  if GetItemCooldown then return GetItemCooldown(id) end
  return 0, 0, 0
end

-- usable items in your bags: { {id=, name=lowercase} }, rebuilt on each refresh
local bagItems
local function BagItems()
  if bagItems then return bagItems end
  bagItems = {}
  local seen = {}
  local slots = (C_Container and C_Container.GetContainerNumSlots) or GetContainerNumSlots
  local itemId = (C_Container and C_Container.GetContainerItemID) or GetContainerItemID
  if not slots or not itemId then return bagItems end
  for bag = 0, NUM_BAG_SLOTS or 4 do
    for slot = 1, slots(bag) or 0 do
      local id = itemId(bag, slot)
      if id and not seen[id] then
        seen[id] = true
        local name = ItemName(id)
        if name and ItemSpell(id) then bagItems[#bagItems + 1] = { id = id, name = name:lower() } end
      end
    end
  end
  return bagItems
end

-- the item you need to use for a quest in your log: the game's own quest item if it has one,
-- else a usable item from your bags whose name is in the quest's text or objectives
local function QuestItem(id)
  if not id or TurnedIn(id) or not Accepted(id) or Finished(id) then return nil end
  local li = LogIndex(id)
  if li and GetQuestLogSpecialItemInfo then
    local ok, link = pcall(GetQuestLogSpecialItemInfo, li)
    local iid = ok and link and tonumber(tostring(link):match("item:(%d+)"))
    if iid then return iid end
  end
  local text = { QName(id), quests[id] and quests[id].o or "" }
  for _, o in ipairs(Objectives(id)) do text[#text + 1] = o[1] end
  text = table.concat(text, "\n"):lower()
  for _, it in ipairs(BagItems()) do
    if text:find(it.name, 1, true) then return it.id end
  end
  return nil
end

-- secure buttons live on their own holder so the tracker itself never becomes protected
local itemHolder = CreateFrame("Frame", "DungeonRouteItemHolder", UIParent)
itemHolder:SetSize(WIDTH, 10)
itemHolder:SetFrameStrata("LOW")
itemHolder:SetFrameLevel((ui:GetFrameLevel() or 1) + 10)
local itemButtons = {}
local itemPending  -- layout to apply when combat ends

local function GetItemButton(i)
  local b = itemButtons[i]
  if b then return b end
  b = CreateFrame("Button", "DungeonRouteItemButton" .. i, itemHolder, "SecureActionButtonTemplate")
  b:SetSize(26, 26)
  b:RegisterForClicks("AnyUp")
  b.icon = b:CreateTexture(nil, "ARTWORK")
  b.icon:SetAllPoints()
  b.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
  local border = b:CreateTexture(nil, "OVERLAY")
  border:SetTexture("Interface\\Buttons\\UI-Quickslot2")
  border:SetPoint("TOPLEFT", -11, 11)
  border:SetPoint("BOTTOMRIGHT", 11, -11)
  b:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
  b:SetPushedTexture("Interface\\Buttons\\UI-Quickslot-Depress")
  b.count = b:CreateFontString(nil, "OVERLAY", "NumberFontNormal")
  b.count:SetPoint("BOTTOMRIGHT", -1, 1)
  b.cd = CreateFrame("Cooldown", nil, b, "CooldownFrameTemplate")
  b.cd:SetAllPoints()
  b:SetScript("OnEnter", function(self)
    if not self.itemId then return end
    GameTooltip:SetOwner(self, "ANCHOR_LEFT")
    GameTooltip:SetHyperlink("item:" .. self.itemId)
    GameTooltip:Show()
  end)
  b:SetScript("OnLeave", function() GameTooltip:Hide() end)
  b:Hide()
  itemButtons[i] = b
  return b
end

local function UpdateItemLooks()
  for _, b in ipairs(itemButtons) do
    if b.itemId and b:IsShown() then
      local start, dur, enable = ItemCooldown(b.itemId)
      if b.cd.SetCooldown then b.cd:SetCooldown(start or 0, dur or 0) end
      local n = GetItemCount and GetItemCount(b.itemId) or 0
      b.count:SetText(n > 1 and n or "")
      b.icon:SetDesaturated(n == 0)
    end
  end
end

-- places = { {itemId=, y=} } in tracker coordinates; only out of combat
local function ApplyItemButtons(places)
  if InCombat() then itemPending = places; UpdateItemLooks() return end
  itemPending = nil
  itemHolder:ClearAllPoints()
  local l, t = ui:GetLeft(), ui:GetTop()
  itemHolder:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", l or 0, t or 0)
  if ui:IsShown() and l and t then itemHolder:Show() else itemHolder:Hide() end
  for i, p in ipairs(places) do
    local b = GetItemButton(i)
    b.itemId = p.itemId
    b:SetAttribute("type", "item")
    b:SetAttribute("item", "item:" .. p.itemId)
    b.icon:SetTexture(ItemIcon(p.itemId))
    b:ClearAllPoints()
    b:SetPoint("TOPRIGHT", itemHolder, "TOPLEFT", WIDTH - 2, p.y - 1)
    b:Show()
  end
  for i = #places + 1, #itemButtons do
    itemButtons[i]:Hide()
    itemButtons[i].itemId = nil
  end
  UpdateItemLooks()
end

-- where a quest happens next on the route: objectives if open, the turn-in if done, else the pickup
local function QuestSpot(id)
  local want = Finished(id) and "turnin" or (Accepted(id) and "do") or "accept"
  local any
  for _, x in ipairs(route) do
    for _, q in ipairs(x.ids) do
      if q == id and x.s.m and x.s.x then
        if x.s.k == want then return x.s end
        any = any or x.s
      end
    end
  end
  return any
end

local function OpenMapAt(s)
  if not (s and s.m and s.x) then return false end
  if C_Map and C_Map.SetUserWaypoint and UiMapPoint and UiMapPoint.CreateFromCoordinates then
    pcall(C_Map.SetUserWaypoint, UiMapPoint.CreateFromCoordinates(s.m, s.x / 100, s.y / 100))
  end
  if OpenWorldMap then
    if pcall(OpenWorldMap, s.m) then return true end
  end
  if WorldMapFrame then
    if not WorldMapFrame:IsShown() and ToggleWorldMap then ToggleWorldMap() end
    if WorldMapFrame.SetMapID then pcall(WorldMapFrame.SetMapID, WorldMapFrame, s.m) end
    return true
  end
  return false
end

-- left-click on a quest: the map with that quest, like the game's tracker
local function ShowQuestOnMap(id)
  if InCombat() then notice("the map can't be opened in combat.") return end
  if QuestMapFrame_OpenToQuestDetails and LogIndex(id) then
    if pcall(QuestMapFrame_OpenToQuestDetails, id) then return end
  end
  if OpenMapAt(QuestSpot(id)) then return end
  -- not on the route: open the quest log on it
  local li = LogIndex(id)
  if li and QuestLogFrame and QuestLog_SetSelection then
    pcall(function()
      ShowUIPanel(QuestLogFrame)
      QuestLog_SetSelection(li)
    end)
  end
end

-- a quest as a tracker entry
local function QuestEntry(id, inside)
  local e = { title = Lv(id) .. QName(id), lines = {}, item = QuestItem(id),
    tip = "Click to show it on the map", onClick = function() ShowQuestOnMap(id) end }
  if TurnedIn(id) then
    e.icon, e.dim = "done", true
    e.lines[1] = "|cff00ff00Turned in|r"
  elseif Finished(id) then
    e.icon = "turnin"
    e.lines[1] = "|cff00ff00Ready for turn-in|r"
  elseif Accepted(id) then
    e.icon = "progress"
    local objs = Objectives(id)
    for _, o in ipairs(objs) do
      e.lines[#e.lines + 1] = (o[2] and "|cff00ff00- " or "|cffffffff- ") .. o[1] .. "|r"
    end
    if #objs == 0 and quests[id] and quests[id].o then e.lines[1] = quests[id].o end
  else
    e.icon, e.dim = "accept", true
    e.lines[1] = (inside and inside[id]) and "|cff999999Picked up inside the dungeon|r"
      or "|cff999999Not picked up yet|r"
  end
  return e
end

local STEP_ICON = { accept = "accept", inside = "accept", turnin = "turnin", ["do"] = "progress",
  run = "progress", go = "go", grind = "grind", loot = "loot" }

-- yellow ? only for a turn-in that is ready now; grey ? for one that comes later
local function IconFor(x)
  if x.s.k == "turnin" then
    for _, id in ipairs(x.ids) do if not Finished(id) then return "progress" end end
  end
  return STEP_ICON[x.s.k]
end

-- sections to show: { key, title, entries = { {icon, title, lines, dim, tip, onClick} } }
local function BuildSections(r)
  local sections = {}
  -- 1) the current step
  local t, s = StepText(r)
  local stepItem
  for _, id in ipairs(r.ids) do stepItem = stepItem or QuestItem(id) end
  local cur = { icon = IconFor(r), title = t, lines = SplitLines(s), item = stepItem,
    tip = "Click to show it on the map and point the arrow here again", onClick = function()
      lastWaypointKey = nil
      SetWaypoint(r)
      if not InCombat() then OpenMapAt(r.s.k == "grind" and Pick(r.s) or r.s) end
    end }
  local n, done = 0, 0
  for _, x in ipairs(route) do
    if x.leg == r.leg then
      n = n + 1
      if StepDone(x) then done = done + 1 end
    end
  end
  -- level goes in its own slot on the right of the bar (dev28): long names are cut, the level never is
  local lv = ""
  if r.leg.lv then
    lv = r.leg.lv[1] == r.leg.lv[2] and string.format("L%d", r.leg.lv[1])
      or string.format("L%d-%d", r.leg.lv[1], r.leg.lv[2])
  end
  local rg = AllRanges()[r.leg]            -- dev51: the same levels as the Route list card
  if rg and rg[1] then lv = RangeText(rg[1], rg[2]) end
  if r.s.lvl then lv = string.format("L%.1f", r.s.lvl) end
  local legName = LegTitle(r.leg)
  sections[#sections + 1] = { key = "step", title = legName,
    info = string.format("%s|cffaaaaaa%d/%d|r", lv ~= "" and ("|cffffffff" .. lv .. "|r  ") or "", done + 1, n),
    entries = { cur } }
  if db.compact then return sections end

  -- 2) the quests that matter now: all quests of this dungeon, or your quests of this part of the route
  local qs = {}
  local runIds
  for _, x in ipairs(r.leg.steps) do
    if x.k == "run" then runIds = x end
  end
  local qtitle, qinfo = "Quests", nil
  if runIds and (r.leg.dungeon or r.leg.plan) and (r.s.k == "go" or r.s.k == "run" or r.s.k == "inside"
      or r.s.k == "loot" or r.s.k == "accept" or r.s.k == "turnin") then
    local ids, fin, inside = {}, 0, {}
    for _, x in ipairs(r.leg.steps) do
      if x.k == "inside" then for _, id in ipairs(x.ids) do inside[id] = true end end
    end
    for _, id in ipairs(runIds.ids) do
      if ClassOk(id) then
        ids[#ids + 1] = id
        if Finished(id) then fin = fin + 1 end
      end
    end
    if #ids > 0 then
      qtitle = "Dungeon quests"
      qinfo = string.format("|cffaaaaaa%d/%d|r", fin, #ids)
      for _, id in ipairs(ids) do qs[#qs + 1] = QuestEntry(id, inside) end
    end
  end
  local seen = {}
  if #qs == 0 then
    local function add(id)
      if not seen[id] and ClassOk(id) and Accepted(id) and not TurnedIn(id) then
        seen[id] = true
        qs[#qs + 1] = QuestEntry(id)
      end
    end
    for _, id in ipairs(r.ids) do add(id) end
    for _, x in ipairs(route) do
      if x.leg == r.leg then for _, id in ipairs(x.ids) do add(id) end end
    end
  else
    for _, id in ipairs(runIds.ids) do seen[id] = true end
  end
  if #qs > 0 then sections[#sections + 1] = { key = "quests", title = qtitle, info = qinfo, entries = qs } end

  -- 3) what comes next
  local nxt = {}
  for i = current + 1, #route do
    if #nxt >= NEXT_STEPS then break end
    local x = route[i]
    if not StepDone(x) then
      inList = true
      local nt, ns2 = StepText(x)
      inList = false
      -- one line per step, like a short list; the details are in the tooltip
      if x.leg ~= r.leg then nt = nt .. "  |cff999999(" .. LegTitle(x.leg) .. ")|r" end
      nxt[#nxt + 1] = { icon = IconFor(x), title = nt, lines = {}, dim = true, small = true,
        tip = ((ns2 and ns2 ~= "") and (ns2 .. "\n\n") or "") .. "|cff999999Click to show it on the map|r",
        onClick = function() if not InCombat() then OpenMapAt(x.s.k == "grind" and Pick(x.s) or x.s) end end }
    end
  end
  if #nxt > 0 then sections[#sections + 1] = { key = "next", title = "Next steps", entries = nxt } end

  -- 4) everything else in your quest log, so the default tracker is not missed
  local others = {}
  if GetNumQuestLogEntries and GetQuestLogTitle then
    for i = 1, GetNumQuestLogEntries() do
      local qtitle2, level, _, isHeader, _, _, _, qid = GetQuestLogTitle(i)
      if qtitle2 and not isHeader and qid and not seen[qid] then
        local inRoute = false
        for _, x in ipairs(route) do
          if x.leg == r.leg then for _, id in ipairs(x.ids) do if id == qid then inRoute = true end end end
        end
        if not inRoute then
          local e = QuestEntry(qid)
          if e.icon == "accept" then e.icon, e.dim, e.lines = "progress", false, {} end -- it is in your log
          e.title = (level and level > 0 and ("[" .. level .. "] ") or "") .. qtitle2
          if not quests[qid] and #e.lines == 0 then e.lines[1] = "" end
          others[#others + 1] = e
        end
      end
    end
  end
  if #others > 0 then
    sections[#sections + 1] = { key = "other", title = "Other quests", info = string.format("|cffaaaaaa%d|r", #others),
      entries = others, closedByDefault = true }
  end
  -- dev31: "Next steps" right under the current step, above the quest list
  for i, sec in ipairs(sections) do
    if sec.key == "next" and i > 2 then
      table.remove(sections, i)
      table.insert(sections, 2, sec)
      break
    end
  end
  return sections
end

local function Collapsed(sec)
  db.collapsed = db.collapsed or {}
  local v = db.collapsed[sec.key]
  if v == nil then return sec.closedByDefault and true or false end
  return v
end

local function Layout(sections)
  usedEntries, usedHeaders = 0, 0
  local y = 0
  local places = {}
  mainHeader:Show()
  mainHeader.toggle.t:SetText(db.trackerCollapsed and "+" or "-")
  mainHeader.toggle:SetScript("OnClick", function()
    db.trackerCollapsed = not db.trackerCollapsed
    Refresh()
  end)
  y = y - mainHeader:GetHeight()
  if db.trackerCollapsed then
    btnRow:Hide()
  else
    btnRow:ClearAllPoints()
    btnRow:SetPoint("TOPLEFT", ui, "TOPLEFT", 0, y - 2)
    btnRow:Show()
    y = y - 24
    for _, sec in ipairs(sections) do
      local h = GetHeader()
      h:ClearAllPoints()
      h:SetPoint("TOPLEFT", ui, "TOPLEFT", 0, y - 2)
      h.text:SetText(sec.title)
      h.info:SetText(sec.info or "")
      local closed = Collapsed(sec)
      h.toggle.t:SetText(closed and "+" or "-")
      local toggle = function()
        db.collapsed = db.collapsed or {}
        db.collapsed[sec.key] = not Collapsed(sec)
        Refresh()
      end
      h.toggle:SetScript("OnClick", toggle)
      h:SetScript("OnClick", toggle)
      h:Show()
      y = y - h:GetHeight() - 6
      if not closed then
        for _, d in ipairs(sec.entries) do
          local e = GetEntry()
          e:ClearAllPoints()
          e:SetPoint("TOPLEFT", ui, "TOPLEFT", 0, y)
          SetIcon(e, d.icon)
          e.title:SetText(d.title)
          e.titleColor = d.dim and { 0.75, 0.62, 0.1 } or { 1, 0.82, 0 }
          e.title:SetTextColor(unpack(e.titleColor))
          e.body:SetText(table.concat(d.lines or {}, "\n"))
          e.icon:SetAlpha(d.dim and 0.7 or 1)
          e.icon:SetSize(d.small and 14 or 20, d.small and 14 or 20)
          e.tip, e.onClick = d.tip, d.onClick
          local tw = d.item and (WIDTH - 32 - 30) or (WIDTH - 32)
          e.title:SetWidth(tw)
          e.body:SetWidth(tw)
          if d.item and #places < 8 then places[#places + 1] = { itemId = d.item, y = y } end
          local bh = (d.lines and #d.lines > 0 and table.concat(d.lines) ~= "") and (e.body:GetStringHeight() + 2) or 0
          local eh = math.max(20, e.title:GetStringHeight() + 2 + bh)
          e:SetHeight(eh)
          e:Show()
          y = y - eh - (d.small and 3 or 8)
        end
      end
    end
  end
  for i = usedEntries + 1, #entryPool do entryPool[i]:Hide() end
  for i = usedHeaders + 1, #headerPool do headerPool[i]:Hide() end
  ui:SetHeight(math.max(40, -y))
  -- dev50: only the header has to stay on screen; a long list may run off the bottom instead of the game
  -- pushing the whole window up (that moved the header when you jumped around the route)
  if ui.SetClampRectInsets then ui:SetClampRectInsets(0, 0, 0, math.max(0, math.max(40, -y) - 60)) end
  ApplyItemButtons(places)
end

function Refresh()
  if not db then return end
  bagItems = nil
  FindCurrent()
  if not current then
    SetArrowTarget(nil)
    local lvl = UnitLevel("player") or 1
    local line
    local maxLevel = ns.maxLevel or 40
    local sub = string.format("The route goes up to level %d for now.", maxLevel)
    if lvl >= maxLevel then
      line = string.format("Level %d reached. Well played!", maxLevel)
      sub = maxLevel >= 60 and "The leveling route is finished." or sub
    elseif #route > 0 then
      line = "Route done. Repeat your current dungeon until the next update."
    else
      line = "No dungeon quests left for your level."
    end
    Layout({ { key = "step", title = "Dungeon Route", entries = { { title = line,
      lines = { sub } } } } })
  else
    local r = route[current]
    Layout(BuildSections(r))
    SetWaypoint(r)
  end
  if list:IsShown() then FillList() end
end

----------------------------------------------------------------------
-- Hide the game's own quest tracker while ours is shown (/dr tracker brings it back)
----------------------------------------------------------------------
local blizzHooked = {}
local function BlizzTrackers()
  local out = {}
  for _, n in ipairs({ "ObjectiveTrackerFrame", "QuestWatchFrame", "WatchFrame" }) do
    if _G[n] then out[#out + 1] = _G[n] end
  end
  return out
end

local function WantBlizzHidden() return ui:IsShown() and not db.keepBlizzTracker end

local function HideBlizz(f)
  if InCombatLockdown and InCombatLockdown() then f:SetAlpha(0) else f:SetAlpha(0); f:Hide() end
end

local function UpdateBlizzTracker()
  if not db then return end
  for _, f in ipairs(BlizzTrackers()) do
    if not blizzHooked[f] then
      blizzHooked[f] = true
      f:HookScript("OnShow", function(self) if WantBlizzHidden() then HideBlizz(self) end end)
    end
    if WantBlizzHidden() then
      HideBlizz(f)
    else
      f:SetAlpha(1)
      if not f:IsShown() and not (InCombatLockdown and InCombatLockdown()) then f:Show() end
    end
  end
end

-- start where the game's tracker sits, until you drag ours somewhere else
local function PlaceLikeBlizz()
  local f = BlizzTrackers()[1]
  if not f or not f.GetTop or not f:GetTop() then return end
  ui:ClearAllPoints()
  ui:SetPoint("TOPRIGHT", UIParent, "BOTTOMLEFT", f:GetRight() or 0, f:GetTop() or 0)
end

ui:SetScript("OnShow", function() UpdateBlizzTracker(); if not InCombat() then itemHolder:Show() end end)
ui:SetScript("OnHide", function() UpdateBlizzTracker(); if not InCombat() then itemHolder:Hide() end end)
ns.Refresh = Refresh

----------------------------------------------------------------------
-- Events
----------------------------------------------------------------------
local pending = false
local function Soon()
  if pending then return end
  pending = true
  C_Timer.After(0.4, function() pending = false; Refresh() end)
end

DR:RegisterEvent("ADDON_LOADED")
DR:RegisterEvent("PLAYER_LOGIN")
DR:SetScript("OnEvent", function(self, event, arg1)
  if event == "ADDON_LOADED" and arg1 == ADDON then
    DungeonRouteDB = DungeonRouteDB or {}
    DungeonRouteCharDB = DungeonRouteCharDB or {}
    db, cdb = DungeonRouteDB, DungeonRouteCharDB
    cdb.done = cdb.done or {}
    cdb.stack = cdb.stack or {}
    cdb.turnedIn = cdb.turnedIn or {}
    cdb.forced = cdb.forced or {} -- dungeons you jumped back to, kept on the route above their level
    if db.trackerPos then
      ui:ClearAllPoints()
      ui:SetPoint(db.trackerPos[1], UIParent, db.trackerPos[2], db.trackerPos[3], db.trackerPos[4])
    end
    if db.arrowPos then
      arrow:ClearAllPoints()
      arrow:SetPoint(db.arrowPos[1], UIParent, db.arrowPos[2], db.arrowPos[3], db.arrowPos[4])
    end
  elseif event == "PLAYER_LOGIN" then
    local faction = UnitFactionGroup("player")
    local data = ns.data and ns.data[faction]
    if not data then
      msg("No route for this character's faction yet.")
      return
    end
    playerClass = select(2, UnitClass("player"))
    quests, legs = data.quests, data.legs
    ns.maxLevel = data.maxLevel or ns.maxLevel or 40
    -- Humans get the questing plan (Elwynn, Westfall, Hall of Thanes, Deadmines) first
    local race = select(2, UnitRace("player"))
    local plan = ns.data[race]
    if plan and faction == "Alliance" then
      local merged, inPlan = {}, {}
      for id, q in pairs(data.quests) do merged[id] = q end
      for id, q in pairs(plan.quests) do merged[id] = merged[id] or q end
      local all = {}
      local planLegs = (plan.byClass and (plan.byClass[playerClass] or plan.byClass.DEFAULT)) or plan.legs or {}
      for _, leg in ipairs(planLegs) do all[#all + 1] = leg; inPlan[leg.name] = true end
      local nPlan = #all
      for _, leg in ipairs(data.legs) do
        -- dev37: the questing plan has its own Hall of Thanes repeat, so the faction route's early
        -- "repeat" stop (14-15) would only show up again after the Deadmines
        local earlyRepeat = leg.name:find("^Level up") and leg.lv and leg.lv[2] <= 16
        if not inPlan[leg.name] and not earlyRepeat then
          -- dev48: a class stop under 16 (bear form at 10, Symbol of Life at 12) goes into the questing
          -- plan where its level fits, not after the Deadmines
          local at
          if leg.clsq and (leg.target or 99) < 16 then
            for i = 1, nPlan do
              if all[i].lv and all[i].lv[1] > leg.target then at = i break end
            end
          end
          if at then table.insert(all, at, leg); nPlan = nPlan + 1 else all[#all + 1] = leg end
        end
      end
      quests, legs = merged, all
      IndexPrep(planLegs, true)
    end
    IndexPrep(data.legs)
    playerClass = select(2, UnitClass("player"))
    -- dev40: a class stop for another class (e.g. the Paladin's Verigan's Fist for a Hunter) leaves two
    -- repeat stops in a row; join them into one (17-21 instead of 17-20 and 20-21)
    do
      local function isRepeat(l) return l.name:find("^Level up") ~= nil end
      local function skip(l) return l.clsq and not ClassOk(l.clsq) end
      local out, pending = {}, nil
      for _, leg in ipairs(legs) do
        if skip(leg) then
          -- left out for this class anyway
        elseif isRepeat(leg) then
          if pending then
            local merged = {}
            for k, v in pairs(leg) do merged[k] = v end
            merged.lv = { math.min(pending.lv and pending.lv[1] or 99, leg.lv and leg.lv[1] or 99), leg.lv and leg.lv[2] or 60 }
            merged.target = math.min(pending.target or 99, leg.target or 99)
            pending = merged
          else
            pending = leg
          end
        else
          if pending then out[#out + 1] = pending; pending = nil end
          out[#out + 1] = leg
        end
      end
      if pending then out[#out + 1] = pending end
      legs = out
    end
    BuildRoute()
    for _, e in ipairs({ "QUEST_ACCEPTED", "QUEST_TURNED_IN", "QUEST_REMOVED", "QUEST_LOG_UPDATE",
      "PLAYER_LEVEL_UP", "TAXIMAP_OPENED", "ZONE_CHANGED_NEW_AREA", "PLAYER_ENTERING_WORLD", "PLAYER_XP_UPDATE", "BAG_UPDATE_DELAYED", "PLAYER_REGEN_ENABLED", "BAG_UPDATE_COOLDOWN" }) do
      pcall(self.RegisterEvent, self, e)
    end
    if not db.trackerPos then PlaceLikeBlizz() end
    -- a position saved before dev50 may hang from the bottom edge: hold it by the top from now on
    if db.trackerPos and not tostring(db.trackerPos[1]):find("^TOP") then
      C_Timer.After(1, function() if ui:IsShown() then AnchorTop() end end)
    end
    if not db.hidden then ui:Show() end
    UpdateBlizzTracker()
    TrackXP()
    CheckInstance()
    Soon()
    if not cdb.greeted then
      cdb.greeted = true
      msg("loaded. Type /dr to show or hide, /dr help for commands. Already past the starting zones? Route > Skip starting zone.")
    end
  elseif event == "PLAYER_XP_UPDATE" then
    TrackXP()
    Soon()
  elseif event == "QUEST_TURNED_IN" then
    if arg1 then cdb.turnedIn[arg1] = true end
    Soon()
  elseif event == "TAXIMAP_OPENED" then
    local ok, n = pcall(ns.LearnTaxi)
    if ok and n and n > 0 then notice(string.format("learned %d flight path%s for the arrow.", n, n > 1 and "s" or "")) end
  elseif event == "PLAYER_LEVEL_UP" then
    C_Timer.After(1, function() TrackXP(); BuildRoute(); Refresh() end)
  elseif db and legs[1] then
    if event == "ZONE_CHANGED_NEW_AREA" or event == "PLAYER_ENTERING_WORLD" then CheckInstance() end
    Soon()
  end
end)

----------------------------------------------------------------------
-- Slash commands
----------------------------------------------------------------------
SLASH_DUNGEONROUTE1 = "/dr"
SLASH_DUNGEONROUTE2 = "/dungeonroute"
SlashCmdList.DUNGEONROUTE = function(input)
  local cmd = (input or ""):lower():match("^%s*(%S*)")
  if cmd == "" then
    if ui:IsShown() then ui:Hide(); db.hidden = true else ui:Show(); db.hidden = false; Refresh() end
  elseif cmd == "back" or cmd == "undo" then
    Undo()
  elseif cmd == "route" then
    ToggleList()
  elseif cmd == "skipstart" then
    SkipStart()
  elseif cmd == "art" then
    for _, name in ipairs({ "The Deadmines", "The Stockade", "Scarlet Monastery", "Razorfen Downs", "Zul'Farrak", "@EK", "@KAL" }) do
      msg(name .. ": " .. (LoadScreenArt(name) or "not in this game client"))
    end
  elseif cmd == "travel" then
    local known = {}
    for name, v in pairs(cdb.taxi or {}) do if v then known[#known + 1] = name end end
    table.sort(known)
    msg(#known > 0 and ("flight paths known: " .. table.concat(known, ", "))
      or "no flight paths read yet: open any flight master's map once (until then only your home city's is used).")
    local d = ns.travelDebug
    if d then
      msg(string.format("last check: walking %s, best way %s%s (usable flight paths: %d)",
        d.direct < math.huge and string.format("%d s", d.direct) or "not possible",
        d.best < math.huge and string.format("%d s", d.best) or "none",
        d.last and (" via " .. d.last) or "", d.known))
    end
  elseif cmd == "reset" then
    wipe(cdb.done); wipe(cdb.stack); wipe(cdb.forced)
    BuildRoute()
    lastWaypointKey = nil
    msg("progress reset. Steps for quests you have already done still tick off by themselves.")
    Refresh()
  elseif cmd == "all" then
    db.showAll = not db.showAll
    BuildRoute(); Refresh()
    msg(db.showAll and "showing every dungeon, also ones below your level." or "hiding dungeons below your level.")
  elseif cmd == "list" then
    if not current then msg("nothing left.") return end
    local leg = route[current].leg
    msg("|cffffcc00" .. leg.name .. "|r")
    for i, r in ipairs(route) do
      if r.leg == leg then
        local t = StepText(r)
        DEFAULT_CHAT_FRAME:AddMessage((i == current and "|cffffcc00> " or (StepDone(r) and "|cff777777  " or "|cffffffff  ")) .. t .. "|r")
      end
    end
  elseif cmd == "tracker" then
    db.keepBlizzTracker = not db.keepBlizzTracker
    UpdateBlizzTracker()
    msg(db.keepBlizzTracker and "showing the game's own quest tracker too." or "hiding the game's quest tracker while Dungeon Route is shown.")
  elseif cmd == "lock" then
    db.locked = not db.locked
    msg(db.locked and "window locked." or "window unlocked. Drag a header bar to move it.")
  elseif cmd == "move" then
    db.trackerPos = nil
    PlaceLikeBlizz()
    msg("window moved back to where the game's quest tracker sits.")
  elseif cmd == "compact" then
    db.compact = not db.compact
    Refresh()
    msg(db.compact and "showing only the current step." or "showing the quest list and the next steps.")
  elseif cmd == "arrow" then
    db.arrowHidden = not db.arrowHidden
    if db.arrowHidden then arrow:Hide() else lastWaypointKey = nil; Refresh() end
    msg(db.arrowHidden and "arrow hidden." or "arrow shown. Drag it to move it.")
  elseif cmd == "tomtom" then
    db.useTomTom = not db.useTomTom
    lastWaypointKey = nil; Refresh()
    msg(db.useTomTom and "also setting TomTom waypoints (if TomTom is installed)." or "not using TomTom.")
  elseif cmd == "runs" then
    if not db.runs or not next(db.runs) then msg("no dungeon runs measured yet.") return end
    for name, runs in pairs(db.runs) do
      local sum, mins = 0, 0
      for _, r in ipairs(runs) do sum = sum + r.xp; mins = mins + r.min end
      msg(string.format("%s: %d runs, average %d XP in %d min (%d XP/hour)", name, #runs, sum / #runs,
        mins / #runs, mins > 0 and sum / mins * 60 or 0))
    end
  else
    msg("/dr runs - XP you got per dungeon run")
    msg("/dr arrow - show or hide the arrow")
    msg("/dr compact - show only the current step, without the list")
    msg("/dr tracker - also show the game's own quest tracker")
    msg("/dr lock - lock or unlock the window; /dr move - put it back at the tracker's spot")
    msg("/dr tomtom - also use TomTom's arrow")
    msg("/dr - show or hide the window")
    msg("/dr list - list the steps of the current dungeon")
    msg("/dr route - open the route list to jump to any part of the route")
    msg("/dr skipstart - skip the starting-zone questing (about 1-12); dungeon quests are kept")
    msg("/dr travel - which flight paths the arrow knows, and why it picked its way")
    msg("/dr back - undo the last jump or step marked done")
    msg("/dr all - also show dungeons below your level")
    msg("/dr reset - clear steps you marked done or skipped")
  end
end
