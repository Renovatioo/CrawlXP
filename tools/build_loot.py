"""Builds CrawlXP's Data_Loot.lua (bosses and their own drops per route dungeon) from forever-db
(https://github.com/foreverfraddons/forever-db, GPL-3.0; drop counts CC BY-SA 4.0).
Reads forever-db's Lua files as TEXT only (never runs them). Usage: build_loot.py <forever-db dir> <out.lua>
Rules (user: keep it simple, no drop percentages):
- a dungeon's creatures: spawned on its instance map, or put inside it by forever-db's `ind` table;
- an item is a creature's own drop if it is green or better, not a world drop, and at most 3 creatures drop it;
- a creature is listed (as a boss) when a drop only it has comes at least 8% of the time (trash with a rare drop of
  its own is left out); no percentages are written out."""
import re, sys, json, os

SRC, OUT = sys.argv[1], sys.argv[2]
FILES = ["ForeverDB.lua", "ForeverDB_2.lua", "ForeverDB_3.lua", "ForeverDB_5.lua"]
texts = [open(os.path.join(SRC, "ForeverDB", f), encoding="utf-8").read() for f in FILES]

def section(name):
    out = {}
    for txt in texts:
        for m in re.finditer(r";\(function\(\) local t = D\.%s\n(.*?)\nend\)\(\)" % name, txt, re.S):
            for line in m.group(1).split("\n"):
                mm = re.match(r't\[("?[\w]+"?)\]=(.*)$', line)
                if mm: out[mm.group(1).strip('"')] = mm.group(2)
    return out

def lstr(s):
    m = re.match(r'\{?"((?:[^"\\]|\\.)*)"', s)
    return m.group(1).replace('\\"', '"').replace("\\\\", "\\") if m else None

npc, item, drop, world, spw, ind = (section(n) for n in ("npc", "item", "drop", "world", "spw", "ind"))
m_ = re.search(r'build="([\d-]+)"', texts[0]); meta = m_.group(1) if m_ else "unknown"

def after_name(s):
    m = re.match(r'\{?"(?:[^"\\]|\\.)*",?(.*)$', s)
    return m.group(1).rstrip("}").split(",") if m else []

def npc_info(cid):
    s = npc.get(str(cid))
    if not s: return None, None
    name = lstr(s)
    rest = after_name(s)
    lv = rest[1] if len(rest) > 1 else "nil"
    return name, (int(lv) if lv.lstrip("-").isdigit() else None)

def item_info(iid):
    s = item.get(str(iid))
    if not s: return None, None
    name = lstr(s)
    if not name: return None, None
    rest = after_name(s)
    q = int(rest[0]) if rest and rest[0].lstrip("-").isdigit() else None
    return name, q

bymob, nsrc = {}, {}
for it, v in drop.items():
    nums = [int(x) for x in re.findall(r"-?\d+", v)]
    pairs = [(nums[i], nums[i + 1]) for i in range(0, len(nums) - 1, 2)]
    nsrc[int(it)] = len(pairs)
    for c, ch in pairs: bymob.setdefault(c, []).append((int(it), ch))

# our route's dungeons: instance map ids (Classic) and forever-db area ids (new dungeons)
DUNGEONS = {
    "Ragefire Chasm": ([389], [2437]), "Wailing Caverns": ([43], [718]), "The Deadmines": ([36], [1581]),
    "Shadowfang Keep": ([33], [209]), "Blackfathom Deeps": ([48], [719]), "The Stockade": ([34], [717]),
    "Gnomeregan": ([90], [133, 721]), "Razorfen Kraul": ([47], [491, 1717]), "Scarlet Monastery": ([189], [796]),
    "Razorfen Downs": ([129], [722]), "Uldaman": ([70], [1337, 1517]), "Zul'Farrak": ([209], [978, 1176]),
    "Maraudon": ([349], [2100]), "Sunken Temple": ([109], [1417, 1477]), "Blackrock Depths": ([230], [1584, 1585]),
    "Blackrock Spire": ([229], [1583]), "Dire Maul": ([429], [2557]),
    "City of Dalaran": ([], [16544]), "The Drowned City": ([], [16550]), "Blackmaw Hold": ([], [16554]),
    "Ruins of Lordaeron": ([], [16611]), "Alcaz Prison": ([], [16620]), "The Shaper's Terrace": ([], [16667]),
    "Excavation Site: Wetlands": ([], [16732]), "Krol'dok Stronghold": ([], [16842]), "The Hall of Thanes": ([], [16919]),
}
inmap = {}
for key, v in spw.items():
    if not key.startswith("c"): continue
    for m in re.findall(r"\{(-?\d+),", v): inmap.setdefault(int(m), set()).add(int(key[1:]))
inarea = {}
for key, v in ind.items():
    if not key.startswith("c"): continue
    for a in re.findall(r"\d+", v): inarea.setdefault(int(a), set()).add(int(key[1:]))

# boss pictures: model (display) ids from cMaNGOS classic-db (GPL-3.0), made once by tools/boss_models.py and kept
# next to this script (Classic bosses; Forever's new ones have none yet and get a placeholder in game)
MODELS = {}
_mp = os.path.join(os.path.dirname(os.path.abspath(__file__)), "boss_models.json")
if os.path.exists(_mp): MODELS = {int(k): v for k, v in json.load(open(_mp)).items()}
MIN_CHANCE = 800  # 8%, in forever-db's units (chance x 10000)
out, stats = {}, {}
for dname, (maps, areas) in DUNGEONS.items():
    mobs = set()
    for m in maps: mobs |= inmap.get(m, set())
    for a in areas: mobs |= inarea.get(a, set())
    bosses = []
    for c in mobs:
        own, best = [], 0
        for it, ch in bymob.get(c, []):
            n, q = item_info(it)
            if not n or q is None or q < 2 or str(it) in world or nsrc.get(it, 99) > 3: continue
            own.append((it, n, q))
            if nsrc.get(it) == 1: best = max(best, ch, 1)  # only an item no other creature drops makes it a boss
        # a boss: one of its own drops comes often (trash with a rare drop of its own is left out)
        # Forever's new dungeons have few recorded kills yet (chance 0 = unknown): there every creature forever-db
        # puts inside with a drop of its own counts
        if own and (best >= MIN_CHANCE or (not maps and best >= 1)):
            name, lv = npc_info(c)
            if not name: continue
            own.sort(key=lambda x: (-x[2], x[1]))
            bosses.append((lv or 0, name, c, own))
    bosses.sort(key=lambda b: (b[0], b[1]))
    out[dname] = bosses
    stats[dname] = (len(bosses), sum(len(b[3]) for b in bosses))

def q(s): return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'
lines = ["-- Generated by tools/build_loot.py from forever-db (https://github.com/foreverfraddons/forever-db), build %s." % meta,
         "-- Do not edit: rebuild with the script. Bosses and their own drops (green or better) per route dungeon:",
         "-- { boss name, npc id, level, { {item id, name, quality}, ... }, model id (cMaNGOS classic-db, GPL-3.0; 0 = none) }",
         "-- Data: forever-db, GPL-3.0 (drop data partly CC BY-SA 4.0); names are Blizzard's game data. See Licenses/.",
         "local _, ns = ...", "ns.LOOT_BUILD = %s" % q(meta), "ns.LOOT = {"]
for dname in DUNGEONS:
    lines.append("  [%s] = {" % q(dname))
    for lv, name, c, own in out[dname]:
        items = ",".join("{%d,%s,%d}" % (it, q(n), qq) for it, n, qq in own)
        lines.append("    {%s,%d,%d,{%s},%d}," % (q(name), c, lv, items, MODELS.get(c, 0)))
    lines.append("  },")
lines.append("}")
for d, (b, i) in stats.items(): print(f"{d}: {b} bosses, {i} items")
total = sum(b for b, _ in stats.values())
# sanity check before writing: if forever-db's layout changed and little was read, keep the old file
if total < 150 or sum(1 for b, _ in stats.values() if b > 0) < 20:
    sys.exit("only %d bosses read: forever-db's layout may have changed; %s left as it was" % (total, OUT))
open(OUT, "w", encoding="utf-8").write("\n".join(lines) + "\n")
print("wrote %s: %d bosses, build %s" % (OUT, total, meta))
