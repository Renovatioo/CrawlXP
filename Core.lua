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

-- XP needed for each level. WoW: Forever uses Classic's curve unchanged: 4,084,700 XP from 1 to 60.
-- (dev86: the table before this was too low from level 16 up, 47,600 for level 33 where the game asks 58,600.)
local XP_FOR = { 400, 900, 1400, 2100, 2800, 3600, 4500, 5400, 6500, 7600, 8800, 10100,
  11400, 12900, 14400, 16000, 17700, 19400, 21300, 23200, 25200, 27300, 29400, 31700,
  34000, 36400, 38900, 41400, 44300, 47400, 50800, 54500, 58600, 62800, 67100, 71600,
  76100, 80800, 85700, 90700, 95800, 101000, 106300, 111800, 117500, 123200, 129100, 135100,
  141200, 147500, 153900, 160400, 167100, 173900, 180800, 187900, 195000, 202300, 209800 }

local activeRun          -- {name=, start=, xp=, level=} while inside a dungeon
local lastXP, lastMax, lastLevel

local function msg(text)
  DEFAULT_CHAT_FRAME:AddMessage("|cffffcc00CrawlXP:|r " .. tostring(text))
end

-- short feedback for button presses: shown briefly in the middle of the screen (like the game's
-- "not enough mana" text) instead of the chat, so pressing a button many times does not fill the chat.
-- Without that frame it goes to the chat, but the same line only once in 10 seconds.
local lastNotice, lastNoticeAt
local function notice(text)
  if UIErrorsFrame and UIErrorsFrame.AddMessage then
    UIErrorsFrame:AddMessage("CrawlXP: " .. tostring(text), 1, 0.82, 0)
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
  if cdb and cdb.skipClass then return false end   -- dev66 setting: skip class quests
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

-- dev58 (user): "if I log into a higher level character, it should see that this doesn't need two trips".
-- A dungeon's second visit (quests that need a higher level) is folded into the first when you are already
-- within a level of the second visit's target and the first visit is not done yet: one card, one trip, the
-- second visit's lead-ups before "Go", its quests in the run, its turn-ins after. `legs` is that view of
-- allLegs (the full list set at login); the folded cards are made once and reused.
local allLegs, lastView
local foldedOf = {}
local function FoldedLeg(first, second)
  local key = first.name
  if foldedOf[key] and foldedOf[key].second == second then return foldedOf[key].leg end
  local pre2, post2, run2, afterRun = {}, {}, nil, false
  for _, st in ipairs(second.steps) do
    if st.k == "run" then run2, afterRun = st, true
    elseif st.k ~= "go" then
      if afterRun then post2[#post2 + 1] = st else pre2[#pre2 + 1] = st end
    end
  end
  local steps = {}
  for _, st in ipairs(first.steps) do
    if st.k == "go" then
      for _, x in ipairs(pre2) do steps[#steps + 1] = x end
      steps[#steps + 1] = st
    elseif st.k == "run" and run2 then
      local ids = {}
      for _, id in ipairs(st.ids) do ids[#ids + 1] = id end
      for _, id in ipairs(run2.ids) do ids[#ids + 1] = id end
      local m = {}
      for k, v in pairs(st) do m[k] = v end
      m.ids = ids
      steps[#steps + 1] = m
    else
      steps[#steps + 1] = st
    end
  end
  for _, x in ipairs(post2) do steps[#steps + 1] = x end
  local leg = {}
  for k, v in pairs(first) do leg[k] = v end
  leg.steps = steps
  leg.folded = second.name
  if first.lv and second.lv then leg.lv = { first.lv[1], math.max(first.lv[2], second.lv[2]) } end
  if first.xp or second.xp then leg.xp = (first.xp or 0) + (second.xp or 0) end
  foldedOf[key] = { second = second, leg = leg }
  return leg
end

local function LegsView()
  if legs ~= lastView then allLegs = legs end      -- set anew at login
  local level = UnitLevel("player") or 1
  local out, skip = {}, {}
  for i, leg in ipairs(allLegs) do
    if not skip[leg] then
      local second
      if leg.dungeon and not leg.name:find("%(second visit%)$") then
        for j = i + 1, #allLegs do
          local l2 = allLegs[j]
          if l2.dungeon == leg.dungeon and l2.name == leg.name .. " (second visit)" then second = l2 break end
        end
      end
      local fold = false
      if second and level >= (second.target or 99) - 1 then
        -- only while the first visit is still to do
        for _, st in ipairs(leg.steps) do
          if st.k == "run" then
            for _, id in ipairs(st.ids or {}) do
              if ClassOk(id) and not Finished(id) then fold = true break end
            end
          end
        end
      end
      if fold then
        out[#out + 1] = FoldedLeg(leg, second)
        skip[second] = true
      else
        out[#out + 1] = leg
      end
    end
  end
  legs, lastView = out, out
end

local function BuildRoute()
  LegsView()
  route = {}
  local usedKeys = {}
  liveCache = nil
  for _, leg in ipairs(legs) do
    for _, s in ipairs(leg.steps) do s.ids = s.ids or {} end
  end
  local level = UnitLevel("player") or 1
  for n, leg in ipairs(allLegs or legs) do leg.uid = leg.uid or n end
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
        local noIds = s.k == "go" or s.k == "grind" or s.k == "fp"
        local ids = noIds and {} or StepIds(s)
        if cdb.dungeonsOnly and not key and not leg.clsq and not noIds then
          -- dev66 setting "dungeon quests only": plain questing steps keep only dungeon prep quests
          local only = {}
          for _, id in ipairs(ids) do if prepOf[id] then only[#only + 1] = id end end
          ids = only
        end
        if keep and (noIds or #ids > 0) then
          -- dev75: every "Level up: repeat the best dungeon" step had the same key, so Done (or a jump past one)
          -- marked all repeat stops on the route done. A key used before gets #2, #3... (the first keeps its
          -- old key, so saved progress stays)
          local key = leg.name .. "|" .. s.k .. "|" .. table.concat(s.ids, ",") .. "|" .. i
          -- each stop's place in the route (fixed for the session, the same order every login): repeat steps
          -- always carry it, other steps only when their key is taken already
          if s.k == "grind" or usedKeys[key] then key = key .. "#" .. (leg.uid or 0) end
          usedKeys[key] = true
          route[#route + 1] = { leg = leg, s = s, ids = ids, key = key }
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

-- dev57 (user): quests that start from a random drop (the Dire Maul class books) only count once you have
-- the quest; until then the route does not wait for them
local function Optional(id)
  local q = quests[id]
  if q == nil or Accepted(id) or TurnedIn(id) then return false end
  -- dev85: a far pick-up that pays less than repeat runs would in the same time (ns.TripEval) is not waited for
  -- either; it counts again the moment it is in your log
  if ns.tripSkip and ns.tripSkip[id] then return true end
  return q.drop == true
end

-- dev73: a quest you can only pick up once another quest is handed in (Leaders of the Fang after Nara Wildmane;
-- KILL ON SIGHT: High Ranking Dark Iron Officials after the first KILL ON SIGHT) is left out of pick-ups, the run
-- and the "Go" check until then; afterwards the route comes back for it. pa = all of these first, po = one of them.
-- dev75: a dungeon quest whose run step you marked done (Done, or a jump past it)
function ns.RunSkipped(id)
  for _, x in ipairs(route) do
    if x.s.k == "run" and cdb.done[x.key] then
      for _, q in ipairs(x.ids) do if q == id then return true end end
    end
  end
  return false
end

-- for the test route walker (tools/test/walk.py)
function ns.CurrentStep() return current and route[current] end
function ns.ClassOkTest(id) return ClassOk(id) end
function ns.OptionalTest(id) return Optional(id) end
function ns.QNameTest(id) return QName(id) end
function ns.RouteIds()
  local out, seen = {}, {}
  for _, r in ipairs(route) do
    for _, id in ipairs(r.ids or {}) do if not seen[id] then seen[id] = true; out[#out + 1] = id end end
  end
  return out
end

-- ids with an accept step anywhere on the route (made once per route build)
function ns.PickedUpSomewhere()
  if ns.pickedFor == legs and ns.picked then return ns.picked end
  local t = {}
  for _, leg in ipairs(legs) do
    for _, st in ipairs(leg.steps) do
      if st.k == "accept" then for _, id in ipairs(st.ids or {}) do t[id] = true end end
    end
  end
  ns.picked, ns.pickedFor = t, legs
  return t
end

function ns.Blocked(id)
  local q = quests[id]
  if not q or Accepted(id) then return false end
  -- dev85: a dungeon quest that needs a higher level than you have is not asked for yet (the stop before the
  -- dungeon levels you to where every quest can be taken; this is the safety net for a character off the plan)
  if q.r and prepOf[id] and q.r > (UnitLevel("player") or 1) then return true end
  if not q.pa and not q.po then return false end
  if q.pa then for _, p in ipairs(q.pa) do if not TurnedIn(p) then return true end end end
  if q.po then
    for _, p in ipairs(q.po) do if TurnedIn(p) then return false end end
    return true
  end
  return false
end

local function LegQuestsDone(leg)
  for _, s in ipairs(leg.steps) do
    if s.k == "run" then
      for _, id in ipairs(s.ids) do
        if ClassOk(id) and not Finished(id) and not Optional(id) and not ns.Blocked(id) then return false end
      end
      return true
    end
  end
  return false
end

-- quest ids of a step that still count. Plain questing you have clearly outleveled
-- (3+ levels) drops out unless it is in your log; dungeon prep quests never do.
local LiveIds0
local function LiveIds(r)
  local out = LiveIds0(r)
  -- dev74: a hand-in only waits for quests that are in your log (or already handed in). A character who starts
  -- past a zone (say at 20, never did the Westfall quests) was stuck on "Turn in: Goretusk Liver Pie".
  if r.s.k == "turnin" or r.s.k == "do" or r.s.k == "loot" then
    -- dev75: the same for "Complete" steps: a quest you abandoned isn't waited for here (you pick it up again
    -- at its pick-up step when that is still on your route)
    local keep = {}
    for _, id in ipairs(out) do
      if LogIndex(id) or TurnedIn(id) then
        -- you moved on from this dungeon (pressed Done on its run, or jumped past it) with this quest unfinished:
        -- don't hold the hand-ins for it; it waits in "Other quests" and says where it goes once it's done
        if r.s.k == "turnin" and not Finished(id) and ns.RunSkipped(id) then
        else keep[#keep + 1] = id end
      end
    end
    return keep
  end
  return out
end
function LiveIds0(r)
  local k = r.s.k
  local out = {}
  -- dev73: a quest you can't pick up yet (its first part isn't handed in) is not waited for
  local waits = k == "accept" or k == "run" or k == "inside" or k == "do" or k == "turnin" or k == "loot"
  if not (r.s.lvl and k ~= "go" and k ~= "run" and (UnitLevel("player") or 1) >= r.s.lvl + 3) then
    for _, id in ipairs(r.ids) do
      if not Optional(id) and not (waits and ns.Blocked(id)) then out[#out + 1] = id end
    end
    return out
  end
  for _, id in ipairs(r.ids) do
    if (LogIndex(id) or MustDo(id)) and not Optional(id) and not (waits and ns.Blocked(id)) then out[#out + 1] = id end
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
  -- dev85: cu = { CLASS = level }: this class has a quest in the dungeon ahead that needs a higher level
  if s.cu and playerClass and s.cu[playerClass] and s.cu[playerClass] > u and not (cdb and cdb.skipClass) then u = s.cu[playerClass] end
  local w = math.floor(u + 0.5)
  if math.abs(u - w) <= 0.1 then return w end
  return u
end

function ns.UntilOf(s) return UntilLv(s) end      -- for the test route walker
local GrindShort   -- dev57, defined after Pick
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
  elseif k == "fp" then
    return ns.FpDone(r.s)
  elseif k == "loot" then
    for _, id in ipairs(ids) do
      if Finished(id) or TurnedIn(id) then return true end
    end
    return r.s.item ~= nil and GetItemCount ~= nil and GetItemCount(r.s.item) >= (r.s.count or 1)
  elseif k == "grind" then
    -- "until" may be a fraction (dev30: 14.72 = 72% into level 14)
    if LevelNow() >= UntilLv(r.s) - 0.001 then return true end
    -- dev57: only a sliver left and nothing ahead needs that level: close enough, move on
    return GrindShort ~= nil and GrindShort(r) == "skip"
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
  for pass = 1, 2 do
    current = nil
    for i, r in ipairs(route) do
      if not StepDone(r) then current = i; break end
    end
    -- dev85: on a new stop (or with new flight paths, a new level) the far pick-ups are weighed once; when that
    -- changes what is left out, look again
    if pass == 2 or not current or not ns.TripEval then return end
    local ok, changed = pcall(ns.TripEval, route[current].leg)
    if not ok or not changed then return end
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
    -- dev57: runs cut short (under 10 minutes, or under a tenth of a level's XP) are not real runs
    local lvlXP = XPAt((r.lvl or level) + 1) - XPAt(r.lvl or level)
    if math.abs((r.lvl or level) - level) <= 2 and (r.min or 0) >= 10 and (r.xp or 0) >= 0.1 * lvlXP then
      xp, mins, n = xp + r.xp, mins + r.min, n + 1
    end
  end
  if n == 0 then return nil end
  return xp / mins * 60, xp / n, n
end

-- dev53: until a dungeon is measured, guess what one run gives: kills per full run (elites and trash, a
-- rough pug clear) x2 for elites x1.4 group bonus / 5 players, mob level = middle of the dungeon's range,
-- x0.6 (Forever pays 60% of Classic kill XP in dungeons since 8 Nov). Same model as tools/dev18/route_sim.py.
local RUN_KILLS = { ["Alcaz Prison"] = 150, ["Blackfathom Deeps"] = 150, ["Blackmaw Hold"] = 180, ["Blackrock Depths"] = 440, ["Blackrock Spire"] = 240, ["City of Dalaran"] = 140, ["Dire Maul"] = 360, ["Excavation Site: Wetlands"] = 130, ["Gnomeregan"] = 220, ["Krol'dok Stronghold"] = 150, ["Maraudon"] = 280, ["Razorfen Downs"] = 170, ["Razorfen Kraul"] = 170, ["Scarlet Monastery"] = 440, ["Scholomance"] = 280, ["Shadowfang Keep"] = 140, ["Stratholme"] = 340, ["Sunken Temple"] = 260, ["The Deadmines"] = 140, ["The Drowned City"] = 140, ["The Hall of Thanes"] = 90, ["The Shaper's Terrace"] = 160, ["The Stockade"] = 120, ["Uldaman"] = 220, ["Zul'Farrak"] = 240,
  ["Ragefire Chasm"] = 80, ["Wailing Caverns"] = 170, ["Ruins of Lordaeron"] = 130,
  -- dev85: Scarlet Monastery's wings are repeat options of their own
  ["Scarlet Monastery (Graveyard)"] = 80, ["Scarlet Monastery (Library)"] = 110, ["Scarlet Monastery (Armory)"] = 120,
  ["Scarlet Monastery (Cathedral)"] = 130 }
function ns.RunKills(o) return (o.w and RUN_KILLS[o.n .. " (" .. o.w .. ")"]) or RUN_KILLS[o.n] end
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
  return (ns.RunKills(o) or 100) * 2 * 1.4 / 5 * MobXP(level, (o.lo + o.hi) / 2) * 0.6 * 0.8
end
ns.EstRunXP = EstRunXP

local LegTitle
-- dev85 (user): "when you can do dungeons, you should try to be in at least the orange area. Not red, but orange,
-- so people still want to go with you" and "grind the next dungeon, then one last run with all its quests".
-- A dungeon fits from one level under its group-finder range (its mobs are orange then) to the top of it.
-- Choice: the dungeon the route goes to next (s.nxt) as soon as it fits and is not a long trip further than an
-- option right where you are, unless a dungeon you measured pays clearly more per hour than you measured
-- there; else the best measured; else the highest one that fits and is not a long trip further.
-- Scarlet Monastery's wings are options of their own (o.w).
local function Pick(s, atLevel)
  if not s.opts or #s.opts == 0 then return { n = s.who, z = s.z, m = s.m, x = s.x, y = s.y } end
  local level = atLevel or UnitLevel("player") or 1
  local cands = {}
  -- fits: you are inside its group-finder range; the dungeon the route goes to next also one level under it
  local function fits(o)
    return level <= o.hi and (o.lo <= level or (o.n == s.nxt and o.lo <= level + 1))
  end
  for _, o in ipairs(s.opts) do
    -- fits your level, or you have already run it near your level (then it is clearly doable)
    if fits(o) or Rate(o.n, level) then cands[#cands + 1] = o end
  end
  if #cands == 0 then
    -- nothing fits (a character far off the plan): the options closest to your level
    local gap
    for _, o in ipairs(s.opts) do
      local g = (level < o.lo) and (o.lo - level) or (level - o.hi)
      if not gap or g < gap then gap = g end
    end
    for _, o in ipairs(s.opts) do
      local g = (level < o.lo) and (o.lo - level) or (level - o.hi)
      if g == gap then cands[#cands + 1] = o end
    end
  end
  local best, bestRate
  for _, o in ipairs(cands) do
    local rate = Rate(o.n, level)
    if rate and (not bestRate or rate > bestRate or (rate == bestRate and o.lo > best.lo and fits(o))) then best, bestRate = o, rate end
  end
  -- the dungeon ahead, when it fits (its highest wing that fits)
  local ahead
  if s.nxt then
    for _, o in ipairs(cands) do
      if o.n == s.nxt and fits(o) and (not ahead or o.lo > ahead.lo) then ahead = o end
    end
  end
  -- the nearest option from where you stand (nil when the map can't tell)
  local near
  for _, o in ipairs(cands) do
    local t = ns.OptSecs and ns.OptSecs(o)
    if t and (not near or t < near) then near = t end
  end
  if ahead then
    -- (user) "let's skip all the running as much as possible": not when it is a long trip further than an
    -- option right here; you go there once, with its quests, when the repeats are done
    local ta = ns.OptSecs and ns.OptSecs(ahead)
    local farAhead = near and ta and ta > near + 900
    local ra = Rate(ahead.n, level)
    if not farAhead and (not best or best.n == ahead.n or not ra or ra >= 0.85 * bestRate) then return ahead, cands end
  end
  if not best then
    -- nothing measured yet: the highest dungeon whose mobs are orange for you, not red
    -- ... and not a long trip away when a closer one fits too (user: Shadowfang Keep or the Deadmines "depending
    -- on the flight paths"): more than 15 minutes further than the nearest is left for when you have run it once
    for _, o in ipairs(cands) do
      local t = ns.OptSecs and ns.OptSecs(o)
      local far = near and t and t > near + 900
      if fits(o) and not far and (not best or o.lo > best.lo) then best = o end
    end
    if not best then
      for _, o in ipairs(cands) do
        local t = ns.OptSecs and ns.OptSecs(o)
        if not (near and t and t > near + 900) and (not best or o.lo > best.lo) then best = o end
      end
    end
    best = best or cands[1]
  end
  return best, cands
end
-- "Scarlet Monastery (Library)"
function ns.PickName(o) return o and (o.n .. (o.w and (" (" .. o.w .. ")") or "")) or "" end
-- seconds from where you stand to a repeat option's entrance, with the flight paths you know (kept for a minute)
function ns.OptSecs(o)
  if not (ns.TravelSecs and o and o.m and C_Map and C_Map.GetBestMapForUnit and C_Map.GetPlayerMapPosition) then return nil end
  local now = GetTime and GetTime() or 0
  ns.optSecs = ns.optSecs or {}
  local c = ns.optSecs[o]
  if c and now - c.at < 60 then return c.t end
  local m = C_Map.GetBestMapForUnit("player")
  local pos = m and C_Map.GetPlayerMapPosition(m, "player")
  local t
  if pos then
    local px, py = pos:GetXY()
    if px and py then t = ns.TravelSecs({ m = m, x = px * 100, y = py * 100 }, o) end
  end
  ns.optSecs[o] = { at = now, t = t }
  return t
end

-- dev57 (user): when a repeat step has only a bar or two left, another full run is not worth it. With less
-- than a quarter of a run (or two bars) to go: if a quest in the next steps needs the level you are short
-- of, the step says "kill a few mobs on the way" (about how many) and the arrow points at the next step;
-- if nothing ahead needs it, the step counts as done. Returns "kill"/"skip", XP to go, kills, level needed.
GrindShort = function(r)
  local s = r.s
  local target = UntilLv(s)
  local need = XPAt(target) - XPAt(LevelNow())
  if need <= 0 then return nil end
  local level = UnitLevel("player") or 1
  local lvlXP = XPAt(level + 1) - XPAt(level)
  local best = Pick(s)
  local _, perRun = Rate(best.n, level)
  perRun = perRun or EstRunXP(best, level) or lvlXP / 2
  -- dev75: only ever the last bit of a level (a level 9 who jumped to the level 60 repeat got "a sliver left":
  -- the run estimate for mobs 50 levels above you is huge)
  if need > lvlXP then return nil end
  if need > math.max(0.25 * perRun, 0.2 * lvlXP) then return nil end
  local idx
  for i, x in ipairs(route) do if x == r then idx = i break end end
  local needLv
  if idx then
    local curLeg, legs2 = r.leg, 0
    for i = idx + 1, math.min(#route, idx + 80) do
      local x = route[i]
      if x.leg ~= curLeg then
        curLeg, legs2 = x.leg, legs2 + 1
        if legs2 > 2 then break end
      end
      if x.s.k == "grind" then break end
      if x.s.k == "accept" or x.s.k == "inside" then
        for _, id in ipairs(x.ids or {}) do
          local q = quests[id]
          -- only a level this repeat would have reached (a stop "until 55% into 14" never makes 15)
          if q and q.r and q.r > level and q.r <= math.floor(target + 0.001) and not TurnedIn(id) then
            needLv = math.max(needLv or 0, q.r)
          end
        end
      end
    end
  end
  local kills = math.ceil(need / math.max(MobXP(level, level), 1))
  if needLv then return "kill", need, kills, needLv end
  return "skip", need, kills
end
ns.GrindShort = GrindShort

local inList = false -- true while writing the "Next" list: plain text, no live status

local function StepText(r)
  local s, ids = r.s, LiveIds(r)
  if #ids == 0 then ids = r.ids end
  if s.k == "accept" then
    -- dev73: say when a quest needs a higher level than you are (the route picks some up a level early)
    local need = 0
    for _, id in ipairs(ids) do
      local q = quests[id]
      if q and q.r and q.r > need and not Accepted(id) then need = q.r end
    end
    local lvl = UnitLevel("player") or 1
    if s.opt then
      -- dev85 (user): a pick-up that is not always there (Lonebrow's Journal): look, and move on if it isn't
      return "If it's there: " .. Names(ids), Where(s) .. "\n|cffaaaaaaNot there? Press Done and the route moves on without it.|r"
    end
    return "Accept: " .. Names(ids) .. (need > lvl and string.format("  |cffff8000(needs level %d)|r", need) or ""), Where(s)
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
    -- dev74: a dungeon quest with no pick-up step anywhere on the route starts inside (a drop, like The Glowing
    -- Shard in Wailing Caverns): not "not in your log yet"
    local picked = ns.PickedUpSomewhere()
    for _, x in ipairs(r.leg.steps) do
      if x.k == "run" then for _, id in ipairs(x.ids) do if not picked[id] then inside[id] = true end end end
    end
    local later = 0
    for _, x in ipairs(r.leg.steps) do
      if x.k == "run" then
        for _, id in ipairs(x.ids) do
          if ClassOk(id) and not inside[id] and not Optional(id) then
            if ns.Blocked(id) then
              later = later + 1                 -- dev73: a follow-up, picked up after this run
            else
              n = n + 1
              if not Accepted(id) then missing[#missing + 1] = QName(id) end
            end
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
    if later > 0 then
      check = (check and (check .. "\n") or "") .. string.format("|cffaaaaaa%d follow-up quest%s come%s after this run.|r",
        later, later == 1 and "" or "s", later == 1 and "s" or "")
    end
    return "Go to " .. r.leg.name, where .. (check and ((where ~= "" and "\n" or "") .. check) or "")
  elseif s.k == "loot" then
    local have = GetItemCount and s.item and GetItemCount(s.item) or 0
    local n = s.count or 1
    return string.format("Loot: %s%s", s.who, n > 1 and string.format(" (%d/%d)", have, n) or ""),
      string.format("In %s, for %s. %s", s.z or "?", Names(ids), s.note or "")
  elseif s.k == "inside" then return "Inside, pick up: " .. Names(ids), (s.who and s.who ~= "") and s.who or "Starts from an NPC or a dropped item in the dungeon"
  elseif s.k == "fp" then
    return "Get the flight path: " .. (s.who or "?"),
      (s.npc and ("Talk to " .. s.npc .. " - ") or "") .. Where({ who = s.z, x = s.x, y = s.y }) .. "\n|cffaaaaaaYou come through here anyway; later trips can fly.|r"
  elseif s.k == "grind" then
    local short, left, kills, needLv = GrindShort(r)
    if short == "kill" then
      return string.format("Kill a few mobs on the way to level %d", needLv),
        string.format("Only %d XP to go: about %d kills of your level, quicker than another run. A quest ahead needs level %d.",
          math.floor(left + 0.5), kills, needLv)
    end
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
    local others, seenOpt = {}, {}
    for _, o in ipairs(cands or {}) do
      if o ~= best and o.n ~= best.n and not seenOpt[o.n] then
        seenOpt[o.n] = true
        local r2 = Rate(o.n, level)
        others[#others + 1] = o.n .. (r2 and string.format(" %d XP/hour", r2) or " (not measured, try one run)")
      end
    end
    if #others > 0 then info = info .. "\nOther options: " .. table.concat(others, ", ") end
    local untilText = (target == math.floor(target)) and string.format("level %d", target)
      or string.format("%d%% into level %d", math.floor((target - math.floor(target)) * 100 + 0.5), math.floor(target))
    local why = ""
    if s.nxt and best.n == s.nxt then
      why = "\n|cffaaaaaaIt is your next dungeon: its last run is the one with all its quests.|r"
    end
    return string.format("Repeat %s until %s", ns.PickName(best), untilText),
      string.format("%d XP to go. %s%s", need, info, why)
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
-- dev92 (user picked it): the hand-painted crystal arrow in a gold frame, one picture that is turned. The grey
-- crystal is tinted, the gold frame on top is not. The 3D sheet and the flat arrow stay as fallbacks.
ns.arrowGem = arrowTex:SetTexture("Interface\\AddOns\\CrawlXP\\ArrowGem") ~= false
  and arrowShine:SetTexture("Interface\\AddOns\\CrawlXP\\ArrowGemFrame") ~= false
local arrowSheet = (not ns.arrowGem) and arrowTex:SetTexture("Interface\\AddOns\\CrawlXP\\ArrowSheet") ~= false
  and arrowShine:SetTexture("Interface\\AddOns\\CrawlXP\\ArrowSheetShine") ~= false
if ns.arrowGem then
  -- a slim arrow: drawn a little larger than the frame so it reads as well as the old one
  for _, t in ipairs({ arrowTex, arrowShine }) do
    t:ClearAllPoints(); t:SetPoint("CENTER", arrow, "CENTER", 0, 0); t:SetSize(88, 88)   -- dev93 (user: "a little big"): the arrow is 73 px long, inside the 84 px frame
  end
elseif arrowSheet then
  arrowTex:SetTexCoord(0, 1 / SHEET_COLS, 0, 1 / SHEET_COLS)
  arrowShine:SetTexCoord(0, 1 / SHEET_COLS, 0, 1 / SHEET_COLS)
elseif arrowTex:SetTexture("Interface\\AddOns\\CrawlXP\\Arrow") == false then
  arrowTex:SetTexture("Interface\\Minimap\\MinimapArrow")
  arrowShine:Hide()
elseif arrowShine:SetTexture("Interface\\AddOns\\CrawlXP\\ArrowShine") == false then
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
  elseif ns.arrowGem then
    -- dev95 (user: "if I turn fast, it stays for like 2 seconds"): turned by its texture coordinates, like the
    -- sheet arrow always was, instead of SetRotation
    local c, s = math.cos(rel) * 0.5, math.sin(rel) * 0.5
    local ulx, uly, llx, lly = 0.5 - c + s, 0.5 - s - c, 0.5 - c - s, 0.5 - s + c
    arrowTex:SetTexCoord(ulx, uly, llx, lly, 1 - llx, 1 - lly, 1 - ulx, 1 - uly)
    arrowShine:SetTexCoord(ulx, uly, llx, lly, 1 - llx, 1 - lly, 1 - ulx, 1 - uly)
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
arrowTitle:SetPoint("BOTTOM", arrow, "TOP", 0, ns.arrowGem and 6 or 2)   -- dev93: room between the arrow and its texts
arrowTitle:SetWidth(260)
local arrowDist = arrow:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
arrowDist:SetPoint("TOP", arrow, "BOTTOM", 0, ns.arrowGem and -6 or -2)
if ns.Skin then -- dev78: our fonts, the distance in gold like the promo
  ns.Skin.Font(arrowTitle, "entry"); ns.Skin.Color(arrowTitle, "text")
  ns.Skin.Font(arrowDist, "head", 14); ns.Skin.Color(arrowDist, "gold")
end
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

-- dev71 (user): the arrow used to point straight through cliffs and mountains between zones. Walking from one
-- zone into another now goes through a known passage: a few known ones (the Great Lift, the Talondeep Path,
-- Thandol Span) and every place you yourself walk from one zone into the next (learned, saved for all your
-- characters). The arrow only points; you steer. Cities count as the zone around them.
ns.CITY_PARENT = { [1453] = 1429, [1455] = 1426, [1454] = 1411, [1456] = 1412, [1458] = 1420, [1457] = 1438 }
ns.zoneCache = {}
function ns.ZoneOf(m)
  if not m then return nil end
  if ns.zoneCache[m] then return ns.zoneCache[m] end
  local z = m
  if C_Map and C_Map.GetMapInfo then
    local guard = 0
    local info = C_Map.GetMapInfo(z)
    while info and info.mapType and info.mapType > 3 and info.parentMapID and info.parentMapID > 0 and guard < 6 do
      z = info.parentMapID; info = C_Map.GetMapInfo(z); guard = guard + 1
    end
  end
  z = ns.CITY_PARENT[z] or z
  ns.zoneCache[m] = z
  return z
end
-- known passages: two sides (zone map, x, y), seconds to get through (lifts)
ns.PASSES = {
  { n = "the Great Lift", a = { m = 1413, x = 44.6, y = 91.3 }, b = { m = 1441, x = 32.2, y = 22.4 }, secs = 40, lift = true },
  { n = "the Talondeep Path", a = { m = 1440, x = 42.3, y = 71.0 }, b = { m = 1442, x = 78.2, y = 42.6 }, secs = 60 },
  { n = "Thandol Span", a = { m = 1437, x = 51.3, y = 8.0 }, b = { m = 1417, x = 43.8, y = 88.0 }, secs = 20 },
}
local travelNodes
ns.ResetTravel = function() travelNodes = nil end
local function BuildTravel()
  if travelNodes ~= nil then return travelNodes end
  travelNodes = false
  -- dev62: Horde characters use the Horde network (wind riders, zeppelins)
  local T = (ns.travelByFaction and ns.travelByFaction[UnitFactionGroup("player") or ""]) or ns.travel
  if not T or not (C_Map and C_Map.GetWorldPosFromMapPos) then return travelNodes end
  local nodes = {}
  for _, f in ipairs(T.fp) do
    local c, wx, wy = World(f.m, f.x / 100, f.y / 100)
    if c then nodes[#nodes + 1] = { kind = "fp", n = f.n, npc = f.npc, c = c, wx = wx, wy = wy, z = ns.ZoneOf(f.m) } end
  end
  ns.linked = {}
  for _, l in ipairs(T.links) do
    local ca, ax, ay = World(l.a.m, l.a.x / 100, l.a.y / 100)
    local cb, bx, by = World(l.b.m, l.b.x / 100, l.b.y / 100)
    if ca and cb then
      local A = { kind = l.kind, n = l.a.n, c = ca, wx = ax, wy = ay, secs = l.secs, z = ns.ZoneOf(l.a.m) }
      local B = { kind = l.kind, n = l.b.n, c = cb, wx = bx, wy = by, secs = l.secs, z = ns.ZoneOf(l.b.m) }
      A.to = B
      if not l.oneway then B.to = A end       -- dev85: the Menethil > Southshore > Auberdine boat sails one way round
      nodes[#nodes + 1] = A; nodes[#nodes + 1] = B
      if A.z and B.z then ns.linked[A.z .. ":" .. B.z] = true; ns.linked[B.z .. ":" .. A.z] = true end
    end
  end
  -- dev71: passages between zones; ns.gated[zone] = a passage out of that zone is known
  ns.gated = {}
  local function gate(n, ca, ax, ay, za, cb, bx, by, zb, secs, lift)
    if not (ca and cb and za and zb) or ca ~= cb then return end
    local A = { kind = "gate", n = n, c = ca, wx = ax, wy = ay, secs = secs or 0, z = za, lift = lift }
    local B = { kind = "gate", n = n, c = cb, wx = bx, wy = by, secs = secs or 0, z = zb, lift = lift }
    A.to, B.to = B, A
    nodes[#nodes + 1] = A; nodes[#nodes + 1] = B
    ns.gated[za], ns.gated[zb] = true, true
  end
  for _, p in ipairs(ns.PASSES) do
    local ca, ax, ay = World(p.a.m, p.a.x / 100, p.a.y / 100)
    local cb, bx, by = World(p.b.m, p.b.x / 100, p.b.y / 100)
    gate(p.n, ca, ax, ay, ns.ZoneOf(p.a.m), cb, bx, by, ns.ZoneOf(p.b.m), p.secs, p.lift)
  end
  for _, x in ipairs(db and db.crossings or {}) do
    gate(nil, x.c, x.ax, x.ay, x.a, x.c, x.bx, x.by, x.b, 0)
  end
  travelNodes = nodes
  return nodes
end

-- flight paths you start with, until you have opened a flight master's map once
local HOME_FP = { Human = "Stormwind", Dwarf = "Ironforge", Gnome = "Ironforge", NightElf = "Rut'theran Village",
  Orc = "Orgrimmar", Troll = "Orgrimmar", Tauren = "Thunder Bluff", Scourge = "Undercity" }
local function KnownFP(name)
  if cdb.taxi and next(cdb.taxi) then return cdb.taxi[name] == true end
  return HOME_FP[select(2, UnitRace("player")) or ""] == name
end

-- read which flight paths you know from the open flight map
local function LearnTaxi()
  local nodes = BuildTravel()
  if not nodes then return end
  cdb.taxi = cdb.taxi or {}
  -- dev85: the flight master you are standing at is one you know now, whatever the client's language calls it
  local pcont, pwx, pwy = PlayerWorld()
  if pcont then
    local nearest, nd
    for _, n in ipairs(nodes) do
      if n.kind == "fp" and n.c == pcont then
        local d = math.sqrt((n.wx - pwx) ^ 2 + (n.wy - pwy) ^ 2)
        if d <= 60 and (not nd or d < nd) then nearest, nd = n, d end
      end
    end
    if nearest then cdb.taxi[nearest.n] = true end
  end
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

-- dev90 (user: "That could be a problem. Not for my paladin. But for others."): riding speed used to count for
-- everyone from level 40. In WoW: Forever riding is bought (Apprentice Riding at 40, about 90 gold), so many
-- characters walk well past 40. A character rides when the game says it knows a riding spell, or when the
-- addon has seen it on a mount (a class mount, another client language). Remembered per character. The fast
-- riding at 60 is not looked at: the route ends there (user: "I don't think fast riding is needed").
ns.RIDING_SPELLS = { 33388, 33391 }   -- Apprentice Riding (40), Journeyman Riding (60)
function ns.Rides()
  if not cdb then return false end
  if cdb.rides then return true end
  local how
  if IsMounted and IsMounted() and not (UnitOnTaxi and UnitOnTaxi("player")) then how = "mounted" end
  if not how then
    for _, id in ipairs(ns.RIDING_SPELLS) do
      for _, f in ipairs({ IsPlayerSpell or false, IsSpellKnown or false,
          (C_SpellBook and C_SpellBook.IsSpellKnown) or false }) do
        if f then
          local ok, known = pcall(f, id)
          if ok and known then how = "spell" break end
        end
      end
      if how then break end
    end
  end
  if not how then return false end
  cdb.rides = how
  ns.tripSig = nil   -- far pick-ups are weighed again, now at riding speed
  notice("riding noted: travel times now count your mount.")
  return true
end

-- fastest way from (pc, px, py) to (tc, tx, ty); nil when walking straight there is about as fast
local function PlanTravel(pc, px, py, tc, tx, ty, tzArg, pzArg)
  local nodes = BuildTravel()
  if not nodes then return nil end
  local run = RUN_SPEED * (ns.Rides() and 1.6 or 1)
  local pz = pzArg or (C_Map.GetBestMapForUnit and ns.ZoneOf(C_Map.GetBestMapForUnit("player")))
  local tz = tzArg or (target and ns.ZoneOf(target.m))
  local start, goal = { c = pc, wx = px, wy = py, z = pz }, { c = tc, wx = tx, wy = ty, z = tz }
  -- dev71: walking from one zone into another counts three times as long when a passage out of one of the two
  -- zones is known (so the passage wins over the straight line through the mountain)
  local function walk(a, b)
    local t = Dist(a, b) / run
    if a.z and b.z and a.z ~= b.z and (ns.gated[a.z] or ns.gated[b.z]) and not ns.linked[a.z .. ":" .. b.z] then
      t = t * 3
    end
    return t
  end
  local direct = (pc == tc) and walk(start, goal) or math.huge
  local use = {}
  for _, n in ipairs(nodes) do
    if n.kind ~= "fp" or KnownFP(n.n) then use[#use + 1] = n end
  end
  local dist, prev, via, done = {}, {}, {}, {}
  for _, n in ipairs(use) do dist[n] = (n.c == pc) and walk(start, n) or math.huge end
  local best, last = direct, nil
  while true do
    local u, du = nil, math.huge
    for _, n in ipairs(use) do
      if not done[n] and dist[n] < du then u, du = n, dist[n] end
    end
    if not u then break end
    done[u] = true
    if u.c == tc then
      local t = du + walk(u, goal)
      if t < best then best, last = t, u end
    end
    local function relax(v, t, how)
      if not done[v] and du + t < dist[v] then dist[v], prev[v], via[v] = du + t, u, how end
    end
    if u.to then relax(u.to, u.secs, u.kind) end
    for _, v in ipairs(use) do
      if v ~= u and v.c == u.c then
        relax(v, walk(u, v), "walk")
        if u.kind == "fp" and v.kind == "fp" then
          -- dev85: the real flight time when players recorded it (TravelData, EG Link), else by distance
          local fs = ns.FlightSecs and ns.FlightSecs(u.n, v.n)
          relax(v, (fs or Dist(u, v) * 1.3 / FLY_SPEED) + 20, "fly")
        end
      end
    end
  end
  -- dev43: take it when it is at all faster (a tenth); a flight is also less running for you
  ns.travelDebug = { direct = direct, best = best, last = last and last.n, known = 0 }
  for _, n in ipairs(use) do if n.kind == "fp" then ns.travelDebug.known = ns.travelDebug.known + 1 end end
  if not last or (direct < math.huge and best > direct * 0.9) then return nil end
  local path, n = {}, last
  while n do table.insert(path, 1, n); n = prev[n] end
  -- dev71: first stop is a passage into the next zone
  if path[1] and path[1].kind == "gate" then
    return { from = path[1], to = path[1].to, how = "gate", secs = best, direct = direct }
  end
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

-- dev85: seconds between two places on the map ({ m, x, y } in map percent) with the flight paths you know
function ns.FlightSecs(a, b)
  local T = ns.flightSecs and ns.flightSecs[UnitFactionGroup("player") or ""]
  if not T then return nil end
  return T[a .. ">" .. b] or T[b .. ">" .. a]
end
function ns.TravelSecs(a, b)
  if not (a and b and a.m and b.m and a.x and b.x) then return nil end
  local ac, ax, ay = World(a.m, a.x / 100, a.y / 100)
  local bc, bx, by = World(b.m, b.x / 100, b.y / 100)
  if not ac or not bc then return nil end
  ns.travelDebug = nil
  PlanTravel(ac, ax, ay, bc, bx, by, ns.ZoneOf(b.m), ns.ZoneOf(a.m))
  local d = ns.travelDebug
  if not d or not d.best or d.best == math.huge then return nil end
  return d.best
end

-- dev85 (user): "get the flight paths when you're passing anyway". A flight path step is done when you know
-- the flight path. What you know is read when you open a flight master's map; until a map of that continent
-- was opened with the addon on we can't tell, and the step is not asked for.
function ns.FpDone(s)
  if not cdb or not s or not s.who then return true end
  if KnownFP(s.who) then return true end
  -- tq: the quests that bring you there. When none of them is still to do (left out, done, not for your class),
  -- there is nothing to come here for
  if s.tq then
    local need = false
    for _, id in ipairs(s.tq) do
      if ClassOk(id) and not TurnedIn(id) and not Optional(id) and not ns.Blocked(id) then need = true break end
    end
    if not need then return true end
  end
  -- only a flight point the addon can tick off itself is asked for (the flight map must be readable here)
  local nodes = BuildTravel()
  if not nodes then return true end
  for _, n in ipairs(nodes) do
    if n.kind == "fp" and n.n == s.who then return false end
  end
  return true
end

local function TravelText(p, near)
  local from, to = p.from.n, p.to.n
  if p.how == "fly" then
    return near and string.format("Talk to %s: fly to %s", p.from.npc or "the flight master", to)
      or string.format("Fly from %s to %s", from, to)
  elseif p.how == "boat" then
    return near and string.format("Wait here for the boat to %s", to) or string.format("Take the boat from %s to %s", from, to)
  elseif p.how == "zeppelin" then
    return near and string.format("Wait here for the zeppelin to %s", to) or string.format("Take the zeppelin from %s to %s", from, to)
  elseif p.how == "tram" then
    return string.format("Take the Deeprun Tram to %s", to)
  elseif p.how == "portal" then
    return string.format("Take the portal to %s", to)
  elseif p.how == "gate" then
    local zname = p.to and p.to.z and C_Map.GetMapInfo and (C_Map.GetMapInfo(p.to.z) or {}).name
    if p.from.lift then return near and string.format("Take %s", from) or string.format("Head for %s", from) end
    if from then return string.format("Head for %s%s", from, zname and (" into " .. zname) or "") end
    return zname and string.format("Head for the way into %s", zname) or "Head for the way into the next zone"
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
  -- dev95: the painted arrow turns smoothly, so it is turned every frame (the sheet arrow has 64 steps: 20 a second)
  elapsedArrow = elapsedArrow + el
  if elapsedArrow < 0.05 and not ns.arrowGem then return end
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
  -- dev94 (user: "I already know from the right side... I don't need it everywhere"): the route's own step is
  -- named in the window, so the arrow only names a quest you picked yourself
  arrowTitle:SetText(t.step and "" or t.title or "")
  arrow:Show()
end

----------------------------------------------------------------------
-- Waypoint: our own arrow, the game's map pin, and TomTom only if you turn it on
----------------------------------------------------------------------
-- dev82: point our arrow, the game's map pin and (if on) TomTom at a place; x, y are 0..1
function ns.PointAt(m, x, y, title, step)
  SetArrowTarget({ m = m, x = x, y = y, title = title, step = step })
  if db.useTomTom and TomTom and TomTom.AddWaypoint then
    if tomtomUid and TomTom.RemoveWaypoint then pcall(TomTom.RemoveWaypoint, TomTom, tomtomUid) end
    local ok, uid = pcall(TomTom.AddWaypoint, TomTom, m, x, y,
      { title = title, persistent = false, minimap = true, world = true, crazy = true, from = "CrawlXP" })
    if ok then tomtomUid = uid end
  end
  if C_Map and C_Map.SetUserWaypoint and UiMapPoint and UiMapPoint.CreateFromCoordinates then
    pcall(function()
      C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(m, x, y))
      if C_SuperTrack and C_SuperTrack.SetSuperTrackedUserWaypoint then
        C_SuperTrack.SetSuperTrackedUserWaypoint(true)
      end
    end)
  end
end

-- dev82 (user): "when you pick up the quest, the game itself has the quest log and markers on it, can't we just use
-- those... the only time we need our own coordinates is where we pick up the quest." For a quest in your log the
-- arrow asks the game where its marker is (objective area, or the turn-in once done); our own spot is only the
-- fallback, and is still used for picking quests up. All calls are guarded: what this client offers is checked.
-- dev89 (user: "It only tracks the quests in our lists, not the quest in my quest log"): the game lists a
-- quest's marker on the quest's own zone map only. When it doesn't name that map, or you are in another zone,
-- every zone map is asked. The map a quest was found on is remembered; a miss is not asked again for a while.
ns.qMap, ns.qMiss = {}, {}
function ns.ZoneMaps()
  if ns.zoneMaps then return ns.zoneMaps end
  local seen, out, listed = {}, {}, false
  local function add(m)
    if type(m) == "number" and m > 0 and not seen[m] then seen[m] = true; out[#out + 1] = m end
  end
  if C_Map and C_Map.GetMapInfo and C_Map.GetMapChildrenInfo and C_Map.GetBestMapForUnit then
    local top, guard = C_Map.GetBestMapForUnit("player"), 0
    while top and guard < 8 do
      local info = C_Map.GetMapInfo(top)
      if not info or not info.parentMapID or info.parentMapID == 0 then break end
      top = info.parentMapID; guard = guard + 1
    end
    if top then
      local ok, kids = pcall(C_Map.GetMapChildrenInfo, top, 3, true)   -- 3: the zone maps, on every continent
      if ok and type(kids) == "table" then
        for _, k in ipairs(kids) do add(k.mapID); listed = true end
      end
    end
  end
  -- and every map our own data uses (also where the game could not list its zones)
  for _, T in pairs(ns.travelByFaction or {}) do
    for _, f in ipairs(T.fp or {}) do add(f.m) end
  end
  if ns.travel then for _, f in ipairs(ns.travel.fp or {}) do add(f.m) end end
  for _, leg in ipairs(legs) do
    for _, st in ipairs(leg.steps or {}) do
      add(st.m)
      for _, o in ipairs(st.opts or {}) do add(o.m) end
    end
  end
  if listed then ns.zoneMaps = out end   -- kept once the game's own list is in
  return out
end

-- where the game's own marker for a quest in your log is: map, x, y (0..1), source. scan: ask every zone now.
function ns.GamePoint(id, scan)
  if not id then return nil end
  local QL = C_QuestLog
  local tr = { id = id }
  ns.gpTrace = tr
  local function onMap(m)
    if not (QL and QL.GetQuestsOnMap and m) then return nil end
    local ok, list = pcall(QL.GetQuestsOnMap, m)
    if ok and type(list) == "table" then
      for _, q in ipairs(list) do
        if q.questID == id and q.x and q.y and (q.x > 0 or q.y > 0) then return q.x, q.y end
      end
    end
  end
  local function found(m, x, y, how, keep)
    tr.src = how
    if keep then ns.qMap[id] = m; ns.qMiss[id] = nil end
    return m, x, y, how
  end
  -- 0) the map it was on last time
  local cm = ns.qMap[id]
  if cm then
    local x, y = onMap(cm)
    if x then return found(cm, x, y, "map", true) end
  end
  -- 1) the map the game puts the quest's marker on, and the marker there
  -- (asked twice: the quest's own map first, then the game's default answer, which can be the map of a boat or
  -- a portal on the way there)
  if GetQuestUiMapID then
    local last
    for pass = 1, 2 do
      local ok, m
      if pass == 1 then ok, m = pcall(GetQuestUiMapID, id, true) else ok, m = pcall(GetQuestUiMapID, id) end
      if pass == 1 then tr.qm = ok and (m or -1) or -2 end
      if ok and type(m) == "number" and m > 0 and m ~= cm and m ~= last then
        last = m
        local x, y = onMap(m)
        if x then return found(m, x, y, "map", true) end
      end
    end
  end
  -- 2) the map you are on, then the zone it belongs to (a cave or a town inside a zone)
  local here = C_Map and C_Map.GetBestMapForUnit and C_Map.GetBestMapForUnit("player")
  tr.here = here
  local m, hops = here, 0
  while m and hops < 3 do
    local x, y = onMap(m)
    if x then return found(m, x, y, "here", true) end
    local info = C_Map.GetMapInfo and C_Map.GetMapInfo(m)
    m = info and info.mapType and info.mapType > 3 and info.parentMapID or nil
    hops = hops + 1
  end
  -- 3) every zone map: the quest is somewhere else and the game did not say where
  local now = GetTime and GetTime() or 0
  if scan or not ns.qMiss[id] or now - ns.qMiss[id] >= 20 then
    local n = 0
    for _, zm in ipairs(ns.ZoneMaps()) do
      n = n + 1
      local x, y = onMap(zm)
      if x then tr.scan = n return found(zm, x, y, "scan", true) end
    end
    tr.scan = n
    ns.qMiss[id] = now
  end
  -- 4) the older call, relative to the map you are on
  if QuestPOIGetIconInfo and here then
    local ok, _, x, y = pcall(QuestPOIGetIconInfo, id)
    if ok and x and y and (x > 0 or y > 0) then return found(here, x, y, "poi") end
  end
  -- 5) the next stop on the way, when the quest is somewhere else (a boat or a portal first)
  if QL and QL.GetNextWaypoint then
    local ok, wm, x, y = pcall(QL.GetNextWaypoint, id)
    if ok and wm and x and y and (x > 0 or y > 0) then return found(wm, x, y, "next") end
  end
  return nil
end

-- the game's marker for a do/turn-in step whose quest is in your log (nil: use our own spot)
function ns.StepGamePoint(r)
  local k = r and r.s and r.s.k
  if (k ~= "do" and k ~= "turnin") or not r.s.ids then return nil end
  for _, id in ipairs(r.s.ids) do
    if LogIndex(id) and not TurnedIn(id) then
      local m, x, y, how = ns.GamePoint(id)
      if m then return m, x, y, how end
    end
  end
  return nil
end

local function SetWaypoint(r)
  if not r then SetArrowTarget(nil) return end
  -- dev82 (user): a quest or step you clicked in the window keeps the arrow until it is done
  if ns.pinWant and ns.PinRetry then ns.PinRetry() end
  if ns.PinWaypoint and ns.PinWaypoint() then return end
  local p = r.s
  if r.s.k == "grind" then
    if GrindShort(r) == "kill" then
      -- dev57: you kill mobs on the way, so the arrow already points at the next step
      local seen
      for _, x in ipairs(route) do
        if seen and not StepDone(x) and x.s.k ~= "grind" then return SetWaypoint(x) end
        if x == r then seen = true end
      end
    end
    p = Pick(r.s)
  end
  local gm, gx, gy, how = ns.StepGamePoint(r)
  if gm then
    local key = r.key .. "|g|" .. gm .. string.format("|%.3f|%.3f", gx, gy)
    if lastWaypointKey == key then return end
    lastWaypointKey = key
    -- a small, silent tally of where the game's markers came from (read from the saved file to check this client)
    db.poiSrc = db.poiSrc or {}
    db.poiSrc[how] = (db.poiSrc[how] or 0) + 1
    ns.PointAt(gm, gx, gy, (StepText(r)), true)
    return
  end
  if not p.m or not p.x then
    -- dev59: a step with no place on the map (a book in your bags): no direction, instead of leaving the
    -- arrow on the previous step (user: the arrow still said "Accept: Blueleaf Tubers")
    if lastWaypointKey ~= r.key then lastWaypointKey = r.key; SetArrowTarget(nil) end
    return
  end
  local key = r.key .. "|" .. (p.n or "")
  if lastWaypointKey == key then return end
  lastWaypointKey = key
  ns.PointAt(p.m, p.x / 100, p.y / 100, (StepText(r)), true)
end

----------------------------------------------------------------------
-- XP measurement per dungeon run
----------------------------------------------------------------------
-- dev57: a run no longer ends the moment you leave the dungeon. The user's Hall of Thanes run (about 5,000 XP,
-- someone left halfway and they waited) was logged as 164 XP in 5 minutes: dying and releasing, being ported
-- out when the group changes or a /reload ended or lost it. Now the run is kept per character
-- (cdb.activeRun, survives /reload), only XP and time inside count, and it carries on when you come back into
-- the same dungeon within RUN_GAP seconds. It ends when you have been out longer or go into another dungeon.
local RUN_GAP = 15 * 60
local function Now() return (time and time()) or (GetTime and GetTime()) or 0 end

local function TrackXP()
  local cur, max, lvl = UnitXP("player") or 0, UnitXPMax("player") or 0, UnitLevel("player") or 1
  if lastXP and activeRun and activeRun.inSince then
    local gained = (lvl > lastLevel) and ((lastMax - lastXP) + cur) or (cur - lastXP)
    if gained > 0 then activeRun.xp = activeRun.xp + gained end
  end
  lastXP, lastMax, lastLevel = cur, max, lvl
end

local function FinishRun()
  local run = activeRun
  activeRun = nil
  if cdb then cdb.activeRun = nil end
  if not run then return end
  local secs = (run.secs or 0) + (run.inSince and (Now() - run.inSince) or 0)
  local minutes = secs / 60
  -- a few minutes inside with almost no XP is a peek or a wipe, not a run
  if minutes >= 10 and minutes <= 240 and run.xp > 0 then
    local key = run.name
    for _, leg in ipairs(legs) do
      if leg.dungeon and InDungeonName(run.name, leg.dungeon) then key = leg.dungeon break end
    end
    db.runs = db.runs or {}
    db.runs[key] = db.runs[key] or {}
    table.insert(db.runs[key], { xp = run.xp, min = math.floor(minutes + 0.5), lvl = run.level })
    msg(string.format("%s run: %d XP in %d minutes.", key, run.xp, minutes))
  end
end

local function CheckInstance()
  local inside, kind = false, nil
  if IsInInstance then inside, kind = IsInInstance() end
  local name = inside and kind == "party" and GetInstanceInfo and GetInstanceInfo() or nil
  if not activeRun and cdb and cdb.activeRun then activeRun = cdb.activeRun end   -- after a /reload or relog
  local now = Now()
  if activeRun and not activeRun.inSince and activeRun.outSince and now - activeRun.outSince > RUN_GAP then
    FinishRun()        -- out for too long: that run is over
  end
  if name then
    if activeRun and activeRun.name ~= name then FinishRun() end
    if not activeRun then
      TrackXP()
      activeRun = { name = name, xp = 0, secs = 0, level = UnitLevel("player") }
    end
    if not activeRun.inSince then
      TrackXP()
      activeRun.inSince, activeRun.outSince = now, nil
    end
  elseif activeRun and activeRun.inSince then
    TrackXP()
    activeRun.secs = (activeRun.secs or 0) + (now - activeRun.inSince)
    activeRun.inSince, activeRun.outSince = nil, now
  end
  if cdb then cdb.activeRun = activeRun end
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
-- dev78: our own look (Skin.lua): a dark purple panel behind the whole window
if ns.Skin then ui.skin = ns.Skin.Window(ui, 10) end
-- dev79 (user): the window can be resized (grip in the bottom-left corner: the top-right corner stays where it
-- is) and the steps scroll with the mouse wheel when they don't fit. Sections and steps live in ui.child, the
-- scroll child of ui.body; the main header and the button row stay on ui itself.
ui.body = CreateFrame("ScrollFrame", "DungeonRouteBody", ui)
ui.child = CreateFrame("Frame", nil, ui.body)
ui.child:SetSize(WIDTH, 10)
ui.body:SetScrollChild(ui.child)
ui.body:EnableMouseWheel(true)
ui.body:SetScript("OnMouseWheel", function(_, delta) if ns.ScrollTracker then ns.ScrollTracker(delta) end end)
ui.scroll = 0
ui.bar = ui:CreateTexture(nil, "OVERLAY")
ui.bar:SetWidth(3)
ui.bar:SetColorTexture(0.5, 0.95, 0.89, 0.55)
ui.bar:Hide()
ui.grip = CreateFrame("Button", "DungeonRouteGrip", ui)
ui.grip:SetSize(16, 16)
ui.grip:SetPoint("BOTTOMLEFT", ui, "BOTTOMLEFT", -8, -8)
ui.grip:SetFrameLevel((ui:GetFrameLevel() or 1) + 5)
ui.grip.tex = ui.grip:CreateTexture(nil, "OVERLAY")
ui.grip.tex:SetAllPoints()
if not (ns.Skin and ns.Skin.Icon(ui.grip.tex, "grip")) then
  ui.grip.tex:SetTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
  ui.grip.tex:SetTexCoord(1, 0, 0, 1) -- mirrored: a bottom-left corner
end
ui.grip:SetAlpha(0.7)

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
  local h = CreateFrame("Button", nil, primary and ui or ui.child)
  h:SetSize(WIDTH, primary and 30 or 26)
  h:RegisterForDrag("LeftButton")
  h:SetScript("OnDragStart", StartDrag)
  h:SetScript("OnDragStop", StopDrag)
  local S = ns.Skin
  local bg = h:CreateTexture(nil, "BACKGROUND")
  bg:SetPoint("LEFT", -8, 0)
  bg:SetPoint("RIGHT", 8, 0)
  bg:SetHeight(primary and 36 or 30)
  if S then
    -- dev78: the main bar is our header bar; a section is gold text over a thin line
    bg:Hide()
    if primary then
      h.skin = S.Panel(h, "header", { corner = 10, inset = { 4, 0, 4, 0 } })
    else
      local line = S.Line(h)
      line:SetPoint("BOTTOMLEFT", 2, 0)
      line:SetPoint("BOTTOMRIGHT", -2, 0)
    end
  elseif not SetArt(bg, primary and { "UI-QuestTracker-Primary-Objective-Header", "ui-questtracker-primary-objective-header" }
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
  if S then
    S.Font(h.text, primary and "title" or "head"); S.Color(h.text, "gold")
    S.Font(h.info, "small"); S.Color(h.info, "sub")
  end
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
  local tc = S and S.color.sub or { 1, 0.82, 0 }
  if S then S.Font(h.toggle.t, "head", 15); h.toggle.t:SetTextColor(tc[1], tc[2], tc[3]) end
  h.toggle:SetScript("OnEnter", function(self) self.t:SetTextColor(1, 1, 1) end)
  h.toggle:SetScript("OnLeave", function(self) self.t:SetTextColor(tc[1], tc[2], tc[3]) end)
  h:Hide()
  return h
end

-- one entry: icon, gold "[level] title" line, and the objective lines under it
local entryPool, usedEntries = {}, 0
local function GetEntry()
  usedEntries = usedEntries + 1
  local e = entryPool[usedEntries]
  if not e then
    e = CreateFrame("Button", nil, ui.child)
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
    if ns.Skin then
      ns.Skin.Font(e.title, "entry"); ns.Skin.Font(e.body, "body"); ns.Skin.Color(e.body, "text")
    end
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
  status = { "Interface\\GossipFrame\\GossipGossipIcon" },
  done = { "Interface\\RaidFrame\\ReadyCheck-Ready", "QuestTurnin", "Interface\\GossipFrame\\ActiveQuestIcon" },
}

local function SetIcon(e, kind)
  e.icon:SetDesaturated(false)
  e.icon:SetVertexColor(1, 1, 1)
  e.icon:SetTexCoord(0, 1, 0, 1)
  if not kind then e.icon:Hide() return end
  e.icon:Show()
  if ns.Skin and ns.Skin.Icon(e.icon, ICONS[kind] and kind or "progress") then return end -- dev78: our icons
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
mainHeader.text:SetText("CrawlXP")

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
btnRow:SetSize(WIDTH, 22)
local function Button(label, x, w, onClick, tip, parent)
  local b
  if ns.Skin then
    b = ns.Skin.Button(parent or btnRow, label, w, 20) -- dev78: our own button
  else
    b = CreateFrame("Button", nil, parent or btnRow, "UIPanelButtonTemplate")
    b:SetSize(w, 18)
    b:SetText(label)
    if b:GetFontString() then Font(b:GetFontString(), { "GameFontNormalSmall" }) end
  end
  b:SetPoint("LEFT", x, 0)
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
    if last.un then for _, k in ipairs(last.un) do cdb.done[k] = true end end   -- dev91
  else
    cdb.done[last] = nil
  end
  ns.tripSig = nil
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
  if leg.dungeon and not IsDungeonLeg(leg) then
    -- dev63: a dungeon's prep stop ("Sunken Temple: prep quests"), only if one of its quests fits this class
    for _, s in ipairs(leg.steps) do
      for _, id in ipairs(s.ids or {}) do if ClassOk(id) then return true end end
    end
    return false
  end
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
        if pick and pick.n then return "Repeat " .. ns.PickName(pick) end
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
            -- dev87: where you are now: the same pick as the step itself; further on: the level the row starts at
            local lvl = UnitLevel("player") or 1
            if leg ~= curLeg then lvl = math.max(lvl, math.floor((a or (leg.lv and leg.lv[1]) or 1) + 1e-6)) end
            local pick = Pick(st, lvl)
            if pick and pick.n then it.name, it.repeatOf = "Repeat " .. ns.PickName(pick), pick.n end
            break
          end
        end
      elseif leg.dungeon then
        -- dev73: a dungeon's prep stop (its lead-up chains as soon as you can do them): the dungeon's picture
        it.kind, it.name, it.prepOf = "prep", leg.name, leg.dungeon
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
          -- dev95 (user: "nothing about the Paladin quest"): name the chain on the card, the first one still open
          local open
          for _, ch in ipairs(order) do if not open and ch.d < ch.n then open = ch end end
          if open then
            it.classNote = open.name .. (#order > 1 and (" +" .. (#order - 1)) or "")
          else
            it.classNote = "Including " .. (cls or "class") .. " quests"
          end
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
    for j = first, #route do   -- dev91: to the end of the route (was: up to where you were)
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
  -- dev91 (user: the Drowned City stop said "Go" with three quests): steps of the stop you jump to, and of
  -- everything after it, that were marked done by hand earlier come back. You are here now: nothing ahead of
  -- you stays skipped. Undo puts the marks back.
  local un = {}
  for j = first, #route do
    local k = route[j].key
    if cdb.done[k] then cdb.done[k] = nil; un[#un + 1] = k end
  end
  if #un > 0 then batch.un = un end
  if #batch > 0 or batch.un then table.insert(cdb.stack, batch) end
  ns.tripSig = nil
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
  class = { 0.7, 0.45, 0.9 }, ["repeat"] = { 0.55, 0.55, 0.55 }, prep = { 0.35, 0.7, 0.3 },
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
if ns.Skin then
  list.skin = ns.Skin.Window(list, 0) -- dev78: our panel
else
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
-- dev81 (user): the window's background, opacity (main window) and colour preset (main window, its header bar
-- and the route list), from the settings
function ns.ApplyBg()
  local S = ns.Skin
  if not (S and S.SetPanelAlpha and ui.skin) then return end
  S.SetPanelAlpha(ui.skin, db.bgAlpha or 0.9)
  for _, set in ipairs({ ui.skin, mainHeader and mainHeader.skin, list.skin, ns.lootFrame and ns.lootFrame.skin }) do
    if set then S.SetPanelTint(set, db.bgTint) end
  end
end
local listTitle = list:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
listTitle:SetPoint("TOPLEFT", 14, -12)
listTitle:SetText("Route")
local listSub = list:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
listSub:SetPoint("TOPLEFT", listTitle, "BOTTOMLEFT", 0, -3)
listSub:SetTextColor(0.7, 0.7, 0.7)
listSub:SetText("Click a part of the route to jump there.")
if ns.Skin then
  ns.Skin.Font(listTitle, "big"); ns.Skin.Color(listTitle, "gold")
  ns.Skin.Font(listSub, "small"); ns.Skin.Color(listSub, "sub")
  ns.Skin.CloseButton(list, function() list:Hide() end)
else
  local closeBtn = CreateFrame("Button", nil, list, "UIPanelCloseButton")
  closeBtn:SetPoint("TOPRIGHT", 2, 2)
  closeBtn:SetScript("OnClick", function() list:Hide() end)
end
list:RegisterForDrag("LeftButton")
list:SetScript("OnDragStart", function(self) self:StartMoving() end)
list:SetScript("OnDragStop", function(self) self:StopMovingOrSizing() end)

local scroll = CreateFrame("ScrollFrame", "DungeonRouteListScroll", list, "UIPanelScrollFrameTemplate")
scroll:SetPoint("TOPLEFT", 8, -52)
scroll:SetPoint("BOTTOMRIGHT", -28, 36)
local content = CreateFrame("Frame", nil, scroll)
content:SetSize(LIST_W - 12, 10)
scroll:SetScrollChild(content)

-- dev82: the bosses of a dungeon and what each drops, next to the route list. Data: Data_Loot.lua, built from
-- forever-db (GPL-3.0) by tools/build_loot.py. No drop chances (user: "we skip drop percentages... keep it simple").
-- Hover an item for the game's tooltip; shift-click puts its link in your chat box (nothing is sent).
function ns.ShowLoot(place)
  local S = ns.Skin
  local f = ns.lootFrame
  if not f then
    f = CreateFrame("Frame", "DungeonRouteLoot", UIParent)
    ns.lootFrame = f
    f:SetSize(320, 540)
    f:SetFrameStrata("DIALOG")
    f:SetClampedToScreen(true)
    f:EnableMouse(true)
    if UISpecialFrames then table.insert(UISpecialFrames, "DungeonRouteLoot") end
    if S then
      f.skin = S.Window(f, 0)
    else
      local bg = f:CreateTexture(nil, "BACKGROUND"); bg:SetAllPoints(); bg:SetColorTexture(0.07, 0.05, 0.03, 0.96)
    end
    f.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    f.title:SetPoint("TOPLEFT", 14, -12)
    f.title:SetPoint("RIGHT", -40, 0)
    f.title:SetJustifyH("LEFT")
    f.title:SetWordWrap(false)
    f.sub = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    f.sub:SetPoint("TOPLEFT", f.title, "BOTTOMLEFT", 0, -3)
    f.sub:SetText("What each boss can drop. Hover an item for details.")
    f.credit = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    f.credit:SetPoint("BOTTOMLEFT", 14, 10)
    f.credit:SetText("Loot data: forever-db (GPL-3.0)")
    if S then
      S.Font(f.title, "big"); S.Color(f.title, "gold")
      S.Font(f.sub, "small"); S.Color(f.sub, "sub")
      S.Font(f.credit, "small"); S.Color(f.credit, "sub")
      S.CloseButton(f, function() f:Hide() end)
    else
      local cb = CreateFrame("Button", nil, f, "UIPanelCloseButton")
      cb:SetPoint("TOPRIGHT", 2, 2)
      cb:SetScript("OnClick", function() f:Hide() end)
    end
    f.scroll = CreateFrame("ScrollFrame", "DungeonRouteLootScroll", f, "UIPanelScrollFrameTemplate")
    f.scroll:SetPoint("TOPLEFT", 10, -52)
    f.scroll:SetPoint("BOTTOMRIGHT", -28, 28)
    f.content = CreateFrame("Frame", nil, f.scroll)
    f.content:SetSize(282, 10)
    f.scroll:SetScrollChild(f.content)
    f.heads, f.lines = {}, {}
  end
  f:ClearAllPoints()
  if list:IsShown() then f:SetPoint("TOPLEFT", list, "TOPRIGHT", 6, 0) else f:SetPoint("CENTER") end
  if S and f.skin then S.SetPanelTint(f.skin, db.bgTint) end
  f.title:SetText(place)
  local bosses = ns.LOOT and ns.LOOT[place] or {}
  local y, nh, nl = 0, 0, 0
  local QC = { [0] = "ff9d9d9d", "ffffffff", "ff1eff00", "ff0070dd", "ffa335ee", "ffff8000", "ffe6cc80" }
  -- dev82 (user): "a picture of the boss and the name of the boss and then under it all the drops": one card per
  -- boss with a round portrait (from its model id, Data_Loot.lua's 5th field) and its name, the drops below
  for _, b in ipairs(bosses) do
    nh = nh + 1
    local card = f.heads[nh]
    if not card then
      card = CreateFrame("Frame", nil, f.content)
      card:SetWidth(280)
      if S then card.skin = S.Panel(card, "card", { corner = 10 }) end
      card.pic = card:CreateTexture(nil, "ARTWORK")
      card.pic:SetSize(46, 46)
      card.pic:SetPoint("TOPLEFT", 8, -7)
      if card.CreateMaskTexture and card.pic.AddMaskTexture then
        pcall(function()
          local m = card:CreateMaskTexture()
          m:SetTexture("Interface\\CharacterFrame\\TempPortraitAlphaMask", "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
          m:SetAllPoints(card.pic)
          card.pic:AddMaskTexture(m)
        end)
      end
      card.name = card:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
      card.name:SetPoint("TOPLEFT", card.pic, "TOPRIGHT", 10, -6)
      card.name:SetPoint("RIGHT", -8, 0)
      card.name:SetJustifyH("LEFT")
      card.name:SetWordWrap(false)
      card.lvl = card:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
      card.lvl:SetPoint("TOPLEFT", card.name, "BOTTOMLEFT", 0, -3)
      if S then
        S.Font(card.name, "head", 15); S.Color(card.name, "gold")
        S.Font(card.lvl, "small"); S.Color(card.lvl, "sub")
      end
      f.heads[nh] = card
    end
    card:ClearAllPoints()
    card:SetPoint("TOPLEFT", f.content, "TOPLEFT", 0, -y)
    card.name:SetText(b[1])
    local n = #b[4]
    card.lvl:SetText((b[3] and b[3] > 0) and string.format("Level %d  ·  %d item%s", b[3], n, n == 1 and "" or "s")
      or string.format("%d item%s", n, n == 1 and "" or "s"))
    local shown = false
    if b[5] and b[5] > 0 and SetPortraitTextureFromCreatureDisplayID then
      shown = pcall(SetPortraitTextureFromCreatureDisplayID, card.pic, b[5])
    end
    if not shown then
      -- no model known (Forever's new bosses for now): our own boss icon
      if not (S and S.Icon(card.pic, "group")) then card.pic:SetTexture("Interface\\TargetingFrame\\UI-TargetingFrame-Skull") end
    elseif card.pic.SetTexCoord then
      card.pic:SetTexCoord(0, 1, 0, 1)
    end
    card:Show()
    local top = 60
    for i, it in ipairs(b[4]) do
      nl = nl + 1
      local l = f.lines[nl]
      if not l then
        l = CreateFrame("Button", nil, f.content)
        l:SetSize(266, 20)
        l.icon = l:CreateTexture(nil, "ARTWORK")
        l.icon:SetSize(18, 18)
        l.icon:SetPoint("LEFT", 4, 0)
        l.text = l:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        l.text:SetPoint("LEFT", l.icon, "RIGHT", 6, 0)
        l.text:SetPoint("RIGHT", -2, 0)
        l.text:SetJustifyH("LEFT")
        l.text:SetWordWrap(false)
        if S then S.Font(l.text, "body", 12) end
        local hl = l:CreateTexture(nil, "HIGHLIGHT")
        hl:SetAllPoints()
        hl:SetColorTexture(1, 1, 1, 0.06)
        l:SetScript("OnEnter", function(self)
          GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
          if GameTooltip.SetItemByID then GameTooltip:SetItemByID(self.itemId)
          else GameTooltip:SetHyperlink("item:" .. self.itemId) end
          GameTooltip:Show()
        end)
        l:SetScript("OnLeave", function() GameTooltip:Hide() end)
        l:SetScript("OnClick", function(self)
          if IsModifiedClick and IsModifiedClick("CHATLINK") and ChatEdit_InsertLink then
            local _, link = GetItemInfo(self.itemId)
            if link then ChatEdit_InsertLink(link) end
          end
        end)
        f.lines[nl] = l
      end
      l.itemId = it[1]
      local icon = (C_Item and C_Item.GetItemIconByID and C_Item.GetItemIconByID(it[1]))
        or (GetItemIcon and GetItemIcon(it[1])) or "Interface\\Icons\\INV_Misc_QuestionMark"
      l.icon:SetTexture(icon)
      l.text:SetText("|c" .. (QC[it[3]] or QC[1]) .. it[2] .. "|r")
      l:ClearAllPoints()
      l:SetPoint("TOPLEFT", card, "TOPLEFT", 8, -(top + (i - 1) * 21))
      if l.SetFrameLevel and card.GetFrameLevel then l:SetFrameLevel((card:GetFrameLevel() or 1) + 2) end
      l:Show()
    end
    local h = top + n * 21 + 6
    card:SetHeight(h)
    y = y + h + 8
  end
  for i = nh + 1, #f.heads do f.heads[i]:Hide() end
  for i = nl + 1, #f.lines do f.lines[i]:Hide() end
  f.content:SetHeight(math.max(10, y))
  if f.scroll.SetVerticalScroll then f.scroll:SetVerticalScroll(0) end
  f:Show()
end
list:HookScript("OnHide", function() if ns.lootFrame then ns.lootFrame:Hide() end end)

local undoBtn = Button("Undo last jump", 10, 120, function() Undo() end,
  "Take back the last jump, or the last step you marked done", list)
undoBtn:ClearAllPoints()
undoBtn:SetPoint("BOTTOMLEFT", 10, 10)
local skipBtn = Button("Skip starting zone", 0, 150, function() SkipStart() end,
  function()
    local leg = StartLeg()
    return "Already levelled another way? Skip " .. (leg and leg.name:gsub("^Questing: ", "") or "the starting zones")
      .. " (the questing to about 12). Class quests and "
      .. ((UnitFactionGroup("player") == "Horde") and "Ragefire Chasm" or "the Hall of Thanes")
      .. " with its quests stay on the route. Undo takes it back."
  end, list)
skipBtn:ClearAllPoints()
skipBtn:SetPoint("BOTTOMRIGHT", -10, 10)
skipBtn:Hide()
ns.setBtn = Button("Settings", 0, 80, function() if ns.OpenSettings then ns.OpenSettings() end end,
  "CrawlXP settings: your role, class quests, dungeon quests only, the window and the arrow", list)
ns.setBtn:ClearAllPoints()
ns.setBtn:SetPoint("BOTTOM", -10, 10)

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
  -- dev82 (user): "when you open the route, an extended view with more information about the dungeons: bosses,
  -- drops". A small button on each dungeon card opens its bosses and their drops (ns.ShowLoot).
  row.lootBtn = ns.Skin and ns.Skin.Button(row, "Bosses", 58, 16) or CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
  if not ns.Skin then row.lootBtn:SetSize(58, 16); row.lootBtn:SetText("Bosses") end
  if ns.Skin and row.lootBtn.label then ns.Skin.Font(row.lootBtn.label, "small") end
  row.lootBtn:SetPoint("LEFT", row.level, "RIGHT", 8, 0)
  row.lootBtn:SetScript("OnClick", function(self)
    if self.place and ns.ShowLoot then ns.ShowLoot(self.place) end
  end)
  row.lootBtn:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetText("Bosses and their drops", 1, 0.82, 0)
    GameTooltip:Show()
  end)
  row.lootBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)
  row.sub:SetPoint("LEFT", row.lootBtn, "RIGHT", 8, 0)
  row.check = row:CreateTexture(nil, "OVERLAY")
  row.check:SetSize(16, 16)
  row.check:SetPoint("RIGHT", row.quests, "LEFT", -3, 0)
  row.check:SetTexture("Interface\\RaidFrame\\ReadyCheck-Ready")
  if ns.Skin then
    local S = ns.Skin
    S.Icon(row.check, "done")
    S.Font(row.name, "head", 15); S.Color(row.name, "gold")
    S.Font(row.quests, "small"); S.Font(row.level, "small"); S.Font(row.sub, "small")
    S.Font(row.note, "small"); S.Color(row.note, "turq")
    local lc = S.color.lilac
    row.hl:SetColorTexture(lc[1], lc[2], lc[3], 0.10)
  end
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
  if it.kind == "prep" then return art[it.prepOf] end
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
      if ns.Skin then -- dev78: turquoise edge on the part you are on, our line colour on the others
        local cc = it.current and ns.Skin.color.turqDeep or ns.Skin.color.line
        t:SetColorTexture(cc[1], cc[2], cc[3], 1)
      elseif it.current then t:SetColorTexture(1, 0.82, 0, 1) else t:SetColorTexture(0.35, 0.28, 0.15, 0.8) end
    end
    local cell = ArtCell(it)
    local place = (it.kind == "dungeon" and it.name) or it.repeatOf or it.prepOf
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
    row.lootBtn.place = place and ns.LOOT and ns.LOOT[place] and #ns.LOOT[place] > 0 and place or nil
    if row.lootBtn.place then row.lootBtn:Show() else row.lootBtn:Hide() end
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
      row.art:SetTexture("Interface\\AddOns\\CrawlXP\\RouteArt")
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
    if it.current then parts[#parts + 1] = "|cff7ff3e2You are here|r" end
    if it.visit then parts[#parts + 1] = it.visit end
    if it.kind == "questing" then parts[#parts + 1] = "Questing" end
    if it.kind == "prep" then parts[#parts + 1] = "Lead-up quests" end
    if it.kind == "class" then parts[#parts + 1] = it.inside and ("Class quest in " .. it.inside) or "Class quest" end
    if it.steps and it.steps > 0 then parts[#parts + 1] = string.format("%d/%d steps", it.stepsDone, it.steps) end
    if not it.canJump then parts[#parts + 1] = "above your level" end
    row.sub:SetText(table.concat(parts, "  ·  "))
    if ns.Skin then ns.Skin.Color(row.sub, "sub") else row.sub:SetTextColor(0.75, 0.75, 0.75) end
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

Button("Route", 74, 76, function() ToggleList() end,
  "Show the whole route: questing zones, every dungeon visit and repeat stops. Click one to jump there.")

-- dev67 (user): "if I press the button, I automatically copy all text ... I just go Control V in every message".
-- Addons can't write to the clipboard, so the button opens a box with your status selected: press Ctrl+C once
-- (the box then closes by itself) and paste it with Ctrl+V into any whisper. Nothing is ever sent by the addon.
Button("Status", 154, 56, function() if ns.CopyStatus then ns.CopyStatus() end end,
  function()
    local m = ns.StatusText and ns.StatusText()
    return "Copy your status for a group leader: press Ctrl+C in the box, then Ctrl+V in any whisper."
      .. (m and ("\n|cffffffff" .. m .. "|r") or "\n|cffaaaaaaNo dungeon ahead on the route right now.|r")
  end)

Button("Arrow", 214, 42, function()
  ns.Unpin()
  if current then SetWaypoint(route[current]) end
end, "Set the arrow to this step again")

-- dev60 (user): a square blue reload button furthest to the right, with the round-arrow icon. WoW only loads
-- an addon's files at login or on /reload, so a new Dungeon Route version needs a whole-UI reload.
do
  -- dev61 (user): the same button look as Done/Route/Arrow, only blue instead of red: the game's panel button,
  -- its textures turned grey and tinted blue (again after each press, since the button swaps them)
  -- dev78: with our look it is our turquoise button
  local rb = ns.Skin and ns.Skin.Button(btnRow, nil, 22, 20, nil, true)
    or CreateFrame("Button", nil, btnRow, "UIPanelButtonTemplate")
  if not ns.Skin then rb:SetSize(22, 18) end
  rb:SetPoint("LEFT", 258, 0)
  rb:SetText("")
  local function Blue()
    if ns.Skin then return end
    for _, r in ipairs({ rb:GetRegions() }) do
      if r.GetObjectType and r:GetObjectType() == "Texture" and r ~= rb.drIcon and r:GetDrawLayer() ~= "HIGHLIGHT" then
        if r.SetDesaturated then r:SetDesaturated(true) end
        r:SetVertexColor(0.45, 0.68, 1.0)
      end
    end
    for _, t in ipairs({ rb.GetNormalTexture and rb:GetNormalTexture(), rb.GetPushedTexture and rb:GetPushedTexture(),
        rb.GetDisabledTexture and rb:GetDisabledTexture() }) do
      if t then
        if t.SetDesaturated then t:SetDesaturated(true) end
        t:SetVertexColor(0.45, 0.68, 1.0)
      end
    end
  end
  rb:HookScript("OnMouseDown", function() Blue() end)
  rb:HookScript("OnMouseUp", function() Blue() end)
  rb:HookScript("OnShow", function() Blue() end)
  if C_Timer then C_Timer.After(0, Blue) end
  local icon = rb:CreateTexture(nil, "OVERLAY")
  rb.drIcon = icon
  icon:SetPoint("CENTER")
  icon:SetSize(13, 13)
  local path = "Interface\\Buttons\\UI-RefreshButton"
  local have = true
  if GetFileIDFromPath then
    local ok, fid = pcall(GetFileIDFromPath, path)
    have = ok and fid ~= nil
  end
  if have then
    icon:SetTexture(path)
  else
    icon:Hide()
    local t = rb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    t:SetPoint("CENTER")
    t:SetText("R")
  end
  Blue()
  rb:SetScript("OnClick", function() if ReloadUI then ReloadUI() end end)
  rb:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_TOP")
    GameTooltip:SetText("Reload the UI (same as /reload). Do this after a new CrawlXP version is installed.", 1, 1, 1, 1, true)
    GameTooltip:Show()
  end)
  rb:SetScript("OnLeave", function() GameTooltip:Hide() end)
  ns.reloadButton = rb
end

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

-- dev82 (user): "normal questing, you click the quest and the arrow tracks that quest. I want that in CrawlXP
-- too." A click on a quest or a coming step points the arrow there and keeps it there (accept, then the
-- objectives, then the turn-in) until it is done, you click the current step, or press "Arrow".
-- Shift-click still opens the map. ns.pin = { id = quest, name } or { step = route step }.
function ns.PinSpot(pin)
  if pin.step then
    local x = pin.step
    if StepDone(x) then return nil end
    local s = x.s.k == "grind" and Pick(x.s) or x.s
    if s and s.m and s.x then return s.m, s.x / 100, s.y / 100, (StepText(x)), x.key end
    return nil
  end
  local id = pin.id
  if not id or TurnedIn(id) then return nil end
  local fin = Finished(id)
  local verb = fin and "Turn in" or (Accepted(id) and "Do" or "Accept")
  local name = pin.name or QName(id)
  if LogIndex(id) then
    -- dev89: when the quest gets ready its marker moves to the hand-in, maybe in another zone: ask every zone
    local turned = pin.fin ~= nil and pin.fin ~= fin
    if turned then pin.gm = nil end
    pin.fin = fin
    local gm, gx, gy = ns.GamePoint(id, turned)
    if not pin.tr then pin.tr = ns.gpTrace end   -- what the game answered the first time (for ns.PinLog)
    if gm then
      pin.gm, pin.gx, pin.gy = gm, gx, gy
      return gm, gx, gy, verb .. ": " .. name, "g" .. id
    end
  end
  local s = QuestSpot(id)
  if s then
    if not Accepted(id) and not pin.route then return nil end -- dropped from the log
    return s.m, s.x / 100, s.y / 100, verb .. ": " .. name, "q" .. id .. (s.k or "")
  end
  -- dev89: not on our list, and the game shows no marker right now (it comes and goes while the game loads
  -- them): stay on the place it showed last, so the arrow does not jump back to the route by itself
  if LogIndex(id) and pin.gm then return pin.gm, pin.gx, pin.gy, verb .. ": " .. name, "g" .. id end
  return nil
end

-- dev89: the name of a quest in your log (for quests that are not on our list)
function ns.LogTitle(id)
  local QL = C_QuestLog
  if QL and QL.GetTitleForQuestID then
    local ok, t = pcall(QL.GetTitleForQuestID, id)
    if ok and t and t ~= "" then return t end
  end
  local i = LogIndex(id)
  if i and QL and QL.GetInfo then
    local ok, info = pcall(QL.GetInfo, i)
    if ok and info and info.title and info.questID == id then return info.title end
  end
  return nil
end

-- dev89: what the game answered when you picked a quest, kept in the saved file (the last 30). Silent: it is
-- there so a "the arrow did not follow" report can be checked against what this client really returned.
function ns.PinLog(id, name, ok, via, tr)
  if not db then return end
  db.pinLog = db.pinLog or {}
  tr = tr or {}
  local L = db.pinLog
  L[#L + 1] = { t = time and time() or 0, id = id, n = name, via = via or "click", ok = ok and true or false,
    src = tr.src, qm = tr.qm, here = tr.here, scan = tr.scan, ours = quests[id] and true or nil,
    fin = (LogIndex(id) and Finished(id)) and true or nil }
  while #L > 30 do table.remove(L, 1) end
end

-- dev89: a short line in the window (not in chat) when a quest you picked has no place
function ns.PinNote()
  local n = ns.pinNote
  if not n then return nil end
  if (GetTime and GetTime() or 0) - n.t > 20 then ns.pinNote = nil return nil end
  return n.text
end

-- dev89: a quest you picked that had no marker yet: take it as soon as the game brings one (it loads them when
-- its map opens), for half a minute
function ns.PinRetry()
  local w = ns.pinWant
  if not w then return end
  local now = GetTime and GetTime() or 0
  if now - w.t > 30 or not LogIndex(w.id) or TurnedIn(w.id) then ns.pinWant = nil return end
  local scan = now - (w.last or -10) >= 2
  if scan then w.last = now end
  if ns.GamePoint(w.id, scan) then
    ns.pinWant, ns.pinNote = nil, nil
    ns.pin = { id = w.id, name = w.name }
    lastWaypointKey = nil
    ns.PinLog(w.id, w.name, true, "late", ns.gpTrace)
    -- the window is drawn before the arrow is set: draw it once more so its "Arrow:" line is there at once
    if C_Timer and C_Timer.After then C_Timer.After(0, function() if Refresh then Refresh() end end) end
  end
end

function ns.PinWaypoint()
  local pin = ns.pin
  if not pin then return false end
  local m, x, y, title, key = ns.PinSpot(pin)
  if not m then
    -- dev89: a quest still in your log lost its place: say so in the window instead of going back silently
    if pin.id and pin.shown and LogIndex(pin.id) and not TurnedIn(pin.id) then
      ns.pinNote = { t = GetTime and GetTime() or 0,
        text = "The game shows no place for " .. (pin.name or QName(pin.id)) .. " any more: the arrow is back on the route." }
    end
    ns.pin = nil
    lastWaypointKey = nil
    return false
  end
  pin.shown = true
  pin.label = title
  key = "pin|" .. key .. "|" .. m .. "|" .. x .. "|" .. y
  if lastWaypointKey == key then return true end
  lastWaypointKey = key
  ns.PointAt(m, x, y, title)
  return true
end

-- point the arrow at a clicked quest or step; false if it has no place we know
function ns.Pin(pin)
  local old = ns.pin
  ns.pin = pin
  ns.pinWant = nil
  lastWaypointKey = nil
  if ns.PinWaypoint() then
    if Refresh then Refresh() end
    return true
  end
  ns.pin = old
  lastWaypointKey = nil
  return false
end

function ns.Unpin()
  ns.pin = nil
  ns.pinWant, ns.pinNote = nil, nil
  lastWaypointKey = nil
end

function ns.ClickQuest(id, name)
  if IsShiftKeyDown and IsShiftKeyDown() then
    ns.showing = id; pcall(ShowQuestOnMap, id); ns.showing = nil   -- the map only, the arrow stays
    return
  end
  if not name and not quests[id] then name = ns.LogTitle(id) end
  ns.qMiss[id] = nil   -- dev89: a click asks every zone map now
  local pin = { id = id, name = name, route = QuestSpot(id) ~= nil }
  local ok = ns.Pin(pin)
  ns.PinLog(id, name, ok, "click", pin.tr)
  if ok then ns.pinNote = nil return end
  -- no place known: say so in the window, show the quest the old way, and take its marker if the game brings one
  local now = GetTime and GetTime() or 0
  ns.pinNote = { t = now, text = "No place known for " .. (name or QName(id))
    .. (LogIndex(id) and ": the game shows no marker for it." or ".") }
  if LogIndex(id) then ns.pinWant = { id = id, name = name, t = now, last = now } end
  ns.showing = id; pcall(ShowQuestOnMap, id); ns.showing = nil
  if Refresh then Refresh() end
  if C_Timer and C_Timer.After then C_Timer.After(21, function() if ns.pinNote and Refresh then Refresh() end end) end
end

-- dev89 (user: "It doesn't change directions to any quest I choose"; dev82: "normal questing, you click the
-- quest and the arrow tracks that quest"): a quest you pick in the game's own quest log or on its map gets the
-- arrow too: its round icon (the game's focus), or its name (the quest's details open). Only while the map is
-- open: the game also changes its focus by itself (a new quest, the nearest one), and that must not pull the
-- arrow off the route. via: "focus" or "log".
function ns.GameChoice(id, via)
  if not db or db.noGameFocus then return end
  if type(id) ~= "number" or id <= 0 or ns.showing == id then return end
  if not LogIndex(id) or TurnedIn(id) then return end
  if ns.pin and ns.pin.id == id then return end
  if not (WorldMapFrame and WorldMapFrame.IsShown and WorldMapFrame:IsShown()) then return end
  local name = (not quests[id]) and ns.LogTitle(id) or nil
  ns.qMiss[id] = nil
  local pin = { id = id, name = name, route = QuestSpot(id) ~= nil }
  local pinned = ns.Pin(pin)
  ns.PinLog(id, name, pinned, via, pin.tr)
  if not pinned then
    ns.pinNote = { t = GetTime and GetTime() or 0,
      text = "No place known for " .. (name or QName(id)) .. ": the game shows no marker for it." }
    if Refresh then Refresh() end
  else
    ns.pinNote = nil
  end
end
function ns.GameFocus()
  local ST = C_SuperTrack
  if not (ST and ST.GetSuperTrackedQuestID) then return end
  local ok, id = pcall(ST.GetSuperTrackedQuestID)
  if ok then ns.GameChoice(id, "focus") end
end
-- the quest whose details you open in the game's quest log (its name). The game may name the same quest again
-- by itself while its details stay open, so the same quest counts once until the map is closed.
function ns.HookGameLog()
  if ns.logHooked then return end
  if not (hooksecurefunc and WorldMapFrame and type(WorldMapFrame.SetFocusedQuestID) == "function") then return end
  ns.logHooked = true
  hooksecurefunc(WorldMapFrame, "SetFocusedQuestID", function(_, id)
    if type(id) ~= "number" or id <= 0 or ns.showing == id or ns.logSeen == id then return end
    ns.logSeen = id
    -- next frame, in our own code: nothing of ours runs inside the game's quest log code
    C_Timer.After(0, function()
      local ok, err = pcall(ns.GameChoice, id, "log")
      if not ok and ns.PinLog then ns.PinLog(0, tostring(err), false, "error") end
    end)
  end)
  if WorldMapFrame.HookScript then
    pcall(WorldMapFrame.HookScript, WorldMapFrame, "OnHide", function() ns.logSeen = nil end)
  end
end

function ns.ClickStep(x)
  if IsShiftKeyDown and IsShiftKeyDown() then
    if not InCombat() then OpenMapAt(x.s.k == "grind" and Pick(x.s) or x.s) end
    return
  end
  if not ns.Pin({ step = x }) and not InCombat() then OpenMapAt(x.s.k == "grind" and Pick(x.s) or x.s) end
end

ns.PIN_TIP = "Click: the arrow follows this quest. Shift-click: show it on the map."
ns.PIN_TIP_OTHER = "Click: the arrow follows this quest, with the game's own marker for it. Shift-click: show it on the map."

-- a quest as a tracker entry
local function QuestEntry(id, inside)
  local e = { title = Lv(id) .. QName(id), lines = {}, item = QuestItem(id),
    tip = ns.PIN_TIP, onClick = function() ns.ClickQuest(id) end }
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
    e.lines[1] = (quests[id] and quests[id].drop) and "|cff999999Only if the book or item drops for you|r"
      or (inside and inside[id]) and "|cff999999Picked up inside the dungeon|r"
      or "|cff999999Not picked up yet|r"
  end
  return e
end

local STEP_ICON = { accept = "accept", inside = "accept", turnin = "turnin", ["do"] = "progress",
  run = "progress", go = "go", grind = "grind", loot = "loot", fp = "go" }

-- yellow ? only for a turn-in that is ready now; grey ? for one that comes later
local function IconFor(x)
  if x.s.k == "turnin" then
    for _, id in ipairs(x.ids) do if not Finished(id) then return "progress" end end
  end
  return STEP_ICON[x.s.k]
end

-- dev63 (user): "if it is a PvP realm, it should be mentioned, so they don't stay just because".
-- On a PvP realm, a step out in a zone the other faction can fight in gets a line saying so.
-- The realm type is seen in game: in a contested zone you are flagged for PvP without asking for it
-- only on a PvP realm. /dr pvp on|off|auto sets it by hand.
local PVP = { safe = {} }   -- one local: the main chunk is near Lua's 200-local limit
PVP.zones = {
  Horde = { "Durotar", "Mulgore", "The Barrens", "Tirisfal Glades", "Silverpine Forest", "Orgrimmar",
            "Thunder Bluff", "Undercity" },
  Alliance = { "Elwynn Forest", "Dun Morogh", "Loch Modan", "Westfall", "Redridge Mountains", "Duskwood",
               "Teldrassil", "Darkshore", "Stormwind City", "Ironforge", "Darnassus" },
}

function PVP.RealmKey() return (GetRealmName and GetRealmName()) or "?" end
function PVP.PvpRealm()
  local v = db and db.pvpRealm and db.pvpRealm[PVP.RealmKey()]
  return v == true or v == "on"
end
function PVP.LearnRealmType()
  if not db or not GetZonePVPInfo then return end
  db.pvpRealm = db.pvpRealm or {}
  local cur = db.pvpRealm[PVP.RealmKey()]
  if cur == "on" or cur == "off" then return end          -- set by hand
  local pvpType = GetZonePVPInfo()
  if pvpType ~= "contested" then return end
  local flagged = UnitIsPVP and UnitIsPVP("player")
  local asked = GetPVPDesired and GetPVPDesired()
  if flagged and not asked then db.pvpRealm[PVP.RealmKey()] = true
  elseif not flagged then db.pvpRealm[PVP.RealmKey()] = false end
end
ns.LearnRealmType = PVP.LearnRealmType

function PVP.StepZone(r)
  local z = r.s.z
  if z and z ~= "" then return z end
  -- a "do" step has no place of its own: the zone of the step before it in the same stop
  for i = (current or 1), 1, -1 do
    local x = route[i]
    if x and x.leg == r.leg and x.s.z and x.s.z ~= "" and i <= (current or 1) then return x.s.z end
  end
  return nil
end

function PVP.PvpNote(r)
  if not PVP.PvpRealm() then return nil end
  local k = r.s.k
  if k == "run" or k == "inside" or k == "grind" then return nil end
  if not PVP.filled then      -- faction known only once logged in
    local f = UnitFactionGroup and UnitFactionGroup("player")
    if not f then return nil end
    for _, z in ipairs(PVP.zones[f] or {}) do PVP.safe[z] = true end
    PVP.filled = true
  end
  local z = PVP.StepZone(r)
  if not z or PVP.safe[z] or prepTop[z] then return nil end   -- own lands, or inside a dungeon
  return string.format("|cffff8000PvP realm: %s is contested, players of the other faction can attack you here. Do what you came for and move on.|r", z)
end

-- dev63 (user): a ready status line for the group leader, "just writing your status and they can decide if
-- they want you or not". Click it: it goes into a whisper to the player you are whispering (Whisper in the
-- group browser) or have targeted, and you press Enter yourself. The addon never sends it on its own.
-- (Kept on ns: the main chunk is at Lua's 200-local limit.)
function ns.SpecName()
  -- newer clients: a chosen specialization
  local getSpec = GetSpecialization or (C_SpecializationInfo and C_SpecializationInfo.GetSpecialization)
  local getInfo = GetSpecializationInfo or (C_SpecializationInfo and C_SpecializationInfo.GetSpecializationInfo)
  if getSpec and getInfo then
    local ok, i = pcall(getSpec)
    if ok and i and i > 0 then
      local r = { pcall(getInfo, i) }
      if r[1] and type(r[3]) == "string" then return r[3] end
    end
  end
  -- talent trees: the tree with the most points. Return lists differ between clients
  -- (name, icon, points... or id, name, text, icon, points...), so: the first text is the name,
  -- and the points are the biggest number up to 100 (icons and ids are bigger)
  if not GetNumTalentTabs or not GetTalentTabInfo then return nil end
  local best, bestPts = nil, 0
  local okN, nTabs = pcall(GetNumTalentTabs)
  for i = 1, (okN and nTabs or 0) do
    local r = { pcall(GetTalentTabInfo, i) }
    if r[1] then
      local name, pts = nil, 0
      for j = 2, #r do
        local v = r[j]
        if type(v) == "string" and not name and not v:find("[\\/]") then name = v end
        if type(v) == "number" and v <= 100 and v > pts then pts = v end
      end
      if name and pts > bestPts then best, bestPts = name, pts end
    end
  end
  return best
end

-- /dr spec: what the talent functions return on this client (to fix the spec name if it is missing)
function ns.SpecDebug()
  local out = {}
  out[#out + 1] = "GetSpecialization " .. tostring(GetSpecialization ~= nil) .. ", C_SpecializationInfo " .. tostring(C_SpecializationInfo ~= nil)
    .. ", GetNumTalentTabs " .. tostring(GetNumTalentTabs ~= nil) .. ", GetTalentTabInfo " .. tostring(GetTalentTabInfo ~= nil)
  if GetNumTalentTabs and GetTalentTabInfo then
    local ok, n = pcall(GetNumTalentTabs)
    for i = 1, (ok and n or 0) do
      local r = { pcall(GetTalentTabInfo, i) }
      local parts = {}
      for j = 1, math.min(#r, 9) do parts[#parts + 1] = tostring(r[j]) end
      out[#out + 1] = "tab " .. i .. ": " .. table.concat(parts, ", ")
    end
  end
  out[#out + 1] = "spec found: " .. tostring(ns.SpecName())
  return out
end

-- dev65 (user): "it's not always Retribution ... a warrior could be either a tank or a DPS". The role the
-- character set with /dr role (saved per character), else the one role ticked in the group browser, else from
-- the talent tree (Protection = Tank, Holy/Discipline/Restoration = Healer, Feral unknown, others DPS).
local ROLE_NAMES = { tank = "Tank", healer = "Healer", dps = "DPS" }
function ns.RoleName(spec)
  if cdb and cdb.role and ROLE_NAMES[cdb.role] then return ROLE_NAMES[cdb.role] end
  if GetLFGRoles then
    local ok, _, tank, heal, dps = pcall(GetLFGRoles)
    if ok then
      local n = (tank and 1 or 0) + (heal and 1 or 0) + (dps and 1 or 0)
      if n == 1 then return tank and "Tank" or heal and "Healer" or "DPS" end
    end
  end
  if not spec then return nil end
  if spec == "Protection" then return "Tank" end
  if spec == "Holy" or spec == "Discipline" or spec == "Restoration" then return "Healer" end
  if spec:find("Feral") then return nil end
  return "DPS"
end

-- dev84 (user): "make the LFG message more casual". Short like players write it: "hey! 14 ret pally dps,
-- got all 5 Deadmines quests. room for one more?" (lower case, short spec and class names, no "The").
ns.SHORT = {
  Paladin = "pally", Warlock = "lock", Retribution = "ret", Protection = "prot", Restoration = "resto",
  Discipline = "disc", Affliction = "affli", Demonology = "demo", Destruction = "destro", Elemental = "ele",
  Enhancement = "enh", Assassination = "assa", Subtlety = "sub", ["Beast Mastery"] = "bm",
  Marksmanship = "mm", ["Feral Combat"] = "feral", Balance = "boomkin",
}
function ns.Short(word)
  if not word or word == "" then return nil end
  return ns.SHORT[word] or word:lower()
end

function ns.StatusText()
  local level = UnitLevel("player") or 1
  local cls = UnitClass and UnitClass("player") or ""
  local spec = ns.SpecName()
  local roleName = ns.RoleName(spec)
  local role = roleName and (roleName == "DPS" and "dps" or roleName:lower()) or nil
  local parts = { tostring(level) }
  parts[#parts + 1] = ns.Short(spec)
  parts[#parts + 1] = ns.Short(cls)
  parts[#parts + 1] = role
  local who = table.concat(parts, " ")                        -- dev69 (user): no brackets, they look like a bot
  local function say(name, have, total)
    name = (name or ""):gsub("^The ", "")
    if not have or have == 0 then
      return string.format("hey! %s, down for %s if you %s", who, name, role and ("need a " .. role) or "have room")
    end
    local got
    if have == total then
      got = have == 1 and ("the " .. name .. " quest") or string.format("all %d %s quests", have, name)
    else
      got = string.format("%d %s quest%s", have, name, have == 1 and "" or "s")
    end
    return string.format("hey! %s, got %s. room for one more?", who, got)
  end
  local function line(name, open)
    local have = 0
    for _, id in ipairs(open) do if Accepted(id) then have = have + 1 end end
    return say(name, have, #open)
  end
  local function openIds(leg)
    local open = {}
    for _, id in ipairs(RunIds(leg)) do
      if not TurnedIn(id) and not ns.Blocked(id) and not Optional(id) then open[#open + 1] = id end
    end
    return open
  end
  -- dev70 (user): you are at a dungeon stop (also one you jumped to in the Route list, also one you have
  -- done): that dungeon, whatever comes after it
  local here = current and route[current]
  if here and (IsDungeonLeg(here.leg) or here.leg.dungeon) then
    local key = DungeonKey(here.leg) or here.leg.name
    for i = current, #route do
      local x = route[i]
      if IsDungeonLeg(x.leg) and (DungeonKey(x.leg) or x.leg.name) == key then return line(key, openIds(x.leg)) end
    end
    return say(key, 0, 0)
  end
  for i = current or 1, #route do
    local x = route[i]
    if x.s.k == "grind" then
      local pick = Pick(x.s)
      if not (pick and pick.n) then return nil end
      -- dev85: the dungeon you repeat may be one you already carry quests for (its stop comes right after)
      for j = i, #route do
        local y = route[j]
        if IsDungeonLeg(y.leg) and (DungeonKey(y.leg) or y.leg.name) == pick.n then
          local open = openIds(y.leg)
          if #open > 0 then return line(pick.n, open) end
          break
        end
      end
      return say(ns.PickName(pick), 0, 0)
    end
    local open = IsDungeonLeg(x.leg) and openIds(x.leg) or {}
    if #open > 0 then          -- ahead on the route: a dungeon you are done with (all handed in) is skipped
      return line(DungeonKey(x.leg) or x.leg.name, open)
    end
  end
  return nil
end

-- the last player a whisper box was opened for (right-click > Whisper in the group browser, /w Name)
if hooksecurefunc then
  pcall(hooksecurefunc, "ChatEdit_UpdateHeader", function(eb)
    if eb and eb.GetAttribute and eb:GetAttribute("chatType") == "WHISPER" then
      local t = eb:GetAttribute("tellTarget")
      if t and t ~= "" then ns.lastTell, ns.lastTellAt = t, (GetTime and GetTime() or 0) end
    end
  end)
end

-- who to whisper: the open whisper box, the last whisper box opened in the last 2 minutes, or your target
function ns.StatusTarget()
  local eb = ChatEdit_GetActiveWindow and ChatEdit_GetActiveWindow()
  if eb and eb.GetAttribute and eb:GetAttribute("chatType") == "WHISPER" then
    local t = eb:GetAttribute("tellTarget")
    if t and t ~= "" then return t end
  end
  if ns.lastTell and GetTime and GetTime() - (ns.lastTellAt or 0) < 120 then return ns.lastTell end
  if UnitExists and UnitExists("target") and UnitIsPlayer and UnitIsPlayer("target")
      and not (UnitIsUnit and UnitIsUnit("target", "player")) then
    return GetUnitName and GetUnitName("target", true) or UnitName("target")
  end
  return nil
end

-- dev65: the user typed /dr status in a whisper box and only got the text in chat. The game closes the chat
-- box right after a slash command runs, which wiped the text put in it. So: find who to whisper now, then
-- open the whisper a moment later, when the box is closed, with the text in it. You press Enter.
function ns.PutStatus()
  local msg = ns.StatusText()
  if not msg then notice("No dungeon ahead on the route to write a status for.") return end
  local name = ns.StatusTarget()
  if not name then
    notice("Click Whisper on the group leader (or target them) first, then your status again.")
    return
  end
  local function put()
    if ChatFrame_SendTell then
      ChatFrame_SendTell(name)
      local eb = ChatEdit_GetActiveWindow and ChatEdit_GetActiveWindow()
      if eb then eb:SetText(""); eb:Insert(msg); return true end
    end
    if ChatFrame_OpenChat then ChatFrame_OpenChat("/w " .. name .. " " .. msg) return true end
  end
  C_Timer.After(0.1, function()
    if put() then notice("Status ready in a whisper to " .. name .. ": press Enter to send.") end
  end)
end

-- dev73: the quest log holds 20 quests (25 on some clients). Blackrock Depths alone asks for 15+ before you go
-- in, so on a dungeon stop's pick-ups and its "Go" step the window says when they won't all fit.
function ns.QuestLogCount()
  local n, max = nil, 20
  if C_QuestLog and C_QuestLog.GetMaxNumQuestsCanAccept then
    local ok, m = pcall(C_QuestLog.GetMaxNumQuestsCanAccept)
    if ok and type(m) == "number" and m > 0 then max = m end
  end
  if C_QuestLog and C_QuestLog.GetNumQuestLogEntries then
    local ok, entries, quests2 = pcall(C_QuestLog.GetNumQuestLogEntries)
    if ok and type(quests2) == "number" then n = quests2
    elseif ok and type(entries) == "number" and C_QuestLog.GetInfo then
      n = 0
      for i = 1, entries do
        local info = C_QuestLog.GetInfo(i)
        if info and not info.isHeader and not info.isHidden then n = n + 1 end
      end
    end
  elseif GetNumQuestLogEntries then
    local _, q = GetNumQuestLogEntries()
    n = q
  end
  return n, max
end

function ns.LogNote(r)
  local k = r.s.k
  if k ~= "accept" and k ~= "go" then return nil end
  local runIds
  for _, st in ipairs(r.leg.steps) do if st.k == "run" then runIds = {} for _, id in ipairs(st.ids) do runIds[id] = true end end end
  if not runIds then return nil end
  local inLog, max = ns.QuestLogCount()
  if not inLog then return nil end
  -- the dungeon's own quests stay in the log until after the run; lead-up quests come and go one at a time
  local need, chain = 0, 0
  for i = current or 1, #route do
    local x = route[i]
    if x.leg ~= r.leg or x.s.k == "go" then break end
    if x.s.k == "accept" then
      for _, id in ipairs(LiveIds(x)) do
        if not Accepted(id) then
          if runIds[id] then need = need + 1 else chain = 1 end
        end
      end
    end
  end
  need = need + chain
  if need == 0 or inLog + need <= max then return nil end
  return string.format("|cffff8000Quest log %d/%d: %d more to pick up here won't fit. Hand in or drop other quests first.|r",
    inLog, max, need)
end

-- dev75: where a quest is handed in (its turn-in step anywhere on the route, done or not) and which dungeon it is for
function ns.TurninStep(id)
  for i = #route, 1, -1 do
    local x = route[i]
    if x.s.k == "turnin" then
      for _, q in ipairs(x.s.ids or {}) do if q == id then return x end end
    end
  end
  return nil
end
function ns.DungeonOf(id)
  local key = prepOf[id]
  return key
end

----------------------------------------------------------------------
-- dev85 (user): is a far pick-up worth the trip? "The quest, if you pick up the quest or not, should be based
-- a little bit on which flight path you have." A pick-up far from the rest of a dungeon stop is left out when
-- the extra travel (there, and back again to hand in), with the flight paths you know, would bring more XP
-- as repeat runs. The window says what was left out; a click brings it back. Weighed once per stop, and again
-- when you learn a flight path or gain a level. (All on ns: the main chunk is at Lua's 200-local limit.)
----------------------------------------------------------------------
-- what a quest pays you at this level. WoW: Forever pays 80% for a quest 6 levels under you, 60% at 7 and
-- half from 8 on (EG Link turn-in records), not Classic's 40/20/10%.
function ns.QuestPays(id, level)
  local q = quests[id]
  if not q or not q.xp then return 0 end
  local d = level - (q.l or level)
  return q.xp * ((d < 6 and 1) or (d == 6 and 0.8) or (d == 7 and 0.6) or 0.5)
end

-- XP per hour of repeat runs for you now: your measured runs, else an estimate from the dungeon's size
function ns.RepeatRate(level)
  local best
  for _, x in ipairs(route) do
    if x.s.k == "grind" and x.s.opts then
      for _, o in ipairs(x.s.opts) do
        if o.lo <= level + 1 and level + 1 <= o.hi then
          local rate = Rate(o.n, level)
          if not rate then
            local est = EstRunXP(o, level)
            if est then rate = est / ((ns.RunKills(o) or 150) * 0.36 + 8) * 60 end
          end
          if rate and (not best or rate > best) then best = rate end
        end
      end
    end
  end
  return best or (400 * level)
end

ns.tripSkip, ns.tripList = {}, {}
function ns.TripEval(leg)
  local level = UnitLevel("player") or 1
  local known, keepN = 0, 0
  for _ in pairs(cdb.taxi or {}) do known = known + 1 end
  for _ in pairs(cdb.tripKeep or {}) do keepN = keepN + 1 end
  local sig = (leg and leg.name or "?") .. "|" .. known .. "|" .. level .. "|" .. keepN .. "|" .. (cdb.tripOff and 1 or 0)
  if ns.tripSig == sig then return false end
  ns.tripSig = sig
  local had = next(ns.tripSkip) ~= nil
  ns.tripSkip, ns.tripList, ns.tripLeg = {}, {}, leg
  if cdb.tripOff or not leg or not leg.dungeon then return had end
  -- my steps of this stop, in order
  local S, goAt = {}, nil
  for _, x in ipairs(route) do
    if x.leg == leg then
      S[#S + 1] = x
      if x.s.k == "go" and not goAt then goAt = #S end
    end
  end
  if not goAt then return had end
  local function at(s) return s.m and s.x and (s.m .. ":" .. math.floor(s.x / 2 + 0.5) .. ":" .. math.floor(s.y / 2 + 0.5)) or nil end
  -- quests still to pick up before the run, by the place they are picked up at
  local groups, order = {}, {}
  for i = 1, goAt - 1 do
    local x = S[i]
    if x.s.k == "accept" and not x.s.opt and at(x.s) and not cdb.done[x.key] then
      for _, id in ipairs(x.ids) do
        local q = quests[id]
        if q and not q.drop and not Accepted(id) and not TurnedIn(id) and not (cdb.tripKeep and cdb.tripKeep[id]) then
          local key = at(x.s)
          if not groups[key] then groups[key] = { ids = {}, set = {} }; order[#order + 1] = key end
          table.insert(groups[key].ids, id); groups[key].set[id] = true
        end
      end
    end
  end
  if #order == 0 then return had end
  local rate = ns.RepeatRate(level)
  local me
  if C_Map and C_Map.GetBestMapForUnit and C_Map.GetPlayerMapPosition then
    local m = C_Map.GetBestMapForUnit("player")
    local pos = m and C_Map.GetPlayerMapPosition(m, "player")
    if pos then
      local px, py = pos:GetXY()
      if px and py then me = { m = m, x = px * 100, y = py * 100 } end
    end
  end
  for _, key in ipairs(order) do
    local g = groups[key]
    -- everything in this stop that hangs on these quests (a follow-up needs its first part handed in)
    local set, grew = {}, true
    for id in pairs(g.set) do set[id] = true end
    while grew do
      grew = false
      for _, x in ipairs(S) do
        for _, id in ipairs(x.ids) do
          local q = quests[id]
          if q and not set[id] and not Accepted(id) and not TurnedIn(id) then
            local dep = false
            for _, p in ipairs(q.pa or {}) do if set[p] then dep = true end end
            if q.po and #q.po > 0 then
              local all = true
              for _, p in ipairs(q.po) do if not set[p] then all = false end end
              if all then dep = true end
            end
            if dep then set[id] = true; grew = true end
          end
        end
      end
    end
    -- a step that is made only for these quests
    local function only(x)
      local ids = x.ids
      -- a flight path stop is made for the quests that bring you there (tq)
      if x.s.k == "fp" then ids = x.s.tq or {} end
      if #ids == 0 then return false end
      for _, id in ipairs(ids) do if not set[id] then return false end end
      return true
    end
    local function placed(x) return x.s.m ~= nil and x.s.x ~= nil end
    -- extra travel: each run of such stops, against going straight from the place before to the place after
    local secs, okT, i = 0, true, 1
    while i <= #S do
      if only(S[i]) and placed(S[i]) then
        local j = i
        while j + 1 <= #S and only(S[j + 1]) do j = j + 1 end
        local prev, nxt = me, nil
        for a = i - 1, 1, -1 do
          if placed(S[a]) and not StepDone(S[a]) then prev = S[a].s break end
        end
        for b = j + 1, #S do
          if placed(S[b]) then nxt = S[b].s break end
        end
        local t, cur = 0, prev
        for a = i, j do
          if placed(S[a]) then
            if cur then
              local d = ns.TravelSecs(cur, S[a].s)
              if not d then okT = false end
              t = t + (d or 0)
            end
            cur = S[a].s
          end
        end
        if nxt and cur then
          local d = ns.TravelSecs(cur, nxt)
          if not d then okT = false end
          t = t + (d or 0)
          if prev then t = t - (ns.TravelSecs(prev, nxt) or 0) end
        end
        secs = secs + math.max(0, t)
        i = j + 1
      else
        i = i + 1
      end
    end
    local xp, names = 0, {}
    for id in pairs(set) do xp = xp + ns.QuestPays(id, level) end
    for _, id in ipairs(g.ids) do names[#names + 1] = QName(id) end
    -- left out only when it is clear: at least 8 minutes of extra travel, and under 90% of what repeat runs pay
    if okT and secs >= 8 * 60 and xp > 0 and xp / secs * 3600 < rate * 0.9 then
      for id in pairs(set) do ns.tripSkip[id] = true end
      table.insert(ns.tripList, { names = table.concat(names, ", "), mins = math.floor(secs / 60 + 0.5),
        xp = math.floor(xp + 0.5), set = set })
    end
  end
  return had or next(ns.tripSkip) ~= nil
end

-- dev91: pick-ups of this stop that are marked done by hand (Done, or a jump in the Route list) while the quest
-- is not in your log. A skipped first quest takes its follow-ups with it, so the stop can look finished with
-- half its quests. One small entry says which ones; a click brings them back.
function ns.SkipEntry(r)
  if not r or not cdb or not cdb.done then return nil end
  local labels, keys = {}, {}
  for _, x in ipairs(route) do
    if x.leg == r.leg and cdb.done[x.key] then
      -- would the game itself count this step as done, without the mark?
      cdb.done[x.key] = nil
      local ok, natural = pcall(StepDone, x)
      cdb.done[x.key] = true
      if ok and not natural then
        keys[#keys + 1] = x.key
        if x.s.k == "accept" or x.s.k == "inside" then
          for _, id in ipairs(x.ids) do
            if quests[id] and not Accepted(id) and not TurnedIn(id) then labels[#labels + 1] = QName(id) end
          end
        elseif x.s.k == "run" then
          labels[#labels + 1] = "the run itself"
        else
          local t = StepText(x)
          labels[#labels + 1] = (tostring(t or x.s.k):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""))
        end
      end
    end
  end
  if #keys == 0 or #labels == 0 then return nil end
  local shown = {}
  for i = 1, math.min(#labels, 4) do shown[i] = labels[i] end
  local line = table.concat(shown, ", ") .. (#labels > 4 and string.format(" and %d more", #labels - 4) or "")
  return { icon = "grind", title = "Skipped by hand in this stop", lines = { line }, small = true, dim = true,
    tip = "These were marked done by hand (Done, or a jump in the Route list), not by the game. "
      .. "Quests that follow from them are left out too. Click: bring them back.",
    onClick = function()
      local batch = { mark = true }
      for _, k in ipairs(keys) do
        if cdb.done[k] then cdb.done[k] = nil; batch[#batch + 1] = k end
      end
      if #batch > 0 then table.insert(cdb.stack, batch) end
      ns.tripSig = nil
      lastWaypointKey = nil
      if Refresh then Refresh() end
    end }
end

-- dev91: marks whose step is gone (the step moved when the route was rebuilt) are dropped at login, for stops
-- that are on your route. Left alone they do nothing, but a later build could line up with them again and
-- hide a step. Marks on stops that are not on your route now are kept.
function ns.CleanMarks()
  if not cdb or not cdb.done then return 0 end
  local keys, live = {}, {}
  for _, x in ipairs(route) do keys[x.key] = true; live[x.leg.name] = true end
  local drop = {}
  for k in pairs(cdb.done) do
    if type(k) == "string" and not keys[k] then
      local leg = k:match("^(.-)|")
      if leg and live[leg] then drop[#drop + 1] = k end
    end
  end
  for _, k in ipairs(drop) do cdb.done[k] = nil end
  return #drop
end

-- the entry under the current step that lists what this stop leaves out
function ns.TripEntry(r)
  if not ns.tripList or #ns.tripList == 0 or ns.tripLeg ~= r.leg then return nil end
  local lines = {}
  for _, g in ipairs(ns.tripList) do
    lines[#lines + 1] = string.format("%s: about %d min of travel for %d XP", g.names, g.mins, g.xp)
  end
  return { icon = "grind", title = "Left out: far for what they pay", lines = lines, small = true, dim = true,
    tip = "With the flight paths you know now, repeat runs pay more than these pick-ups in the same time. "
      .. "Learn a flight path there and they come back by themselves. Click: do them anyway.",
    onClick = function()
      cdb.tripKeep = cdb.tripKeep or {}
      for _, g in ipairs(ns.tripList or {}) do
        for id in pairs(g.set) do cdb.tripKeep[id] = true end
      end
      ns.tripSig = nil
      if Refresh then Refresh() end
    end }
end

-- dev85 (user): short lines under the current step, only while they matter, never in chat and never a step:
-- a group member too high for the mobs to give XP, bags almost full, gear close to breaking.
function ns.Hints(r)
  local out = {}
  local k = r.s.k
  local inInst = IsInInstance and IsInInstance()
  -- WoW: Forever (since 14 Nov 2026): nobody in the group gets XP for a mob when a member is more than 12 levels
  -- above it
  local n = GetNumGroupMembers and GetNumGroupMembers() or 0
  if type(n) == "number" and n > 1 and (k == "go" or k == "run" or k == "inside" or k == "grind" or inInst) then
    local my, top = UnitLevel("player") or 1, 0
    for i = 1, 4 do
      local l = UnitExists and UnitExists("party" .. i) and UnitLevel("party" .. i)
      if type(l) == "number" and l > top then top = l end
    end
    local cut = top - 12
    -- the lowest mobs of the dungeon this step is about
    local name = (k == "grind") and (Pick(r.s) or {}).n or DungeonKey(r.leg)
    local low
    for _, x in ipairs(route) do
      if x.s.k == "grind" and x.s.opts then
        for _, o in ipairs(x.s.opts) do
          if o.n == name and (not low or o.lo < low) then low = o.lo end
        end
      end
    end
    low = low or (my - 2)
    if top > my and cut > low then
      out[#out + 1] = string.format("|cffff8000A level %d is in your group: mobs under %d give no XP.|r", top, cut)
    end
  end
  if not inInst then
    local free, any = 0, false
    for bag = 0, 4 do
      local f = (C_Container and C_Container.GetContainerNumFreeSlots and C_Container.GetContainerNumFreeSlots(bag))
        or (GetContainerNumFreeSlots and GetContainerNumFreeSlots(bag))
      if type(f) == "number" then free = free + f; any = true end
    end
    local worn
    if GetInventoryItemDurability then
      for slot = 1, 18 do
        local cur, max = GetInventoryItemDurability(slot)
        if type(cur) == "number" and type(max) == "number" and max > 0 and (not worn or cur / max < worn) then worn = cur / max end
      end
    end
    if any and free <= 2 then
      out[#out + 1] = "|cffffd100Bags almost full: a town trip fits here.|r"
    elseif worn and worn < 0.2 then
      out[#out + 1] = "|cffffd100Your gear is close to breaking: a repair fits here.|r"
    end
  end
  return out
end

-- sections to show: { key, title, entries = { {icon, title, lines, dim, tip, onClick} } }
local function BuildSections(r)
  local sections = {}
  -- 1) the current step
  local t, s = StepText(r)
  local pvp = PVP.PvpNote(r)
  if pvp then s = (s and s ~= "" and (s .. "\n") or "") .. pvp end
  local full = ns.LogNote(r)
  if full then s = (s and s ~= "" and (s .. "\n") or "") .. full end
  -- dev85: one short line each, only while it matters (a high-level group member, full bags, broken gear)
  for _, h in ipairs(ns.Hints and ns.Hints(r) or {}) do s = (s and s ~= "" and (s .. "\n") or "") .. h end
  local stepItem
  for _, id in ipairs(r.ids) do stepItem = stepItem or QuestItem(id) end
  local cur = { icon = IconFor(r), title = t, lines = SplitLines(s), item = stepItem,
    tip = "Click to show it on the map and point the arrow here again", onClick = function()
      ns.Unpin()
      SetWaypoint(r)
      if Refresh then Refresh() end
      if not InCombat() then OpenMapAt(r.s.k == "grind" and Pick(r.s) or r.s) end
    end }
  -- dev82: when the arrow follows a quest you clicked, say so here (a click here brings it back to the route)
  local pinLabel = ns.pin and select(4, ns.PinSpot(ns.pin))
  if pinLabel then
    cur.lines[#cur.lines + 1] = "|cff5ef0dcArrow: " .. pinLabel .. "|r"
    cur.lines[#cur.lines + 1] = "|cff999999Click here to point it at this step again.|r"
  end
  -- dev89: a quest you picked has no place: one line here (it goes away by itself), nothing in chat
  local pinNote = ns.PinNote and ns.PinNote()
  if pinNote then cur.lines[#cur.lines + 1] = "|cffff9900" .. pinNote .. "|r" end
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
  local stepEntries = { cur }
  local k = r.s.k
  if k == "go" or k == "inside" or k == "run" or k == "grind" then
    local msg = ns.StatusText()
    if msg then
      stepEntries[#stepEntries + 1] = { icon = "status", title = "Your status for the group", lines = { msg },
        small = true, tip = "Click: put it in a whisper to the player you clicked Whisper on (group browser) "
          .. "or have targeted. You press Enter to send it.", onClick = ns.PutStatus }
    end
  end
  -- dev85: far pick-ups this stop leaves out; a click brings them back
  local trip = ns.TripEntry and ns.TripEntry(r)
  if trip then stepEntries[#stepEntries + 1] = trip end
  local skipped = ns.SkipEntry and ns.SkipEntry(r)   -- dev91
  if skipped then stepEntries[#stepEntries + 1] = skipped end
  sections[#sections + 1] = { key = "step", title = legName,
    info = string.format("%s|cffaaaaaa%d/%d|r", lv ~= "" and ("|cffffffff" .. lv .. "|r  ") or "", done + 1, n),
    entries = stepEntries }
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
        tip = ((ns2 and ns2 ~= "") and (ns2 .. "\n\n") or "") .. "|cff999999Click: the arrow points here. Shift-click: the map.|r",
        onClick = function() ns.ClickStep(x) end }
    end
  end
  if #nxt > 0 then sections[#sections + 1] = { key = "next", title = "Next steps", entries = nxt } end

  -- 4) everything else in your quest log, so the default tracker is not missed
  local others = {}
  -- dev57: the user's Winter Veil quest never showed up here. WoW: Forever's client has the modern quest log
  -- API (C_QuestLog.GetNumQuestLogEntries / GetInfo) and not the old GetQuestLogTitle, so this section was
  -- always empty. Read the log with whichever API the client has.
  local log = {}
  local readyN = 0
  if C_QuestLog and C_QuestLog.GetNumQuestLogEntries and C_QuestLog.GetInfo then
    for i = 1, C_QuestLog.GetNumQuestLogEntries() or 0 do
      local info = C_QuestLog.GetInfo(i)
      if info and not info.isHidden then
        log[#log + 1] = { info.title, info.level, info.isHeader, info.questID }
      end
    end
  elseif GetNumQuestLogEntries and GetQuestLogTitle then
    for i = 1, GetNumQuestLogEntries() do
      local t, lv, _, hdr, _, _, _, id = GetQuestLogTitle(i)
      log[#log + 1] = { t, lv, hdr, id }
    end
  end
  do
    for _, row in ipairs(log) do
      local qtitle2, level, isHeader, qid = row[1], row[2], row[3], row[4]
      if qtitle2 and not isHeader and qid and qid > 0 and not seen[qid] then
        local inRoute = false
        for _, x in ipairs(route) do
          if x.leg == r.leg then for _, id in ipairs(x.ids) do if id == qid then inRoute = true end end end
        end
        if not inRoute then
          local e = QuestEntry(qid)
          if e.icon == "accept" then e.icon, e.dim, e.lines = "progress", false, {} end -- it is in your log
          e.title = (level and level > 0 and ("[" .. level .. "] ") or "") .. qtitle2
          e.onClick = function() ns.ClickQuest(qid, qtitle2) end
          if not quests[qid] and #e.lines == 0 then e.lines[1] = "" end
          if not quests[qid] then e.tip = ns.PIN_TIP_OTHER end
          -- dev75 (user: "you haven't done all the quests but you want to go to the next part, what happens with
          -- the first quest?"): a route quest you left behind keeps where it goes. Ready: where to hand it in,
          -- click points the arrow there. Not done yet: which dungeon it is for.
          local tin = ns.TurninStep(qid)
          if tin and Finished(qid) then
            readyN = readyN + 1
            e.lines = { string.format("|cff00ff00Ready: hand in to %s%s|r", tin.s.who ~= "" and tin.s.who or "the quest giver",
              tin.s.z ~= "" and (" (" .. tin.s.z .. ")") or "") }
            e.tip = "Click: the arrow points at where you hand it in. Shift-click: the map."
            e.onClick = function() ns.ClickQuest(qid, qtitle2) end
          elseif tin and ns.DungeonOf(qid) then
            e.lines[#e.lines + 1] = "|cffaaaaaa" .. ns.DungeonOf(qid) .. " quest|r"
          end
          others[#others + 1] = e
        end
      end
    end
  end
  if #others > 0 then
    sections[#sections + 1] = { key = "other", title = "Other quests",
      info = (readyN > 0 and string.format("|cff00ff00%d ready|r  ", readyN) or "") .. string.format("|cffaaaaaa%d|r", #others),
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
  -- dev72: in a group at a dungeon stop, who is missing quests (short: see ns.PartySection)
  local ps = ns.PartySection and ns.PartySection(r)
  if ps then table.insert(sections, math.min(3, #sections + 1), ps) end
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
  -- dev79: the width you dragged it to (280 to 600)
  WIDTH = math.max(280, math.min(600, math.floor(db.trackerW or 280)))
  ui:SetWidth(WIDTH); mainHeader:SetWidth(WIDTH); btnRow:SetWidth(WIDTH); itemHolder:SetWidth(WIDTH)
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
    ui.top = y         -- where the scrolling part starts
    y = 0              -- from here on: positions in the scroll child
    for _, sec in ipairs(sections) do
      local h = GetHeader()
      h:SetWidth(WIDTH)
      h:ClearAllPoints()
      h:SetPoint("TOPLEFT", ui.child, "TOPLEFT", 0, y - 2)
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
          e:SetWidth(WIDTH)
          e:ClearAllPoints()
          e:SetPoint("TOPLEFT", ui.child, "TOPLEFT", 0, y)
          SetIcon(e, d.icon)
          e.title:SetText(d.title)
          e.titleColor = ns.Skin and (d.dim and ns.Skin.color.goldDim or ns.Skin.color.gold)
            or (d.dim and { 0.75, 0.62, 0.1 } or { 1, 0.82, 0 })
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
  -- dev79: the scrolling part. Without a height of your own the window grows with its steps, as before;
  -- with one (dragged with the grip) the steps scroll inside it.
  local total
  if db.trackerCollapsed then
    ui.body:Hide(); ui.bar:Hide()
    total = -y
    ui.contentH, ui.viewH = 0, 0
  else
    local topH, contentH = -ui.top, math.max(1, -y)
    local viewH = contentH
    if db.trackerH then viewH = math.max(40, math.floor(db.trackerH) - topH) end
    ui.contentH, ui.viewH = contentH, viewH
    ui.child:SetSize(WIDTH, contentH)
    ui.body:ClearAllPoints()
    ui.body:SetPoint("TOPLEFT", ui, "TOPLEFT", 0, ui.top)
    ui.body:SetSize(WIDTH, viewH)
    ui.body:Show()
    total = topH + viewH
  end
  ui:SetHeight(math.max(40, total))
  ui.places = places
  -- dev81 (user): how see-through the window's background is (settings slider; default a bit lighter than dev78)
  if ns.ApplyBg then ns.ApplyBg() end
  if db.locked or db.trackerCollapsed then ui.grip:Hide() else ui.grip:Show() end
  -- dev50: only the header has to stay on screen; a long list may run off the bottom instead of the game
  -- pushing the whole window up (that moved the header when you jumped around the route)
  if ui.SetClampRectInsets then ui:SetClampRectInsets(0, 0, 0, math.max(0, math.max(40, total) - 60)) end
  if ns.ScrollTracker then ns.ScrollTracker(0) else ApplyItemButtons(places) end
end

-- dev79: scroll the steps (mouse wheel over them); delta 0 just clamps and places things again.
-- Item buttons are secure and can't move in combat, so the wheel does nothing then while one is shown.
function ns.ScrollTracker(delta)
  if not ui.body:IsShown() then ApplyItemButtons(ui.places or {}) return end
  if delta ~= 0 and InCombat() and ui.places and #ui.places > 0 then return end
  local maxOff = math.max(0, (ui.contentH or 0) - (ui.viewH or 0))
  ui.scroll = math.max(0, math.min(maxOff, (ui.scroll or 0) - delta * 40))
  if ui.body.SetVerticalScroll then ui.body:SetVerticalScroll(ui.scroll) end
  if maxOff > 0 then
    local vh = ui.viewH
    local bh = math.max(16, vh * vh / ui.contentH)
    ui.bar:ClearAllPoints()
    ui.bar:SetPoint("TOPRIGHT", ui, "TOPRIGHT", 6, ui.top - (vh - bh) * (ui.scroll / maxOff))
    ui.bar:SetHeight(bh)
    ui.bar:Show()
  else
    ui.bar:Hide()
  end
  -- item buttons: tracker coordinates, only those in view
  local shown = {}
  for _, p in ipairs(ui.places or {}) do
    local yy = ui.top + p.y + ui.scroll
    if yy <= ui.top and yy - 24 >= ui.top - ui.viewH then shown[#shown + 1] = { itemId = p.itemId, y = yy } end
  end
  ApplyItemButtons(shown)
end

-- dev79: the resize grip (in a function: the main chunk is at Lua's 200-local limit). Drag: width and height
-- (the top-right corner stays). Right-click: back to the automatic size.
ns.MakeGrip = function()
  local g = ui.grip
  g:SetScript("OnEnter", function(self)
    self:SetAlpha(1)
    GameTooltip:SetOwner(self, "ANCHOR_LEFT")
    GameTooltip:SetText("Drag to make the window wider or taller. The steps scroll with the mouse wheel.\nRight-click: automatic size again.", 1, 1, 1, 1, true)
    GameTooltip:Show()
  end)
  g:SetScript("OnLeave", function(self) self:SetAlpha(0.7); GameTooltip:Hide() end)
  g:SetScript("OnMouseDown", function(self, btn)
    if btn ~= "LeftButton" or db.locked then return end
    local sc = UIParent:GetEffectiveScale() or 1
    local x, y = GetCursorPosition()
    self.drag = { x = x / sc, y = y / sc, w = WIDTH, h = ui:GetHeight() or 200, sc = sc }
    self.acc = 0
    self:SetScript("OnUpdate", function(me, el)
      me.acc = (me.acc or 0) + (el or 0)
      if me.acc < 0.03 then return end
      me.acc = 0
      local d = me.drag
      if not d then return end
      local cx, cy = GetCursorPosition()
      cx, cy = cx / d.sc, cy / d.sc
      local topH = ui.top and -ui.top or 54
      db.trackerW = math.max(280, math.min(600, d.w + (d.x - cx)))
      db.trackerH = math.max(topH + 40, math.min(1400, d.h + (d.y - cy)))
      Refresh()
    end)
  end)
  g:SetScript("OnMouseUp", function(self, btn)
    if btn == "RightButton" then
      db.trackerW, db.trackerH, ui.scroll = nil, nil, 0
      Refresh()
      notice("window size back to automatic.")
      return
    end
    self:SetScript("OnUpdate", nil)
    self.drag = nil
    AnchorTop()
  end)
end
ns.MakeGrip()

function Refresh()
  if not db then return end
  if cdb and not cdb.rides and ns.Rides then ns.Rides() end   -- dev90
  bagItems = nil
  FindCurrent()
  if not current then
    if not (ns.PinWaypoint and ns.PinWaypoint()) then SetArrowTarget(nil) end   -- dev89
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
    Layout({ { key = "step", title = "CrawlXP", entries = { { title = line,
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
    -- dev77: own saved-variable names since the rename (an old Dungeon Route copy can't share them)
    CrawlXPDB = CrawlXPDB or {}
    CrawlXPCharDB = CrawlXPCharDB or {}
    db, cdb = CrawlXPDB, CrawlXPCharDB
    if ns.OldCopyCheck then ns.OldCopyCheck() end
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
    -- Humans get the questing plan (Elwynn, Westfall, Hall of Thanes, Deadmines) first; dev62: the Horde
    -- races too (Durotar/Mulgore/Tirisfal, Ragefire Chasm at 13, Wailing Caverns at 16)
    local race = select(2, UnitRace("player"))
    local plan = ns.data[race]
    if plan then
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
      "PLAYER_LEVEL_UP", "TAXIMAP_OPENED", "ZONE_CHANGED_NEW_AREA", "PLAYER_ENTERING_WORLD", "PLAYER_XP_UPDATE", "BAG_UPDATE_DELAYED", "PLAYER_REGEN_ENABLED", "BAG_UPDATE_COOLDOWN",
      "QUEST_POI_UPDATE", "ZONE_CHANGED", "SUPER_TRACKING_CHANGED",
      "PLAYER_MOUNT_DISPLAY_CHANGED", "LEARNED_SPELL_IN_TAB", "LEARNED_SPELL_IN_SKILL_LINE" }) do -- dev82: the game moved a quest marker, or you walked into another part of a zone
      pcall(self.RegisterEvent, self, e)
    end
    if not db.trackerPos then PlaceLikeBlizz() end
    if ns.HookGameLog then pcall(ns.HookGameLog) end   -- dev89
    if ns.CleanMarks then pcall(ns.CleanMarks) end      -- dev91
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
      msg("loaded. Type /cxp to show or hide, /cxp help for commands. Already past the starting zones? Route > Skip starting zone.")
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
    ns.tripSig = nil        -- dev85: new flight paths change which far pick-ups are worth the trip
    Soon()
  elseif event == "PLAYER_LEVEL_UP" then
    C_Timer.After(1, function() TrackXP(); BuildRoute(); Refresh() end)
  elseif event == "SUPER_TRACKING_CHANGED" then
    -- dev89: you focused a quest in the game's quest log or on its map
    if ns.HookGameLog then pcall(ns.HookGameLog) end
    if db and legs[1] and ns.GameFocus then
      local ok, err = pcall(ns.GameFocus)
      if not ok and ns.PinLog then ns.PinLog(0, tostring(err), false, "error") end
    end
  elseif db and legs[1] then
    if event == "ZONE_CHANGED_NEW_AREA" or event == "PLAYER_ENTERING_WORLD" then
      if ns.HookGameLog then pcall(ns.HookGameLog) end   -- dev89: the game's map may load after us
      CheckInstance()
      -- the PvP flag can lag the zone change a moment
      C_Timer.After(3, function() pcall(PVP.LearnRealmType); Soon() end)
    end
    Soon()
  end
end)

----------------------------------------------------------------------
-- dev56: /dr bug - one line with what a bug report needs (the user asked for it: CurseForge comments are
-- free text and people leave out the version, race and class). Shown in a box with the text selected so
-- it can be copied with Ctrl+C (chat lines can't be copied), and printed to chat too.
----------------------------------------------------------------------
local function BugLine()
  local meta = (C_AddOns and C_AddOns.GetAddOnMetadata) or GetAddOnMetadata
  local ver = meta and meta("CrawlXP", "Version") or "?"
  local lvl = UnitLevel("player") or 0
  local xp, xpMax = UnitXP and UnitXP("player") or 0, UnitXPMax and UnitXPMax("player") or 0
  local parts = {
    "CrawlXP " .. ver,
    (UnitFactionGroup("player") or "?") .. " " .. (select(2, UnitRace("player")) or "?") .. " " .. (playerClass or "?"),
    string.format("level %.2f", lvl + ((xpMax and xpMax > 0) and xp / xpMax or 0)),
  }
  if lvl >= 40 then parts[#parts + 1] = (cdb and cdb.rides) and "rides" or "on foot" end   -- dev90
  if current and route[current] then
    local r = route[current]
    local ids = {}
    for _, id in ipairs(r.ids or (r.s and r.s.ids) or {}) do ids[#ids + 1] = tostring(id) end
    parts[#parts + 1] = "stop: " .. (LegTitle and LegTitle(r.leg) or r.leg.name)
    parts[#parts + 1] = string.format("step %d/%d: %s", current, #route, StepText(r))
    if #ids > 0 then parts[#parts + 1] = "quests " .. table.concat(ids, ",") end
  else
    parts[#parts + 1] = "no step (route finished or empty)"
  end
  local map = C_Map and C_Map.GetBestMapForUnit and C_Map.GetBestMapForUnit("player")
  if map then
    local pos = C_Map.GetPlayerMapPosition and C_Map.GetPlayerMapPosition(map, "player")
    local x, y = 0, 0
    if pos and pos.GetXY then x, y = pos:GetXY() end
    parts[#parts + 1] = string.format("map %d %.1f,%.1f", map, (x or 0) * 100, (y or 0) * 100)
  end
  local line = table.concat(parts, " | ")
  return (line:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("|T.-|t", ""))
end
ns.BugLine = BugLine

function ns.BugReport()
  local line = BugLine()
  msg("for a bug report, copy this line (also shown in a box): " .. line)
  if ns.OpenBugBox then ns.OpenBugBox() return end   -- dev76: the report window
  if StaticPopupDialogs and StaticPopup_Show then
    StaticPopupDialogs.DUNGEONROUTE_BUG = StaticPopupDialogs.DUNGEONROUTE_BUG or {
      text = "CrawlXP: press Ctrl+C to copy this, then paste it into your bug report.",
      button1 = OKAY or "OK", hasEditBox = 1, editBoxWidth = 420, timeout = 0, whileDead = 1, hideOnEscape = 1,
      OnShow = function(self, data)
        local eb = self.editBox or self.EditBox or (self.GetEditBox and self:GetEditBox())
        if eb then eb:SetText(data or ""); eb:HighlightText(); eb:SetFocus() end
      end,
      EditBoxOnEscapePressed = function(self) self:GetParent():Hide() end,
      EditBoxOnEnterPressed = function(self) self:GetParent():Hide() end,
    }
    StaticPopup_Show("DUNGEONROUTE_BUG", nil, nil, line)
  end
end

----------------------------------------------------------------------
-- Slash commands
----------------------------------------------------------------------
SLASH_DUNGEONROUTE1 = "/cxp"
SLASH_DUNGEONROUTE2 = "/crawlxp"
SLASH_DUNGEONROUTE3 = "/dr"   -- the old name (Dungeon Route) keeps working
SLASH_DUNGEONROUTE4 = "/dungeonroute"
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
    msg(string.format("passages between zones: %d known, %d learned from your own walking (all characters).",
      #ns.PASSES, #(db.crossings or {})))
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
  elseif cmd == "bug" then
    ns.BugReport()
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
    msg(db.keepBlizzTracker and "showing the game's own quest tracker too." or "hiding the game's quest tracker while CrawlXP is shown.")
  elseif cmd == "lock" then
    db.locked = not db.locked
    Refresh()
    msg(db.locked and "window locked." or "window unlocked. Drag a header bar to move it, the corner to resize it.")
  elseif cmd == "move" then
    db.trackerPos, db.trackerW, db.trackerH, ui.scroll = nil, nil, nil, 0
    PlaceLikeBlizz()
    Refresh()
    msg("window moved back to where the game's quest tracker sits, at its automatic size.")
  elseif cmd == "compact" then
    db.compact = not db.compact
    Refresh()
    msg(db.compact and "showing only the current step." or "showing the quest list and the next steps.")
  elseif cmd == "arrow" then
    db.arrowHidden = not db.arrowHidden
    if db.arrowHidden then arrow:Hide() else lastWaypointKey = nil; Refresh() end
    msg(db.arrowHidden and "arrow hidden." or "arrow shown. Drag it to move it.")
  elseif cmd == "follow" then
    db.noGameFocus = (not db.noGameFocus) or nil
    msg(db.noGameFocus and "the arrow no longer follows a quest you pick in the game's quest log or on its map."
      or "the arrow follows a quest you pick in the game's quest log or on its map.")
  elseif cmd == "tomtom" then
    db.useTomTom = not db.useTomTom
    lastWaypointKey = nil; Refresh()
    msg(db.useTomTom and "also setting TomTom waypoints (if TomTom is installed)." or "not using TomTom.")
  elseif cmd == "settings" or cmd == "options" or cmd == "config" then
    ns.OpenSettings()
  elseif cmd == "status" then
    ns.PutStatus()
  elseif cmd == "copy" then
    ns.CopyStatus()
  elseif cmd == "role" then
    local arg = input:lower():match("^%s*role%s+(%a+)") or ""
    if ROLE_NAMES[arg] then cdb.role = arg elseif arg == "auto" then cdb.role = nil end
    msg("Role in your status: " .. (ns.RoleName(ns.SpecName()) or "none") .. (cdb.role and " (set by you)" or " (from the game)")
      .. ". /cxp role tank, healer, dps or auto.")
    Refresh()
  elseif cmd == "spec" then
    for _, l in ipairs(ns.SpecDebug()) do msg(l) end
  elseif cmd == "pvp" then
    local arg = (input:lower():match("^%s*pvp%s+(%a+)") or "")
    db.pvpRealm = db.pvpRealm or {}
    if arg == "on" or arg == "off" then db.pvpRealm[PVP.RealmKey()] = arg
    elseif arg == "auto" then db.pvpRealm[PVP.RealmKey()] = nil; pcall(PVP.LearnRealmType) end
    local v = db.pvpRealm[PVP.RealmKey()]
    msg(string.format("PvP realm notes on %s: %s.", PVP.RealmKey(),
      v == "on" and "on (set by hand)" or v == "off" and "off (set by hand)" or v == true and "on (seen in game)"
      or v == false and "off (seen in game)" or "not known yet (seen the first time you enter a contested zone)"))
    msg("/cxp pvp on, /cxp pvp off, or /cxp pvp auto to let the game tell.")
    Refresh()
  elseif cmd == "runs" and input:lower():find("clear") then
    db.runs = {}
    msg("dungeon run measurements cleared. Repeat stops go by mob level again until you run them.")
  elseif cmd == "runs" then
    if not db.runs or not next(db.runs) then msg("no dungeon runs measured yet.") return end
    for name, runs in pairs(db.runs) do
      local sum, mins, n, cut = 0, 0, 0, 0
      for _, r in ipairs(runs) do
        local lvlXP = XPAt((r.lvl or 1) + 1) - XPAt(r.lvl or 1)
        if (r.min or 0) >= 10 and (r.xp or 0) >= 0.1 * lvlXP then
          sum = sum + r.xp; mins = mins + r.min; n = n + 1
        else
          cut = cut + 1
        end
      end
      if n > 0 then
        msg(string.format("%s: %d runs, average %d XP in %d min (%d XP/hour)%s", name, n, sum / n,
          mins / n, mins > 0 and sum / mins * 60 or 0, cut > 0 and string.format("; %d cut-short run%s ignored", cut, cut > 1 and "s" or "") or ""))
      else
        msg(string.format("%s: %d cut-short run%s only (ignored). /cxp runs clear removes them.", name, cut, cut > 1 and "s" or ""))
      end
    end
  else
    msg("/cxp settings - the settings page (also in the game's AddOns options, or right-click the minimap button)")
    msg("/cxp bug - a line to copy into a bug report (version, race, class, level, step)")
    msg("/cxp runs - XP you got per dungeon run (/cxp runs clear wipes them)")
    msg("/cxp pvp on|off|auto - PvP realm notes for steps in contested zones")
    msg("/cxp status - put your status (level, spec, class, role, dungeon quests) in a whisper to the leader")
    msg("/cxp role tank|healer|dps|auto - the role your status says")
    msg("/cxp copy (or the Status button) - your status in a box to copy with Ctrl+C")
    msg("/cxp arrow - show or hide the arrow")
    msg("/cxp follow - the arrow follows a quest you pick in the game's quest log or on its map (on or off)")
    msg("/cxp compact - show only the current step, without the list")
    msg("/cxp tracker - also show the game's own quest tracker")
    msg("/cxp lock - lock or unlock the window; /cxp move - put it back at the tracker's spot and size")
    msg("/cxp tomtom - also use TomTom's arrow")
    msg("/cxp - show or hide the window")
    msg("/cxp list - list the steps of the current dungeon")
    msg("/cxp route - open the route list to jump to any part of the route")
    msg("/cxp skipstart - skip the starting-zone questing (about 1-12); dungeon quests are kept")
    msg("/cxp travel - which flight paths the arrow knows, and why it picked its way")
    msg("/cxp back - undo the last jump or step marked done")
    msg("/cxp all - also show dungeons below your level")
    msg("/cxp reset - clear steps you marked done or skipped")
  end
end

----------------------------------------------------------------------
-- dev66 (user): a settings page, "role, the PvP setting ... skip class quests ... skip leveling quests, only
-- dungeon quests". In the game's AddOns options (Settings API, or the old Interface Options), and /dr settings.
-- In a function of its own: the main chunk is at Lua's 200-local limit.
----------------------------------------------------------------------
ns.MakeSettings = function()
  local panel = CreateFrame("Frame", "DungeonRouteSettings", UIParent)
  panel.name = "CrawlXP"
  panel:Hide()
  local S = ns.Skin
  local title = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
  title:SetPoint("TOPLEFT", 16, -16)
  title:SetText("CrawlXP")
  local sub = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  sub:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -6)
  sub:SetText("* = this character only. Everything else is for all your characters.")
  if S then
    -- dev78: our logo and fonts on the page
    local logo = panel:CreateTexture(nil, "ARTWORK")
    logo:SetSize(36, 36)
    logo:SetPoint("TOPLEFT", 14, -12)
    logo:SetTexture(S.PATH .. "Logo")
    title:ClearAllPoints(); title:SetPoint("TOPLEFT", 58, -14)
    sub:ClearAllPoints(); sub:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -4)
    S.Font(title, "big"); S.Color(title, "gold")
    S.Font(sub, "small"); S.Color(sub, "sub")
  end

  local refreshers = {}
  local y = -62
  local function Head(text)
    y = y - 10
    local h = panel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    h:SetPoint("TOPLEFT", 16, y)
    h:SetText(text)
    if S then S.Font(h, "head", 14); S.Color(h, "lilac") end
    y = y - 22
  end
  local function Check(label, tip, get, set)
    local cb = CreateFrame("CheckButton", nil, panel, "UICheckButtonTemplate")
    cb:SetSize(24, 24)
    cb:SetPoint("TOPLEFT", 20, y)
    local t = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    t:SetPoint("LEFT", cb, "RIGHT", 4, 0)
    t:SetText(label)
    local d = panel:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
    d:SetPoint("TOPLEFT", t, "BOTTOMLEFT", 0, -2)
    d:SetWidth(520); d:SetJustifyH("LEFT")
    d:SetText(tip or "")
    if S then S.Font(t, "body", 13); S.Color(t, "text"); S.Font(d, "small"); S.Color(d, "sub") end
    cb:SetScript("OnClick", function(self)
      set(self:GetChecked() and true or false)
      BuildRoute(); lastWaypointKey = nil; Refresh()
    end)
    refreshers[#refreshers + 1] = function() cb:SetChecked(get() and true or false) end
    y = y - (tip and 40 or 28)
  end
  local function Cycle(label, tip, values, get, set)
    local t = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    t:SetPoint("TOPLEFT", 24, y - 4)
    t:SetText(label)
    local b = S and S.Button(panel, nil, 110, 22) or CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    b:SetSize(110, 22)
    b:SetPoint("TOPLEFT", 230, y)
    local d = panel:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
    d:SetPoint("TOPLEFT", 24, y - 20)
    d:SetWidth(520); d:SetJustifyH("LEFT")
    d:SetText(tip or "")
    if S then S.Font(t, "body", 13); S.Color(t, "text"); S.Font(d, "small"); S.Color(d, "sub") end
    local function show()
      local v = get()
      for _, o in ipairs(values) do if o[1] == v then b:SetText(o[2]) end end
    end
    b:SetScript("OnClick", function()
      local v, i = get(), 1
      for n, o in ipairs(values) do if o[1] == v then i = n end end
      set(values[i % #values + 1][1]); show(); Refresh()
    end)
    refreshers[#refreshers + 1] = show
    y = y - (tip and 42 or 30)
  end
  local function Action(label, x, w, onClick)
    local b = S and S.Button(panel, nil, w, 22) or CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    b:SetSize(w, 22)
    b:SetPoint("TOPLEFT", x, y)
    b:SetText(label)
    b:SetScript("OnClick", onClick)
    return b
  end

  Head("Route")
  Check("Skip class quests *", "Class quest stops and class quests in dungeons are left out of your route.",
    function() return cdb.skipClass end, function(v) cdb.skipClass = v or nil end)
  Check("Dungeon quests only *", "No leveling quests: questing parts keep only the lead-up chains for dungeon quests. You level the rest your own way (for example by repeating dungeons).",
    function() return cdb.dungeonsOnly end, function(v) cdb.dungeonsOnly = v or nil end)
  Check("Show dungeons below your level", "Keep dungeons on the route even when you have outleveled them.",
    function() return db.showAll end, function(v) db.showAll = v or nil end)
  Check("Leave out far pick-ups *", "A quest far from the rest that pays less XP than repeat runs would in the same time is left out (the window says which). It depends on the flight paths you know.",
    function() return not cdb.tripOff end, function(v) cdb.tripOff = (not v) or nil; ns.tripSig = nil end)

  Head("Group status")
  Cycle("Role in your status *", "What \"Your status for the group\" says you play. Auto: the role ticked in the group browser, else from your talents.",
    { { nil, "Auto" }, { "tank", "Tank" }, { "healer", "Healer" }, { "dps", "DPS" } },
    function() return cdb.role end, function(v) cdb.role = v end)
  Cycle("PvP realm notes", "A line on steps in contested zones on a PvP realm. Auto: seen the first time you enter a contested zone.",
    { { nil, "Auto" }, { "on", "On" }, { "off", "Off" } },
    function()
      local v = db.pvpRealm and db.pvpRealm[PVP.RealmKey()]
      return (v == "on" or v == "off") and v or nil
    end,
    function(v) db.pvpRealm = db.pvpRealm or {}; db.pvpRealm[PVP.RealmKey()] = v; if not v then pcall(PVP.LearnRealmType) end end)

  Head("Window and arrow")
  -- dev81 (user): background opacity of the window, 30% to 100% (our own slider, no game template)
  do
    local t = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    t:SetPoint("TOPLEFT", 24, y - 4)
    t:SetText("Window background")
    local val = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    val:SetPoint("TOPLEFT", 446, y - 4)
    local sl = CreateFrame("Slider", "DungeonRouteOpacity", panel)
    sl:SetOrientation("HORIZONTAL")
    sl:SetSize(200, 16)
    sl:SetPoint("TOPLEFT", 230, y - 2)
    sl:SetMinMaxValues(0.3, 1)
    if sl.SetValueStep then sl:SetValueStep(0.05) end
    if sl.SetObeyStepOnDrag then sl:SetObeyStepOnDrag(true) end
    sl:EnableMouse(true)
    local track = sl:CreateTexture(nil, "BACKGROUND")
    track:SetPoint("LEFT", 0, 0); track:SetPoint("RIGHT", 0, 0); track:SetHeight(4)
    local lc = S and S.color.line or { 0.3, 0.3, 0.3 }
    track:SetColorTexture(lc[1], lc[2], lc[3], 1)
    local thumb = sl:CreateTexture(nil, "OVERLAY")
    thumb:SetSize(14, 14)
    if not (S and S.Icon(thumb, "done")) then thumb:SetColorTexture(0.5, 0.95, 0.89, 1) end
    sl:SetThumbTexture(thumb)
    if S then S.Font(t, "body", 13); S.Color(t, "text"); S.Font(val, "body", 13); S.Color(val, "turq") end
    local function show(v) val:SetText(string.format("%d%%", math.floor((v or 0.9) * 100 + 0.5))) end
    sl:SetScript("OnValueChanged", function(_, v)
      v = math.floor(v * 20 + 0.5) / 20
      db.bgAlpha = v
      show(v)
      if ns.ApplyBg then ns.ApplyBg() end
    end)
    refreshers[#refreshers + 1] = function() sl:SetValue(db.bgAlpha or 0.9); show(db.bgAlpha or 0.9) end
    y = y - 32
  end
  -- dev81 (user): background colour presets (purple is our own look; black and dark blue for those who want them)
  if S and S.TINTS then
    local t = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    t:SetPoint("TOPLEFT", 24, y - 4)
    t:SetText("Background colour")
    S.Font(t, "body", 13); S.Color(t, "text")
    local btns = {}
    local function mark()
      for _, b in ipairs(btns) do
        local on = (db.bgTint or "purple") == b.tint
        S.SetPanelKind(b.skin, on and "accent" or "button")
        S.Color(b.label, on and "turq" or "gold")
      end
    end
    for i, tint in ipairs(S.TINTS) do
      local b = S.Button(panel, tint.name, 86, 22, "DungeonRouteTint" .. i)
      b.tint = tint.key
      b:SetPoint("TOPLEFT", 230 + (i - 1) * 92, y)
      b:SetScript("OnClick", function()
        db.bgTint = (tint.key ~= "purple") and tint.key or nil
        mark()
        if ns.ApplyBg then ns.ApplyBg() end
      end)
      btns[i] = b
    end
    refreshers[#refreshers + 1] = mark
    y = y - 32
  end
  Check("Only the current step", "Hide the quest list and the next steps.",
    function() return db.compact end, function(v) db.compact = v or nil end)
  Check("Lock the window", nil, function() return db.locked end, function(v) db.locked = v or nil end)
  Check("Also show the game's quest tracker", nil,
    function() return db.keepBlizzTracker end, function(v) db.keepBlizzTracker = v or nil; UpdateBlizzTracker() end)
  Check("Show the arrow", nil, function() return not db.arrowHidden end,
    function(v) db.arrowHidden = (not v) or nil; if not v then arrow:Hide() end end)
  Check("Also set TomTom waypoints", "Only if TomTom is installed.",
    function() return db.useTomTom end, function(v) db.useTomTom = v or nil end)
  Check("Show the minimap button", "Left-click: show or hide the window. Right-click: these settings. Drag it around the minimap.",
    function() return not db.minimapHidden end,
    function(v) db.minimapHidden = (not v) or nil; if ns.UpdateMinimapButton then ns.UpdateMinimapButton() end end)

  -- dev76 (user): report a bug from here (right-click the minimap button), top right so it is easy to find
  local bug = S and S.Button(panel, nil, 130, 24, "DungeonRouteSettingsBug", true)
    or CreateFrame("Button", "DungeonRouteSettingsBug", panel, "UIPanelButtonTemplate")
  bug:SetSize(130, 24)
  bug:SetPoint("TOPRIGHT", -20, -18)
  bug:SetText("Report a bug")
  bug:SetScript("OnClick", function() if ns.OpenBugBox then ns.OpenBugBox() end end)

  y = y - 6
  Action("Skip starting zone *", 20, 160, function() SkipStart() end)
  Action("Window spot and size back", 190, 170, function()
    db.trackerPos, db.trackerW, db.trackerH, ui.scroll = nil, nil, nil, 0
    PlaceLikeBlizz(); Refresh()
  end)
  Action("Clear dungeon run times", 370, 170, function()
    if db.runs then wipe(db.runs) end
    notice("dungeon run times cleared.")
  end)

  panel:SetScript("OnShow", function()
    for _, f in ipairs(refreshers) do f() end
  end)

  -- register in the game's options
  local category
  if Settings and Settings.RegisterCanvasLayoutCategory and Settings.RegisterAddOnCategory then
    local ok, c = pcall(Settings.RegisterCanvasLayoutCategory, panel, "CrawlXP")
    if ok and c then category = c; pcall(Settings.RegisterAddOnCategory, c) end
  elseif InterfaceOptions_AddCategory then
    pcall(InterfaceOptions_AddCategory, panel)
    category = "old"
  end

  -- no options window on this client: show the page on its own, with a close button
  local function Standalone()
    panel:SetParent(UIParent)
    panel:ClearAllPoints()
    panel:SetPoint("CENTER")
    panel:SetSize(600, 712)
    panel:SetFrameStrata("DIALOG")
    if not panel.bg then
      panel.bg = panel:CreateTexture(nil, "BACKGROUND")
      panel.bg:SetAllPoints()
      panel.bg:SetColorTexture(0, 0, 0, 0.85)
      if S then
        panel.bg:SetAlpha(0); S.Window(panel, 0)
        S.CloseButton(panel)
        bug:ClearAllPoints(); bug:SetPoint("TOPRIGHT", -40, -14)
      else
        local close = CreateFrame("Button", nil, panel, "UIPanelCloseButton")
        close:SetPoint("TOPRIGHT", -2, -2)
      end
      panel:EnableMouse(true)
    end
    panel:Show()
  end

  function ns.OpenSettings()
    if InCombatLockdown and InCombatLockdown() then notice("settings open after combat.") return end
    if type(category) == "table" and Settings and Settings.OpenToCategory then
      local id = category.GetID and category:GetID() or category.ID
      if pcall(Settings.OpenToCategory, id) then return end
    elseif category == "old" and InterfaceOptionsFrame_OpenToCategory then
      InterfaceOptionsFrame_OpenToCategory(panel); InterfaceOptionsFrame_OpenToCategory(panel)
      return
    end
    Standalone()
  end
end
ns.MakeSettings()

-- dev67: the copy box for the Status button (in a function: the main chunk is at Lua's 200-local limit)
ns.MakeCopyBox = function()
  local f = CreateFrame("Frame", "DungeonRouteCopyBox", UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
  f:SetSize(460, 78)
  f:SetPoint("CENTER", 0, 160)
  f:SetFrameStrata("DIALOG")
  f:EnableMouse(true)
  f:Hide()
  local S = ns.Skin
  local bg = f:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints()
  bg:SetColorTexture(0, 0, 0, 0.85)
  local t = f:CreateFontString(nil, "ARTWORK", "GameFontNormal")
  t:SetPoint("TOP", 0, -10)
  t:SetText("Press Ctrl+C, then Ctrl+V in any whisper")
  local eb = CreateFrame("EditBox", "DungeonRouteCopyEdit", f, "InputBoxTemplate")
  eb:SetSize(420, 24)
  eb:SetPoint("TOP", 0, -34)
  eb:SetAutoFocus(false)
  if S then
    -- dev78: our panel, fonts, field and close button
    f:SetSize(480, 86)
    bg:SetAlpha(0); S.Window(f, 0)
    S.Font(t, "head"); S.Color(t, "gold"); t:ClearAllPoints(); t:SetPoint("TOP", 0, -14)
    eb:ClearAllPoints(); eb:SetPoint("TOP", 0, -42)
    S.Input(eb)
    S.CloseButton(f, function() f:Hide() end)
  else
    local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", 0, 0)
  end
  local text = ""
  eb:SetScript("OnEscapePressed", function() f:Hide() end)
  eb:SetScript("OnEnterPressed", function() f:Hide() end)
  -- keep the text as it is (typing would change what you copy)
  eb:SetScript("OnTextChanged", function(self, user) if user then self:SetText(text); self:HighlightText() end end)
  eb:SetScript("OnKeyDown", function(_, key)
    if key == "C" and IsControlKeyDown and IsControlKeyDown() then
      C_Timer.After(0.1, function()
        f:Hide()
        notice("Status copied: Ctrl+V in a whisper, then Enter.")
      end)
    end
  end)
  ns.CopyStatus = function()
    local m = ns.StatusText()
    if not m then notice("No dungeon ahead on the route to write a status for.") return end
    text = m
    f:Show()
    eb:SetText(m)
    eb:SetFocus()
    eb:HighlightText()
  end
end
ns.MakeCopyBox()

-- dev76 (user): "Report a bug" from the settings (right-click the minimap button) or /dr bug, so people send
-- more reports. Addons can't open web pages or write the clipboard, so: the player writes what happened, presses
-- "Copy report" (their text + BugLine, selected), Ctrl+C, then pastes it on GitHub or CurseForge. The link sits in
-- its own box to copy as well.
-- dev80 (user): reports go to the CurseForge comments, not GitHub (keeps the GitHub account out of sight)
ns.BUG_URL = "www.curseforge.com/wow/addons/crawlxp/comments"
ns.MakeBugBox = function()
  local MARK = "\n\n-- CrawlXP info --\n"
  local f = CreateFrame("Frame", "DungeonRouteBugBox", UIParent)
  f:SetSize(500, 330)
  f:SetPoint("CENTER", 0, 60)
  f:SetFrameStrata("FULLSCREEN_DIALOG")
  f:EnableMouse(true)
  f:SetMovable(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", function(self) self:StartMoving() end)
  f:SetScript("OnDragStop", function(self) self:StopMovingOrSizing() end)
  f:Hide()
  if UISpecialFrames then table.insert(UISpecialFrames, "DungeonRouteBugBox") end   -- Escape closes it
  local bg = f:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints()
  bg:SetColorTexture(0.04, 0.03, 0.08, 0.95)
  local edge = f:CreateTexture(nil, "BORDER")
  edge:SetPoint("TOPLEFT", 0, 0); edge:SetPoint("TOPRIGHT", 0, 0); edge:SetHeight(2)
  edge:SetColorTexture(0.79, 0.64, 0.29, 1)
  local S = ns.Skin
  if S then
    -- dev78: our panel and close button
    bg:SetAlpha(0); edge:SetAlpha(0)
    S.Window(f, 0)
    S.CloseButton(f, function() f:Hide() end)
  else
    local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", 0, 0)
  end

  local title = f:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
  title:SetPoint("TOPLEFT", 16, -14)
  title:SetText("Report a bug")
  local step1 = f:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
  step1:SetPoint("TOPLEFT", 16, -42)
  step1:SetWidth(468); step1:SetJustifyH("LEFT")
  step1:SetText("1. What went wrong? (what you did, what you expected, what the window said)")

  -- the text box (multi-line, scrolls)
  local boxbg = f:CreateTexture(nil, "ARTWORK")
  boxbg:SetPoint("TOPLEFT", 16, -64); boxbg:SetSize(468, 120)
  boxbg:SetColorTexture(0, 0, 0, 0.6)
  local sf = CreateFrame("ScrollFrame", "DungeonRouteBugScroll", f)
  sf:SetPoint("TOPLEFT", 22, -68); sf:SetSize(456, 112)
  local eb = CreateFrame("EditBox", "DungeonRouteBugEdit", sf)
  eb:SetMultiLine(true)
  eb:SetAutoFocus(false)
  eb:SetFontObject(ChatFontNormal or GameFontHighlight)
  eb:SetWidth(456); eb:SetHeight(112)
  eb:SetMaxLetters(1500)
  sf:SetScrollChild(eb)
  sf:EnableMouse(true)
  sf:SetScript("OnMouseDown", function() eb:SetFocus() end)
  eb:SetScript("OnCursorChanged", function(_, _, cy, _, ch)
    local top, h = sf:GetVerticalScroll() or 0, sf:GetHeight() or 112
    cy = -(cy or 0)
    if cy < top then sf:SetVerticalScroll(cy)
    elseif cy + (ch or 14) > top + h then sf:SetVerticalScroll(cy + (ch or 14) - h) end
  end)
  eb:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)

  local info = f:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
  info:SetPoint("TOPLEFT", 16, -190)
  info:SetWidth(468); info:SetJustifyH("LEFT")
  info:SetText("Your version, race, class, level, route step and map position are added for you.")

  local status = f:CreateFontString(nil, "ARTWORK", "GameFontNormal")
  status:SetPoint("TOPLEFT", 164, -216)
  status:SetWidth(320); status:SetJustifyH("LEFT")
  local copy = S and S.Button(f, nil, 140, 24, "DungeonRouteBugCopy", true)
    or CreateFrame("Button", "DungeonRouteBugCopy", f, "UIPanelButtonTemplate")
  copy:SetSize(140, 24)
  copy:SetPoint("TOPLEFT", 16, -212)
  copy:SetText("Copy report")

  local step3 = f:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
  step3:SetPoint("TOPLEFT", 16, -250)
  step3:SetWidth(468); step3:SetJustifyH("LEFT")
  step3:SetText("3. Open this page in your browser and paste the report (Ctrl+V) in a comment:")
  local link = CreateFrame("EditBox", "DungeonRouteBugLink", f, "InputBoxTemplate")
  link:SetSize(350, 22)
  link:SetPoint("TOPLEFT", 24, -286)
  link:SetAutoFocus(false)
  link:SetText(ns.BUG_URL)
  -- the link box can't be typed in; clicking selects it for Ctrl+C
  link:SetScript("OnTextChanged", function(self, user) if user then self:SetText(ns.BUG_URL); self:HighlightText() end end)
  link:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
  link:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
  link:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
  local lt = f:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
  lt:SetPoint("LEFT", link, "RIGHT", 10, 0)
  lt:SetText("click, Ctrl+C")
  if S then
    S.Font(title, "big"); S.Color(title, "gold")
    S.Font(step1, "body"); S.Color(step1, "text")
    S.Font(step3, "body"); S.Color(step3, "text")
    S.Font(info, "small"); S.Color(info, "sub")
    S.Font(lt, "small"); S.Color(lt, "sub")
    S.Font(status, "head"); S.Color(status, "turq")
    S.Font(eb, "body")
    boxbg:SetAlpha(0)
    local box = CreateFrame("Frame", nil, f)
    box:SetPoint("TOPLEFT", 16, -64); box:SetSize(468, 120)
    box:SetFrameLevel(math.max(0, sf:GetFrameLevel() - 1))
    S.Panel(box, "input", { corner = 8 })
    S.Input(link)
  end

  local ready = false   -- the box holds the finished report, selected
  local function Desc()
    local t = eb:GetText() or ""
    local at = t:find(MARK, 1, true)
    if at then t = t:sub(1, at - 1) end
    return (t:gsub("^%s+", ""):gsub("%s+$", ""))
  end
  function ns.BugReportText(desc)
    local line = ns.BugLine and ns.BugLine() or "?"
    desc = (desc and desc ~= "") and desc or "(no description)"
    return desc .. MARK .. line
  end
  copy:SetScript("OnClick", function()
    local text = ns.BugReportText(Desc())
    eb:SetText(text)
    eb:SetFocus()
    eb:HighlightText()
    ready = true
    status:SetText("2. Now press Ctrl+C")
  end)
  eb:SetScript("OnTextChanged", function(_, user)
    if user and ready then ready = false; status:SetText("") end
  end)
  eb:SetScript("OnKeyDown", function(_, key)
    if ready and key == "C" and IsControlKeyDown and IsControlKeyDown() then
      C_Timer.After(0.1, function()
        status:SetText("Copied. Now step 3.")
        eb:ClearFocus()
        notice("Bug report copied. Paste it in a comment on the CrawlXP CurseForge page.")
      end)
    end
  end)
  link:SetScript("OnKeyDown", function(_, key)
    if key == "C" and IsControlKeyDown and IsControlKeyDown() then
      C_Timer.After(0.1, function() link:ClearFocus(); notice("Link copied.") end)
    end
  end)

  function ns.OpenBugBox()
    if InCombatLockdown and InCombatLockdown() then notice("bug report opens after combat.") return end
    -- the box is on FULLSCREEN_DIALOG, above the game's options window, so that can stay open
    -- (closing it from addon code risks taint)
    f:Raise()
    eb:SetText(Desc())   -- keep what was written, drop an old info block
    ready = false
    status:SetText("")
    f:Show()
    eb:SetFocus()
  end
end
ns.MakeBugBox()

-- dev77: renamed from Dungeon Route. If the old DungeonRoute folder is still installed and turned on (an update
-- that didn't remove it, or a copy put in by hand), turn it off for the next reload and say so once: two copies
-- would fight over the same window and commands.
ns.OldCopyCheck = function()
  local A = C_AddOns or {}
  local info = A.GetAddOnInfo or GetAddOnInfo
  local disable = A.DisableAddOn or DisableAddOn
  local loaded = A.IsAddOnLoaded or IsAddOnLoaded
  if not info then return end
  local ok, name, _, _, loadable, reason = pcall(info, "DungeonRoute")
  if not ok or not name or reason == "MISSING" then return end   -- not installed
  if reason == "DISABLED" and not (loaded and loaded("DungeonRoute")) then return end
  if disable then pcall(disable, "DungeonRoute") end
  C_Timer.After(5, function()
    msg("Dungeon Route is now called CrawlXP. The old DungeonRoute addon is still installed: it is turned off now, "
      .. "type /reload. You can delete the DungeonRoute folder in Interface\\AddOns.")
  end)
end

-- dev68 (user): a minimap button like other addons have. Our own simple one (no library): a round button on the
-- minimap's edge with the game's tracking border; left-click shows or hides the window, right-click opens the
-- settings, drag moves it around the edge (angle saved in db.minimapAngle).
ns.MakeMinimapButton = function()
  if not Minimap then return end
  local b = CreateFrame("Button", "DungeonRouteMinimapButton", Minimap)
  b:SetSize(31, 31)
  b:SetFrameStrata("MEDIUM")
  b:SetFrameLevel(8)
  b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  b:RegisterForDrag("LeftButton")
  b:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
  local bg = b:CreateTexture(nil, "BACKGROUND")
  bg:SetSize(20, 20)
  bg:SetTexture("Interface\\Minimap\\UI-Minimap-Background")
  bg:SetPoint("TOPLEFT", 7, -5)
  local icon = b:CreateTexture(nil, "ARTWORK")
  icon:SetSize(17, 17)
  icon:SetTexture("Interface\\Icons\\INV_Misc_Map_01")
  icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
  icon:SetPoint("TOPLEFT", 7, -6)
  if ns.Skin then
    -- dev78: our logo (round) in the button
    icon:SetTexture(ns.Skin.PATH .. "LogoRound")
    icon:SetTexCoord(0, 1, 0, 1)
    icon:SetSize(20, 20)
    icon:SetPoint("TOPLEFT", 6, -5)
  end
  local border = b:CreateTexture(nil, "OVERLAY")
  border:SetSize(53, 53)
  border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
  border:SetPoint("TOPLEFT")

  local function Place()
    local a = math.rad((db and db.minimapAngle) or 200)
    local r = (Minimap:GetWidth() or 140) / 2 + 10
    b:ClearAllPoints()
    b:SetPoint("CENTER", Minimap, "CENTER", math.cos(a) * r, math.sin(a) * r)
  end
  b:SetScript("OnDragStart", function(self)
    self:SetScript("OnUpdate", function()
      local mx, my = Minimap:GetCenter()
      local px, py = GetCursorPosition()
      local sc = Minimap:GetEffectiveScale()
      if mx and px then
        db.minimapAngle = math.deg(math.atan2(py / sc - my, px / sc - mx))
        Place()
      end
    end)
  end)
  b:SetScript("OnDragStop", function(self) self:SetScript("OnUpdate", nil) end)
  b:SetScript("OnClick", function(_, mouse)
    if mouse == "RightButton" then
      if ns.OpenSettings then ns.OpenSettings() end
    else
      SlashCmdList.DUNGEONROUTE("")
    end
  end)
  b:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_LEFT")
    GameTooltip:SetText("CrawlXP", 1, 0.82, 0)
    GameTooltip:AddLine("Left-click: show or hide the window", 1, 1, 1)
    GameTooltip:AddLine("Right-click: settings and bug report", 1, 1, 1)
    GameTooltip:AddLine("Drag: move around the minimap", 0.7, 0.7, 0.7)
    GameTooltip:Show()
  end)
  b:SetScript("OnLeave", function() GameTooltip:Hide() end)

  ns.UpdateMinimapButton = function()
    if db and db.minimapHidden then b:Hide() else Place(); b:Show() end
  end
  -- db is there once the addon's saved settings are loaded
  local ev = CreateFrame("Frame")
  ev:RegisterEvent("PLAYER_LOGIN")
  ev:SetScript("OnEvent", function() ns.UpdateMinimapButton() end)
  if db then ns.UpdateMinimapButton() end
end
ns.MakeMinimapButton()


-- dev71: learn the places where you walk from one zone into the next. Checked every half second: if your
-- zone changed while you were walking (not flying, not on a boat or zeppelin between two zones with a
-- link, and you moved only a little), the two points are saved as a passage for the arrow.
ns.MakeCrossingLearner = function()
  local f = CreateFrame("Frame")
  ns.crossingFrame = f
  local last, acc = nil, 0
  f:SetScript("OnUpdate", function(_, el)
    acc = acc + el
    if acc < 0.5 then return end
    acc = 0
    if not db or not (C_Map and C_Map.GetBestMapForUnit) then return end
    if (UnitOnTaxi and UnitOnTaxi("player")) or (IsInInstance and IsInInstance()) then last = nil return end
    local m = C_Map.GetBestMapForUnit("player")
    local pos = m and C_Map.GetPlayerMapPosition and C_Map.GetPlayerMapPosition(m, "player")
    if not pos then last = nil return end
    local x, y = pos:GetXY()
    local c, wx, wy = World(m, x, y)
    if not c then last = nil return end
    local z = ns.ZoneOf(m)
    local now = GetTime and GetTime() or 0
    if last and last.z ~= z and last.c == c and now - last.t < 2 then
      local d = math.sqrt((wx - last.wx) ^ 2 + (wy - last.wy) ^ 2)
      if d < 30 and not (ns.linked and ns.linked[last.z .. ":" .. z]) then
        db.crossings = db.crossings or {}
        local near = false
        for _, k in ipairs(db.crossings) do
          if ((k.a == last.z and k.b == z) or (k.a == z and k.b == last.z)) and k.c == c
              and math.sqrt((k.ax - last.wx) ^ 2 + (k.ay - last.wy) ^ 2) < 80 then near = true break end
        end
        if not near then
          table.insert(db.crossings, { c = c, a = last.z, ax = last.wx, ay = last.wy, b = z, bx = wx, by = wy })
          if #db.crossings > 400 then table.remove(db.crossings, 1) end
          if ns.ResetTravel then ns.ResetTravel() end
        end
      end
    end
    last = { z = z, c = c, wx = wx, wy = wy, t = now }
  end)
end
ns.MakeCrossingLearner()

-- dev72 (user): a party check, "as long as it doesn't make the list super long". In a group, at a dungeon stop,
-- your Dungeon Route asks the group's (addon message, never chat) which of that dungeon's quests they are
-- missing; theirs answer for their own class. The window then shows one short Group section: a line per member
-- who is missing quests (at most three names, then "+N"), one line for everyone who has them all, and one for
-- members without Dungeon Route (the game doesn't show other players' quest logs).
ns.MakeParty = function()
  if not (C_ChatInfo and C_ChatInfo.SendAddonMessage and C_ChatInfo.RegisterAddonMessagePrefix) then return end
  local PREFIX = "DungeonRoute"
  pcall(C_ChatInfo.RegisterAddonMessagePrefix, PREFIX)
  local answers, asked = {}, { key = nil, t = -99 }   -- answers[name] = { key, missing = {ids}, done }
  local firstAsked = {}                                -- ["name|dungeon"] = time we first asked them
  local function Short(name) return name and (Ambiguate and Ambiguate(name, "short") or name:gsub("%-.*", "")) end
  local function Members()
    local out = {}
    if not (IsInGroup and IsInGroup()) or (IsInRaid and IsInRaid()) then return out end
    for i = 1, 4 do
      local n = UnitName("party" .. i)
      if n then out[#out + 1] = n end
    end
    return out
  end
  local function CurrentDungeon()
    local here = current and route[current]
    if not here then return nil end
    local key = here.leg.dungeon or (IsDungeonLeg(here.leg) and DungeonKey(here.leg))
    if not key then return nil end
    local ids, seen = {}, {}
    for _, leg in ipairs(legs) do
      if (leg.dungeon or DungeonKey(leg)) == key then
        for _, st in ipairs(leg.steps) do
          if st.k == "run" then
            for _, id in ipairs(st.ids or {}) do if not seen[id] then seen[id] = true; ids[#ids + 1] = id end end
          end
        end
      end
    end
    return key, ids
  end
  local function Ask(force)
    local key, ids = CurrentDungeon()
    if not key or #Members() == 0 then return end
    local now = GetTime and GetTime() or 0
    if not force and asked.key == key and now - asked.t < 5 then return end
    asked.key, asked.t = key, now
    for _, n in ipairs(Members()) do firstAsked[n .. "|" .. key] = firstAsked[n .. "|" .. key] or now end
    local msg = "R|" .. key .. "|" .. table.concat(ids, ",")
    if #msg <= 250 then pcall(C_ChatInfo.SendAddonMessage, PREFIX, msg, "PARTY") end
  end
  ns.PartyAsk = Ask
  local function Answer(sender, key, idlist)
    local miss, any = {}, false
    for id in (idlist or ""):gmatch("%d+") do
      id = tonumber(id)
      if quests[id] and ClassOk(id) and not Optional(id) and not ns.Blocked(id) then
        any = true
        if not Accepted(id) then miss[#miss + 1] = id end
      end
    end
    local msg = "A|" .. key .. "|" .. (any and table.concat(miss, ",") or "none")
    pcall(C_ChatInfo.SendAddonMessage, PREFIX, msg:sub(1, 250), "WHISPER", sender)
  end
  local f = CreateFrame("Frame")
  ns.partyFrame = f
  f:RegisterEvent("CHAT_MSG_ADDON")
  f:RegisterEvent("GROUP_ROSTER_UPDATE")
  f:RegisterEvent("QUEST_ACCEPTED")
  f:RegisterEvent("QUEST_TURNED_IN")
  f:SetScript("OnEvent", function(_, ev, prefix, text, _, sender)
    if ev == "CHAT_MSG_ADDON" then
      if prefix ~= PREFIX or not text or not sender then return end
      if Short(sender) == UnitName("player") then return end
      local kind, key, rest = text:match("^(%a)|([^|]+)|(.*)$")
      if kind == "R" then
        Answer(sender, key, rest)
        -- they may be on another stop: show them what we are at too
        local mine = CurrentDungeon()
        if mine and mine ~= asked.key then Ask(true) end
      elseif kind == "A" then
        local miss = {}
        for id in rest:gmatch("%d+") do miss[#miss + 1] = tonumber(id) end
        answers[Short(sender)] = { key = key, missing = miss, none = rest == "none" }
        if Refresh then Refresh() end
      end
    elseif ev == "GROUP_ROSTER_UPDATE" then
      for n in pairs(answers) do
        local still = false
        for _, m in ipairs(Members()) do if m == n then still = true end end
        if not still then answers[n] = nil end
      end
      C_Timer.After(1, function() Ask(true) end)
    else
      -- your own quest log changed: ask again (others' answers stay until they change)
      C_Timer.After(1, function() Ask(true) end)
    end
  end)

  ns.PartySection = function(r)
    local key = CurrentDungeon()
    local members = Members()
    if not key or #members == 0 then return nil end
    Ask(false)
    -- dev73 (user): one short line per member, "Anna: missing 2"; the quest names in the tooltip
    local entries, haveAll, noAddon = {}, {}, {}
    local now = GetTime and GetTime() or 0
    for _, n in ipairs(members) do
      local a = answers[n]
      if a and a.key == key then
        if #a.missing == 0 then haveAll[#haveAll + 1] = n
        else
          local names = {}
          for _, id in ipairs(a.missing) do names[#names + 1] = QName(id) end
          entries[#entries + 1] = { title = string.format("%s: missing %d", n, #a.missing), lines = {}, small = true,
            tip = n .. " is missing:\n" .. table.concat(names, "\n") }
        end
      elseif now - (firstAsked[n .. "|" .. key] or now) > 4 then
        noAddon[#noAddon + 1] = n
      end
    end
    if #haveAll > 0 then
      entries[#entries + 1] = { title = "|cff00ff00" .. table.concat(haveAll, ", ") .. ": all quests|r", lines = {}, small = true }
    end
    if #noAddon > 0 then
      entries[#entries + 1] = { title = "|cffaaaaaa" .. table.concat(noAddon, ", ") .. ": no CrawlXP|r", lines = {}, small = true,
        tip = "The game doesn't show other players' quest logs, so only members who also run CrawlXP can answer." }
    end
    if #entries == 0 then entries[1] = { title = "|cffaaaaaaAsking your group...|r", lines = {}, small = true } end
    return { key = "party", title = "Group: " .. key, info = string.format("|cffaaaaaa%d|r", #members), entries = entries }
  end
end
ns.MakeParty()
