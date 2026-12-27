CrawlXP - dungeon leveling for WoW: Forever
===========================================

(Formerly Dungeon Route.)

Level by running dungeons instead of questing all over the world. CrawlXP gives you a step-by-step
route from level 1 to 60 for your faction, race and class: pick up a dungeon's quests and the quest chains
that lead to them, go in, hand them in, and on to the next dungeon. Steps tick off by themselves when you
accept, finish or hand in quests.

Alliance: Human, Dwarf, Gnome, Night Elf. Horde: Orc, Troll, Tauren, Undead. Every class.

How it goes
-----------
- Levels 1-12: normal questing in your race's starting zones, planned so you finish each area before you
  leave it. Already levelled another way? Route > "Skip starting zone".
- Then dungeons only: Hall of Thanes at 13 and the Deadmines at 16 (Alliance), Ragefire Chasm at 14 and
  Wailing Caverns at 16 (Horde), and so on to 60. One stop per dungeon: the quest chains that lead to its
  quests right before it, the run, the hand-ins. The only chain done early is Sunken Temple's.
- Class quests for your class are part of the route.
- When the next dungeon is still too high for you, the route says to repeat a dungeon: the one you go to
  next once you are a level under its range, unless that is a long trip while another fits right where you
  are, or your own runs show another pays clearly more (see /cxp runs).
- "Get the flight path" steps come up where the route brings you anyway, only for flight paths you do not
  have. Open the flight master's map and the step ticks off.
- A pick-up that is far away for what it pays, with the flight paths you know, is left out. The window says
  which one; click it to do it anyway (or turn "Leave out far pick-ups" off in the settings).
- "Go to <dungeon>" only comes once every quest for it is in your log. Quests you can only pick up after
  handing in an earlier part come after the run; the route comes back for them.
- Higher-level character? The route starts where you are and leaves out dungeons you have outleveled.

The window
----------
It takes the place of the game's quest tracker (on the right). From the top: the current step, the next
steps, the quests that matter now with their objectives, and "Other quests" (the rest of your log, folded).
Click a quest or a coming step and the arrow follows it until it is done (click the current step to go back to
the route); shift-click shows it on the map. A quest that needs an item from your bags gets an item button.
Once a quest is in your log, the arrow follows the game's own quest marker; CrawlXP's spots are for picking up.
In the route list, "Bosses" on a dungeon shows its bosses and what each can drop; hover an item for its tooltip.
Resize it with the corner at the bottom left (right-click the corner for the automatic size again); when
the steps don't fit, scroll them with the mouse wheel. Drag the top bar to move the window.

Buttons: Done (mark a step done; right-click undoes), Route (the whole route, click a part to jump there),
Status, Arrow (point the arrow at the step again), and the blue reload button (after installing a new
version).

Status: opens a box with a line for a group leader, like "hey! 30 ret pally dps, got all
4 Razorfen Kraul quests. room for one more?" Press Ctrl+C, then Ctrl+V in a whisper and Enter. The addon never sends anything.

Group: in a party at a dungeon stop, a short Group section shows who is missing that dungeon's quests
("Anna: missing 2", hover for the names). Only members who also run CrawlXP can answer.

The arrow points at the step, at a flight master, boat or zeppelin when that is faster, and through known
passages between zones (it learns the ones you walk through). It only points; you steer.

Minimap button: left-click shows or hides the window, right-click opens the settings.

Settings
--------
Esc > Options > AddOns > CrawlXP, or /cxp settings, or right-click the minimap button.
Skip class quests, dungeon quests only, your role for the status line, PvP realm notes, how see-through
the window is and its colour, window and arrow options. On a PvP realm, steps in contested zones say so.

Commands
--------
/cxp - show or hide the window            /cxp settings - the settings page
/cxp route - the route list               /cxp runs - XP per dungeon run (/cxp runs clear)
/cxp status, /cxp copy - the status line  /cxp bug - report a bug
/cxp help - all commands (the old /dr still works)

Good to know
------------
- Left out for Alliance: Ragefire Chasm, Wailing Caverns and the Ruins of Lordaeron (Horde lands). Left out
  for Horde: The Stockade and the Hall of Thanes.
- Left out of 40-60: raid quests, the Upper Blackrock Spire key, level 60 gear chains, Scholomance.
- Quest data comes from player recordings (QuestieDB) and XP and times are estimates, so some steps may be
  off. Done moves past a step. Found a bug? Right-click the minimap button, press "Report a bug" (or
  type /cxp bug), write what happened, copy the report and paste it in a comment on the CrawlXP
  CurseForge page.
- The quest log holds 20 quests. Big dungeons (Blackrock Depths) need most of it; the window warns you.

Credits and license
-------------------
Quest data is derived from QuestieDB (https://github.com/Questie/QuestieDB), licensed under GPLv3. This
addon is shared under the same license (GPLv3). It is not affiliated with Questie or Blizzard.
Fonts: DM Sans and Archivo Black, under the SIL Open Font License (see the Fonts folder).
Levels 1-13 of every race follow PoleStar's starting routes (https://github.com/fitzforge/polestar, GPL-3.0,
Portions Copyright (c) 2026 The Polestar authors), cut at level 13 where CrawlXP's dungeon route takes over.
Boss loot (Data_Loot.lua) is built from forever-db (https://github.com/foreverfraddons/forever-db), GPL-3.0,
whose drop data is partly CC BY-SA 4.0 (Drop Tables contributors, https://github.com/valcheffnet/DropTables).
Its licences are in the Licenses folder. Item and boss names are Blizzard's game data.
Quest XP, quest levels and flight times: Data from Efficient Games (https://efficient.games), licensed under
CC BY 4.0. The data was processed for this addon (see Licenses/eg-link).
The changes of each test build are in CHANGELOG.txt.
