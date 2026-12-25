--[[
Trade automation: given a player name and an item link, open a trade with
them and place the item in it. Modeled directly on Gargul's own
Classes/TradeWindow.lua / Classes/AwardedLoot.lua, since trading touches
semi-protected client behavior and that's a known-working reference:

- InitiateTrade(name) accepts a plain player name, no unit-token resolution
  needed. There's no CheckInteractDistance anywhere in Gargul either -
  failure (out of range, player not found) is inferred purely from the
  native TRADE_SHOW event not firing within ~1 second (Gargul's own timeout
  constant).
- Once TRADE_SHOW fires, the trade partner's name is read via Util.UnitName("NPC")
  - "NPC" is the real unit token WoW exposes for "the other side of an active
  trade", regardless of them being a player. Goes through the wrapper (not a
  bare UnitName call) since Forever's UnitName returns first/last name as two
  separate values that need combining - see Core/Util.lua.
- A single item is placed with UseContainerItem(bag, slot) while the trade
  window is open (WoW auto-routes a "used" item into the next free trade
  slot). Auto-fill places a whole batch in one frame instead, so each item
  goes to an explicit trade slot (PickupContainerItem + ClickTradeButton);
  several same-frame UseContainerItem calls could all target the same
  "next free" slot before the server confirms the first.
- An item can "bounce" back out of the trade slot right after being added;
  a single ITEM_UNLOCKED-triggered re-attempt within Gargul's own 0.5s
  bounce window covers that. After the bounce window the trade slot is
  checked: a miss gets one more try, then fails, so it's never assumed placed.
- Completing a trade dequeues entries only for items actually seen in the
  player's side of the trade window (see onTradeComplete), never just for
  the ones we tried to place.
- Finalizing the trade (clicking "Trade") is never done here, on purpose -
  Gargul's own code documents that Blizzard blocks the equivalent action
  "for security reasons"; that step is always left to the human.
]]

local FL = ForeverLoot;
local Trade = FL.Trade;
local Util = FL.Util;

local TRADE_OPEN_TIMEOUT = 1;
local BOUNCE_WINDOW = 0.6; -- slightly past Gargul's own 0.5s bounce window
-- Wait after TRADE_SHOW before auto-filling queued items (see
-- autoFillForPartner), so an item a queue Retry places on that same
-- TRADE_SHOW is already locked in its bag slot and can't be picked twice.
local AUTO_FILL_DELAY = 0.3;
local MAX_TRADE_SLOTS = MAX_TRADABLE_ITEMS or 6; -- the 7th slot is "will not be traded"
local ERR_TRADE_COMPLETE = ERR_TRADE_COMPLETE;
local TRADE_CLOSED_REASON = "The trade window closed.";

-- Classic has no native "trade completed" event; like Gargul
-- (Classes/TradeWindow.lua:362-374), the only real signal is the stock
-- UI_INFO_MESSAGE system message matching ERR_TRADE_COMPLETE. TRADE_CLOSED
-- fires on both a completed AND a cancelled trade with no way to tell them
-- apart, so it must never be treated as success on its own.
--
-- placedEntries holds the Trade.Queue entries whose item was placed in the
-- current trade window (by identity), so a completed trade removes exactly
-- those entries - including two copies of the same item to the same player.
--
-- tradedItems is an itemID -> count snapshot of what's actually sitting in
-- the player's side of the trade, refreshed on every TRADE_PLAYER_ITEM_CHANGED
-- / TRADE_ACCEPT_UPDATE. Completion is reconciled against it, so an entry
-- whose placement silently failed (empty slot) is never dequeued.
local activeSession = { partner = nil, placedEntries = {}, tradedItems = {} };

local function tradeSlotItemID(tradeSlot)
    local link = GetTradePlayerItemLink(tradeSlot);
    return link and Util.itemIDFromLink(link) or nil;
end

local function findTradeSlotWithItem(itemID)
    for i = 1, MAX_TRADE_SLOTS do
        if (tradeSlotItemID(i) == itemID) then return i; end
    end
    return nil;
end

local function firstEmptyTradeSlot()
    for i = 1, MAX_TRADE_SLOTS do
        if (not GetTradePlayerItemLink(i)) then return i; end
    end
    return nil;
end

local function snapshotTradedItems()
    if (not (TradeFrame and TradeFrame:IsShown())) then return; end
    local counts = {};
    for i = 1, MAX_TRADE_SLOTS do
        local itemID = tradeSlotItemID(i);
        if (itemID) then counts[itemID] = (counts[itemID] or 0) + 1; end
    end
    activeSession.tradedItems = counts;
end

-- A bound item can only be traded while its loot trade timer is running;
-- unbound items are always fine.
local function isSlotTradeable(bag, slot, info)
    if (not info.isBound) then return true; end
    return FL.SessionItems and FL.SessionItems.IsBagSlotTradeable
        and FL.SessionItems.IsBagSlotTradeable(bag, slot) or false;
end

-- Skips locked slots: an item already sitting in the trade window stays in
-- its bag slot but locked, and "using" it again wouldn't add a second copy.
-- Also skips bound copies whose trade timer has run out (e.g. the leader's
-- own copy) - the server rejects those, leaving the trade slot empty.
-- On failure the second return is a reason string, for a clearer message.
-- `claimed` (optional, keyed "bag:slot") skips slots an in-flight batch fill
-- has already picked but the client may not show as locked yet.
local function findItemInBags(itemID, claimed)
    local sawLocked, sawUntradeable = false, false;
    for bag = 0, FL.Util.LastBagIndex() do
        local numSlots = C_Container.GetContainerNumSlots(bag) or 0;
        for slot = 1, numSlots do
            local info = C_Container.GetContainerItemInfo(bag, slot);
            if (info and info.itemID == itemID) then
                if (info.isLocked or (claimed and claimed[bag .. ":" .. slot])) then
                    sawLocked = true;
                elseif (not isSlotTradeable(bag, slot, info)) then
                    sawUntradeable = true;
                else
                    return bag, slot;
                end
            end
        end
    end

    if (sawLocked) then return nil, "That item is already in the trade window."; end
    if (sawUntradeable) then return nil, "You don't have a tradeable copy of this item."; end
    return nil, "You don't have this item in your bags.";
end


local function isQueued(entry)
    for _, queued in ipairs(Trade.Queue) do
        if (queued == entry) then return true; end
    end

    return false;
end

-- Shared queue of items that couldn't be auto-traded (out of range, trade
-- window didn't open, or we simply didn't have the item at award time).
-- {id, itemLink, itemIcon, itemID, winner, rollOffId, rollSessionId, rollAmount, classification, winnerClass}
--
-- `id` is assigned by QueueAdd if the entry doesn't already have one - a
-- stable per-entry identity, needed once a single rollOffId can have more
-- than one queue entry (multi-copy roll awards - see RollTracker.lua). Not
-- persisted deliberately: it's regenerated fresh each session, which is fine
-- since queue entries are already short-lived by nature.
-- `rollSessionId` is only ever set by roll-off awards (an alias of
-- rollOffId, added so RollTracker's lookups read clearly); LootCouncil.lua's
-- entries simply don't have it, same as they don't have rollAmount.
--
-- Backed directly by FL.DB.tradeQueue (see Trade.Init) - every entry here is
-- plain serializable data (strings/numbers, no frames or closures), so
-- pointing this at the saved-variable table itself means every existing
-- table.insert/table.remove call below already persists it, with no separate
-- save step needed. Defaults to a plain local table here since FL.DB isn't
-- set until ADDON_LOADED, well before Trade.Init reassigns it.
Trade.Queue = {};

local nextEntryId = 0;

-- Called after every add/remove below so the EllesmereUI Bags highlight
-- (BagHighlight.lua) tracks the queue immediately.
local function queueChanged()
    if (FL.BagHighlight and FL.BagHighlight.Refresh) then
        FL.BagHighlight.Refresh();
    end
end

--- True when `playerName` is the local player - an award to yourself needs
--- no trade, so award paths skip queueing it. Loose match, same as
--- AttemptTrade's partner check, since Forever names can show up as either
--- the full or half form.
---@param playerName string
---@return boolean
function Trade.IsSelf(playerName)
    return Util.namesMatch(playerName, Util.UnitName("player"), true);
end

function Trade.QueueAdd(entry)
    if (not entry.id) then
        nextEntryId = nextEntryId + 1;
        entry.id = nextEntryId;
    end

    table.insert(Trade.Queue, entry);
    queueChanged();

    -- Keep an already-open trade queue window in sync immediately - without
    -- this, an item added while the window happened to be open (or was open
    -- from an earlier award) simply wouldn't appear until manually reopened,
    -- which looks indistinguishable from "never got queued at all."
    if (FL.UI.TradeQueueWindow and FL.UI.TradeQueueWindow.Refresh) then
        FL.UI.TradeQueueWindow.Refresh();
    end
end

-- Removal is by object identity, not index: Trade.AttemptTrade is
-- asynchronous (up to ~1.6s), so an index captured when a retry starts can
-- point at the wrong entry by the time its callback fires if the queue
-- changed shape in the meantime (another retry finished first, or a new
-- item got queued).
function Trade.QueueRemoveEntry(entry)
    for i, queued in ipairs(Trade.Queue) do
        if (queued == entry) then
            table.remove(Trade.Queue, i);
            queueChanged();
            return true;
        end
    end

    return false;
end

-- Drops any queued entry from a specific roll-off - used when that roll-off's
-- item is re-awarded to someone else, so a stale "still owes this to the old
-- winner" entry can't linger after the decision changed. Scoped by roll-off
-- id rather than itemLink so a second, separate roll-off for an identical
-- item (it dropped twice) queues its own independent entry instead of wiping
-- out an earlier roll-off's still-pending one just because the item matches.
function Trade.QueueRemoveByRollOff(rollOffId)
    local removed = false;
    for i = #Trade.Queue, 1, -1 do
        if (Trade.Queue[i].rollOffId == rollOffId) then
            table.remove(Trade.Queue, i);
            removed = true;
        end
    end
    if (removed) then queueChanged(); end
end

-- Same idea as QueueRemoveByRollOff, but scoped to one winner within that
-- roll-off - used by a roll-off Reassign (RollTracker.ReassignItem), which
-- must drop only the specific winner(s) being replaced and leave any other
-- still-pending copies of the same roll-off untouched. Returns whether an
-- entry was actually found/removed, so the caller can tell "already traded
-- (auto-removed on completion)" and "manually removed from the Trade Queue
-- window" apart from "still here" - RollTracker distinguishes the first two
-- via its own tradedWinnerNames record (see OnQueueEntryTraded below).
function Trade.QueueRemoveByRollOffAndWinner(rollOffId, winnerName)
    for i = #Trade.Queue, 1, -1 do
        local entry = Trade.Queue[i];
        if (entry.rollOffId == rollOffId and Util.namesMatch(entry.winner, winnerName)) then
            table.remove(Trade.Queue, i);
            queueChanged();
            if (FL.UI.TradeQueueWindow and FL.UI.TradeQueueWindow.Refresh) then
                FL.UI.TradeQueueWindow.Refresh();
            end
            return true;
        end
    end

    return false;
end

-- Per-entry UI state (queued/busy/failed) for the trade queue window's row
-- display. Keyed by object identity on a WEAK table, deliberately not a field
-- on the entry itself - entries here are the literal FL.DB.tradeQueue rows
-- (see Trade.Queue above), so a plain field would get written into the saved
-- variables at next logout. This is purely transient UI state: it resets to
-- "queued" (the default GetEntryState returns for anything unset) on reload,
-- which is fine since nothing durable depends on it.
local entryState = setmetatable({}, { __mode = "k" });

function Trade.GetEntryState(entry)
    return entryState[entry] or "queued";
end

function Trade.SetEntryState(entry, state)
    entryState[entry] = state;
end

-- How many tradeable copies of an item this player is currently holding.
-- Reuses SessionItems' own bag scan (bound items with a tradeable-timer
-- remaining) rather than a plain bag count, since an already-BoP'd item past
-- its trade window couldn't be handed off anyway.
function Trade.CountTradeableInBags(itemID)
    if (not itemID or not FL.SessionItems or not FL.SessionItems.ScanBagsForTradeable) then
        return 0;
    end

    local count = 0;
    for _, link in ipairs(FL.SessionItems.ScanBagsForTradeable()) do
        if (Util.itemIDFromLink(link) == itemID) then
            count = count + 1;
        end
    end

    return count;
end

-- How many queue entries currently claim a copy of this item (traded or not
-- yet attempted - entries are only ever removed once actually traded or
-- manually deleted). Compared against Trade.CountTradeableInBags by the
-- award-another-copy popup to warn when there isn't a free copy left.
function Trade.CountQueuedForItem(itemID)
    local count = 0;
    for _, entry in ipairs(Trade.Queue) do
        if (entry.itemID == itemID) then
            count = count + 1;
        end
    end

    return count;
end

--- Attempt to trade `itemLink` to `playerName`. Always calls onResult(success,
--- reason) exactly once, synchronously or asynchronously.
---@param playerName string
---@param itemLink string
---@param onResult fun(success: boolean, reason: string|nil)
---@param placement { bag: number, slot: number, tradeSlot: number }|nil
---  autoFillForPartner's pre-picked bag slot and trade slot, so a whole batch
---  can be placed in the same frame without two items racing for the same
---  "next free" trade slot (only used while the trade is already open).
function Trade.AttemptTrade(playerName, itemLink, onResult, placement)
    onResult = onResult or function() end;

    local itemID = Util.itemIDFromLink(itemLink);

    -- NOTE: `bag, slot = itemID and findItemInBags(itemID) or nil` would
    -- silently discard `slot` - a multi-return call used as an `and`/`or`
    -- operand gets truncated to its first return value in Lua.
    local bag, slot, missingReason;
    local tradeSlot = placement and placement.tradeSlot;
    if (placement) then
        bag, slot = placement.bag, placement.slot;
    elseif (itemID) then
        local found, second = findItemInBags(itemID);
        if (found) then
            bag, slot = found, second;
        else
            missingReason = second;
        end
    end

    if (not bag) then
        onResult(false, missingReason or "You don't have this item in your bags.");
        return;
    end

    local tradeAlreadyOpen = TradeFrame and TradeFrame:IsShown();
    local currentPartner = tradeAlreadyOpen and Util.UnitName("NPC");

    if (tradeAlreadyOpen and not (currentPartner and Util.namesMatch(currentPartner, playerName, true))) then
        onResult(false, "You're already trading with someone else.");
        return;
    end

    local finished = false;
    local watchFrame = CreateFrame("Frame");
    watchFrame:RegisterEvent("ITEM_UNLOCKED");
    if (not tradeAlreadyOpen) then
        watchFrame:RegisterEvent("TRADE_SHOW");
    end

    local timeoutTimer;

    local function finish(success, reason)
        if (finished) then return; end
        finished = true;
        watchFrame:UnregisterAllEvents();
        onResult(success, reason);
    end

    local function placeItem()
        if (not (TradeFrame and TradeFrame:IsShown())) then return; end

        if (tradeSlot) then
            -- Explicit slot: pick up and drop into that exact trade slot.
            -- Never touch the cursor if the player is already holding
            -- something, and never leave our item stuck on it.
            if (CursorHasItem()) then return; end
            C_Container.PickupContainerItem(bag, slot);
            if (CursorHasItem()) then
                ClickTradeButton(tradeSlot);
                if (CursorHasItem()) then ClearCursor(); end
            end
        else
            C_Container.UseContainerItem(bag, slot);
        end
    end

    -- Whether our item really made it into the trade window. With an explicit
    -- slot, that slot must hold it; otherwise any slot holding it while our
    -- bag slot is locked counts (an unlocked bag slot means it bounced).
    local function isPlaced()
        if (not (TradeFrame and TradeFrame:IsShown())) then return false; end
        if (tradeSlot) then
            return tradeSlotItemID(tradeSlot) == itemID;
        end
        local info = C_Container.GetContainerItemInfo(bag, slot);
        return (info and info.isLocked and findTradeSlotWithItem(itemID)) and true or false;
    end

    -- Shared by both the "trade window already open with this partner" path
    -- and the "just watched TRADE_SHOW fire for this partner" path: place the
    -- item, wait out the bounce window, then check it actually landed. A miss
    -- gets one more try (to the first empty slot if ours got taken); a second
    -- miss is a failure, so the entry never counts as placed. Recording the
    -- placed queue entry in activeSession is AttemptTradeForQueueEntry's job.
    local function placeAndResolve()
        placeItem();

        C_Timer.After(BOUNCE_WINDOW, function()
            if (finished) then return; end
            if (isPlaced()) then finish(true); return; end
            if (not (TradeFrame and TradeFrame:IsShown())) then
                finish(false, TRADE_CLOSED_REASON);
                return;
            end

            if (tradeSlot and GetTradePlayerItemLink(tradeSlot)) then
                tradeSlot = firstEmptyTradeSlot();
                if (not tradeSlot) then
                    finish(false, "No free trade slot left.");
                    return;
                end
            end
            placeItem();

            C_Timer.After(BOUNCE_WINDOW, function()
                if (isPlaced()) then
                    finish(true);
                elseif (not (TradeFrame and TradeFrame:IsShown())) then
                    finish(false, TRADE_CLOSED_REASON);
                else
                    finish(false, "Item didn't go into the trade window.");
                end
            end);
        end);
    end

    -- The event handler is wired up before anything is placed or initiated,
    -- in both branches, so a bounce-back ITEM_UNLOCKED can never fire before
    -- OnEvent is listening for it.
    watchFrame:SetScript("OnEvent", function(_, event, ...)
        if (finished) then return; end

        if (event == "TRADE_SHOW") then
            local partner = Util.UnitName("NPC");
            if (not partner or not Util.namesMatch(partner, playerName, true)) then
                return; -- some other trade window opened, not ours - keep waiting
            end

            if (timeoutTimer) then timeoutTimer:Cancel(); end
            placeAndResolve();
        elseif (event == "ITEM_UNLOCKED") then
            local unlockedBag, unlockedSlot = ...;
            if (unlockedBag == bag and unlockedSlot == slot) then
                placeItem(); -- bounced back out of the trade slot - try once more
            end
        end
    end);

    if (tradeAlreadyOpen) then
        placeAndResolve();
    else
        -- InitiateTrade takes a unit token; the bare name is only a fallback
        -- for someone we can't find in the group, and may well be rejected.
        InitiateTrade(Util.unitTokenForName(playerName) or playerName);

        timeoutTimer = C_Timer.NewTimer(TRADE_OPEN_TIMEOUT, function()
            finish(false, "Trade window did not open.");
        end);
    end
end

--- Same as Trade.AttemptTrade, but for a queued entry specifically: tracks its
--- busy/failed UI state (see entryState above) and notifies the trade queue
--- window at each step, on top of the identical underlying AttemptTrade call.
--- Used by both the window's own retry-click and the automatic attempt made
--- right after an award (RollTracker.lua/LootCouncil.lua), so both paths show
--- the same "Trading..." row state and status message.
---@param entry table one of Trade.Queue's own entries
---@param onResult fun(success: boolean, reason: string|nil)
---@param autoFill boolean|nil true when autoFillForPartner is adding it to an already-open trade
---@param placement table|nil see Trade.AttemptTrade
function Trade.AttemptTradeForQueueEntry(entry, onResult, autoFill, placement)
    onResult = onResult or function() end;

    Trade.SetEntryState(entry, "busy");
    if (FL.UI.TradeQueueWindow and FL.UI.TradeQueueWindow.NotifyAttemptStarted) then
        FL.UI.TradeQueueWindow.NotifyAttemptStarted(entry, autoFill);
    end

    Trade.AttemptTrade(entry.winner, entry.itemLink, function(success, reason)
        if (not success and reason == TRADE_CLOSED_REASON) then
            -- Closed mid-placement: not a real failure, just back to queued.
            -- (If it actually completed, onTradeComplete still dequeues it
            -- from the trade-window snapshot.)
            Trade.SetEntryState(entry, "queued");
            if (FL.UI.TradeQueueWindow and FL.UI.TradeQueueWindow.Refresh) then
                FL.UI.TradeQueueWindow.Refresh();
            end
            onResult(false, reason);
            return;
        elseif (not success) then
            Trade.SetEntryState(entry, "failed");
        elseif (TradeFrame and TradeFrame:IsShown()) then
            -- Placed, not yet traded: stays "busy" until onItemActuallyTraded
            -- (below) removes it, or the trade closes without completing and
            -- the TRADE_CLOSED handler in Trade.Init puts it back to "queued".
            table.insert(activeSession.placedEntries, entry);
        else
            -- The trade closed during the bounce window.
            Trade.SetEntryState(entry, "queued");
        end

        if (FL.UI.TradeQueueWindow and FL.UI.TradeQueueWindow.NotifyAttemptResult) then
            FL.UI.TradeQueueWindow.NotifyAttemptResult(entry, success, reason);
        end

        onResult(success, reason);
    end, placement);
end

-- Fires whenever a queued item is confirmed actually traded away (not just
-- placed). Used to notify the player and refresh the trade queue window.
local function onItemActuallyTraded(entry)
    print(("|cff8865ffForeverLoot|r Confirmed: %s traded to %s."):format(entry.itemLink or "?", entry.winner or "?"));

    -- Roll-off awards want to know an entry was genuinely traded (as opposed
    -- to manually removed from the Trade Queue window), so a later Reassign
    -- can tell the two apart - see RollTracker.OnQueueEntryTraded. Only
    -- entries created by a roll-off award carry rollSessionId.
    if (entry.rollSessionId and FL.RollTracker and FL.RollTracker.OnQueueEntryTraded) then
        pcall(FL.RollTracker.OnQueueEntryTraded, entry);
    end

    if (FL.UI.TradeQueueWindow and FL.UI.TradeQueueWindow.NotifySuccess) then
        FL.UI.TradeQueueWindow.NotifySuccess(entry);
    end
    if (FL.UI.TradeQueueWindow and FL.UI.TradeQueueWindow.Refresh) then
        FL.UI.TradeQueueWindow.Refresh();
    end
end

-- Persistent (not per-attempt) trade-session watcher: the only thing that's
-- allowed to remove an item from Trade.Queue, and only once ERR_TRADE_COMPLETE
-- actually fires for it. Kept separate from Trade.AttemptTrade's own per-call
-- watch frame, which only cares about opening the window and placing an item.
--
-- Reconciled against activeSession.tradedItems (what was really in the
-- trade window), never against placedEntries alone: a placement that
-- silently failed left an empty slot, and that entry must stay queued. Each
-- traded copy dequeues exactly one entry, so two queue entries sharing the
-- same winner+item (multi-copy roll awards) aren't both dropped by one copy.
-- Placed entries are matched first; any copies left over then match other
-- queued entries for this partner, so an item the leader dragged in by hand
-- (e.g. into a slot auto-fill missed) is dequeued too.
local function onTradeComplete()
    local placed = activeSession.placedEntries;
    local remaining = {};
    for itemID, count in pairs(activeSession.tradedItems) do
        remaining[itemID] = count;
    end
    activeSession.placedEntries = {};
    activeSession.tradedItems = {};

    local function entryItemID(entry)
        return entry.itemID or Util.itemIDFromLink(entry.itemLink);
    end

    local function take(entry)
        local itemID = entryItemID(entry);
        if (not itemID or (remaining[itemID] or 0) <= 0) then return; end
        if (Trade.QueueRemoveEntry(entry)) then
            remaining[itemID] = remaining[itemID] - 1;
            onItemActuallyTraded(entry);
        end
    end

    for _, entry in ipairs(placed) do
        take(entry);
    end

    if (activeSession.partner and next(remaining)) then
        -- Copy first: take() removes from Trade.Queue while we walk it.
        local candidates = {};
        for _, entry in ipairs(Trade.Queue) do
            if (Util.namesMatch(entry.winner, activeSession.partner, true)) then
                table.insert(candidates, entry);
            end
        end
        for _, entry in ipairs(candidates) do
            take(entry);
        end
    end
end

-- When the trade closes without completing, entries placed in it go back to
-- "queued" so their rows stop showing "Trading..." and can be retried (or
-- auto-filled again the next time that player opens a trade).
-- activeSession.placedEntries itself is left alone - see the TRADE_CLOSED
-- note in Trade.Init.
-- "removed" rows (pulled out of this trade by hand) also go back to "queued":
-- once the trade is over, plain "Queued" already says it's still pending.
local function onTradeClosed()
    local changed = false;
    for _, entry in ipairs(activeSession.placedEntries) do
        if (Trade.GetEntryState(entry) == "busy") then
            Trade.SetEntryState(entry, "queued");
            changed = true;
        end
    end
    for _, entry in ipairs(Trade.Queue) do
        if (Trade.GetEntryState(entry) == "removed") then
            Trade.SetEntryState(entry, "queued");
            changed = true;
        end
    end
    if (changed and FL.UI.TradeQueueWindow and FL.UI.TradeQueueWindow.Refresh) then
        FL.UI.TradeQueueWindow.Refresh();
    end
end

-- Keeps the queue rows in step with the trade window while it's open, after
-- each TRADE_PLAYER_ITEM_CHANGED snapshot:
-- - A placed entry whose item was taken out of the window drops out of
--   placedEntries and shows "removed" (still owed, still in the queue).
-- - A copy that appears with no placed or in-flight entry behind it (dragged
--   in by hand) claims a "removed"/"queued" entry for this partner, which
--   goes back to "busy" and counts as placed again.
-- Each copy in the window backs at most one entry, so two entries for the
-- same item are told apart by count.
local function reconcileWithTradeWindow()
    local partner = activeSession.partner;
    local remaining = {};
    for itemID, count in pairs(activeSession.tradedItems) do
        remaining[itemID] = count;
    end

    local function entryItemID(entry)
        return entry.itemID or Util.itemIDFromLink(entry.itemLink);
    end

    local window = FL.UI.TradeQueueWindow;
    local changed = false;

    local stillPlaced, isPlacedEntry = {}, {};
    for _, entry in ipairs(activeSession.placedEntries) do
        local itemID = entryItemID(entry);
        if (itemID and (remaining[itemID] or 0) > 0) then
            remaining[itemID] = remaining[itemID] - 1;
            table.insert(stillPlaced, entry);
            isPlacedEntry[entry] = true;
        elseif (isQueued(entry)) then
            Trade.SetEntryState(entry, "removed");
            changed = true;
            if (window and window.NotifyRemovedFromTrade) then
                window.NotifyRemovedFromTrade(entry);
            end
        end
    end
    activeSession.placedEntries = stillPlaced;

    if (partner) then
        -- In-flight attempts (busy, not yet placed) own their copy already.
        for _, entry in ipairs(Trade.Queue) do
            if (not isPlacedEntry[entry] and Trade.GetEntryState(entry) == "busy"
                and Util.namesMatch(entry.winner, partner, true)) then
                local itemID = entryItemID(entry);
                if (itemID and (remaining[itemID] or 0) > 0) then
                    remaining[itemID] = remaining[itemID] - 1;
                end
            end
        end

        -- Hand-added copies: prefer an entry that was just pulled out.
        for _, wanted in ipairs({ "removed", "queued", "failed" }) do
            for _, entry in ipairs(Trade.Queue) do
                local itemID = entryItemID(entry);
                if (itemID and (remaining[itemID] or 0) > 0
                    and Trade.GetEntryState(entry) == wanted
                    and Util.namesMatch(entry.winner, partner, true)) then
                    remaining[itemID] = remaining[itemID] - 1;
                    Trade.SetEntryState(entry, "busy");
                    table.insert(activeSession.placedEntries, entry);
                    changed = true;
                    if (window and window.NotifyAttemptResult) then
                        window.NotifyAttemptResult(entry, true);
                    end
                end
            end
        end
    end

    if (changed and window and window.Refresh) then
        window.Refresh();
    end
end

-- Whenever a trade opens with someone who has items waiting in the queue,
-- place those items for them - whoever opened the trade. The whole batch (up
-- to the free trade slots) goes in the same frame: each entry gets its own
-- bag slot and its own empty trade slot up front, so nothing waits on the
-- previous item's bounce window. Entries already "busy" (a Retry that opened
-- this very trade) are left to their own attempt, and entries with no free
-- copy in bags are skipped quietly rather than flagged as failed.
local function autoFillForPartner(partner)
    if (not partner or not FL.Settings.GetTradeQueueAutoFillEnabled()) then return; end

    local pending = {};
    for _, entry in ipairs(Trade.Queue) do
        if (Util.namesMatch(entry.winner, partner, true)) then
            table.insert(pending, entry);
        end
    end
    if (#pending == 0) then return; end

    C_Timer.After(AUTO_FILL_DELAY, function()
        if (not (TradeFrame and TradeFrame:IsShown())) then return; end
        local current = Util.UnitName("NPC");
        if (not (current and Util.namesMatch(current, partner, true))) then return; end
        -- Don't drop whatever the player is holding into the trade.
        if (CursorHasItem()) then return; end

        local openSlots = {};
        for i = 1, MAX_TRADE_SLOTS do
            if (not GetTradePlayerItemLink(i)) then
                table.insert(openSlots, i);
            end
        end

        -- A Retry that opened this trade places its item with
        -- UseContainerItem ("next free slot"), which may not have shown up
        -- yet. Leave the lowest open slot free for each such in-flight item
        -- so the batch can't drop into it and swap the Retry's item out.
        local nextOpen = 1;
        for _, entry in ipairs(pending) do
            if (Trade.GetEntryState(entry) == "busy") then
                local itemID = entry.itemID or Util.itemIDFromLink(entry.itemLink);
                if (not (itemID and findTradeSlotWithItem(itemID))) then
                    nextOpen = nextOpen + 1;
                end
            end
        end

        local claimed = {};
        for _, entry in ipairs(pending) do
            local tradeSlot = openSlots[nextOpen];
            if (not tradeSlot) then break; end

            if (isQueued(entry) and Trade.GetEntryState(entry) ~= "busy") then
                local bag, slot = findItemInBags(entry.itemID or Util.itemIDFromLink(entry.itemLink), claimed);
                if (bag and slot) then
                    claimed[bag .. ":" .. slot] = true;
                    nextOpen = nextOpen + 1;
                    Trade.AttemptTradeForQueueEntry(entry, nil, true,
                        { bag = bag, slot = slot, tradeSlot = tradeSlot });
                end
            end
        end
    end);
end

function Trade.Init()
    FL.DB.tradeQueue = FL.DB.tradeQueue or {};
    Trade.Queue = FL.DB.tradeQueue;

    -- Queued items persist in the saved variables across a login/reload, so
    -- surface the window immediately instead of leaving already-owed trades
    -- silently sitting in the queue until it's manually opened.
    if (#Trade.Queue > 0 and FL.UI.TradeQueueWindow and FL.UI.TradeQueueWindow.Show) then
        FL.UI.TradeQueueWindow.Show();
    end

    local sessionFrame = CreateFrame("Frame");
    sessionFrame:RegisterEvent("TRADE_SHOW");
    sessionFrame:RegisterEvent("TRADE_CLOSED");
    sessionFrame:RegisterEvent("UI_INFO_MESSAGE");
    sessionFrame:RegisterEvent("TRADE_PLAYER_ITEM_CHANGED");
    sessionFrame:RegisterEvent("TRADE_ACCEPT_UPDATE");

    -- NOTE: TRADE_CLOSED must never reset activeSession. Confirmed directly in
    -- Gargul's own Classes/TradeWindow.lua ("We don't want resetState to
    -- trigger since TRADE_CLOSED is fired before TRADE_COMPLETED"): for a
    -- real successful trade, the native TRADE_CLOSED event fires BEFORE the
    -- UI_INFO_MESSAGE/ERR_TRADE_COMPLETE completion signal, not after.
    -- Resetting activeSession on TRADE_CLOSED would wipe the partner/placed-
    -- items data the completion check below still needs moments later,
    -- silently making every successful trade look uncompleted. Instead,
    -- session state is simply left alone until the next TRADE_SHOW (this
    -- trade retrying, or an unrelated new one) naturally starts a fresh one -
    -- a cancelled trade (no completion message ever arrives) just leaves it
    -- stale until then, which is harmless since nothing else can trigger a
    -- spurious ERR_TRADE_COMPLETE in the meantime. The TRADE_CLOSED handler
    -- only resets the queue rows' UI state (onTradeClosed), which the
    -- completion check doesn't read.
    sessionFrame:SetScript("OnEvent", function(_, event, ...)
        if (event == "TRADE_SHOW") then
            activeSession.partner = Util.UnitName("NPC");
            activeSession.placedEntries = {};
            activeSession.tradedItems = {};
            activeSession.playerAccepted = false;
            autoFillForPartner(activeSession.partner);
        elseif (event == "TRADE_ACCEPT_UPDATE") then
            local playerAccepted = ...;
            activeSession.playerAccepted = playerAccepted == 1 or playerAccepted == true;
            snapshotTradedItems();
        elseif (event == "TRADE_PLAYER_ITEM_CHANGED") then
            -- Once we've accepted, our items can't change without the accept
            -- being reset first (TRADE_ACCEPT_UPDATE re-snapshots then), so
            -- a change seen here is the window emptying as the trade goes
            -- through - keep the snapshot completion needs.
            if (not activeSession.playerAccepted and TradeFrame and TradeFrame:IsShown()) then
                snapshotTradedItems();
                reconcileWithTradeWindow();
            end
        elseif (event == "TRADE_CLOSED") then
            onTradeClosed();
        elseif (event == "UI_INFO_MESSAGE") then
            local _, message = ...;
            if (message == ERR_TRADE_COMPLETE) then
                onTradeComplete();
            end
        end
    end);
end
