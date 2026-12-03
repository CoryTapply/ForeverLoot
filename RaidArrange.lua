--[[
Raid group re-arranging: turns a wanted raid layout (8 groups x 5 ordered
slots of player keys - GUIDs, see LootCouncilRoster) into SwapRaidSubgroup/SetRaidSubgroup calls and sends
them at a pace the server accepts. Logic only - the drag-and-drop grid lives
in UI/SettingsWindow/Pages/LootCouncil.lua.

Position model (the same one LootCouncilRoster.BuildGroups and MRT use): a
player's slot is their index among their subgroup's members in
GetRaidRosterInfo order, and the leader is always first in their group.
  - SwapRaidSubgroup(a, b) (a and b in DIFFERENT groups): they trade places,
    each taking the other's exact slot.
  - SetRaidSubgroup(a, g): a joins the END of group g, and whoever was after
    a in the old group moves up one slot.
Same-group swaps are never used - their server behavior isn't reliable.

Compared with MRT's RaidGroups.lua, which fires every call of a pass in one
frame (including 3-swap "bridge" chains whose later calls depend on the
earlier ones) and then waits on a 0.5s debounced GROUP_ROSTER_UPDATE:
  - The plan is computed up front, by simulation, at the lowest call count
    we can find: mutual swaps fix two players per call, swap partners are
    chosen so players land in their target SLOT (swaps keep slots), moves
    into groups with room arrive in target-slot order, and in-group order is
    fixed by "park and return" through a free slot (2 calls per player) when
    the raid has room, falling back to cross-group bridges (3 calls per pair)
    only when it's full.
  - Calls go out in small rounds of INDEPENDENT calls only (no shared
    players, no two moves touching the same group), so the client's
    not-yet-updated roster view never makes a later call in the round wrong.
    Dependent calls wait for the server to confirm the earlier ones.
  - Rounds are paced by a learned call rate: halved (and capped just under
    the rate that failed) when the server drops calls, raised slowly after
    clean rounds.
  - After each round, the real roster is compared with the simulation's
    expected state. Calls the server dropped are resent on their own (the
    rest of the plan is still valid, since a round's calls are
    independent); anything else unexpected - a raider joining or leaving,
    or the order not matching the position model - re-plans from the real
    roster, switching from park-and-return to bridges if parking was the
    culprit. Rounds that make no progress stop the run instead of looping.
]]

local FL = ForeverLoot;
local RaidArrange = FL.RaidArrange;

local MAX_GROUPS, GROUP_SIZE = 8, 5;
local MAX_PLAN_OPS = 400;

-- Pacing is a learned call rate (calls per second): halved (and capped just
-- under the rate that failed) whenever the server drops calls, raised slowly
-- after clean rounds. A round is at most ROUND_SIZE_MAX independent calls.
local RATE_START, RATE_MIN, RATE_MAX, RATE_STEP = 4, 1, 10, 0.5;
local ROUND_SIZE_MAX = 6;
local SETTLE_SECONDS = 0.15;       -- quiet time after the last roster event before checking
local ROUND_TIMEOUT_SECONDS = 1.2; -- give up waiting for a round's calls after this
local MAX_STALLS = 4;              -- rounds in a row where nothing landed
local MAX_CALLS_FACTOR = 3;        -- stop if calls sent pass this many times the first plan (+ slack)

local function log(level, fmt, ...)
    if (FL.Sync and FL.Sync.Debug and FL.Sync.Debug.Log) then
        FL.Sync.Debug.Log("GROUPS", level, fmt, ...);
    end
end

--------------------------------------------------------------------------
-- Layout helpers (pure - no WoW API, so tools can test the planner)
--------------------------------------------------------------------------

local function copyLayout(layout)
    local c = {};
    for g = 1, MAX_GROUPS do
        c[g] = {};
        for i, name in ipairs(layout[g] or {}) do c[g][i] = name; end
    end
    return c;
end
RaidArrange.CopyLayout = copyLayout;

--- name -> { g = group, i = slot }
local function locate(layout)
    local pos = {};
    for g = 1, MAX_GROUPS do
        for i, name in ipairs(layout[g] or {}) do pos[name] = { g = g, i = i }; end
    end
    return pos;
end
RaidArrange.Locate = locate;

local function indexOf(list, value)
    for i, v in ipairs(list) do
        if (v == value) then return i; end
    end
end

--- Moves the leader to slot 1 of whichever group they're in (raid1 always
--- lists first). Edits `layout` in place.
local function normalizeLeader(layout, leader)
    if (not leader) then return layout; end
    for g = 1, MAX_GROUPS do
        local i = indexOf(layout[g], leader);
        if (i and i > 1) then
            table.remove(layout[g], i);
            table.insert(layout[g], 1, leader);
        end
    end
    return layout;
end
RaidArrange.NormalizeLeader = normalizeLeader;

--- `leader` if the live raid really lists them first in their group (the
--- position model's assumption), else nil - then nobody is pinned and the
--- leader is planned like anyone else.
function RaidArrange.PinnedLeader(live, leader)
    if (not leader) then return nil; end
    for g = 1, MAX_GROUPS do
        if ((live[g] or {})[1] == leader) then return leader; end
    end
    return nil;
end

function RaidArrange.LayoutsEqual(a, b)
    for g = 1, MAX_GROUPS do
        local ga, gb = a[g] or {}, b[g] or {};
        if (#ga ~= #gb) then return false; end
        for i = 1, #ga do
            if (ga[i] ~= gb[i]) then return false; end
        end
    end
    return true;
end

--- Same players in each group, ignoring order.
local function sameMembership(a, b)
    local pa, pb = locate(a), locate(b);
    for name, p in pairs(pa) do
        if (not pb[name] or pb[name].g ~= p.g) then return false; end
    end
    for name in pairs(pb) do
        if (not pa[name]) then return false; end
    end
    return true;
end

--- Fits a wanted layout to who is actually in the raid now: drops players
--- who left, and puts players who aren't in it yet into their real group if
--- it has room, otherwise the first group that does. Returns a new layout.
function RaidArrange.Reconcile(wanted, live, leader)
    local livePos = locate(live);
    local result = {};
    local placed = {};
    for g = 1, MAX_GROUPS do
        result[g] = {};
        for _, name in ipairs(wanted[g] or {}) do
            if (livePos[name] and not placed[name] and #result[g] < GROUP_SIZE) then
                table.insert(result[g], name);
                placed[name] = true;
            end
        end
    end
    for g = 1, MAX_GROUPS do
        for _, name in ipairs(live[g] or {}) do
            if (not placed[name]) then
                local dest = (#result[g] < GROUP_SIZE) and g or nil;
                if (not dest) then
                    for g2 = 1, MAX_GROUPS do
                        if (#result[g2] < GROUP_SIZE) then dest = g2; break; end
                    end
                end
                if (dest) then
                    table.insert(result[dest], name);
                    placed[name] = true;
                end
            end
        end
    end
    return normalizeLeader(result, leader);
end

--- Applies one op to a simulated layout, in place.
local function applyOp(layout, op, leader)
    local pos = locate(layout);
    if (op.op == "swap") then
        local pa, pb = pos[op.a], pos[op.b];
        if (not pa or not pb) then return false; end
        layout[pa.g][pa.i], layout[pb.g][pb.i] = op.b, op.a;
    else
        local pa = pos[op.a];
        if (not pa or #layout[op.g] >= GROUP_SIZE) then return false; end
        table.remove(layout[pa.g], pa.i);
        table.insert(layout[op.g], op.a);
    end
    normalizeLeader(layout, leader);
    return true;
end
RaidArrange.ApplyOp = applyOp;

--------------------------------------------------------------------------
-- Planner
--------------------------------------------------------------------------

--- Ordered list of calls that turns `current` into `target`, by
--- simulation. Each op is { op = "swap", a = name, b = name } or
--- { op = "set", a = name, g = group }; ops of one bridge or park sequence
--- share `chain` (for logging only - the executor works out independence
--- itself).
---@param opts table|nil { noPark = true } to fix in-group order with bridges only
---@return table ops, table simulatedFinal, boolean reachedTarget
function RaidArrange.Plan(current, target, leader, opts)
    opts = opts or {};
    local sim = normalizeLeader(copyLayout(current), leader);
    target = RaidArrange.Reconcile(target, sim, leader);
    local tpos = locate(target);
    local ops = {};
    local chainId = 0;

    local function emit(op)
        if (#ops >= MAX_PLAN_OPS) then return false; end
        if (not applyOp(sim, op, leader)) then return false; end
        table.insert(ops, op);
        return true;
    end

    ------------------------------------------------------------------
    -- Phase 1: everyone into the right group.
    ------------------------------------------------------------------
    while (#ops < MAX_PLAN_OPS) do
        local misplaced = {};
        for g = 1, MAX_GROUPS do
            for i, name in ipairs(sim[g]) do
                local t = tpos[name];
                if (t and t.g ~= g) then
                    table.insert(misplaced, { name = name, g = g, i = i, tg = t.g, ti = t.i });
                end
            end
        end
        if (#misplaced == 0) then break; end

        local progressed = false;

        -- a) Mutual pairs: one swap fixes both. Prefer pairs that also land
        -- both players in their target slot.
        local bestA, bestB, bestScore;
        for _, A in ipairs(misplaced) do
            for _, B in ipairs(misplaced) do
                if (A.tg == B.g and B.tg == A.g and A.name ~= B.name) then
                    local score = ((B.i == A.ti) and 1 or 0) + ((A.i == B.ti) and 1 or 0);
                    if (not bestScore or score > bestScore) then
                        bestA, bestB, bestScore = A, B, score;
                    end
                end
            end
        end
        if (bestA) then
            progressed = emit({ op = "swap", a = bestA.name, b = bestB.name });
        end

        -- b) Moves into groups with room, lowest target slot first so
        -- arrivals end up in target order.
        if (not progressed) then
            local pick;
            for _, A in ipairs(misplaced) do
                if (#sim[A.tg] < GROUP_SIZE and (not pick or A.ti < pick.ti)) then pick = A; end
            end
            if (pick) then
                progressed = emit({ op = "set", a = pick.name, g = pick.tg });
            end
        end

        -- c) Longer cycles: swap a player into their (full) target group
        -- with someone there who doesn't belong, preferring the one sitting
        -- in the player's target slot.
        if (not progressed) then
            for _, A in ipairs(misplaced) do
                local partner;
                for i, name in ipairs(sim[A.tg]) do
                    local t = tpos[name];
                    if (t and t.g ~= A.tg) then
                        if (not partner or i == A.ti) then partner = name; end
                        if (i == A.ti) then break; end
                    end
                end
                if (partner) then
                    progressed = emit({ op = "swap", a = A.name, b = partner });
                    if (progressed) then break; end
                end
            end
        end

        if (not progressed) then break; end
    end

    ------------------------------------------------------------------
    -- Phase 2: the right order inside each group.
    ------------------------------------------------------------------
    -- Park moves rotate through every group with room, so park moves out
    -- of a group can all go in the same round instead of queueing on one
    -- free slot.
    local parkTurn = 0;
    local function findParkGroup(exceptG)
        local options = {};
        for g = MAX_GROUPS, 1, -1 do
            if (g ~= exceptG) then
                for _ = 1, GROUP_SIZE - #sim[g] do table.insert(options, g); end
            end
        end
        if (#options == 0) then return nil; end
        parkTurn = parkTurn + 1;
        return options[(parkTurn - 1) % #options + 1];
    end

    -- Bridges rotate through every eligible player (non-leader, other
    -- group), so separate bridge swaps don't all queue on the same player
    -- and can share rounds. Each bridge ends back in its own slot.
    local bridgeTurn = 0;
    local function findBridge(exceptG)
        local options = {};
        for g = MAX_GROUPS, 1, -1 do
            if (g ~= exceptG) then
                for i = #sim[g], 1, -1 do
                    if (sim[g][i] ~= leader) then table.insert(options, sim[g][i]); end
                end
            end
        end
        if (#options == 0) then return nil; end
        bridgeTurn = bridgeTurn + 1;
        return options[(bridgeTurn - 1) % #options + 1];
    end

    for g = 1, MAX_GROUPS do
        local tgt = target[g];
        if (not RaidArrange.LayoutsEqual({ [g] = sim[g] }, { [g] = tgt })) then
            -- Only order is left to fix if phase 1 finished; bail otherwise.
            if (#sim[g] ~= #tgt) then break; end

            -- Keepers: the longest start of the target order that already
            -- sits in that relative order - everyone after them gets parked
            -- and re-added in target order.
            local keep, j = 0, 0;
            for t = 1, #tgt do
                local found;
                for c = j + 1, #sim[g] do
                    if (sim[g][c] == tgt[t]) then found = c; break; end
                end
                if (not found) then break; end
                j, keep = found, t;
            end
            local parkCost = 2 * (#tgt - keep);

            local transpositions = 0;
            do
                local work = {};
                for i, n in ipairs(sim[g]) do work[i] = n; end
                for i = 1, #work do
                    if (work[i] ~= tgt[i]) then
                        local k = indexOf(work, tgt[i]);
                        work[i], work[k] = work[k], work[i];
                        transpositions = transpositions + 1;
                    end
                end
            end
            local bridgeCost = 3 * transpositions;

            local canPark = findParkGroup(g) ~= nil;
            local bridge = findBridge(g);
            local usePark = canPark and (opts.noPark ~= true or not bridge)
                and (parkCost <= bridgeCost or not bridge);

            if (usePark) then
                local freeElsewhere = 0;
                for g2 = 1, MAX_GROUPS do
                    if (g2 ~= g) then freeElsewhere = freeElsewhere + (GROUP_SIZE - #sim[g2]); end
                end
                if (freeElsewhere >= #tgt - keep) then
                    -- All the park moves first (independent of each other),
                    -- then the returns in target order.
                    local parked = {};
                    for t = keep + 1, #tgt do
                        chainId = chainId + 1;
                        parked[t] = chainId;
                        emit({ op = "set", a = tgt[t], g = findParkGroup(g), chain = chainId, park = true });
                    end
                    for t = keep + 1, #tgt do
                        emit({ op = "set", a = tgt[t], g = g, chain = parked[t], park = true });
                    end
                else
                    -- Not enough room to park them all at once: out and
                    -- straight back, one player at a time.
                    for t = keep + 1, #tgt do
                        chainId = chainId + 1;
                        emit({ op = "set", a = tgt[t], g = findParkGroup(g), chain = chainId, park = true });
                        emit({ op = "set", a = tgt[t], g = g, chain = chainId, park = true });
                    end
                end
            elseif (bridge) then
                -- Swap X (slot i) and Y (slot k) of group g using bridge Z
                -- from another group, cross-group swaps only:
                --   swap(X,Z): Z -> i, X -> Z's slot
                --   swap(Y,X): X -> k, Y -> Z's slot
                --   swap(Z,Y): Y -> i, Z back home
                for i = 1, #tgt do
                    if (sim[g][i] ~= tgt[i]) then
                        local X, Y = sim[g][i], tgt[i];
                        bridge = findBridge(g);
                        chainId = chainId + 1;
                        emit({ op = "swap", a = X, b = bridge, chain = chainId });
                        emit({ op = "swap", a = Y, b = X, chain = chainId });
                        emit({ op = "swap", a = bridge, b = Y, chain = chainId });
                    end
                end
            end
        end
    end

    return ops, sim, RaidArrange.LayoutsEqual(sim, target);
end

-- Layout entries are member keys (GUIDs, see LootCouncilRoster.memberKey);
-- the last raid read keeps their display names for chat and the log.
local nameByKey = {};

--- A layout entry's display name.
function RaidArrange.DisplayName(key)
    return nameByKey[key] or key;
end

--- "swap A <> B" / "move A -> group 3" for chat and the debug log.
function RaidArrange.DescribeOp(op)
    local name = RaidArrange.DisplayName;
    if (op.op == "swap") then
        return ("swap %s <> %s"):format(name(op.a), name(op.b));
    end
    return ("move %s -> group %d%s"):format(name(op.a), op.g, op.park and " (order)" or "");
end

--------------------------------------------------------------------------
-- Round picking: the longest run of independent ops at the front of the
-- plan, without breaking the plan's dependencies.
--------------------------------------------------------------------------

--- Whether op `later` must stay after op `earlier`. They share a player;
--- or both are moves and `later` either joins the same group as `earlier`
--- (append order) or joins the group `earlier` leaves (it needs that room).
--- Leaving a group never depends on anything, and swaps don't change group
--- sizes, so everything else can go in either order.
local function dependsOn(later, earlier, pos)
    if (later.a == earlier.a or later.a == earlier.b
        or (later.b and (later.b == earlier.a or later.b == earlier.b))) then
        return true;
    end
    if (later.op == "set" and earlier.op == "set") then
        if (later.g == earlier.g) then return true; end
        local from = pos[earlier.a];
        if (from and from.g == later.g) then return true; end
    end
    return false;
end

--- Pulls up to `size` ops out of `plan` (in place) that can all be sent in
--- the same frame. An op may jump ahead of an earlier, skipped op only when
--- it doesn't conflict with it, so the final result is unchanged.
local function takeRound(plan, size, layout)
    local pos = locate(layout);
    local taken, skipped, rest = {}, {}, {};
    local free = {};
    for g = 1, MAX_GROUPS do free[g] = GROUP_SIZE - #(layout[g] or {}); end
    for _, op in ipairs(plan) do
        local ok = #taken < size;
        -- Moves in one round can only use room that's free right now (the
        -- client still sees the old sizes until the server answers).
        if (ok and op.op == "set" and free[op.g] < 1) then ok = false; end
        if (ok) then
            for _, s in ipairs(skipped) do
                if (dependsOn(op, s, pos)) then ok = false; break; end
            end
        end
        if (ok) then
            for _, t in ipairs(taken) do
                if (dependsOn(op, t, pos)) then ok = false; break; end
            end
        end
        if (ok) then
            table.insert(taken, op);
            if (op.op == "set") then free[op.g] = free[op.g] - 1; end
        else
            table.insert(skipped, op);
            table.insert(rest, op);
        end
    end
    for i = #plan, 1, -1 do plan[i] = nil; end
    for i, op in ipairs(rest) do plan[i] = op; end
    return taken;
end
RaidArrange.TakeRound = takeRound;

--------------------------------------------------------------------------
-- Live raid reading and checks
--------------------------------------------------------------------------

local function readRaid()
    local groupsResult = FL.LootCouncilRoster.BuildGroups();
    local layout, leader, indexByName, names = FL.LootCouncilRoster.LayoutFromGroups(groupsResult);
    nameByKey = names;
    return layout, RaidArrange.PinnedLeader(layout, leader), indexByName;
end
RaidArrange.ReadRaid = readRaid;

local function raidMembersInCombat()
    local names = {};
    for i = 1, GetNumGroupMembers() do
        local unit = "raid" .. i;
        if (UnitExists(unit) and UnitAffectingCombat and UnitAffectingCombat(unit)) then
            table.insert(names, FL.Util.UnitName(unit) or unit);
        end
    end
    return names;
end

local function canMovePlayers()
    if (UnitIsGroupLeader and UnitIsGroupLeader("player")) then return true; end
    if (UnitIsGroupAssistant and UnitIsGroupAssistant("player")) then return true; end
    return false;
end

--- Why the player can't re-arrange groups right now, or nil if they can.
function RaidArrange.CannotApplyReason()
    if (not IsInRaid()) then return "Join a raid to re-arrange groups."; end
    if (type(SwapRaidSubgroup) ~= "function" or type(SetRaidSubgroup) ~= "function") then
        return "This game client doesn't allow addons to move raid members.";
    end
    if (not canMovePlayers()) then return "Only the raid leader or an assistant can move players."; end
    if (InCombatLockdown()) then return "Can't move players while you're in combat."; end
    local fighting = raidMembersInCombat();
    if (#fighting > 0) then
        return ("Can't move players while raiders are in combat: %s"):format(table.concat(fighting, ", "));
    end
    return nil;
end

--- Whether the player may edit the layout (drag players around). Anyone in
--- a raid can plan one; only applying it needs leader or assistant (see
--- CannotApplyReason).
function RaidArrange.CanEdit()
    return IsInRaid() and not RaidArrange.IsRunning();
end

--------------------------------------------------------------------------
-- Pending layout: the edits made on the Loot Council page, kept here so
-- /fl arrange can read them too.
--------------------------------------------------------------------------

RaidArrange.pending = nil;

function RaidArrange.GetPending() return RaidArrange.pending; end
function RaidArrange.SetPending(layout) RaidArrange.pending = layout; end

--------------------------------------------------------------------------
-- Executor
--------------------------------------------------------------------------

local run;          -- the active run, or nil
local eventFrame;

function RaidArrange.IsRunning() return run ~= nil; end

function RaidArrange.Progress()
    if (not run) then return nil; end
    return run.sent, run.sent + #run.plan;
end

local function finish(ok, message)
    local r = run;
    if (not r) then return; end
    run = nil;
    if (r.settleTimer) then r.settleTimer:Cancel(); end
    if (r.timeoutTimer) then r.timeoutTimer:Cancel(); end
    if (r.nextTimer) then r.nextTimer:Cancel(); end
    if (eventFrame) then eventFrame:UnregisterAllEvents(); end
    log(1, "%s after %d calls: %s", ok and "done" or "stopped", r.callsSent, message);
    FL.Util.Print(message);
    if (r.onDone) then r.onDone(ok, message); end
end

local sendRound; -- forward

local function scheduleNextRound()
    local r = run;
    if (not r) then return; end
    -- Spread calls at the learned rate: the next round waits until the last
    -- one's calls have "used up" their share of time.
    local due = (r.lastRoundAt or 0) + (r.lastRoundSize or 0) / r.rate;
    local delay = math.max(0.05, due - GetTime());
    r.nextTimer = C_Timer.NewTimer(delay, function()
        r.nextTimer = nil;
        if (run == r) then sendRound(); end
    end);
end

--- Re-plans from the real raid (someone joined/left, or the position model
--- was off). `before` is how many calls were left before the last round went
--- out; a new plan that isn't shorter counts as a stall.
local function replan(actual, leader, before)
    local r = run;
    r.target = RaidArrange.Reconcile(r.target, actual, leader);
    local plan, _, reached = RaidArrange.Plan(actual, r.target, leader, { noPark = r.noPark });
    r.plan = plan;
    r.reachable = reached;
    if (#plan >= before) then r.stalls = r.stalls + 1; else r.stalls = 0; end
    log(2, "re-planned: %d calls left (was %d), stalls %d", #plan, before, r.stalls);
    return math.max(0, before - #plan);
end

--- Which of a round's calls took effect, judged by group membership (the
--- calls in a round share no players, so each one can be checked alone).
local function landedOps(roundStart, actual, round)
    local before, now = locate(roundStart), locate(actual);
    local landed, missed = {}, {};
    for _, op in ipairs(round) do
        local ok;
        if (op.op == "swap") then
            local a0, b0, a1, b1 = before[op.a], before[op.b], now[op.a], now[op.b];
            ok = a0 and b0 and a1 and b1 and a1.g == b0.g and b1.g == a0.g;
        else
            local a1 = now[op.a];
            ok = a1 and a1.g == op.g;
        end
        table.insert(ok and landed or missed, op);
    end
    return landed, missed;
end

local function slowDown(r, missedCount, roundCount)
    r.rateCap = math.max(RATE_MIN, r.rate * 0.75);
    r.rate = math.max(RATE_MIN, r.rate / 2);
    r.cleanRounds = 0;
    log(1, "%d of %d calls didn't apply (throttled?) - slowing to %.1f calls/s", missedCount, roundCount, r.rate);
end

--- Compares the real raid with what the round should have produced.
--- `timedOut` means the round's wait is over, so a membership mismatch is
--- a dropped/throttled call rather than one still in flight.
local function checkRound(timedOut)
    local r = run;
    if (not r or not r.expected) then return; end

    if (not IsInRaid()) then finish(false, "Stopped re-arranging groups: you left the raid."); return; end
    if (not canMovePlayers()) then finish(false, "Stopped re-arranging groups: you're no longer raid leader or assistant."); return; end

    local actual, leader = readRaid();
    local exact = RaidArrange.LayoutsEqual(actual, r.expected);
    local membersOk = exact or sameMembership(actual, r.expected);

    if (not membersOk and not timedOut) then return; end -- calls still landing

    if (r.settleTimer) then r.settleTimer:Cancel(); r.settleTimer = nil; end
    if (r.timeoutTimer) then r.timeoutTimer:Cancel(); r.timeoutTimer = nil; end
    local round, roundStart = r.round, r.roundStart;
    r.expected, r.round, r.roundStart = nil, nil, nil;
    local remainingBefore = #r.plan + #round;

    if (exact) then
        r.sent = r.sent + #round;
        r.stalls = 0;
        r.cleanRounds = r.cleanRounds + 1;
        if (r.cleanRounds >= 2) then
            r.rate = math.min(r.rateCap or RATE_MAX, r.rate + RATE_STEP);
            r.cleanRounds = 0;
        end
    elseif (membersOk) then
        -- Everyone is in the expected group but the order differs: the
        -- position model was wrong for this round, not a throttle. If it was
        -- a park-and-return move, stop using those.
        for _, op in ipairs(round) do
            if (op.park) then r.noPark = true; break; end
        end
        log(1, "order differs from the expected layout after %d calls%s", #round,
            r.noPark and " - switching to bridge swaps for in-group order" or "");
        r.sent = r.sent + replan(actual, leader, remainingBefore);
    else
        local landed, missed = landedOps(roundStart, actual, round);
        local partial = copyLayout(roundStart);
        for _, op in ipairs(landed) do applyOp(partial, op, leader); end
        slowDown(r, #missed, #round);

        if (RaidArrange.LayoutsEqual(actual, partial)) then
            -- Only some calls were dropped: send just those again. The rest
            -- of the plan is still right, since the round's calls didn't
            -- depend on each other.
            for i = #missed, 1, -1 do table.insert(r.plan, 1, missed[i]); end
            r.sent = r.sent + #landed;
            if (#landed == 0) then r.stalls = r.stalls + 1; else r.stalls = 0; end
        else
            -- Something else changed (a raider joined or left, ...).
            r.sent = r.sent + replan(actual, leader, remainingBefore);
        end
    end

    if (r.stalls >= MAX_STALLS) then
        finish(false, "Stopped re-arranging groups: the server isn't accepting the moves. Try again in a moment.");
        return;
    end
    if (r.callsSent > MAX_CALLS_FACTOR * r.firstPlanSize + 20) then
        finish(false, "Stopped re-arranging groups: it's taking far more moves than planned. Try again in a moment.");
        return;
    end
    if (r.onProgress) then r.onProgress(RaidArrange.Progress()); end
    scheduleNextRound();
end

sendRound = function()
    local r = run;
    if (not r) then return; end

    local reason = RaidArrange.CannotApplyReason();
    if (reason) then finish(false, "Stopped re-arranging groups. " .. reason); return; end

    local actual, leader, indexByName = readRaid();
    if (#r.plan == 0) then
        if (RaidArrange.LayoutsEqual(actual, RaidArrange.Reconcile(r.target, actual, leader))) then
            finish(true, ("Raid groups re-arranged (%d moves)."):format(r.callsSent));
        elseif (not r.finalReplanDone) then
            r.finalReplanDone = true;
            replan(actual, leader, 0);
            r.lastRoundSize = 0;
            scheduleNextRound();
        else
            finish(false, "Raid groups re-arranged as far as possible - some players couldn't be placed exactly.");
        end
        return;
    end

    local size = math.max(1, math.min(ROUND_SIZE_MAX, math.floor(r.rate)));
    local round = takeRound(r.plan, size, actual);
    if (#round == 0) then
        -- The raid changed under the plan (e.g. someone joined the group a
        -- move was headed for): plan again from what's there now.
        replan(actual, leader, #r.plan);
        round = takeRound(r.plan, size, actual);
        if (#round == 0) then
            if (#r.plan == 0) then r.lastRoundSize = 0; scheduleNextRound(); return; end
            finish(false, "Stopped re-arranging groups: couldn't find a move that fits the raid as it is now.");
            return;
        end
    end
    local expected = copyLayout(actual);
    for _, op in ipairs(round) do applyOp(expected, op, leader); end

    for _, op in ipairs(round) do
        local ia = indexByName[op.a];
        if (op.op == "swap") then
            local ib = indexByName[op.b];
            if (ia and ib) then SwapRaidSubgroup(ia, ib); end
        else
            if (ia) then SetRaidSubgroup(ia, op.g); end
        end
        log(2, "%s", RaidArrange.DescribeOp(op));
    end
    r.callsSent = r.callsSent + #round;
    r.lastRoundAt, r.lastRoundSize = GetTime(), #round;

    r.round, r.roundStart, r.expected = round, actual, expected;
    r.timeoutTimer = C_Timer.NewTimer(ROUND_TIMEOUT_SECONDS, function()
        r.timeoutTimer = nil;
        if (run == r) then checkRound(true); end
    end);
end

local function onEvent(_, event)
    local r = run;
    if (not r) then return; end
    if (event == "PLAYER_REGEN_DISABLED") then
        finish(false, "Stopped re-arranging groups: you entered combat.");
        return;
    end
    -- GROUP_ROSTER_UPDATE: check once the burst of updates settles.
    if (not r.expected) then return; end
    if (r.settleTimer) then r.settleTimer:Cancel(); end
    r.settleTimer = C_Timer.NewTimer(SETTLE_SECONDS, function()
        r.settleTimer = nil;
        if (run == r) then checkRound(false); end
    end);
end

--- Starts moving players toward `wanted`. Returns false plus a reason if it
--- can't start. onProgress(done, total) runs after each round;
--- onDone(ok, message) when it ends for any reason.
function RaidArrange.Apply(wanted, onProgress, onDone)
    if (run) then return false, "Already re-arranging groups."; end
    local reason = RaidArrange.CannotApplyReason();
    if (reason) then return false, reason; end

    local actual, leader = readRaid();
    local target = RaidArrange.Reconcile(wanted, actual, leader);
    local plan, _, reached = RaidArrange.Plan(actual, target, leader);
    if (#plan == 0) then return false, "The raid already matches this layout."; end

    run = {
        target = target, plan = plan, reachable = reached,
        sent = 0, callsSent = 0, firstPlanSize = #plan, rate = RATE_START, cleanRounds = 0, stalls = 0,
        onProgress = onProgress, onDone = onDone,
    };
    log(1, "starting: %d calls planned%s", #plan, reached and "" or " (target not fully reachable)");

    if (not eventFrame) then
        eventFrame = CreateFrame("Frame");
        eventFrame:SetScript("OnEvent", onEvent);
    end
    eventFrame:RegisterEvent("GROUP_ROSTER_UPDATE");
    eventFrame:RegisterEvent("PLAYER_REGEN_DISABLED");

    if (onProgress) then onProgress(RaidArrange.Progress()); end
    sendRound();
    return true;
end

function RaidArrange.Cancel()
    if (run) then finish(false, "Stopped re-arranging groups."); end
end

--- Dry run for /fl arrange: prints the plan for the pending layout.
function RaidArrange.DescribePlan(wanted)
    wanted = wanted or RaidArrange.pending;
    if (not IsInRaid()) then FL.Util.Print("Not in a raid."); return; end
    if (not wanted) then FL.Util.Print("No group changes to apply - drag raiders on the Loot Council page first."); return; end
    local actual, leader = readRaid();
    local target = RaidArrange.Reconcile(wanted, actual, leader);
    local plan, _, reached = RaidArrange.Plan(actual, target, leader);
    FL.Util.Print(("Re-arrange plan: %d calls%s"):format(#plan, reached and "" or " (can't fully reach the layout)"));
    for i, op in ipairs(plan) do
        print(("  %d. %s"):format(i, RaidArrange.DescribeOp(op)));
    end
end
