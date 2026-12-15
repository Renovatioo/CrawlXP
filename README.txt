Dungeon Route 0.1.0 (dev build 46) - WoW: Forever
==================================

A step-by-step dungeon quest leveling route. It picks your faction, class and level
automatically: accept, complete, go to the dungeon, hand in. Steps tick off by themselves
when you accept, finish or turn in the quests.

The window looks like the game's quest tracker on the right side of the screen and takes its place:
the game's own tracker is hidden while Dungeon Route is shown (/dr tracker shows it again). It has a
"Dungeon Route" header bar and sections you can fold with -/+: the current step, the quests that matter
now ("[level] name" with objectives), the next steps, and "Other quests" (the rest of your quest log,
folded by default). Click the current step to point the arrow there again.

Quest items: when a quest needs an item from your bags (for example the Crystal Phial), a button with the
item sits next to the quest, so you can use it without opening your bags. Click a quest to see it on the
world map; click a step to see where it is.

It works like a quest log in step order: the current step on top, then the next six steps,
then your quests with their objectives (all quests of the dungeon when you are on a dungeon). The current step shows live progress (for example "Wolf meat: 3/8"), turn-ins are
marked "(ready)" when the quest is complete, and if a quest is not finished yet the step says
"Finish first" with what is left, so you never walk to a quest giver too early. Explore and escort
quests have their own "Complete" step too. /dr compact shows only the current step. The plans pick up all quests at a hub,
do the objectives in that area, and turn them in together.

dev14: the level 1-16 questing plans were rebuilt to cut running back and forth. The planner now looks
ahead: at each choice it plays out its best few next moves to the Deadmines and keeps the fastest, so it
batches hub quests and saves lone far turn-ins for when the route passes by. The starting valley
(Northshire, Coldridge, Shadowglen) is finished, turn-ins included, before you leave. Simulated time to
Deadmines: Human 6.4 -> 5.9 h, Night Elf 6.9 -> 6.3 h, Dwarf/Gnome 7.0 -> 6.9 h.

dev17: the 1-16 plans were checked against two free public leveling guides (Sage's guide and MarkyMark's
guide). Fixes from that: Dwarves and Gnomes now do the Coldridge Valley "Dwarven Outfitters" chain (it was
skipped), and quests that are finished are turned in at Sentinel Hill after the Deadmines instead of being
left in the log. The planner also tries Sage's next quest at every choice and keeps it when it is faster.
Simulated time to the Deadmines: Human 5.1 h, Night Elf 5.2 h, Dwarf/Gnome 5.6 h.

dev25: Dwarves and Gnomes pick up Old Ironforge Incursion (Hall of Thanes) at about level 12, right when they
turn in Underground Map, instead of walking back to Earthseer Farsen at 13. Humans and Night Elves still get
the Hall of Thanes quests on the trip at 13, since Ironforge is far from their questing zones.

dev18: the Alliance route now goes from 40 to 60: Krol'dok Stronghold, Zul'Farrak, Maraudon, Sunken
Temple, Alcaz Prison, Blackrock Depths, Blackmaw Hold, Blackrock Spire, Dire Maul and The Shaper's
Terrace, each with its lead-up chains and class quests (for example the level 50 class quests for
Sunken Temple), with "repeat the best dungeon" steps where there is a level gap. A rough simulation
(no rested XP, estimated kill XP and travel) puts the dungeon part at about 47 h from 17 to 40 and
66 h from 40 to 60. When you reach 60 the window says the route is finished.

dev19: dungeon prep quests are never skipped. A dungeon's own quests and its lead-up chains (for
example the Defias Brotherhood and Alba Fairmoon chains before the Deadmines) stay in the route even
when you are 3+ levels above the plan; only plain questing steps are skipped when you outlevel them.
Such a dungeon stays as long as you have started it (any of its quests picked up or done) or you are
at most 3 levels above its level range. A character far above a dungeon it never started still skips it.

dev21: fix for higher-level characters. In dev19/dev20 a quest turned in long ago (for example an old
Westfall quest) counted as "started", so a level 30 was sent back to the Deadmines lead-ups. Now a
dungeon keeps its prep quests while you are at most 3 levels above its range, or at most 6 above while
one of its quests is in your quest log right now. Past that the route skips it as before.

dev22: the route starts where your character is. A dungeon stays on the route until you are above its
level range (or more than 3 levels past the level the route plans it for, whichever is later). Above
that, it is skipped unless one of its quests or lead-up quests is in your quest log, so a level 30 who
did most of The Stockade but never picked up the last quest goes on to the next dungeon instead.

dev23: clearer dungeon steps. The route only says "Go to <dungeon>" after every quest's pickup step (and
its lead-up chain) is done, and the Go step now confirms "All N quests to bring are in your log", or
lists the ones that are missing if you skipped their pickup by hand. Quests that start inside the
dungeon say "Picked up inside the dungeon" instead of "Not picked up yet". Turn-ins further down the
list have a grey ? until the quest is ready; a yellow ? means you can hand it in now.

Humans, Dwarves, Gnomes and Night Elves start with a full leveling plan from level 1, made for their
class (class quests such as the Paladin Tome of Divinity are part of it). Every plan reaches Hall of
Thanes at 13 and Deadmines at 16 with all their quests:
- Human: Northshire and Elwynn, Westfall, Hall of Thanes trip at 13, Westfall and the Deadmines chains.
- Dwarf and Gnome: Coldridge Valley, Dun Morogh, Loch Modan, Hall of Thanes at 13 (right by Ironforge),
  then the tram to Stormwind and Westfall for the Deadmines chains.
- Night Elf: Shadowglen, Teldrassil, Darkshore, then the portal in Auberdine to Stormwind for Hall of
  Thanes at 13, and Westfall afterwards.
The window shows the level you are expected to be at each step. Steps you have clearly outleveled
are skipped. Other races go straight to the dungeon route.

From Deadmines on it is dungeons only: the lead-up chains for the next dungeon, pick up all its
quests, run it. If you are not yet the right level for the next dungeon, the route tells you to repeat the dungeon
that gives you the most XP per hour, and until what level. The addon measures the XP and time of
every dungeon run; the repeat step compares your runs within 2 levels of your current level and
picks the best. Before anything is measured it guesses from mob levels, and it lists the other
options so you can try each one once to compare.

The Alliance route goes all the way to level 60 (order: Hall of Thanes, Deadmines, Blackfathom Deeps,
The Stockade, Razorfen Kraul, Gnomeregan, Excavation Site: Wetlands, City of Dalaran, Razorfen Downs,
Scarlet Monastery, The Drowned City, Uldaman, Krol'dok Stronghold, Zul'Farrak, Maraudon, Sunken Temple,
Alcaz Prison, Blackrock Depths, Blackmaw Hold, Blackrock Spire, Dire Maul, The Shaper's Terrace, then
repeat runs to 60). The Horde route still ends at 40. Quests that need a higher level than the dungeon's
first run come back as a "second visit" when you reach that level. Repeat steps only use dungeons
you have already done, or ones with no quests for you, so a first run never happens without its quests.

Class quests that need items from several dungeons get their own steps, for example the Paladin
weapon Verigan's Fist (Deadmines, Shadowfang Keep, Blackfathom Deeps and Loch Modan) and the Warlock
Orb of Soran'ruk. "Loot" steps tick off when the item is in your bags.

Install
-------
1. Close the game.
2. Put the whole "DungeonRoute" folder in:
   World of Warcraft\_forever_\Interface\AddOns\
   so that you get ...\AddOns\DungeonRoute\DungeonRoute.toc
3. Start the game. If the addon is not listed, tick "Load out of date AddOns"
   in the AddOns menu on the character screen.

Arrow
-----
The addon has its own arrow, no other addon needed. It points to the current step, turns green when
you are heading the right way, and shows the distance in yards. Drag it to move it. It also sets the
game's map pin. Inside dungeons and on another continent it shows a short note instead of a direction.
The arrow images (Arrow.tga, ArrowShine.tga) are new in dev16: restart the game fully once after updating, /reload is not
enough to load a new image.
If you prefer TomTom's arrow, install TomTom and type /dr tomtom.

Commands
--------
/dr          show or hide the window
/dr list     list every step of the current dungeon in chat
/dr all      also show dungeons below your level
/dr reset    clear steps you marked done or skipped
/dr runs     XP, time and XP per hour per dungeon, measured by the addon
/dr arrow    show or hide the arrow
/dr compact  show only the current step, without the list
/dr tomtom   also use TomTom's arrow (if installed)
/dr tracker  also show the game's own quest tracker
/dr lock     lock or unlock the window
/dr move     put the window back where the game's tracker sits

Buttons under the header: Done (mark the step done; right-click it to undo), Route (the route list: click any part
of the route to jump there), Arrow (set the arrow again).
Drag a header bar to move the window.

Good to know
------------
- Left out for Alliance: Ragefire Chasm (Orgrimmar), Wailing Caverns (far away, few Alliance
  quests) and Ruins of Lordaeron (the entrance is in the Undercity courtyard, where Alliance
  characters get flagged for PvP). Left out for Horde: The Stockade and The Hall of Thanes.
- Left out of the level 40-60 route: raid quests (Upper Blackrock Spire, Onyxia attunement and
  similar), the Upper Blackrock Spire key, level 60 gear chains (tier 0.5, Valthalak), and
  Scholomance (its door needs the Skeleton Key from a long level 60 quest chain).
- Travel between zones is not planned; the route tells you where to go next.
- The quest data comes from player recordings and has not been checked in game yet,
  so some steps may be off. Use Done or Dungeon > to move past them.

Credits and license
-------------------
Quest data is derived from QuestieDB (https://github.com/Questie/QuestieDB), licensed
under GPLv3. This addon is shared under the same license (GPLv3). It is not affiliated
with Questie or Blizzard.

dev26: "< Dungeon" now always takes you back to the dungeon before the one you are on, in the route's order,
with its quest chains and pickups, also when you are above its level (before, dungeons you had outleveled
were left out, so the button said "no earlier dungeon has steps left to do"). That dungeon then stays on
the route until you finish it or skip past it with "Dungeon >". Back undoes the jump. If an earlier
dungeon has nothing left (all its quests turned in), it tries the one before and says which ones it
skipped. The button's tooltip names the dungeon it goes to.

dev27: less chat spam. What the buttons say ("back to ...", "jumped to ...", "nothing left to do in ...") now
shows briefly in the middle of the screen, like the game's own warnings, instead of in the chat. The
"loaded" line shows only the first time on each character. /dr commands still answer in the chat.

dev28: the header bars no longer cut off the level. The level range ("L30-31", or the expected level on
questing steps) and the step count ("10/29") now sit in their own spot on the right of the bar, and only the
name is shortened with "..." when it is too long. "(second visit)" is shown as "(2nd)". The quest counts on
"Dungeon quests" and "Other quests" moved to the right side the same way.

dev29: the Back, < Dungeon and Dungeon > buttons are replaced by one Route button. It opens a list of the whole
route in order: the questing zones, every dungeon visit (Blackfathom Deeps 1st visit, 2nd visit, ...), class quests
and repeat stops, each with its level range and how many of its quests are done. The part you are on is marked
"You are here"; finished parts are dimmed with a green check. Click a part to jump to its first step: going back
brings back what you skipped (also for a dungeon you are above, like "< Dungeon" did), going ahead skips the steps
in between. Undo: right-click Done, the "Undo last jump" button in the list, or /dr back. /dr route opens the list.

dev30: less open-world questing. Between the Hall of Thanes and the Deadmines the route now only does the quest
chains that lead to dungeon quests. Quests that were there only for XP (for Humans and Night Elves in Westfall:
The People's Militia, The Killing Fields, Harvesting the Harvesters and others; for Dwarves and Gnomes in Loch
Modan) are gone. Instead, right after the Hall of Thanes you repeat the Hall of Thanes until a set point in
level 14 (for example "72% into level 14"), so you still reach the Deadmines at level 16.

dev31: "Next steps" now sits right under the current step, above the quest list.

dev32: a new arrow. It is a real 3D arrow (thick, rounded edges, glossy highlights, dark outline and a soft
shadow) lying flat and seen from behind, pre-rendered at 64 angles, so it turns like an arrow on the ground
instead of a flat picture spinning. It still goes from green (straight ahead) to red (behind you).
New image files (ArrowSheet.tga, ArrowSheetShine.tga): restart the game fully once, /reload is not enough.

dev33: the arrow is now crystal glass: cut facets, strong colour you can partly see through, sharp
highlights and bright edges. Restart the game fully once so the new pictures load.

dev34: the arrow follows your reference picture: a cursor-style glass arrow (long head, swept-back barbs,
short stem) with thick rounded glass edges, deep colour inside, bright coloured rims and a light streak down
the middle. Restart the game fully once so the new pictures load.

dev35: the Route list has pictures. Every row has its own painted banner inspired by the place: Hall of Thanes
pillars and lanterns, the Deadmines ship, the Stockade bars, Gnomeregan gears and green glow, Dalaran's violet
dome, Scarlet Monastery, Zul'Farrak's pyramid, Blackrock lava and more, plus the questing zones (Elwynn,
Westfall, Dun Morogh, Loch Modan, Teldrassil), repeat stops and class quests. All drawn for this addon.
New image file (RouteArt.tga): restart the game fully once.

dev36: new Route list pictures. Each place is now a small 3D scene with real light, shadows, mist and glow
(Hall of Thanes colonnade, the Deadmines ship in its cove, Gnomeregan's gears in toxic light, Dalaran's
spires, Scarlet Monastery at sunset, Shadowfang Keep under the moon and more). All made for this addon.
Restart the game fully once so the new picture loads.

dev37: the Route list no longer shows a second "Repeat the best dungeon (14-15)" after the Deadmines for
Humans, Dwarves, Gnomes and Night Elves (their plan already repeats the Hall of Thanes before Westfall).

dev38: the arrow knows the fastest way. When a flight path, boat, the Deeprun Tram or a portal gets you to the
step faster than walking, the arrow points to it and says what to do, for example "Fly from Stormwind to
Sentinel Hill" or "Take the boat from Auberdine to Menethil Harbor". At the flight master it says who to talk to
and where to fly; at a dock it says which boat to wait for. It only uses flight paths you know: open any flight
master's map once and Dungeon Route reads them (until then it assumes your home city's flight path).
Boats: Menethil-Auberdine, Menethil-Theramore, Auberdine-Rut'theran, Booty Bay-Ratchet. Portals: Darnassus-
Rut'theran and Auberdine-Stormwind. Alliance only for now. New file: restart the game fully once.

dev39: repeat stops in the Route list name the dungeon ("Repeat The Deadmines") and show its picture, picked for
your level or the stop's level (your own measured runs first, then mob levels).

dev40: classes without the Paladin's Verigan's Fist stop no longer get two repeat stops in a row (17-20 and
20-21); they are one stop, 17-21.

dev41: the Route list looks like the game's dungeon journal: bigger cards with the name in gold at the top, quests
at the top right, the level range at the bottom. Dungeons show the game's own dungeon pictures (read from the
journal in your game client, nothing copied into the addon); other rows keep Dungeon Route's own pictures.

dev42: Route cards use the game's own loading-screen paintings where the game client has them (for example the
Deadmines, Blackfathom Deeps, Gnomeregan, Shadowfang Keep, Scarlet Monastery; the questing zones get the Eastern
Kingdoms or Kalimdor painting). The addon only names those game files, nothing is copied. Places without a game
painting keep Dungeon Route's own pictures.

dev43: the arrow takes a flight, boat or tram whenever it is faster at all (before: only when it saved a fifth
of the time), so Stormwind to Westfall now sends you to the gryphon master. /dr travel shows which flight
paths the arrow knows and the times it compared.

dev44: also looks for the game's own loading-screen paintings of Forever's new dungeons (Hall of Thanes, Ruins of
Lordaeron, Excavation Site, Dalaran, Drowned City, Krol'dok, Alcaz, Blackmaw Hold, Shaper's Terrace) under their
likely file names; used only when the game has them.

dev45: Route cards without a game painting of their own (Hall of Thanes, Excavation Site, Dalaran, Drowned City,
Krol'dok, Alcaz Prison, Blackmaw Hold, Shaper's Terrace, class quests) show the game's painting of the continent
they are on, so every card uses the game's own art.

dev46: tidier picture lookup: one fixed game painting per dungeon (the guesses for Forever's new dungeons are gone,
they use the continent painting). /dr art shows which paintings your game client has.

dev47: class quests for every Alliance class and race, picked automatically from your character (class and race
are read from the game, nothing to set up). 34 new class stops (Succubus, Felhunter and Felsteed for warlocks,
Symbol of Life for paladins, the racial priest spells, Touch of Zanzil and Ravenholdt for rogues, bear and cat
form and Aquatic Form for night elf druids, Call of Water for shamans, mage robes and wands, warrior armour and
the Whirlwind weapon). A stop only shows when it is for your class, and race-only quests (Elune's Grace, Arcane
Feedback, Chastise, Contingency Plan...) only for that race. Made by tools/dev47/class_legs.py from QuestieDB.

dev48: the Route list's level ranges now follow the route: each card starts where the one before it ended
(lead-up quests included) and ends where you will be after it, so there are no jumps any more
(Repeat Deadmines 17-21 -> Blackfathom Deeps 21-23 -> Stockade 23-25 ...). Before, a dungeon card showed the
levels of the dungeon's own quests. Class quests under level 16 (bear form, Symbol of Life...) now sit in the
starting-zone part where their level fits instead of after the Deadmines. New "Skip starting zone" button at
the bottom of the Route list (and /dr skipstart) for characters that levelled another way: skips only the
starting-zone questing; Hall of Thanes and Deadmines quests stay. Undo takes it back.

dev49: every class quest gets its own row in the Route list. Class quests done in the middle of a questing
part or a dungeon (Hunter pet taming in Elwynn Forest, Warlock Orb of Soran'ruk in Blackfathom Deeps) show
as "Hunter: Training the Beast - Class quest in Elwynn Forest" right after that part, with their own levels
and step count; click one to jump to its first open step. The steps stay where they were, batched with the
zone's quests. "Skip starting zone" now keeps class quests too. Repeat stops you reach already at their level
are no longer listed.

dev50: the window keeps its header where you put it. It is now always held by its top edge and grows
downward; before, after a drag low on the screen it hung from its bottom edge (and a long list was pushed up
to stay on screen), so the header jumped when the route changed length. A long list may now run off the
bottom of the screen; only the header has to stay on it. Positions saved before are converted once.

dev51: the window's header names a repeat stop after the dungeon it picks ("Repeat The Deadmines", like the
Route list) instead of the cut-off "Level up: repeat the be...", also in Next steps, and drops "Questing: ".
The header's level range is the same as the Route list card's.

dev52: a repeat target within a tenth of a whole level is rounded to that level: "Repeat The Hall of Thanes
until level 15" instead of "until 98% into level 14" (a few hundred XP difference).

dev53: a repeat stop you have not measured yet now also says roughly how many runs it takes: "Estimate: about
4 runs (~3000 XP each)". The estimate is the kill-XP model (60% of Classic) minus 20% on purpose, so it rather
says one run too many. Once /dr runs has your own runs, your measured XP is used instead.

dev54: class quests done inside a questing part or a dungeon are no longer separate rows (their levels looked
out of order under "Elwynn Forest 1-12"). The card says "Including Hunter quests" under its name instead, and
its tooltip lists each class quest chain with its steps done.

dev55: boats as WoW: Forever has them: Stormwind Harbor <-> Auberdine (was taken as a portal), Menethil Harbor
<-> Southshore and Southshore <-> Auberdine are new; Menethil <-> Auberdine and Menethil <-> Theramore stay.
The Southshore dock position is a guess from the town until checked in game.
