local FL = ForeverLoot;
local Util = FL.Util;

-- Every module's chat output goes through this instead of a bare print(), so
-- the "|cff8865ffForeverLoot|r " prefix only lives in one place.
function Util.Print(msg)
    print("|cff8865ffForeverLoot|r " .. msg);
end

-- Turn a Blizzard global format string (e.g. RANDOM_ROLL_RESULT, containing
-- %s/%d or positional %1$s/%2$d tokens) into a Lua match pattern with capture
-- groups, in the same left-to-right order the tokens appear in the string.
--
-- Gargul's own Utils/Strings.lua GL:createPattern builds this via
-- string.gsub(..., "%%d", "%(%%d-%)") - a REPLACEMENT STRING containing "%("
-- and "%)". Lua's gsub only validates a replacement string's %-escapes when
-- the search pattern actually finds a match (confirmed empirically), so that
-- call is a latent "invalid use of '%' in replacement string" runtime error
-- for any format string where it matches - and this function runs at addon
-- load time (RollTracker.lua sets rollPattern = Util.createPattern(...) on
-- load), so a real match there would abort the whole addon's load. We get
-- the same capture-group result by using a replacement FUNCTION instead,
-- which sidesteps %-escaping entirely.
function Util.createPattern(formatString)
    -- Escape Lua pattern magic characters that can appear as literal text
    -- around the format specifiers (e.g. the parens/dash in "(%d-%d)").
    -- '%', '$', and digits are deliberately left alone - they're part of the
    -- format specifiers we handle next, and '$' is only special as the very
    -- last character of a whole pattern (not the case here).
    local escaped = string.gsub(formatString, "[%(%)%.%+%-%*%?%[%]]", "%%%1");

    return (string.gsub(escaped, "%%(%d*)%$?([sd])", function(_, kind)
        if (kind == "s") then
            return "(.-)";
        end
        return "(%d-)";
    end));
end

-- Roll results never include a realm suffix, so group-member matching and
-- display both work off the base (realm-stripped) name.
function Util.stripRealm(name)
    if (not name) then return name; end
    local base = string.match(name, "^([^%-]+)");
    return base or name;
end

-- Trims leading/trailing whitespace. Used by RespondWindow's note popover
-- (CloseNote) - no existing trim helper anywhere in the addon before this.
function Util.Trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""));
end

function Util.iEquals(a, b)
    if (type(a) ~= "string" or type(b) ~= "string") then
        return a == b;
    end
    return string.lower(a) == string.lower(b);
end

-- Counts the keys in a set/table - #t only works for a dense array, never a
-- set with arbitrary keys. t may be nil (e.g. a candidate that hasn't voted).
function Util.tcount(t)
    if (not t) then return 0; end
    local count = 0;
    for _ in pairs(t) do count = count + 1; end
    return count;
end

-- Forever characters have two names separated by a space ("First Last"), and
-- different sources (roll messages, roster, unit names, trade window) report
-- either the full pair or just one half. All name comparisons go through the
-- helpers below rather than plain equality.
local function nameParts(name)
    local parts = {};
    for part in string.gmatch(string.lower(Util.stripRealm(name)), "%S+") do
        table.insert(parts, part);
    end
    return parts;
end

-- True when a and b are the same name, ignoring case and realm. With `loose`,
-- also true when they share one of their space-separated names - but never
-- when both are complete two-part names, since "Aelin Frost" and "Aelin
-- Stormrage" are different players.
function Util.namesMatch(a, b, loose)
    if (type(a) ~= "string" or type(b) ~= "string") then return false; end

    if (string.lower(Util.stripRealm(a)) == string.lower(Util.stripRealm(b))) then
        return true;
    end
    if (not loose) then return false; end

    local partsA, partsB = nameParts(a), nameParts(b);
    if (#partsA > 1 and #partsB > 1) then return false; end

    for _, partA in ipairs(partsA) do
        for _, partB in ipairs(partsB) do
            if (partA == partB) then return true; end
        end
    end

    return false;
end

-- Forever's UnitName(unit) returns the character's first and last name as
-- two separate values (unlike standard UnitName, whose second return is the
-- realm) - every caller in this addon that wants the player's whole name
-- goes through this wrapper instead of calling UnitName directly, which
-- would silently drop the last name whenever the call isn't in tail
-- position (the common case: passed as a non-final argument, or the result
-- of `local x = UnitName(unit)`).
function Util.UnitName(unit)
    local firstName, lastName = UnitName(unit);
    if (not firstName or Util.isSecret(firstName)) then return firstName; end
    if (lastName and lastName ~= "" and not Util.isSecret(lastName)) then
        return firstName .. " " .. lastName;
    end
    return firstName;
end

-- Picks whichever of two same-player name strings has more space-separated
-- name parts (a Forever character's full name is "First Last" - see the
-- comment on nameParts above - but GetRaidRosterInfo's `name` field and the
-- matching unit token's UnitName don't always agree on full-vs-half for the
-- same raid member). Either side may be nil or a secret value.
local function fullerName(a, b)
    if (not a or Util.isSecret(a)) then a = nil; end
    if (not b or Util.isSecret(b)) then b = nil; end
    if (not a) then return b; end
    if (not b) then return a; end
    if (#nameParts(b) > #nameParts(a)) then return b; end
    return a;
end
Util.FullerName = fullerName;

-- Returns a map of base-name -> class token ("WARRIOR", "MAGE", ...) for
-- everyone currently in our group (raid, party, or just ourselves if solo).
-- The class is false when it isn't known yet, so membership can be tested
-- with `~= nil` without a missing class hiding the player.
--
-- A second map, base-name -> boolean (true == connected), is also returned;
-- existing callers that only capture the first return value are unaffected.
function Util.groupMembers()
    local members = {};
    local online = {};
    local function add(name, classFile, isOnline)
        if (name and not Util.isSecret(name)) then
            local key = Util.stripRealm(name);
            members[key] = classFile or false;
            online[key] = isOnline and true or false;
        end
    end

    if (IsInRaid()) then
        for i = 1, GetNumGroupMembers() do
            local name, _, _, _, _, classFile, _, isOnline = GetRaidRosterInfo(i);
            local unit = "raid" .. i;
            if (UnitExists(unit)) then
                name = fullerName(name, Util.UnitName(unit));
            end
            add(name, classFile, isOnline);
        end
    elseif (IsInGroup()) then
        add(Util.UnitName("player"), select(2, UnitClass("player")), true);

        for i = 1, (GetNumGroupMembers() or 1) - 1 do
            local unit = "party" .. i;
            if (UnitExists(unit)) then
                add(Util.UnitName(unit), select(2, UnitClass(unit)), UnitIsConnected(unit));
            end
        end
    else
        add(Util.UnitName("player"), select(2, UnitClass("player")), true);
    end

    return members, online;
end

-- Finds `name` in a groupMembers() map: the full name first, then any
-- roster entry sharing one of its names (used when the roster and the source
-- of `name` disagree on full-vs-half). Returns the roster's own name and the
-- class token (nil while unknown), or nil when nobody matches - or when
-- several people share a name half, since guessing would mis-colour someone.
function Util.findMember(members, name)
    if (type(members) ~= "table" or type(name) ~= "string") then return nil; end

    local exact = Util.stripRealm(name);
    if (members[exact] ~= nil) then
        return exact, members[exact] or nil;
    end

    local found, foundClass, looseMatches = nil, nil, 0;
    for memberName, classFile in pairs(members) do
        if (Util.namesMatch(memberName, exact)) then
            return memberName, classFile or nil;
        elseif (Util.namesMatch(memberName, exact, true)) then
            found, foundClass = memberName, classFile or nil;
            looseMatches = looseMatches + 1;
        end
    end

    if (looseMatches == 1) then return found, foundClass; end

    return nil;
end

-- Class token for a player name, or nil when not in the group / unknown.
function Util.lookupClass(members, name)
    local _, classFile = Util.findMember(members, name);
    return classFile;
end

-- Resolves a player name (realm suffix ignored) to a unit token ("raid5",
-- "party2", "player") for someone in our group, or nil if they aren't in it.
-- Needed because InitiateTrade takes a unit token rather than a bare name.
function Util.unitTokenForName(name)
    if (type(name) ~= "string" or name == "") then return nil; end

    local units = { "player" };
    if (IsInRaid()) then
        for i = 1, GetNumGroupMembers() do table.insert(units, "raid" .. i); end
    elseif (IsInGroup()) then
        for i = 1, (GetNumGroupMembers() or 1) - 1 do table.insert(units, "party" .. i); end
    end

    -- Full-name match beats a shared-half match, so two characters who
    -- share one name never get confused with each other.
    for _, loose in ipairs({ false, true }) do
        for _, unit in ipairs(units) do
            if (UnitExists(unit) and Util.namesMatch(Util.UnitName(unit), name, loose)) then
                return unit;
            end
        end
    end

    return nil;
end

-- Class-colored player name, e.g. "|cffc79c6eThrall|r". Falls back to white
-- if the class token is unknown.
function Util.classColoredName(name, classFile)
    local color = classFile and RAID_CLASS_COLORS and RAID_CLASS_COLORS[classFile];
    if (color and color.colorStr) then
        return ("|c%s%s|r"):format(color.colorStr, name);
    end

    return name;
end

-- Rarity-colored item name, e.g. "|cff0070ddSulfuron Hammer|r", for callers
-- that only have a bare item name/id (no item link, which already carries
-- its own color codes). Falls back to white if quality is unknown.
function Util.qualityColoredItemName(name, quality)
    local color = quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality];
    if (color and color.hex) then
        return ("%s%s|r"):format(color.hex, name);
    end

    return name;
end

-- Lowercase, space-separated class name (as used by softres.it/Gargul, e.g.
-- "death knight") -> WoW class token (e.g. "DEATHKNIGHT"), for
-- RAID_CLASS_COLORS lookups.
local CLASS_NAME_TO_TOKEN = {
    druid = "DRUID", hunter = "HUNTER", mage = "MAGE", paladin = "PALADIN",
    priest = "PRIEST", rogue = "ROGUE", shaman = "SHAMAN", warlock = "WARLOCK",
    warrior = "WARRIOR", ["death knight"] = "DEATHKNIGHT",
    ["demon hunter"] = "DEMONHUNTER", evoker = "EVOKER", monk = "MONK",
};

function Util.classNameToToken(className)
    if (not className) then return nil; end
    return CLASS_NAME_TO_TOKEN[string.lower(className)];
end

-- Joins only the non-empty parts with " · ", collapsing them to one if both
-- sides are the same word. equipLoc's own global (e.g. INVTYPE_NON_EQUIP)
-- resolves to "" rather than nil for non-equippable items - a plain "and"
-- chain treats that "" as truthy and produces a leading " · " with nothing
-- before it, hence the explicit non-empty checks here. Shared by
-- StartSessionWindow and RespondWindow's item type-line rendering.
function Util.JoinTypeParts(primary, subType)
    local parts = {};
    if (primary and primary ~= "") then tinsert(parts, primary); end
    if (subType and subType ~= "" and subType ~= primary) then tinsert(parts, subType); end
    return table.concat(parts, " \194\183 "); -- "Back · Cloth" / "Recipe · Alchemy"
end

-- True when `value` is a secret value (the client hides chat text from
-- addons during chat lockdown - string operations on it throw).
function Util.isSecret(value)
    return issecretvalue(value);
end

-- Item-info wrappers. The bare GetItemInfo/GetItemIcon/GetItemQualityColor
-- globals no longer exist; the C_Item namespace versions have the same return
-- values, so every caller goes through these.
function Util.GetItemInfo(itemInfo)
    return C_Item.GetItemInfo(itemInfo);
end

-- Item quality (Enum.ItemQuality) for an item link/id/name, or nil while the
-- item isn't cached yet.
function Util.GetItemQuality(itemInfo)
    return (select(3, C_Item.GetItemInfo(itemInfo)));
end

function Util.GetItemIcon(itemID)
    return C_Item.GetItemIconByID(itemID);
end

function Util.GetItemQualityColor(quality)
    -- quality is nil while the item link's info hasn't been cached by the
    -- client yet (GetItemQuality falls through to nil); C_Item.GetItemQualityColor
    -- throws a hard Lua error on a nil/invalid quality instead of returning nil,
    -- so callers need this to be able to safely fall back to a default border color.
    if (type(quality) ~= "number") then return nil; end
    return C_Item.GetItemQualityColor(quality);
end

-- True when the item's tooltip shows any red line for this character: an
-- armor/weapon type they can't use, a class restriction, an unmet level or
-- skill requirement. Same signal the client uses to tint an item red. The
-- item must already be cached (an uncached link renders an empty tooltip,
-- which reads as usable) - callers wait on ContinueOnItemLoad first.
local usabilityTooltip;
local USABILITY_TOOLTIP_NAME = "ForeverLootUsabilityScanTooltip";

local function isRedLine(fontString)
    if (not fontString or not fontString:IsShown()) then return false; end
    local text = fontString:GetText();
    if (not text or text == "") then return false; end
    local r, g, b = fontString:GetTextColor();
    return r > 0.99 and g < 0.2 and b < 0.2;
end

function Util.IsItemUnusableByPlayer(itemLink)
    if (not Util.isValidItemLink(itemLink)) then return false; end
    if (not usabilityTooltip) then
        usabilityTooltip = CreateFrame("GameTooltip", USABILITY_TOOLTIP_NAME, nil, "GameTooltipTemplate");
    end
    usabilityTooltip:SetOwner(UIParent, "ANCHOR_NONE");
    usabilityTooltip:ClearLines();
    usabilityTooltip:SetHyperlink(itemLink);

    local unusable = false;
    for i = 2, usabilityTooltip:NumLines() do -- line 1 is the item name
        if (isRedLine(_G[USABILITY_TOOLTIP_NAME .. "TextLeft" .. i])
            or isRedLine(_G[USABILITY_TOOLTIP_NAME .. "TextRight" .. i])) then
            unusable = true;
            break;
        end
    end
    usabilityTooltip:Hide();
    return unusable;
end

function Util.itemIDFromLink(itemLink)
    if (type(itemLink) ~= "string") then return nil; end
    local id = string.match(itemLink, "item:(%d+)");
    return id and tonumber(id) or nil;
end

function Util.isValidItemLink(itemLink)
    return type(itemLink) == "string" and string.match(itemLink, "item:%d+") ~= nil;
end

-- IsMouseOver on a region only tests the cursor against that region's own
-- rect - it has no idea the region sits inside a ScrollFrame, so a pooled
-- row icon scrolled up past the top (or down past the bottom) of the visible
-- list still reports "mouse over" if the cursor happens to be wherever that
-- icon would have been on screen, even well outside the scroll frame (or the
-- window entirely). Blizzard's ScrollFrame only clips rendering, not mouse
-- hit-testing. Used by every scrollable icon list's tooltip poll (TradeQueue,
-- LootCouncilAddItems, LootCouncilResponse) instead of a bare
-- icon:IsMouseOver() - also requiring the cursor to be within the
-- scrollFrame's own (unscrolled, always-visible-viewport) bounds confines the
-- tooltip to icons actually on screen.
function Util.IsMouseOverVisible(region, scrollFrame)
    return region:IsMouseOver() and scrollFrame:IsMouseOver();
end

-- Shared shift/ctrl-click behavior for every item-icon button in the addon
-- (RollWindow, GroupLootFrame, TradeQueueWindow, SoftResImportWindow): shift-click inserts the
-- item's chat link into the open chat edit box, ctrl-click opens the
-- Dressing Room preview. Returns true if the click was one of those two, so
-- a caller with its own plain-click behavior (e.g. TradeQueueWindow's
-- row-click retry) knows to skip it instead of also firing.
function Util.HandleItemLinkClick(itemLink)
    if (not itemLink) then return false; end

    if (IsModifiedClick("CHATLINK")) then
        ChatFrameUtil.InsertLink(itemLink);
        return true;
    elseif (IsModifiedClick("DRESSUP")) then
        DressUpItemLink(itemLink);
        return true;
    end

    return false;
end

-- Chat channel to announce something to the current group, or nil when we
-- aren't in one at all. SendChatMessage(..., "PARTY") while solo throws
-- ERR_NOT_IN_GROUP, so every group announcement must check this first rather
-- than assuming "not in a raid" means "in a party" (`raidChannel` lets a
-- caller ask for "RAID_WARNING" instead of the default "RAID").
function Util.GroupChatChannel(raidChannel)
    if (IsInRaid()) then
        return raidChannel or "RAID";
    elseif (IsInGroup()) then
        return "PARTY";
    end

    return nil;
end

local chatQueue = {};

local function resolveAndSend(entry)
    local msg, chatType, languageID, target = entry.msgOrFn, entry.chatType, entry.languageID, entry.target;
    if (type(entry.msgOrFn) == "function") then
        msg, chatType, languageID, target = entry.msgOrFn();
    end
    if (msg) then
        local ok = pcall(SendChatMessage, msg, chatType, languageID, target);
        if (not ok and entry.onFail) then entry.onFail(); end
    end
end

-- SendChatMessage only becomes a protected function - and therefore throws
-- ADDON_ACTION_BLOCKED no matter how it's pcall'd - during an active boss
-- encounter, or anywhere inside a Mythic Keystone dungeon run, while in
-- combat. Ordinary open-world/trash combat is unaffected.
function Util.IsChatMessageRestricted()
    if (not InCombatLockdown()) then return false; end
    return IsEncounterInProgress() or (C_ChallengeMode and C_ChallengeMode.IsChallengeModeActive());
end

-- Sends a chat message now, or - if SendChatMessage is currently restricted
-- (see Util.IsChatMessageRestricted) - queues it to send once it isn't.
-- `msgOrFn` can be a plain string, or a function() return msg, chatType,
-- languageID, target end resolved at actual send time (immediately, or at
-- flush time), so time-sensitive text can reflect current state and return
-- nil to skip sending if it's no longer relevant. `onFail` (optional) is
-- called if the underlying SendChatMessage pcall fails for an unrelated
-- reason (e.g. no raid warning permission) - only fires on an immediate
-- send, since a queued failure has no one left listening.
function Util.SendChatMessageSafe(msgOrFn, chatType, languageID, target, onFail)
    local entry = { msgOrFn = msgOrFn, chatType = chatType, languageID = languageID, target = target, onFail = onFail };
    if (Util.IsChatMessageRestricted()) then
        table.insert(chatQueue, entry);
    else
        resolveAndSend(entry);
    end
end

function Util.FlushChatMessageQueue()
    if (#chatQueue == 0 or Util.IsChatMessageRestricted()) then return; end
    local queued = chatQueue;
    chatQueue = {};
    for _, entry in ipairs(queued) do
        resolveAndSend(entry);
    end
end

-- PLAYER_REGEN_ENABLED covers leaving combat entirely (including the end of
-- a Mythic+ trash pull); ENCOUNTER_END covers a boss dying/wiping while
-- still in combat with adds, where IsEncounterInProgress() alone would clear
-- but InCombatLockdown() wouldn't yet. Either way, FlushChatMessageQueue
-- re-checks the restriction itself and no-ops if it's still active.
local chatQueueFrame = CreateFrame("Frame");
chatQueueFrame:RegisterEvent("PLAYER_REGEN_ENABLED");
chatQueueFrame:RegisterEvent("ENCOUNTER_END");
chatQueueFrame:SetScript("OnEvent", Util.FlushChatMessageQueue);

-- Resolve a logical channel ("GROUP" or an explicit distribution) into a
-- concrete AceComm distribution + recipient. Shared by every comm layer in
-- the addon so each doesn't need its own "not grouped -> whisper myself"
-- fallback.
function Util.GroupDistribution(channel, recipient)
    if (channel ~= "GROUP") then
        return channel, recipient;
    end

    if (IsInRaid()) then
        return "RAID", recipient;
    elseif (IsInGroup()) then
        return "PARTY", recipient;
    end

    return "WHISPER", Util.UnitName("player");
end

function Util.playerFqn()
    local realm = GetRealmName();
    realm = realm and string.gsub(realm, "%s+", "") or "";
    return Util.UnitName("player") .. "-" .. realm;
end

-- Wraps PlaySound in a pcall so a bad/unavailable sound kit ID never breaks
-- the caller (mirrors Gargul's GL:playSound in Utils/Misc.lua).
function Util.playSound(soundKitID, channel)
    pcall(PlaySound, soundKitID, channel or "SFX");
end

-- Same pcall-wrapped safety, for a bundled Media\Sounds\*.ogg file instead of
-- a built-in SOUNDKIT id.
function Util.playSoundFile(filePath, channel)
    pcall(PlaySoundFile, filePath, channel or "SFX");
end

-- Plays a saved LibSharedMedia "sound" key - RollTracker.lua's roll-off
-- start, keyed by whatever the user picked in the General settings page's
-- Sounds section dropdowns (UI/SettingsWindow/Pages/General.lua). `key` ==
-- Constants.SOUND_RAID_WARNING_KEY and SOUND_BNET_TOAST_KEY are sentinels
-- (see those constants' own comments) for Blizzard's built-in sound kits
-- rather than real LSM-registered files; anything else is resolved through
-- LSM:Fetch and played as a file, so any sound key registered by any
-- installed addon works here.
local LSM = LibStub("LibSharedMedia-3.0");
local SENTINEL_SOUND_KITS = {
    [FL.Constants.SOUND_RAID_WARNING_KEY] = SOUNDKIT.RAID_WARNING,
    [FL.Constants.SOUND_BNET_TOAST_KEY] = FL.Constants.SOUND_BNET_TOAST_KIT,
};
function Util.playConfiguredSound(key, channel)
    local soundKit = SENTINEL_SOUND_KITS[key];
    if (soundKit) then
        Util.playSound(soundKit, channel);
        return;
    end

    local path = LSM:Fetch("sound", key);
    if (path) then Util.playSoundFile(path, channel); end
end

-- Levenshtein edit distance between two strings (case-sensitive - callers
-- normalize case first, same convention as GL:levenshtein).
function Util.levenshtein(str1, str2)
    local len1, len2 = #str1, #str2;
    if (len1 == 0) then return len2; end
    if (len2 == 0) then return len1; end
    if (str1 == str2) then return 0; end

    local matrix = {};
    for i = 0, len1 do matrix[i] = { [0] = i }; end
    for j = 0, len2 do matrix[0][j] = j; end

    for i = 1, len1 do
        for j = 1, len2 do
            local cost = (str1:byte(i) == str2:byte(j)) and 0 or 1;
            matrix[i][j] = math.min(matrix[i - 1][j] + 1, matrix[i][j - 1] + 1, matrix[i - 1][j - 1] + cost);
        end
    end

    return matrix[len1][len2];
end

-- Response colors (Core/Responses.lua) are stored as plain 6-hex-digit
-- strings (no '#'), while every render call site needs the 0-1 float RGB
-- triple SetVertexColor/SetTextColor/etc. expect - these two are the only
-- hex<->float conversion in the addon (everywhere else already stores/reads
-- plain {r,g,b} tables).
function Util.HexToRGB(hex)
    hex = hex or "ffffff";
    local r = tonumber(hex:sub(1, 2), 16) or 255;
    local g = tonumber(hex:sub(3, 4), 16) or 255;
    local b = tonumber(hex:sub(5, 6), 16) or 255;
    return r / 255, g / 255, b / 255;
end

function Util.RGBToHex(r, g, b)
    return string.format("%02x%02x%02x",
        math.floor(math.min(1, math.max(0, r)) * 255 + 0.5),
        math.floor(math.min(1, math.max(0, g)) * 255 + 0.5),
        math.floor(math.min(1, math.max(0, b)) * 255 + 0.5));
end

-- Highest bag index of the player's own carried bags: the backpack (0), the
-- four bag slots (1-4) and, on clients that have one (WoW Forever), the
-- reagent bag slot (Enum.BagIndex.ReagentBag, 5). Bank and keyring are
-- excluded. Every "scan my bags" loop goes `for bag = 0, Util.LastBagIndex()`.
function Util.LastBagIndex()
    local reagentBag = Enum and Enum.BagIndex and Enum.BagIndex.ReagentBag;
    if (reagentBag) then return reagentBag; end

    return (NUM_BAG_SLOTS or 4) + (NUM_REAGENTBAG_SLOTS or 0);
end
