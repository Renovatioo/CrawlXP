"""Model (creature display) ids for CrawlXP's bosses, from cMaNGOS classic-db (GPL-3.0, Full_DB/*.sql.gz),
read as text. Usage: boss_models.py <classic-db dir> <Data_Loot.lua> -> prints a JSON {npcId: displayId}."""
import gzip, glob, re, sys, json, os
db, loot = sys.argv[1], sys.argv[2]
want = set(int(x) for x in re.findall(r'^\s*\{"(?:[^"\\]|\\.)*",(\d+),', open(loot, encoding="utf-8").read(), re.M))
sql = glob.glob(os.path.join(db, "Full_DB", "*.sql.gz"))[0]
models = {}
with gzip.open(sql, "rt", encoding="utf-8", errors="replace") as f:
    on = False
    for line in f:
        if line.startswith("INSERT INTO `creature_template` VALUES"): on = True
        elif on and line.startswith("INSERT INTO"): on = False
        if not on: continue
        for m in re.finditer(r"\((\d+),'(?:[^'\\]|\\.)*',(?:NULL|'(?:[^'\\]|\\.)*'),\d+,\d+,(\d+),", line):
            e = int(m.group(1))
            if e in want and int(m.group(2)) > 0: models[e] = int(m.group(2))
print(json.dumps(models))
print("found %d of %d" % (len(models), len(want)), file=sys.stderr)
