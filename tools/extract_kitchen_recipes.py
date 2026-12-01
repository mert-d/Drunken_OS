#!/usr/bin/env python3
"""
Extract Farmer's Delight, Ars Delight, and Vanilla Smoking culinary recipes
from a Minecraft modpack directory into CC:Tweaked textutils.unserialize Lua DB
(data/kitchen_recipes_default.db) for Drunken Bites v2 Automated Kitchen.
Uses Python 3 standard library only.
"""

import argparse
import json
import re
import sys
import zipfile
from pathlib import Path

RECIPE_PATH_RE = re.compile(r"^data/([^/]+)/recipes?/(.+)\.json$")
MOD_ID_RE = re.compile(r'modId\s*=\s*"([^"]+)"')

# Built-in Farmer's Delight container remainders when omitted from JSON
FD_IMPLICIT_BOTTLE_ITEMS = {
    "farmersdelight:apple_cider",
    "farmersdelight:hot_cocoa",
    "farmersdelight:glow_berry_custard",
    "farmersdelight:melon_juice",
}
FD_NO_CONTAINER_ITEMS = {
    "farmersdelight:cabbage_rolls",
    "farmersdelight:dumplings",
}

TURTLE_SLOT_MAP = (
    (1, 2, 3),
    (5, 6, 7),
    (9, 10, 11),
)

MA_CULINARY_RESULTS = {
    "minecraft:apple", "minecraft:beef", "minecraft:beetroot", "minecraft:brown_mushroom",
    "minecraft:carrot", "minecraft:chicken", "minecraft:cocoa_beans", "minecraft:cod",
    "minecraft:egg", "minecraft:honey_bottle", "minecraft:ink_sac", "minecraft:kelp",
    "minecraft:melon", "minecraft:milk_bucket", "minecraft:mutton", "minecraft:porkchop",
    "minecraft:potato", "minecraft:pumpkin", "minecraft:rabbit", "minecraft:red_mushroom",
    "minecraft:salmon", "minecraft:sugar_cane", "minecraft:wheat",
}

NON_CULINARY_CUTTING_KEYWORDS = (
    "_bark", "tree_bark", "planks", "_log", "_wood", "_stem", "_hyphae", "brick", "clay_ball",
    "leather", "boots", "helmet", "chestplate", "leggings", "saddle",
    "horse_armor", "_wool", "_carpet", "_dye", "scute", "amethyst", "quartz",
    "cobblestone", "deepslate", "tuff", "calcite", "gravel", "flint", "nautilus_shell",
    "_sign", "_door", "_trapdoor", "_boat", "_raft", "canvas",
    "straw", "rope", "wild_",
)

VANILLA_SMOKING_RECIPES = [
    ("minecraft:cooked_beef", "minecraft:beef"),
    ("minecraft:cooked_chicken", "minecraft:chicken"),
    ("minecraft:cooked_porkchop", "minecraft:porkchop"),
    ("minecraft:cooked_mutton", "minecraft:mutton"),
    ("minecraft:cooked_rabbit", "minecraft:rabbit"),
    ("minecraft:cooked_cod", "minecraft:cod"),
    ("minecraft:cooked_salmon", "minecraft:salmon"),
    ("minecraft:baked_potato", "minecraft:potato"),
    ("minecraft:dried_kelp", "minecraft:kelp"),
]

NON_CULINARY_SMOKING_KEYWORDS = (
    "sponge", "charcoal", "rubber", "plastic", "ingot", "dye", "lime",
    "slime", "brick", "terracotta", "glass", "leather", "rotten_flesh",
)


def lua_quote(s):
    escaped = (
        str(s)
        .replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
        .replace("\r", "\\r")
    )
    return f'"{escaped}"'


def humanize_item_id(item_id):
    short = str(item_id).split(":", 1)[-1]
    words = [w for w in short.replace("-", "_").split("_") if w]
    return " ".join(w[:1].upper() + w[1:] for w in words) if words else str(item_id)


def normalize_ingredient(spec):
    if isinstance(spec, str):
        return spec
    if isinstance(spec, dict):
        if "tag" in spec and isinstance(spec["tag"], str):
            return "#" + spec["tag"]
        if "item" in spec and isinstance(spec["item"], str):
            return spec["item"]
        if "ingredient" in spec:
            return normalize_ingredient(spec["ingredient"])
        if "ingredients" in spec:
            return normalize_ingredient(spec["ingredients"])
    if isinstance(spec, list) and spec:
        for entry in spec:
            if isinstance(entry, dict) and "tag" in entry and isinstance(entry["tag"], str):
                return "#" + entry["tag"]
        for entry in spec:
            resolved = normalize_ingredient(entry)
            if resolved:
                return resolved
    return None


def extract_result(res_obj):
    if isinstance(res_obj, str):
        return res_obj, 1
    if isinstance(res_obj, dict):
        if "item" in res_obj and isinstance(res_obj["item"], dict):
            inner = res_obj["item"]
            rid = inner.get("id") or inner.get("item")
            cnt = int(inner.get("count") or res_obj.get("count") or 1)
            return rid, max(1, cnt)
        item_id = res_obj.get("id") or res_obj.get("item")
        count = int(res_obj.get("count") or 1)
        return item_id, max(1, count)
    return None, 1


def discover_installed_mod_ids(mods_dir: Path):
    if not mods_dir.is_dir():
        return None
    jars = sorted(mods_dir.glob("*.jar"))
    if not jars:
        return None
    mod_ids = {"minecraft", "neoforge", "forge", "c"}
    for jar in jars:
        try:
            with zipfile.ZipFile(jar, "r") as zf:
                for toml_name in ("META-INF/neoforge.mods.toml", "META-INF/mods.toml"):
                    if toml_name in zf.namelist():
                        txt = zf.read(toml_name).decode("utf-8", errors="ignore")
                        for m in MOD_ID_RE.finditer(txt):
                            mod_ids.add(m.group(1))
        except Exception:
            pass
    return mod_ids


def check_mod_conditions(conds, installed_mods):
    if not installed_mods or not isinstance(conds, list):
        return True
    for cond in conds:
        if not isinstance(cond, dict):
            continue
        ctype = cond.get("type")
        if ctype in ("neoforge:mod_loaded", "forge:mod_loaded"):
            modid = cond.get("modid")
            if isinstance(modid, str) and modid not in installed_mods:
                return False
        elif ctype in ("neoforge:not", "forge:not"):
            inner = cond.get("value")
            if isinstance(inner, dict) and check_mod_conditions([inner], installed_mods):
                return False
        elif ctype in ("neoforge:and", "forge:and"):
            vals = cond.get("values")
            if isinstance(vals, list) and not check_mod_conditions(vals, installed_mods):
                return False
        elif ctype in ("neoforge:or", "forge:or"):
            vals = cond.get("values")
            if isinstance(vals, list) and vals:
                if not any(check_mod_conditions([v], installed_mods) for v in vals if isinstance(v, dict)):
                    return False
    return True


def is_installed_item_id(item_id, installed_mods):
    if not installed_mods or not isinstance(item_id, str) or ":" not in item_id:
        return True
    mod_ns = item_id.split(":", 1)[0].lstrip("#")
    return mod_ns in installed_mods


def infer_cooking_container(data, result_id):
    cont_raw = data.get("container")
    if cont_raw:
        cid, _ = extract_result(cont_raw)
        if cid:
            return cid
    if result_id in FD_NO_CONTAINER_ITEMS:
        return ""
    if result_id in FD_IMPLICIT_BOTTLE_ITEMS:
        return "minecraft:glass_bottle"
    if result_id.startswith("farmersdelight:"):
        return "minecraft:bowl"
    tab = str(data.get("recipe_book_tab") or "").lower()
    if tab == "drinks":
        return "minecraft:glass_bottle"
    return ""


def infer_menu_category(station, data, result_id):
    lid = result_id.lower()
    tab = str(data.get("recipe_book_tab") or "").lower()
    if station == "cutting_board":
        if any(k in lid for k in ("slice", "pie", "cake", "roll", "kelp", "cookie")):
            return "Tatli & Dilim"
        return "Hazirlik (Kesme)"
    if station == "smoking":
        return "Izgara & Tutsu"
    if tab == "drinks" or any(k in lid for k in ("cider", "cocoa", "tea", "juice", "jam", "jelly", "custard")):
        return "Icecek & Tatli"
    if any(k in lid for k in ("soup", "stew", "broth", "ramen", "noodle")):
        return "Corba & Yahni"
    return "Ana Yemekler"


def compute_default_price(station, total_count, container_id):
    if station == "cutting_board":
        return 8
    if station == "smoking":
        return 12
    base = 10 + total_count * 5
    if container_id:
        base += 3
    return min(60, base)


def parse_cooking_pot_recipe(data, installed_mods=None):
    if not check_mod_conditions(data.get("neoforge:conditions") or data.get("conditions"), installed_mods):
        return None
    raw_ings = data.get("ingredients")
    if not isinstance(raw_ings, list) or not raw_ings or len(raw_ings) > 6:
        return None
    res_id, res_cnt = extract_result(data.get("result"))
    if not res_id or not is_installed_item_id(res_id, installed_mods):
        return None
    if "dog_food" in res_id or "horse_feed" in res_id or "pet_food" in res_id:
        return None

    ingredients = {}
    total_count = 0
    for entry in raw_ings:
        matcher = normalize_ingredient(entry)
        if not matcher or not is_installed_item_id(matcher, installed_mods):
            return None
        ingredients[matcher] = ingredients.get(matcher, 0) + 1
        total_count += 1

    container = infer_cooking_container(data, res_id)
    cat = infer_menu_category("cooking_pot", data, res_id)
    return {
        "name": humanize_item_id(res_id),
        "result": res_id,
        "resultCount": res_cnt,
        "station": "cooking_pot",
        "category": cat,
        "price": compute_default_price("cooking_pot", total_count, container),
        "onMenu": True,
        "container": container,
        "totalCount": total_count,
        "ingredients": ingredients,
    }


def is_knife_tool(tool_spec):
    txt = json.dumps(tool_spec or {}).lower()
    return "knife" in txt or "knives" in txt


def is_culinary_cutting(base_ing, res_id):
    combined = (base_ing + " " + res_id).lower()
    for bad in NON_CULINARY_CUTTING_KEYWORDS:
        if bad in combined:
            return False
    return True


def parse_cutting_board_recipe(data, installed_mods=None):
    if not check_mod_conditions(data.get("neoforge:conditions") or data.get("conditions"), installed_mods):
        return None
    if not is_knife_tool(data.get("tool")):
        return None
    raw_ings = data.get("ingredients")
    if not isinstance(raw_ings, list) or len(raw_ings) != 1:
        return None
    base_ing = normalize_ingredient(raw_ings[0])
    if not base_ing or not is_installed_item_id(base_ing, installed_mods):
        return None

    raw_res = data.get("result")
    if not isinstance(raw_res, list) or not raw_res:
        return None
    res_id, res_cnt = extract_result(raw_res[0])
    if not res_id or not is_installed_item_id(res_id, installed_mods):
        return None
    if not is_culinary_cutting(base_ing, res_id):
        return None

    cat = infer_menu_category("cutting_board", data, res_id)
    on_menu = (cat == "Tatli & Dilim")
    return {
        "name": humanize_item_id(res_id),
        "result": res_id,
        "resultCount": res_cnt,
        "station": "cutting_board",
        "category": cat,
        "price": compute_default_price("cutting_board", 1, ""),
        "onMenu": on_menu,
        "container": "",
        "totalCount": 1,
        "ingredients": {base_ing: 1},
    }


def parse_smoking_recipe(data, installed_mods=None):
    if not check_mod_conditions(data.get("neoforge:conditions") or data.get("conditions"), installed_mods):
        return None
    ing_spec = data.get("ingredient")
    base_ing = normalize_ingredient(ing_spec)
    if not base_ing or not is_installed_item_id(base_ing, installed_mods):
        return None
    res_id, res_cnt = extract_result(data.get("result"))
    if not res_id or not is_installed_item_id(res_id, installed_mods):
        return None
    combined = (base_ing + " " + res_id).lower()
    for bad in NON_CULINARY_SMOKING_KEYWORDS:
        if bad in combined:
            return None

    return {
        "name": humanize_item_id(res_id),
        "result": res_id,
        "resultCount": res_cnt,
        "station": "smoking",
        "category": "Izgara & Tutsu",
        "price": compute_default_price("smoking", 1, ""),
        "onMenu": True,
        "container": "",
        "totalCount": 1,
        "ingredients": {base_ing: 1},
    }


def parse_craft_turtle_essence(recipe_id, data, installed_mods=None):
    if not recipe_id.startswith("mysticalagriculture:"):
        return None
    if not check_mod_conditions(data.get("neoforge:conditions") or data.get("conditions"), installed_mods):
        return None
    res_id, res_cnt = extract_result(data.get("result"))
    if res_id not in MA_CULINARY_RESULTS:
        return None

    grid = {}
    ingredients = {}
    total_count = 0
    rtype = str(data.get("type") or "")
    if "crafting_shaped" in rtype or isinstance(data.get("pattern"), list):
        pattern = data.get("pattern")
        key_map = data.get("key")
        if not isinstance(pattern, list) or not isinstance(key_map, dict):
            return None
        for r_idx, row in enumerate(pattern[:3]):
            for c_idx, ch in enumerate(str(row)[:3]):
                if ch != " " and ch in key_map:
                    m = normalize_ingredient(key_map[ch])
                    if not m:
                        return None
                    slot = TURTLE_SLOT_MAP[r_idx][c_idx]
                    grid[slot] = m
                    ingredients[m] = ingredients.get(m, 0) + 1
                    total_count += 1
    elif "crafting_shapeless" in rtype or isinstance(data.get("ingredients"), list):
        raw_ings = data.get("ingredients")
        flat_slots = [1, 2, 3, 5, 6, 7, 9, 10, 11]
        if not isinstance(raw_ings, list) or len(raw_ings) > 9:
            return None
        for idx, entry in enumerate(raw_ings):
            m = normalize_ingredient(entry)
            if not m:
                return None
            slot = flat_slots[idx]
            grid[slot] = m
            ingredients[m] = ingredients.get(m, 0) + 1
            total_count += 1
    else:
        return None

    if total_count == 0 or not any("essence" in k for k in ingredients):
        return None

    return {
        "name": humanize_item_id(res_id),
        "result": res_id,
        "resultCount": res_cnt,
        "station": "craft_turtle",
        "category": "Essence & Hazirlik",
        "price": 5,
        "onMenu": False,
        "container": "",
        "totalCount": total_count,
        "ingredients": ingredients,
        "grid": grid,
    }


def process_json(recipe_id, raw_bytes, raw_map, installed_mods):
    data = json.loads(raw_bytes.decode("utf-8-sig", errors="ignore"))
    if not isinstance(data, dict):
        return
    rtype = data.get("type")
    parsed = None
    if rtype == "farmersdelight:cooking":
        parsed = parse_cooking_pot_recipe(data, installed_mods)
    elif rtype == "farmersdelight:cutting":
        parsed = parse_cutting_board_recipe(data, installed_mods)
    elif rtype == "minecraft:smoking":
        parsed = parse_smoking_recipe(data, installed_mods)
    else:
        parsed = parse_craft_turtle_essence(recipe_id, data, installed_mods)
    if parsed:
        raw_map[f"{parsed['station']}::{recipe_id}"] = parsed


def dedupe_and_build_db(raw_map):
    by_sig = {}
    sig_to_rid = {}
    for rid, rec in raw_map.items():
        sig = (
            rec["station"],
            rec["result"] if rec["station"] == "craft_turtle" else "",
            rec.get("container", ""),
            tuple(sorted(rec["ingredients"].items())),
            tuple(sorted((rec.get("grid") or {}).items())),
        )
        if sig in sig_to_rid:
            del by_sig[sig_to_rid[sig]]
        sig_to_rid[sig] = rid
        by_sig[rid] = rec

    db = {}
    used = {}
    for rid in sorted(by_sig.keys()):
        rec = dict(by_sig[rid])
        base_key = f"craft:{rec['result']}" if rec["station"] == "craft_turtle" else rec["result"]
        n = used.get(base_key, 0) + 1
        used[base_key] = n
        final_key = base_key if n == 1 else f"{base_key}_{n}"
        if n > 1 and rec["station"] != "craft_turtle":
            rec["name"] = f"{rec['name']} #{n}"
        db[final_key] = rec
    return db


def format_lua_kitchen_db(db):
    lines = ["{"]
    keys = sorted(db.keys())
    for idx, key in enumerate(keys):
        rec = db[key]
        parts = [
            f"name={lua_quote(rec['name'])}",
            f"result={lua_quote(rec['result'])}",
        ]
        if int(rec.get("resultCount", 1)) != 1:
            parts.append(f"resultCount={int(rec['resultCount'])}")
        parts.append(f"station={lua_quote(rec['station'])}")
        parts.append(f"category={lua_quote(rec['category'])}")
        parts.append(f"price={int(rec['price'])}")
        parts.append(f"onMenu={'true' if rec.get('onMenu') else 'false'}")
        if rec.get("container"):
            parts.append(f"container={lua_quote(rec['container'])}")
        parts.append(f"totalCount={int(rec['totalCount'])}")
        ing_parts = [
            f"[{lua_quote(k)}]={int(v)}"
            for k, v in sorted(rec["ingredients"].items())
        ]
        parts.append("ingredients={" + ",".join(ing_parts) + "}")
        if rec.get("grid"):
            grid_parts = [
                f"[{int(s)}]={lua_quote(item)}"
                for s, item in sorted(rec["grid"].items())
            ]
            parts.append("grid={" + ",".join(grid_parts) + "}")
        comma = "," if idx < len(keys) - 1 else ""
        lines.append(f"  [{lua_quote(key)}]={{ " + ", ".join(parts) + f" }}{comma}")
    lines.append("}")
    return "\n".join(lines) + "\n"


BUILTIN_KITCHEN_PREP_CRAFT = [
    ("craft::minecraft:sugar", {
        "name": "Sugar", "result": "minecraft:sugar", "resultCount": 1,
        "station": "craft_turtle", "category": "Essence & Hazirlik", "price": 5, "onMenu": False,
        "container": "", "totalCount": 1,
        "ingredients": {"minecraft:sugar_cane": 1},
        "grid": {1: "minecraft:sugar_cane"},
    }),
    ("craft::minecraft:bread", {
        "name": "Bread", "result": "minecraft:bread", "resultCount": 1,
        "station": "craft_turtle", "category": "Essence & Hazirlik", "price": 5, "onMenu": False,
        "container": "", "totalCount": 3,
        "ingredients": {"minecraft:wheat": 3},
        "grid": {1: "minecraft:wheat", 2: "minecraft:wheat", 3: "minecraft:wheat"},
    }),
    ("craft::farmersdelight:wheat_dough", {
        "name": "Wheat Dough", "result": "farmersdelight:wheat_dough", "resultCount": 3,
        "station": "craft_turtle", "category": "Essence & Hazirlik", "price": 5, "onMenu": False,
        "container": "", "totalCount": 4,
        "ingredients": {"#c:crops/wheat": 3, "#c:eggs": 1},
        "grid": {1: "#c:crops/wheat", 2: "#c:crops/wheat", 3: "#c:crops/wheat", 5: "#c:eggs"},
    }),
    ("craft::farmersdelight:milk_bottle", {
        "name": "Milk Bottle", "result": "farmersdelight:milk_bottle", "resultCount": 4,
        "station": "craft_turtle", "category": "Essence & Hazirlik", "price": 5, "onMenu": False,
        "container": "", "totalCount": 5,
        "ingredients": {"minecraft:milk_bucket": 1, "minecraft:glass_bottle": 4},
        "grid": {
            1: "minecraft:milk_bucket", 2: "minecraft:glass_bottle",
            3: "minecraft:glass_bottle", 5: "minecraft:glass_bottle", 6: "minecraft:glass_bottle"
        },
    }),
]


def extract_kitchen_recipes(modpack_dir: Path):
    mods_dir = modpack_dir / "mods"
    installed_mods = discover_installed_mod_ids(mods_dir)
    raw_map = {}

    for rk, rec in BUILTIN_KITCHEN_PREP_CRAFT:
        raw_map[rk] = dict(rec)

    for res_id, ing_id in VANILLA_SMOKING_RECIPES:
        raw_map[f"smoking::minecraft:{res_id.split(':')[1]}"] = {
            "name": humanize_item_id(res_id),
            "result": res_id,
            "resultCount": 1,
            "station": "smoking",
            "category": "Izgara & Tutsu",
            "price": 12,
            "onMenu": True,
            "container": "",
            "totalCount": 1,
            "ingredients": {ing_id: 1},
        }

    if mods_dir.is_dir():
        for jar in sorted(mods_dir.glob("*.jar")):
            try:
                with zipfile.ZipFile(jar, "r") as zf:
                    for member in sorted(zf.namelist()):
                        m = RECIPE_PATH_RE.match(member)
                        if not m:
                            continue
                        rid = f"{m.group(1)}:{m.group(2)}"
                        try:
                            process_json(rid, zf.read(member), raw_map, installed_mods)
                        except Exception:
                            pass
            except Exception:
                pass

    for sub in (modpack_dir / "datapacks", modpack_dir / "kubejs" / "data"):
        if sub.is_dir():
            for jp in sorted(sub.rglob("*.json")):
                if "/recipe" not in str(jp):
                    continue
                try:
                    parts = jp.parts
                    di = max(i for i, x in enumerate(parts) if x == "data")
                    rel = parts[di + 1 :]
                    if len(rel) >= 3 and rel[1] in ("recipe", "recipes"):
                        rid = f"{rel[0]}:" + "/".join(rel[2:])[:-5]
                        process_json(rid, jp.read_bytes(), raw_map, installed_mods)
                except Exception:
                    pass

    return dedupe_and_build_db(raw_map)


def main():
    parser = argparse.ArgumentParser(description="Extract Drunken Bites Kitchen recipes into Lua DB.")
    parser.add_argument("--modpack-dir", required=True)
    parser.add_argument("--output", default="data/kitchen_recipes_default.db")
    args = parser.parse_args()

    modpack_dir = Path(args.modpack_dir)
    if not modpack_dir.is_dir():
        print(f"ERROR: Modpack dir not found: {modpack_dir}", file=sys.stderr)
        return 1

    db = extract_kitchen_recipes(modpack_dir)
    text = format_lua_kitchen_db(db)
    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(text, encoding="utf-8")

    by_st = {}
    for r in db.values():
        by_st[r["station"]] = by_st.get(r["station"], 0) + 1
    print(f"Exported {len(db)} kitchen recipes -> {out_path} ({len(text.encode('utf-8'))} bytes) | {by_st}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
