local ADDON, ns = ...
local match, tonumber, pairs, ipairs, wipe = string.match, tonumber, pairs, ipairs, wipe

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------
local db
local Overrides = ns.Overrides or {}
local GetItemInfo = GetItemInfo or (C_Item and C_Item.GetItemInfo)

local cache    = {}                                   -- itemID -> {level, reason} | false (wiped when quest state changes)
local info     = {}                                   -- itemID -> {quest, starter} | false (static, tooltip scanned once)
local seen     = setmetatable({}, { __mode = "k" })   -- item button -> last icon texture
local overlays = setmetatable({}, { __mode = "k" })   -- item button -> overlay texture
local activeByItem, activeByName, activeQuests = {}, {}, {}
local activeText, activeDone = {}, {}               -- questID -> lowercase quest text / ready-to-turn-in flag
local completed = {}                                  -- only used if the client lacks IsQuestFlaggedCompleted
local mode, pendingItem                               -- capture mode: "add" | "remove"
local toggleBtn
local queued = false
local ignoreUntil = 0
local Invalidate                                     -- defined with the overlay code below
local sourceIndex = {}                                -- Questie: itemID -> {questIDs} (built in small chunks)
local qState = "not started"

local COLORS = {
  red    = { 0.90, 0.10, 0.10 },
  yellow = { 0.95, 0.80, 0.10 },
  green  = { 0.10, 0.80, 0.20 },
}
local TEXT = {
  red    = { "Don't delete",   1.00, 0.30, 0.30 },
  yellow = { "Check first",    1.00, 0.82, 0.00 },
  green  = { "Safe to delete", 0.30, 1.00, 0.30 },
}

local function Print(msg)
  DEFAULT_CHAT_FRAME:AddMessage("|cff33ff99SafetoDelete:|r " .. msg)
end

-- lowercase and fold typographic apostrophes so "Zamah's Note" matches either spelling
local function Norm(str)
  return (str:lower():gsub("\226\128\153", "'"))
end

---------------------------------------------------------------------------
-- API compatibility (picks the right functions once, at load)
---------------------------------------------------------------------------
local useCQL = C_QuestLog and C_QuestLog.GetInfo and C_QuestLog.GetNumQuestLogEntries and true or false

local GetItemLink, GetItemIcon
if C_Container and C_Container.GetContainerItemInfo then
  GetItemLink = C_Container.GetContainerItemLink
  GetItemIcon = function(bag, slot)
    local i = C_Container.GetContainerItemInfo(bag, slot)
    return i and i.iconFileID
  end
else
  GetItemLink = GetContainerItemLink
  GetItemIcon = function(bag, slot) return (GetContainerItemInfo(bag, slot)) end
end

local IsDone
if C_QuestLog and C_QuestLog.IsQuestFlaggedCompleted then
  IsDone = C_QuestLog.IsQuestFlaggedCompleted
elseif IsQuestFlaggedCompleted then
  IsDone = IsQuestFlaggedCompleted
else
  IsDone = function(id) return completed[id] end
end

local DEFAULT_FREQ = LE_QUEST_FREQUENCY_DEFAULT or 0
local function IsRepeat(f) return (f and f ~= 0 and f ~= DEFAULT_FREQ) and true or nil end

local function Paint(tex, r, g, b, a)
  if tex.SetColorTexture then tex:SetColorTexture(r, g, b, a) else tex:SetTexture(r, g, b, a) end
end

local After
do
  local timerFrame
  After = function(sec, fn)
    if C_Timer and C_Timer.After then return C_Timer.After(sec, fn) end
    timerFrame = timerFrame or CreateFrame("Frame")
    local t = 0
    -- one-shot: the OnUpdate removes itself the moment it fires
    timerFrame:SetScript("OnUpdate", function(self, elapsed)
      t = t + elapsed
      if t >= sec then self:SetScript("OnUpdate", nil); fn() end
    end)
  end
end

---------------------------------------------------------------------------
-- Item classification (tooltip scanned once per item, then cached forever)
---------------------------------------------------------------------------
local QUESTITEM = ITEM_BIND_QUEST or "Quest Item"
local STARTS    = ITEM_STARTS_QUEST or "This Item Begins a Quest"
local scanTip

local QUEST_CLASS = (Enum and Enum.ItemClass and Enum.ItemClass.Questitem) or 12

local function ScanItem(itemID)
  local i = info[itemID]
  if i ~= nil then return i end
  local name, _, _, _, _, _, _, _, _, _, _, classID, _, bindType = GetItemInfo(itemID)
  if not name then return nil end   -- item data not ready yet; try again later
  local quest = (classID == QUEST_CLASS) or (bindType == 4) or nil
  local starter
  scanTip = scanTip or CreateFrame("GameTooltip", "SafetoDeleteScanTip", nil, "GameTooltipTemplate")
  scanTip:SetOwner(UIParent, "ANCHOR_NONE")
  scanTip:ClearLines()
  scanTip:SetHyperlink("item:" .. itemID)
  for l = 1, scanTip:NumLines() do
    local fs = _G["SafetoDeleteScanTipTextLeft" .. l]
    local text = fs and fs:GetText()
    if text == QUESTITEM then quest = true
    elseif text == STARTS then starter = true end
  end
  i = (quest or starter) and { quest = quest, starter = starter } or false
  info[itemID] = i
  return i
end

---------------------------------------------------------------------------
-- Questie integration (optional; every call is guarded, so a missing field just means no link)
---------------------------------------------------------------------------
local qdb

local function QDB()
  if qdb then return qdb end
  local loader = _G.QuestieLoader
  if loader and loader.ImportModule then
    local ok, m = pcall(loader.ImportModule, loader, "QuestieDB")
    if ok and type(m) == "table" and m.QueryQuestSingle then qdb = m end
  end
  return qdb
end

local function QuestQuery(q, key)
  local db = QDB()
  if not (db and db.QueryQuestSingle) then return nil end
  local ok, v = pcall(db.QueryQuestSingle, q, key)
  if ok then return v end
end

local function QuestName(q)
  return QuestQuery(q, "name") or activeQuests[q] or ("quest " .. q)
end

local function QuestieIsRepeatable(q)
  local db = QDB()
  if db and db.IsRepeatable then
    local ok, r = pcall(db.IsRepeatable, q)
    return ok and r and true or false
  end
  return false
end

local function AddUnique(list, q)
  for _, v in ipairs(list) do if v == q then return end end
  list[#list + 1] = q
end

-- Which quests list this item as a source item, required item or item objective.
-- Built lazily, a few quests at a time, so there is never a single big hitch.
local function IndexQuest(qid, db)
  local function add(itemID)
    if type(itemID) ~= "number" or itemID <= 0 then return end
    local t = sourceIndex[itemID]
    if not t then t = {}; sourceIndex[itemID] = t end
    if t[#t] ~= qid then t[#t + 1] = qid end
  end
  local ok, src = pcall(db.QueryQuestSingle, qid, "sourceItemId")
  if ok then add(src) end
  local ok2, req = pcall(db.QueryQuestSingle, qid, "requiredSourceItems")
  if ok2 and type(req) == "table" then
    for _, id in ipairs(req) do add(id) end
  end
  local ok3, objs = pcall(db.QueryQuestSingle, qid, "objectives")
  if ok3 and type(objs) == "table" and type(objs[3]) == "table" then
    for _, o in ipairs(objs[3]) do add(type(o) == "table" and o[1] or nil) end
  end
end

local pointers, lastKey, qTries = nil, nil, 0

local function IndexStep()
  local db = QDB()
  if not (db and pointers) then return end
  local n, k = 0, lastKey
  while n < 100 do
    k = next(pointers, k)
    if k == nil then
      qState = "done"
      Invalidate()
      return
    end
    if type(k) == "number" then IndexQuest(k, db) end
    n = n + 1
  end
  lastKey = k
  After(0.05, IndexStep)
end

local function StartQuestieIndex()
  local db = QDB()
  if not db then qState = "Questie database module not found"; return end
  local ptrs = db.QuestPointers or db.questPointers or db.questData
  if type(ptrs) == "table" and next(ptrs) ~= nil then
    pointers, lastKey, qState = ptrs, nil, "building"
    IndexStep()
  elseif qTries < 10 then
    qTries = qTries + 1
    qState = "waiting for Questie to finish loading its database"
    After(6, StartQuestieIndex)
  else
    qState = "no quest table found in Questie's database"
  end
end

local function LayerActive(itemID)
  local out = {}
  local loader = _G.QuestieLoader
  if not (loader and loader.ImportModule) then return out end
  local ok, T = pcall(loader.ImportModule, loader, "QuestieTooltips")
  local entry = ok and type(T) == "table" and type(T.lookupByKey) == "table" and T.lookupByKey["i_" .. itemID]
  if type(entry) == "table" then
    for _, v in pairs(entry) do
      if type(v) == "table" then
        local q = v.questId or v.questID
        if type(q) == "number" then AddUnique(out, q) end
      end
    end
  end
  return out
end

local function LayerStart(itemID)
  local out = {}
  local db = QDB()
  if db and db.QueryItemSingle then
    local ok, q = pcall(db.QueryItemSingle, itemID, "startQuest")
    if ok and type(q) == "number" and q > 0 then out[1] = q end
  end
  return out
end

local function QuestieQuestsFor(itemID)
  if not QDB() then return nil end
  local out = {}
  for _, q in ipairs(LayerActive(itemID)) do AddUnique(out, q) end
  local src = sourceIndex[itemID]
  if src then for _, q in ipairs(src) do AddUnique(out, q) end end
  for _, q in ipairs(LayerStart(itemID)) do AddUnique(out, q) end
  return #out > 0 and out or nil
end

local function EvalQuestie(itemID)
  local qs = QuestieQuestsFor(itemID)
  if not qs then return end
  for _, q in ipairs(qs) do
    if activeQuests[q] then
      return "red", "Questie links this item to '" .. activeQuests[q] .. "', which is in your quest log."
    end
  end
  local pendingName, doneName, repName
  for _, q in ipairs(qs) do
    if QuestieIsRepeatable(q) then repName = repName or QuestName(q)
    elseif IsDone(q) then doneName = doneName or QuestName(q)
    else pendingName = pendingName or QuestName(q) end
  end
  if pendingName then
    return "yellow", "Questie links this item to '" .. pendingName .. "', which you have not completed."
  end
  if repName then
    return "yellow", "Questie links this item to repeatable quest '" .. repName .. "'. You may need it again."
  end
  return "green", "Questie links this item only to completed quests ('" .. doneName .. "'). Nothing in your log needs it."
end

local function QuestieStatus()
  local n = 0
  for _ in pairs(sourceIndex) do n = n + 1 end
  return "Questie: loader=" .. tostring(_G.QuestieLoader ~= nil) .. ", DB=" .. tostring(QDB() ~= nil) ..
    ", index=" .. qState .. " (" .. n .. " items)"
end

local function QuestieReport(itemID)
  Print(QuestieStatus())
  if not itemID then
    Print("usage: /std questie <itemID or shift+clicked item link> to see what Questie links to an item.")
    return
  end
  local function show(label, list)
    if #list == 0 then Print("  " .. label .. ": none"); return end
    local parts = {}
    for _, q in ipairs(list) do parts[#parts + 1] = QuestName(q) .. " (" .. q .. ")" end
    Print("  " .. label .. ": " .. table.concat(parts, "; "))
  end
  Print("item " .. itemID .. ":")
  show("active-quest tooltip entries", LayerActive(itemID))
  show("quests that give or need it", sourceIndex[itemID] or {})
  show("quest it starts", LayerStart(itemID))
  local level, reason = EvalQuestie(itemID)
  Print("  Questie verdict: " .. (level and (level .. " - " .. reason) or "no link"))
end

---------------------------------------------------------------------------
-- Verdict logic
---------------------------------------------------------------------------
local function EvalOverride(ov)
  if ov.level and COLORS[ov.level] then
    return ov.level, ov.reason or "Set manually in your override table."
  end
  local quests = ov.quests
  if type(quests) == "number" then quests = { quests } end
  if quests and #quests > 0 then
    local allDone = true
    for _, q in ipairs(quests) do
      if activeQuests[q] then
        return "red", ov.reason or ("Linked quest '" .. activeQuests[q] .. "' is in your quest log.")
      end
      if not IsDone(q) then allDone = false end
    end
    if allDone then return "green", ov.reason or "All linked quests are completed." end
    return "yellow", ov.reason or "A linked quest is not completed and not in your log."
  end
  return "yellow", ov.reason or "Listed as an edge case with no quests linked yet."
end

local function Compute(itemID)
  local ov = db.overrides[itemID] or Overrides[itemID]
  if ov then return EvalOverride(ov) end

  local i = ScanItem(itemID)
  if i == nil then return nil, nil, true end

  local name = GetItemInfo(itemID)
  local a = activeByItem[itemID] or (name and activeByName[name])
  if a then
    if a.done then
      return "red", "Objective complete for '" .. a.title .. "'. Keep it until you turn the quest in."
    end
    return "red", "Required for '" .. a.title .. "', which is in your quest log."
  end

  if not i then return end   -- ordinary item that no active quest needs: no overlay

  -- Questie's database knows which quests hand out, start or need this item.
  local qLevel, qReason = EvalQuestie(itemID)
  if qLevel == "red" then return qLevel, qReason end

  -- Hand-in and tool items are not listed as objectives, so look for the item's
  -- name in the text of the quests in your log.
  local lname = name and Norm(name)
  if lname and #lname >= 4 then
    for qid, text in pairs(activeText) do
      if text:find(lname, 1, true) then
        local title = activeQuests[qid] or "a quest"
        if activeDone[qid] then
          return "red", "Mentioned in '" .. title .. "', which is ready to turn in. Likely a hand-in or delivery item."
        end
        return "red", "Mentioned in the text of '" .. title .. "', which is in your quest log. Likely needed for it."
      end
    end
  end

  if qLevel then return qLevel, qReason end

  local L = db.learned[itemID]
  if L then
    if L.r then
      return "yellow", "Used by repeatable quest '" .. L.t .. "'. You may need it again."
    end
    if L.q and IsDone(L.q) then
      return "green", "Quest '" .. L.t .. "' is completed and nothing in your log needs this."
    end
    return "yellow", "Was for '" .. L.t .. "', which is not completed (abandoned or no longer in your log)."
  end

  if i.starter then
    return "yellow", "Starts a quest. Check whether you still want that quest."
  end
  return "yellow", "Quest item not tied to any quest in your log. It may belong to a quest you haven't picked up."
end

local function GetVerdict(itemID)
  local v = cache[itemID]
  if v == nil then
    local level, reason, retry = Compute(itemID)
    if retry then return end
    v = level and { level, reason } or false
    cache[itemID] = v
  end
  if v then return v[1], v[2] end
end

---------------------------------------------------------------------------
-- Overlay (one reusable texture per existing item button, never recreated)
---------------------------------------------------------------------------
local lastScan = 0

local function BagSlot(button)
  local slot = button:GetID()
  local bag = button.GetBagID and button:GetBagID()
  if not bag then
    local parent = button:GetParent()
    bag = parent and parent:GetID()
  end
  return bag, slot
end

local function Apply(button, texture)
  seen[button] = texture or false
  local tex = overlays[button]
  if texture and db and db.enabled then
    local bag, slot = BagSlot(button)
    local link = bag and GetItemLink(bag, slot)
    local id = link and tonumber(match(link, "item:(%d+)"))
    -- icon check first: rejects non-bag buttons (stable, merchant, quest rewards...) that share IDs
    local level = id and GetItemIcon(bag, slot) == texture and GetVerdict(id)
    if level then
      if not tex then
        tex = button:CreateTexture(nil, "OVERLAY", nil, 1)
        local name = button:GetName()
        tex:SetAllPoints(button.icon or (name and _G[name .. "IconTexture"]) or button)
        overlays[button] = tex
      end
      if tex.level ~= level or tex.alpha ~= db.alpha then
        local c = COLORS[level]
        Paint(tex, c[1], c[2], c[3], db.alpha)
        tex.level, tex.alpha = level, db.alpha
      end
      tex:Show()
      return
    end
  end
  if tex then tex:Hide() end
end

local function ApplyBag(button)
  local bag, slot = BagSlot(button)
  if bag then Apply(button, GetItemIcon(bag, slot)) end
end

-- Walks the visible bag buttons directly, so it works even if the bag UI
-- never calls the SetItemButtonTexture global.
local function ScanBagButtons()
  local n = 0
  if ContainerFrameUtil_EnumerateContainerFrames then
    for _, frame in ContainerFrameUtil_EnumerateContainerFrames() do
      if frame:IsShown() and frame.EnumerateValidItems then
        for _, b in frame:EnumerateValidItems() do ApplyBag(b); n = n + 1 end
      end
    end
  end
  local cb = ContainerFrameCombinedBags
  if cb and cb:IsShown() and cb.EnumerateValidItems then
    for _, b in cb:EnumerateValidItems() do ApplyBag(b); n = n + 1 end
  end
  for i = 1, NUM_CONTAINER_FRAMES or 13 do
    for j = 1, 40 do
      local b = _G["ContainerFrame" .. i .. "Item" .. j]
      if not b then break end
      if b:IsVisible() then ApplyBag(b); n = n + 1 end
    end
  end
  lastScan = n
end

local scanQueued = false
local function ScheduleBagScan()
  if scanQueued then return end
  scanQueued = true
  After(0.05, function() scanQueued = false; ScanBagButtons() end)
end

local function RefreshAll()
  for button, texture in pairs(seen) do
    if texture and button:IsVisible() then Apply(button, texture)
    elseif overlays[button] then overlays[button]:Hide() end
  end
  ScanBagButtons()
end

function Invalidate()
  wipe(cache)
  RefreshAll()
end

---------------------------------------------------------------------------
-- Quest log scan (event driven, debounced)
---------------------------------------------------------------------------
local function AddObjective(text, done, questID, title, rep)
  local name = text and match(text, "^(.+):%s*%-?%d+%s*/%s*%-?%d+")
  if not name then return end
  local _, link = GetItemInfo(name)
  local id = link and tonumber(match(link, "item:(%d+)"))
  local e = activeByName[name] or (id and activeByItem[id])
  if e then
    if not e.title:find(title, 1, true) then e.title = e.title .. ", " .. title end
    e.done = e.done and done
  else
    e = { title = title, done = done and true or false }
    if id and questID then
      local L = db.learned[id]
      if not L or L.q ~= questID or L.r ~= rep then
        db.learned[id] = { q = questID, t = title, r = rep }
      end
    end
  end
  activeByName[name] = e
  if id then activeByItem[id] = e end
end

local function AddSpecialItem(index, questID, title, done, rep)
  if not GetQuestLogSpecialItemInfo then return end
  local ok, link = pcall(GetQuestLogSpecialItemInfo, index)
  local id = ok and link and tonumber(match(link, "item:(%d+)"))
  if not id then return end
  local e = activeByItem[id]
  if e then
    if not e.title:find(title, 1, true) then e.title = e.title .. ", " .. title end
    e.done = e.done and done
  else
    activeByItem[id] = { title = title, done = done and true or false }
    if questID then
      local L = db.learned[id]
      if not L or L.q ~= questID or L.r ~= rep then
        db.learned[id] = { q = questID, t = title, r = rep }
      end
    end
  end
end

local function AddText(parts, str)
  if type(str) == "string" and str ~= "" then parts[#parts + 1] = str end
end

local function ScanQuestLog()
  wipe(activeByItem); wipe(activeByName); wipe(activeQuests); wipe(activeText); wipe(activeDone)

  if useCQL then
    for i = 1, C_QuestLog.GetNumQuestLogEntries() do
      local q = C_QuestLog.GetInfo(i)
      if q and not q.isHeader and q.questID then
        local qid = q.questID
        activeQuests[qid] = q.title
        local done = C_QuestLog.IsComplete and C_QuestLog.IsComplete(qid) or false
        activeDone[qid] = done
        local rep = IsRepeat(q.frequency)
        local objs = C_QuestLog.GetQuestObjectives(qid)

        local parts = {}
        AddText(parts, q.title)
        if objs then
          for _, o in ipairs(objs) do
            AddText(parts, o.text)
            if o.type == "item" then AddObjective(o.text, o.finished, qid, q.title, rep) end
          end
        end
        if GetQuestLogQuestText then
          local ok, desc, obj = pcall(GetQuestLogQuestText, i)
          if ok then AddText(parts, desc); AddText(parts, obj) end
        end
        activeText[qid] = Norm(table.concat(parts, " "))
        AddSpecialItem(i, qid, q.title, done, rep)
      end
    end
    return
  end

  -- Legacy API: quests under collapsed headers are invisible to the API, so expand,
  -- scan, then put the headers back the way the player had them.
  local collapsed
  for i = 1, GetNumQuestLogEntries() do
    local title, _, _, isHeader, isCollapsed = GetQuestLogTitle(i)
    if isHeader and isCollapsed then collapsed = collapsed or {}; collapsed[title] = true end
  end
  if collapsed then ExpandQuestHeader(0) end

  for i = 1, GetNumQuestLogEntries() do
    local title, _, _, isHeader, _, isComplete, freq, questID = GetQuestLogTitle(i)
    if not isHeader then
      local done = (isComplete == 1 or isComplete == true)
      if questID then activeQuests[questID] = title; activeDone[questID] = done end
      local rep = IsRepeat(freq)
      for j = 1, GetNumQuestLeaderBoards(i) do
        local desc, objType, objDone = GetQuestLogLeaderBoard(j, i)
        if objType == "item" then AddObjective(desc, objDone, questID, title, rep) end
      end
      AddSpecialItem(i, questID, title, done, rep)
    end
  end

  if collapsed then
    for i = GetNumQuestLogEntries(), 1, -1 do
      local title, _, _, isHeader, isCollapsed = GetQuestLogTitle(i)
      if isHeader and not isCollapsed and collapsed[title] then CollapseQuestHeader(i) end
    end
    ignoreUntil = GetTime() + 0.5   -- ignore the QUEST_LOG_UPDATE echoes from our own expand/collapse
  end
end

local function Rescan()
  queued = false
  ScanQuestLog()
  if not useCQL and not IsQuestFlaggedCompleted and QueryQuestsCompleted then QueryQuestsCompleted() end
  Invalidate()
end

---------------------------------------------------------------------------
-- Tooltip rationale
---------------------------------------------------------------------------
local function OnItemTooltip(tip, itemID)
  if not (itemID and db and db.enabled) then return end
  local owner = tip:GetOwner()
  local tex = owner and overlays[owner]
  if not (tex and tex:IsShown()) then return end
  local level, reason = GetVerdict(itemID)
  if level then
    local t = TEXT[level]
    tip:AddLine("SafetoDelete: " .. t[1] .. ". " .. reason, t[2], t[3], t[4], true)
    tip:Show()
  end
end

---------------------------------------------------------------------------
-- Enable / toggle button
---------------------------------------------------------------------------
local toggleBtns = {}

local function UpdateToggle()
  for _, b in ipairs(toggleBtns) do
    local fs = b:GetFontString()
    if db.enabled then fs:SetTextColor(0.3, 1, 0.3) else fs:SetTextColor(0.6, 0.6, 0.6) end
  end
end

local function SetEnabled(on)
  db.enabled = on and true or false
  UpdateToggle()
  RefreshAll()
  Print("overlays " .. (db.enabled and "on." or "off."))
end

-- Button position relative to the bag search box. Adjust these if it overlaps something.
local TOGGLE_X, TOGGLE_Y = -4, 0

local function NewToggle(parent, name)
  local b = CreateFrame("Button", name, parent, "UIPanelButtonTemplate")
  b:SetSize(28, 20)
  b:SetText("SD")
  b:SetFrameLevel(parent:GetFrameLevel() + 5)
  b:SetScript("OnClick", function() SetEnabled(not db.enabled) end)
  b:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:AddLine("SafetoDelete")
    GameTooltip:AddLine("Click to show or hide the quest item safety overlays.", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  b:SetScript("OnLeave", function() GameTooltip:Hide() end)
  toggleBtns[#toggleBtns + 1] = b
  return b
end

-- Preferred: one button just left of the bag search box. The box moves between the
-- combined bag and the separate backpack, and the button follows it.
-- Fallbacks: the bag frame title bar, then a small draggable button on screen.
local function MakeToggle()
  local box = BagItemSearchBox
  if box then
    local b = NewToggle(box, "SafetoDeleteToggle")
    b:SetPoint("RIGHT", box, "LEFT", TOGGLE_X, TOGGLE_Y)
    UpdateToggle()
    return
  end

  local parents = {}
  if ContainerFrameCombinedBags then parents[#parents + 1] = ContainerFrameCombinedBags end
  if ContainerFrame1 then parents[#parents + 1] = ContainerFrame1 end
  if #parents == 0 then parents[1] = UIParent end

  for idx, parent in ipairs(parents) do
    local b = NewToggle(parent, "SafetoDeleteToggle" .. idx)
    if parent == UIParent then
      b:SetPoint("BOTTOMRIGHT", UIParent, "BOTTOMRIGHT", -300, 90)
      b:SetMovable(true)
      b:RegisterForDrag("LeftButton")
      b:SetScript("OnDragStart", b.StartMoving)
      b:SetScript("OnDragStop", b.StopMovingOrSizing)
    else
      b:SetPoint("TOPRIGHT", parent, "TOPRIGHT", -26, -3)
    end
  end
  UpdateToggle()
end

local function HookBagFrames()
  local function hook(fr)
    if fr and fr.HookScript then fr:HookScript("OnShow", ScheduleBagScan) end
  end
  hook(ContainerFrameCombinedBags)
  for i = 1, NUM_CONTAINER_FRAMES or 13 do hook(_G["ContainerFrame" .. i]) end
end

---------------------------------------------------------------------------
-- Shift+click capture for building the override table in game
---------------------------------------------------------------------------
local function CaptureItem(link)
  local id = tonumber(match(link, "item:(%d+)"))
  if not id then return end
  if mode == "remove" then
    if db.overrides[id] then
      db.overrides[id] = nil
      Print("removed your saved override for " .. link .. ".")
    else
      Print("no saved override for " .. link .. " (entries in Overrides.lua are edited in the file).")
    end
  else
    pendingItem = id
    db.overrides[id] = db.overrides[id] or { quests = {} }
    Print(link .. " added. Shift+click a quest in your quest log to link it, or type /std red, /std yellow or /std green [reason].")
  end
  Invalidate()
end

local function CaptureQuest(questID, title)
  if mode ~= "add" or not pendingItem or not questID then return end
  local ov = db.overrides[pendingItem]
  if not ov then return end
  ov.quests = ov.quests or {}
  for _, q in ipairs(ov.quests) do if q == questID then return end end
  ov.quests[#ov.quests + 1] = questID
  Print("linked quest " .. (title or activeQuests[questID] or questID) .. " (" .. questID .. ") to the selected item.")
  Invalidate()
end

local function InstallHooks()
  if SetItemButtonTexture then hooksecurefunc("SetItemButtonTexture", Apply) end

  -- tooltip
  if TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall and Enum and Enum.TooltipDataType then
    TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, function(tip, data)
      OnItemTooltip(tip, data and data.id)
    end)
  else
    GameTooltip:HookScript("OnTooltipSetItem", function(self)
      local _, link = self:GetItem()
      OnItemTooltip(self, link and tonumber(match(link, "item:(%d+)")))
    end)
  end

  -- shift+click an item in a bag
  if ContainerFrameItemButton_OnModifiedClick then
    hooksecurefunc("ContainerFrameItemButton_OnModifiedClick", function(self)
      if not mode or not IsShiftKeyDown() then return end
      local parent = self:GetParent()
      local link = parent and GetItemLink(parent:GetID(), self:GetID())
      if link then
        if StackSplitFrame then StackSplitFrame:Hide() end
        CaptureItem(link)
      end
    end)
  elseif HandleModifiedItemClick then
    hooksecurefunc("HandleModifiedItemClick", function(link)
      if mode and link and IsShiftKeyDown() then CaptureItem(link) end
    end)
  end

  -- shift+click a quest in the quest log (map-style log, then legacy log)
  if QuestMapLogTitleButton_OnClick then
    hooksecurefunc("QuestMapLogTitleButton_OnClick", function(self)
      if mode == "add" and pendingItem and IsShiftKeyDown() then CaptureQuest(self.questID) end
    end)
  end
  if QuestLogTitleButton_OnClick then
    hooksecurefunc("QuestLogTitleButton_OnClick", function(self)
      if not (mode == "add" and pendingItem and IsShiftKeyDown()) then return end
      local offset = (FauxScrollFrame_GetOffset and QuestLogListScrollFrame) and FauxScrollFrame_GetOffset(QuestLogListScrollFrame) or 0
      local title, _, _, isHeader, _, _, _, questID = GetQuestLogTitle(self:GetID() + offset)
      if not isHeader and questID then CaptureQuest(questID, title) end
    end)
  end
end

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------
local function ItemLinkFor(id)
  local _, link = GetItemInfo(id)
  return link or ("item:" .. id)
end

SLASH_SAFETODELETE1 = "/std"
SLASH_SAFETODELETE2 = "/safetodelete"
SlashCmdList["SAFETODELETE"] = function(msg)
  local cmd, rest = match(msg or "", "^(%S*)%s*(.-)$")
  cmd = cmd:lower()

  if cmd == "" or cmd == "toggle" then
    SetEnabled(not db.enabled)

  elseif cmd == "add" or cmd == "remove" then
    if mode == cmd then
      mode, pendingItem = nil, nil
      Print(cmd .. " mode off.")
    else
      mode, pendingItem = cmd, nil
      if cmd == "add" then
        Print("add mode on. Shift+click an item in your bags, then shift+click a quest in the quest log to link it. /std done to finish.")
      else
        Print("remove mode on. Shift+click an item in your bags to remove its saved override. /std done to finish.")
      end
    end

  elseif cmd == "done" then
    mode, pendingItem = nil, nil
    Print("capture mode off.")

  elseif COLORS[cmd] then
    if not (mode == "add" and pendingItem and db.overrides[pendingItem]) then
      Print("use /std add and shift+click an item first.")
    else
      local ov = db.overrides[pendingItem]
      ov.level = cmd
      ov.reason = rest ~= "" and rest or nil
      Print(ItemLinkFor(pendingItem) .. " forced to " .. cmd .. ".")
      Invalidate()
    end

  elseif cmd == "auto" then
    local ov = pendingItem and db.overrides[pendingItem]
    if ov then
      ov.level, ov.reason = nil, nil
      Print(ItemLinkFor(pendingItem) .. " back to quest-based logic.")
      Invalidate()
    else
      Print("use /std add and shift+click an item first.")
    end

  elseif cmd == "alpha" then
    local a = tonumber(rest)
    if a and a >= 0.1 and a <= 1 then
      db.alpha = a
      RefreshAll()
      Print("overlay opacity set to " .. a .. ".")
    else
      Print("usage: /std alpha 0.1 - 1.0 (current " .. db.alpha .. ").")
    end

  elseif cmd == "list" then
    local n = 0
    for id, ov in pairs(db.overrides) do
      n = n + 1
      if n <= 25 then
        Print(ItemLinkFor(id) .. ": " .. (ov.level or "quest-based") .. ", " .. (ov.quests and #ov.quests or 0) .. " quest(s)")
      end
    end
    Print(n .. " saved override(s)." .. (n > 25 and " Showing first 25." or ""))

  elseif cmd == "questie" then
    QuestieReport(tonumber(match(rest, "item:(%d+)") or rest))

  elseif cmd == "debug" then
    local tcount = 0
    for _ in pairs(db.learned) do tcount = tcount + 1 end
    Print("quest API: " .. (useCQL and "C_QuestLog" or "legacy") ..
      " | bag API: " .. ((C_Container and C_Container.GetContainerItemInfo) and "C_Container" or "legacy") ..
      " | completed check: " .. ((C_QuestLog and C_QuestLog.IsQuestFlaggedCompleted) and "C_QuestLog" or (IsQuestFlaggedCompleted and "IsQuestFlaggedCompleted" or "GetQuestsCompleted")))
    Print("hooks: SetItemButtonTexture=" .. tostring(SetItemButtonTexture ~= nil) ..
      ", bagClick=" .. tostring(ContainerFrameItemButton_OnModifiedClick ~= nil) ..
      ", questMapClick=" .. tostring(QuestMapLogTitleButton_OnClick ~= nil) ..
      ", questClick=" .. tostring(QuestLogTitleButton_OnClick ~= nil))
    Print(QuestieStatus())
    local aq, ov = 0, 0
    for _ in pairs(activeQuests) do aq = aq + 1 end
    for _ in pairs(overlays) do ov = ov + 1 end
    Print("learned items: " .. tcount .. " | active quests: " .. aq .. " | bag buttons scanned: " .. lastScan ..
      " | overlays created: " .. ov .. " | SD buttons: " .. #toggleBtns)
    Print("frames: CombinedBags=" .. tostring(ContainerFrameCombinedBags ~= nil) ..
      ", ContainerFrame1=" .. tostring(ContainerFrame1 ~= nil) ..
      ", EnumerateContainerFrames=" .. tostring(ContainerFrameUtil_EnumerateContainerFrames ~= nil))
    local nt = 0
    for _ in pairs(activeText) do nt = nt + 1 end
    Print("quests with searchable text: " .. nt .. " | GetQuestLogQuestText=" .. tostring(GetQuestLogQuestText ~= nil) ..
      ", GetQuestLogSpecialItemInfo=" .. tostring(GetQuestLogSpecialItemInfo ~= nil))

  else
    Print("commands: /std (toggle overlays), add, remove, done, red|yellow|green [reason], auto, alpha <0.1-1>, list, questie <item>, debug")
  end
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local f = CreateFrame("Frame")
f:RegisterEvent("PLAYER_LOGIN")

f:SetScript("OnEvent", function(self, event)
  if event == "PLAYER_LOGIN" then
    SafetoDeleteDB = SafetoDeleteDB or {}
    db = SafetoDeleteDB
    if db.enabled == nil then db.enabled = true end
    db.alpha = db.alpha or 0.45
    db.overrides = db.overrides or {}
    db.learned = db.learned or {}

    InstallHooks()
    MakeToggle()
    HookBagFrames()

    for _, ev in ipairs({ "QUEST_LOG_UPDATE", "QUEST_ACCEPTED", "QUEST_REMOVED", "QUEST_TURNED_IN",
                          "QUEST_QUERY_COMPLETE", "PLAYER_ENTERING_WORLD", "BAG_UPDATE_DELAYED" }) do
      pcall(self.RegisterEvent, self, ev)
    end
    ScheduleBagScan()
    queued = true
    After(1, Rescan)
    if _G.QuestieLoader then
      After(8, StartQuestieIndex)
    else
      qState = "Questie not loaded"
    end

  elseif event == "BAG_UPDATE_DELAYED" then
    ScheduleBagScan()

  elseif event == "QUEST_QUERY_COMPLETE" then
    if GetQuestsCompleted then
      local t = GetQuestsCompleted(completed)
      if type(t) == "table" and t ~= completed then completed = t end
    end
    Invalidate()

  elseif not queued and GetTime() >= ignoreUntil then
    queued = true
    After(0.5, Rescan)
  end
end)
