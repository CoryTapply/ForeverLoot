--[[
Sharing for Loot Responses profiles (Core/Responses.lua) - two ways:

1. Export/import strings. Responses.Share.Export(profileName) returns a
   printable string ("!FLR1!" + LibSerialize -> LibDeflate -> EncodeForPrint)
   the leader can copy anywhere; Responses.Share.Decode(text) turns a pasted
   string back into a validated { name, list } the settings page imports
   as a new profile.

2. Chat links, the same way WeakAuras shares auras. "Link in Chat" puts a
   PLAIN TEXT tag - "[ForeverLoot Responses: Name]" - into the chat box. The
   server never sees a custom hyperlink (it strips those from outgoing chat
   anyway); instead every ForeverLoot client's chat filter below rewrites
   that tag, on display, into a clickable "addon" link carrying the sender's
   name. Clicking it whispers the sender's client over the FLootResp addon
   prefix, which replies with the profile; the receiver then gets the same
   import popup a pasted string opens. Players without the addon just see
   the plain tag. The sender has to be online for a click to work.

Everything coming in (pasted string or addon reply) goes through
Share.Sanitize, so a malformed or hostile payload can never put a list
into FL.DB.responses that breaks Core/Responses.lua's own rules (1-8 text
responses, unique labels, one Pass and it's last, at most one Transmog/PvP).
]]

local FL = ForeverLoot;
local Util = FL.Util;
local Responses = FL.Responses;

local Share = {};
Responses.Share = Share;

local LibSerialize = LibStub("LibSerialize");
local LibDeflate = LibStub("LibDeflate");
local AceComm = LibStub("AceComm-3.0");

local EXPORT_HEADER = "!FLR1!";
local PAYLOAD_VERSION = 1;
local COMM_PREFIX = "FLootResp";
local REQUEST_TIMEOUT = 8;
local MAX_IMPORT_ENTRIES = 16;

-- The chat tag. Kept readable for players without the addon. The name part
-- can't contain the characters that would end the tag or break the link's
-- ":"-separated fields - see Share.LinkSafeName.
local TAG_TEXT = "ForeverLoot Responses";
local TAG_PATTERN = "%[" .. TAG_TEXT .. ": ([^%]%[|:]+)%]";
local LINK_COMMAND = "responses";

-- Transmog/PvP/Pass labels can't be renamed, so an import always uses ours.
local FIXED_LABELS, FIXED_COLORS = {}, {};
for _, entry in ipairs(Responses.DEFAULT_LIST) do
    if (entry.kind ~= "text") then
        FIXED_LABELS[entry.kind] = entry.label;
        FIXED_COLORS[entry.kind] = entry.color;
    end
end

--------------------------------------------------------------------------
-- Encoding
--------------------------------------------------------------------------

--- `name` with the characters a chat tag/link can't carry removed. Profile
--- names created since this file existed can't contain them at all (see
--- Responses.ValidateProfileName); this covers older ones.
function Share.LinkSafeName(name)
    return Util.Trim((name or ""):gsub("[%[%]|:]", ""));
end

local function buildPayload(name, list)
    local entries = {};
    for i, entry in ipairs(list) do
        entries[i] = { kind = entry.kind, label = entry.label, color = entry.color, enabled = entry.enabled };
    end
    return { v = PAYLOAD_VERSION, name = name, list = entries };
end

local function encodeTable(tbl)
    return LibDeflate:CompressDeflate(LibSerialize:Serialize(tbl));
end

local function decodeTable(compressed)
    if (not compressed) then return nil; end
    local serialized = LibDeflate:DecompressDeflate(compressed);
    if (not serialized) then return nil; end
    local ok, tbl = LibSerialize:Deserialize(serialized);
    if (not ok or type(tbl) ~= "table") then return nil; end
    return tbl;
end

local function profileList(name)
    local profile = FL.DB.responses.profiles[name];
    return profile and profile.list;
end

--- Export string for a profile (the active one when `name` is nil).
function Share.Export(name)
    name = name or Responses.GetActiveProfile();
    local list = profileList(name);
    if (not list) then return nil; end
    return EXPORT_HEADER .. LibDeflate:EncodeForPrint(encodeTable(buildPayload(name, list)));
end

--------------------------------------------------------------------------
-- Validation
--------------------------------------------------------------------------

--- Turns an untrusted payload into a list Core/Responses.lua can store as-is,
--- with fresh ids. Returns sanitized { name, list } or nil, errorMessage.
function Share.Sanitize(payload)
    if (type(payload) ~= "table" or type(payload.list) ~= "table") then
        return nil, "That isn't a ForeverLoot responses string.";
    end
    if (type(payload.v) ~= "number" or payload.v > PAYLOAD_VERSION) then
        return nil, "That string is from a newer ForeverLoot. Update the addon to import it.";
    end
    if (#payload.list < 1 or #payload.list > MAX_IMPORT_ENTRIES) then
        return nil, "That string doesn't hold a valid set of responses.";
    end

    local list, seenFixed, textCount = {}, {}, 0;
    local passColor;
    for _, raw in ipairs(payload.list) do
        if (type(raw) ~= "table") then return nil, "That string doesn't hold a valid set of responses."; end

        local color = type(raw.color) == "string" and raw.color:lower() or nil;
        if (not color or not color:match("^%x%x%x%x%x%x$")) then color = Responses.PALETTE_PRESETS[1]; end

        local kind = raw.kind;
        if (kind == "text") then
            local ok, err, label = Responses.ValidateLabel(list, type(raw.label) == "string" and raw.label or "");
            if (not ok) then return nil, err; end
            textCount = textCount + 1;
            -- Needs an id right away: ValidateLabel skips the entry whose id
            -- matches its (nil) excludeId, which would be every id-less one.
            table.insert(list, { id = #list + 1, kind = "text", label = label, color = color });
        elseif (kind == "mog" or kind == "pvp") then
            if (not seenFixed[kind]) then
                seenFixed[kind] = true;
                table.insert(list, { kind = kind, label = FIXED_LABELS[kind], color = color, enabled = raw.enabled ~= false });
            end
        elseif (kind == "pass") then
            -- Always re-added last, below, whatever position it came in at.
            passColor = passColor or color;
        end
        -- Unknown kinds (from some future version) are dropped.
    end

    if (textCount < Responses.MIN_TEXT_RESPONSES) then
        return nil, "That string has no custom responses.";
    end
    if (textCount > Responses.MAX_TEXT_RESPONSES) then
        return nil, ("That string has more than %d custom responses."):format(Responses.MAX_TEXT_RESPONSES);
    end

    -- A missing Transmog/PvP comes in hidden, so the import shows exactly
    -- the buttons the sender's raiders would have seen.
    for _, kind in ipairs({ "pvp", "mog" }) do
        if (not seenFixed[kind]) then
            table.insert(list, { kind = kind, label = FIXED_LABELS[kind], color = FIXED_COLORS[kind], enabled = false });
        end
    end
    table.insert(list, { kind = "pass", label = FIXED_LABELS.pass, color = passColor or FIXED_COLORS.pass });

    for i, entry in ipairs(list) do entry.id = i; end

    local name = Share.LinkSafeName(type(payload.name) == "string" and payload.name or "");
    if (name == "") then name = "Imported"; end
    name = name:sub(1, Responses.MAX_PROFILE_NAME_LENGTH);

    return { name = name, list = list };
end

--- Decodes a pasted export string. Returns { name, list } or nil, errorMessage.
function Share.Decode(text)
    text = (text or ""):gsub("%s", "");
    if (text == "") then return nil, nil; end
    if (text:sub(1, #EXPORT_HEADER) ~= EXPORT_HEADER) then
        return nil, "That isn't a ForeverLoot responses string.";
    end
    local payload = decodeTable(LibDeflate:DecodeForPrint(text:sub(#EXPORT_HEADER + 1)));
    if (not payload) then
        return nil, "That string is damaged. Copy it again, all of it.";
    end
    return Share.Sanitize(payload);
end

--- Re-encodes an already-sanitized { name, list } - used to hand a chat
--- link's reply to the same paste-box import popup a string goes through.
function Share.EncodeSanitized(data)
    return EXPORT_HEADER .. LibDeflate:EncodeForPrint(encodeTable(buildPayload(data.name, data.list)));
end

--------------------------------------------------------------------------
-- Chat links
--------------------------------------------------------------------------

local function chatFrameUtil(name, legacy)
    if (ChatFrameUtil and ChatFrameUtil[name]) then return ChatFrameUtil[name]; end
    return _G[legacy];
end

--- Puts the chat tag for a profile (the active one when nil) into the chat
--- box - appended to whatever's already being typed, or in a freshly opened
--- box otherwise.
function Share.LinkInChat(name)
    name = Share.LinkSafeName(name or Responses.GetActiveProfile());
    if (name == "") then return false; end
    local tag = ("[%s: %s]"):format(TAG_TEXT, name);

    local getActive = chatFrameUtil("GetActiveWindow", "ChatEdit_GetActiveWindow");
    local editBox = getActive and getActive();
    if (editBox) then
        editBox:Insert(tag);
        return true;
    end
    local openChat = chatFrameUtil("OpenChat", "ChatFrame_OpenChat");
    if (openChat) then
        openChat(tag);
        return true;
    end
    return false;
end

local function normalizeName(name)
    if (type(name) ~= "string") then return nil; end
    return (Ambiguate(name, "none") or name):lower();
end

local function isSelf(name)
    return normalizeName(name) == normalizeName(Util.UnitName("player"));
end

local function formatLink(sender, name)
    local text = ("[%s: %s]"):format(TAG_TEXT, name);
    local link = LinkUtil.FormatLink(LinkTypes.AddOn, text, FL.name, LINK_COMMAND, sender, name);
    -- Same purple as the "ForeverLoot" prefix on the addon's chat messages.
    return "|cff8865ff" .. link .. "|r";
end

local function chatFilter(_frame, event, msg, author, ...)
    if (type(msg) ~= "string" or Util.isSecret(msg) or Util.isSecret(author)) then return false; end
    if (not msg:find("[" .. TAG_TEXT .. ": ", 1, true)) then return false; end

    -- Your own whisper echoes as WHISPER_INFORM with the RECIPIENT as author.
    local sender = (event == "CHAT_MSG_WHISPER_INFORM") and Util.UnitName("player") or author;
    if (type(sender) ~= "string" or sender == "") then return false; end

    local newMsg = msg:gsub(TAG_PATTERN, function(name) return formatLink(sender, name); end);
    return false, newMsg, author, ...;
end

local CHAT_EVENTS = {
    "CHAT_MSG_SAY", "CHAT_MSG_YELL", "CHAT_MSG_GUILD", "CHAT_MSG_OFFICER",
    "CHAT_MSG_PARTY", "CHAT_MSG_PARTY_LEADER", "CHAT_MSG_RAID", "CHAT_MSG_RAID_LEADER",
    "CHAT_MSG_RAID_WARNING", "CHAT_MSG_INSTANCE_CHAT", "CHAT_MSG_INSTANCE_CHAT_LEADER",
    "CHAT_MSG_WHISPER", "CHAT_MSG_WHISPER_INFORM", "CHAT_MSG_CHANNEL",
};

local addFilter = chatFrameUtil("AddMessageEventFilter", "ChatFrame_AddMessageEventFilter");
if (addFilter) then
    for _, event in ipairs(CHAT_EVENTS) do addFilter(event, chatFilter); end
end

--------------------------------------------------------------------------
-- Request/reply over the FLootResp addon prefix
--------------------------------------------------------------------------

local pending = {}; -- [normalized sender] = { name = ..., timer = ... }

local function send(message, target)
    AceComm:SendCommMessage(COMM_PREFIX, LibDeflate:EncodeForWoWAddonChannel(encodeTable(message)), "WHISPER", target);
end

local function findProfileByLinkName(linkName)
    for _, name in ipairs(Responses.GetProfileNames()) do
        if (Util.iEquals(Share.LinkSafeName(name), linkName)) then return name; end
    end
    return nil;
end

--- Opens the settings window on Loot Responses with the import popup filled
--- in. `source` is who it came from, shown in the popup's title.
local function openImport(exportString, source)
    FL.UI.SettingsWindow.Show();
    FL.UI.SettingsRegistry.SelectPage("lootresponses");
    if (Share.OnImportRequested) then Share.OnImportRequested(exportString, source); end
end

local function requestFrom(sender, name)
    if (isSelf(sender)) then
        -- Your own link: nothing to fetch, just open the page it came from.
        if (findProfileByLinkName(name)) then
            FL.UI.SettingsWindow.Show();
            FL.UI.SettingsRegistry.SelectPage("lootresponses");
        else
            Util.Print(("You don't have a responses profile named \"%s\" any more."):format(name));
        end
        return;
    end

    local key = normalizeName(sender);
    if (pending[key]) then pending[key].timer:Cancel(); end
    pending[key] = {
        name = name,
        timer = C_Timer.NewTimer(REQUEST_TIMEOUT, function()
            pending[key] = nil;
            Util.Print(("%s didn't answer. They need to be online with ForeverLoot loaded to share \"%s\"."):format(sender, name));
        end),
    };
    Util.Print(("Asking %s for \"%s\"..."):format(sender, name));
    send({ t = "req", n = name }, sender);
end

local function onMessage(prefix, encoded, distribution, sender)
    if (prefix ~= COMM_PREFIX or distribution ~= "WHISPER") then return; end
    local message = decodeTable(LibDeflate:DecodeForWoWAddonChannel(encoded or ""));
    if (not message or type(message.n) ~= "string") then return; end

    if (message.t == "req") then
        local name = findProfileByLinkName(message.n);
        if (name) then
            send({ t = "data", n = message.n, p = buildPayload(name, profileList(name)) }, sender);
        else
            send({ t = "none", n = message.n }, sender);
        end
        return;
    end

    -- Replies: only accepted for a request we actually made to this player.
    local key = normalizeName(sender);
    local request = pending[key];
    if (not request or not Util.iEquals(request.name, message.n)) then return; end
    request.timer:Cancel();
    pending[key] = nil;

    if (message.t == "none") then
        Util.Print(("%s no longer has a responses profile named \"%s\"."):format(sender, message.n));
    elseif (message.t == "data") then
        local data, err = Share.Sanitize(message.p);
        if (not data) then
            Util.Print(("Couldn't import \"%s\" from %s: %s"):format(message.n, sender, err));
            return;
        end
        openImport(Share.EncodeSanitized(data), Ambiguate(sender, "none"));
    end
end

AceComm:RegisterComm(COMM_PREFIX, onMessage);

EventRegistry:RegisterCallback("SetItemRef", function(_owner, link)
    local linkType, addonName, command, sender, name = strsplit(":", link);
    if (linkType ~= LinkTypes.AddOn or addonName ~= FL.name or command ~= LINK_COMMAND) then return; end
    if (not sender or not name or name == "") then return; end
    requestFrom(sender, name);
end, Share);
