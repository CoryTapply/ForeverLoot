# Changelog

## 1.0.12

### Loot history

- Fixed druid names still showing white in the loot history list, the expanded candidate list and the pin dialog for older history.
- Older history that's missing a player's class now gets it saved from your guild roster, so the name keeps its class color even after that player leaves the guild.
- Fixed some winners who did respond showing "was awarded this item without responding" in the loot history.

### Loot council

- Hover anywhere on an item in the loot council response window, not just its icon, to see the item's tooltip. It appears to the right of the item, or to the left when the window is near the right edge of your screen. It also shows while you hover the response and Note buttons, and their own tooltips now appear above the button.
- Fixed items you had already answered in the loot council response window sometimes jumping back to unanswered a few seconds after the session started.
- The loot council response window now reopens exactly where you left it. Before, it could open lower down (or shifted sideways) if you had moved it while it was showing several items. You'll need to move it to your preferred spot once after updating.

### Trade queue

- Fixed auto-fill sometimes leaving a trade slot empty while the missed item was still removed from the trade queue when the trade went through. Now only items that were really in the trade window are removed. A missed item gets one more try, and if it still doesn't go in, its row shows as failed so you can retry it.
- If you drag a queued item into the trade by hand, it's also removed from the queue when the trade goes through.
- Taking an item back out of the trade window now marks its row "Removed" instead of leaving it on "Trading…", and the status line says it's still in the queue. Drag it back in and the row goes back to "Trading…". Once the trade closes, the row shows "Queued" again.
- Auto-fill no longer picks a copy of the item that can't be traded anymore (for example, your own soulbound copy) when you also have a tradeable one.

## 1.0.11

### Trade queue

- When a trade opens, ForeverLoot now adds all of that player's queued items to the trade window at once, up to 6, instead of one about every half second.
- Items in your reagent bag can now be traded from the Trade Queue. They're also included when you add tradeable items from your bags to a loot council session, and the bag highlight marks them.

### Loot council

- New **Show the item list on the right** option in the General settings page's **Review and Award** section moves the Review and Award window's item list to the right side. It's off by default.

## 1.0.10

### Trade queue

- When a player with items waiting in the Trade Queue opens a trade with you, or you open one with them, ForeverLoot puts their items into the trade window for you. You still click **Trade** yourself. Turn it off with **Add Trade Queue items when a trade opens** on the General settings page.
- Cancelling a trade now puts its items back to waiting in the Trade Queue window, instead of leaving them stuck on "Trading…" until you reload.
- Trading two copies of the same item to the same player in one trade now removes both from the Trade Queue.
- Items you award to yourself, from a roll-off or the loot council, no longer go into the Trade Queue.

### Loot council

- New **Only show usable items** setting at the top of the Loot Responses settings page, off by default. When it's on, ForeverLoot automatically passes on council items you can't equip. They still appear under the sent items at the bottom of the response window, so you can change your response.
- When a whole raid responds at once, the loot council windows no longer redraw once for every single response.
- Hover the large item icon at the top of the loot council window to see the selected item's tooltip.
- Loot council history now always goes to the guild of the person who started the session, even when they're too far away for your game to see their guild. Before, those runs could end up under "Other guild" in the history window.
- Shift-click an item's icon in the loot history window to link it in chat, or ctrl-click it to preview it in the Dressing Room.
- When you expand an item in the loot history window, candidates with the same number of votes are now sorted by response, the same order the award window uses.
- Fixed some loot history not syncing between guild members, and reassigned items sometimes showing up twice in history.
- Fixed druids showing up with white names in the loot history window. Druid history synced from other players lost its class, so the name had no class color.

## 1.0.9

### Loot rolls

- New **Skip Roll Confirmation** section on the Loot Rolls settings page. Add items to its list and ForeverLoot accepts the "are you sure?" popup for you when you roll on them, like Need on a Bind on Pickup item. You still choose Need, Greed or Pass yourself. Untick **Skip roll confirmation for these items** to turn it off without clearing the list.
- Shift-click an item's icon on the group loot roll popup to link it in chat, or ctrl-click it to preview it in the Dressing Room.
- Fixed the group loot roll popup's timer bar sometimes sitting too high and touching the item name, and the item name and timer bar overlapping after you change the font on the Appearance page.

## 1.0.8

### Commands

- `/fl start`, `/fl add [item link] ...` and `/fl open` now work the same as `/flc start`, `/flc add` and `/flc`.

## 1.0.7

### Raid groups

- You can now plan raid groups from the Loot Council settings page. Drag a raider onto another raider to swap them, or onto an empty slot to move them there. Raiders you've moved get a blue border. Anyone in a raid can plan a layout, but only the raid leader or an assistant can apply it.
- Click **Re-arrange Groups** to move everyone into the layout shown, including their slot order inside each group. ForeverLoot paces the moves so the server doesn't drop them, and it resends any that don't go through. Click the button again to stop.
- Click **Reset** to throw away your changes and show the raid as it is now.
- The raid leader always stays in the top slot of their group. If a move would put them lower, they go back to the top, and they get a light orange border and a tooltip warning saying so.
- `/fl arrange` lists the moves Re-arrange Groups would make, without moving anyone.

### Loot responses

- You can now share a response profile from the new **Share** section on the Loot Responses settings page. **Export** gives you a string to copy, and **Import** turns a pasted string into a new profile.
- **Link in Chat** puts `[ForeverLoot Responses: Name]` in your chat box. Anyone with ForeverLoot sees it as a link, and clicking it imports the profile from you, like sharing a WeakAura. You need to be online for the link to work.
- Any profile can now be the default. Pick it and click **Make Default** on the Loot Responses page. The default profile has a star next to its name and can't be deleted, so you can now delete the original "Default" profile once another profile is the default.
- The **Duplicate** button is gone. To copy a profile, click **New** and tick **Duplicate current profile**.
- Profile names can no longer contain `[`, `]`, `|` or `:`, because those characters break chat links.

## 1.0.6

### Settings

- The Settings window now shows the ForeverLoot version in its bottom-left corner.

## 1.0.5

### Loot chat

- The options to print "receives loot" messages and to hide Blizzard loot messages in the main chat tab are now off by default for new installs. If you already use ForeverLoot, your current settings stay as they are.

## 1.0.4

### Group Loot

- Rolling Need or Greed on an item that asks you to confirm first, such as a Bind on Pickup item, now shows only the game's own confirmation. ForeverLoot no longer shows a second one.
- When Automatic Rolls rolls on a Bind on Pickup item for you, the game's confirmation no longer stays open on screen afterwards.

## 1.0.3

### Group Loot

- Fixed an error when rolling Need or Greed on an item that asks you to confirm first, such as a Bind on Pickup item. The confirmation now shows, and the roll goes through.

## 1.0.2

### Windows

- Everything inside ForeverLoot windows (text, icons, buttons, borders and dividers) now lines up exactly with your screen's pixels, so it looks sharper. Before, only the window edges did.
- Because of this, windows may look a little bigger or smaller than before, depending on your resolution and UI scale. For example, about 10% bigger at 4K, and about 30% smaller at 1080p with UI scale 1.0. Windows keep their saved positions.
- Window Scale 1.0 gives the sharpest result. Other values still zoom smoothly but look a little softer.
- New installs on a screen 1080 pixels tall or less start at Window Scale 1.2, so windows aren't too small there. If you already use ForeverLoot, your Window Scale stays as it is.
- Dropdown lists in Settings and the name suggestions in the History search now follow Window Scale. Before, they stayed at their original size.
- The auto-roll popup now follows Window Scale too.

## 1.0.1

### Windows

- Item tooltips no longer show through a window from icons in a window underneath it.
- Opening the Settings or Respond window now brings it to the front. Before, it could open behind other ForeverLoot windows.
- Alt+left-clicking an item to start a roll-off now brings the roll-off window to the front, even if it was already open behind other windows.
- Box borders no longer go missing on one or two sides at some resolutions and UI scales.
- Windows now line up with your screen's pixels at any resolution and UI scale, so their edges stay sharp.
- Borders and divider lines now update straight away when you change UI scale, resolution or Window Scale. Before, some needed a `/reload`.

## 1.0.0

### Slash commands

- Cleaned up all of the `/fl` and `/flc` commands
- `/flc history` (or `/flc h`) opens the loot history window, same as `/fl history`.
- `/fl roll [item link]` now starts a roll-off for that item, the same as alt+left-clicking it. It used to open the roll window, which didn't work.

## 0.2.2-beta1

### Loot history

- If your account has history for another guild, the History window shows a guild picker at the left of its title bar. It lists your current guild by name first, then the others. Picking another guild shows its history read-only: no Add Entry, deleting or pinning, and it's never synced. Reopening the window goes back to your own guild.

### Loot responses

- Response sets are now saved as named profiles shared by every character on your account. "Default" always exists and can't be deleted. Profiles are managed on the Loot Responses settings page, and the separate Profiles page is gone.

### Sounds

- The default soft-reserve alert is now Blizzard's Battle.net toast. The bundled Sonic Ring sound was removed, and anyone who had it selected moves to the new default.

## 0.2.1 (pre-release)

### Loot history sync

- **Each guild now has its own loot history.** Before, every character on an account shared one history, so a raider whose alt was in another guild using ForeverLoot brought that guild's history back into yours and sync spread it to everyone. Now each guild's history is kept separately, and only your current guild's history is shown and synced.
- Your existing history belongs to the first guild you log into after updating (one chat line says so). Log your main first.
- Awards from a loot council run by another guild's raid leader are kept in that guild's history on your client, not in your guild's, and never synced.
- History sync and live award updates are only accepted from members of your own guild.
- Sync protocol bumped: 0.2.0 clients and 0.2.1 clients no longer sync with each other. Everyone in the guild needs to update.
- Rows from other guilds that already reached your history are not removed. Officers can delete them from the History window.

## 0.2.0 (pre-release)

### Trade Queue

- With EllesmereUI Bags or Baganator enabled, items waiting in the Trade Queue now glow in your bags, in the item's quality color. Toggle it in Settings > General > Trade Queue (on by default; greyed out without either bag addon). In Baganator the glow is listed as a corner widget ("ForeverLoot: Trade Queue glow") in its Corners settings; keep it at the top of its corner.

### Loot history sync

- Loot history now syncs across the whole guild. Awards, deletes and pins are sent live to everyone online, and anyone who was offline catches up automatically the next time they log in (outside instances, out of combat). The first login after updating may take a few minutes to catch up.
- **Only officers can delete history rows.** Deletes spread to every guild member's history.
- Rows older than 4 months are pruned automatically at the start of each month. Pinned rows ("keep forever") are never pruned.
- Raid members who join late, reload or disconnect during a loot council session catch up to the leader's current session state within seconds.
- A loot council session you missed the end of (you were offline when the leader ended it) no longer stops you from starting a new one. A session counts as finished once its leader isn't in your group, and the leader's own unended session expires after 12 hours.
- If you miss the end of a loot council session and log back in while still in the leader's raid, your copy is now corrected to ended within seconds. Before, the leader only answered your catch-up request some of the time, so the session could stay stuck as active for a long while.
- Loot council catch-up on login, /reload and joining a group now works in a 5-man party, not just in a raid.
- Loot council catch-up no longer needs you to be in a guild, so pugs catch up too. Guild history sync still does.
- Debug log lines are rewritten in plain words (`area: what happened · details`), with reply times on sync requests and a visible line when a reply arrives too late to count. Council, roll and softres debug lines moved from `/fl commdebug` into `/fl debug` (new categories COUNCIL, ROLL, SOFTRES; `SNAP` is now COUNCIL). See `docs/debug-logs.md`.
- The Debug Log window (`/fl debug log`) has a toolbar: debug on/off, level, category mute list, clear, sync history / council session now, network probe, and the test-data tools (generate, drop, purge, wipe). It updates live while open.
- If a guildmate runs a newer ForeverLoot, you'll see one chat line telling you an update is available.
- New slash commands for troubleshooting: `/fl sync status`, `/fl sync digest`, `/fl debug log`. Debug output is off by default.
- New **Sync** settings page. Turn automatic sync off, or pause it until your next login (a /reload keeps it paused), and press Sync Now to compare right away. The page shows live status, active transfers with progress bars, speed and time left, the guild members you sync with and their versions, your local history, and a log of recent syncs. With sync off or paused, your client sends no sync traffic at all, but new awards are still shared live. While the page is open, it checks with your peers every 30 seconds, so the peer list stays current.
