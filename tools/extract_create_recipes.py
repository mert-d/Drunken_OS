#!/usr/bin/env python3
"""
Extract Create Mechanical Crafting ("create:mechanical_crafting"),
Create Sequenced Assembly ("create:sequenced_assembly"), and
Create Basin Mixing ("create:mixing") recipes
from a Minecraft modpack directory (mods/*.jar, datapacks/, kubejs/data/, saves/*/datapacks/)
into CC: Tweaked textutils.unserialize-compatible Lua table databases.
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


def normalize_ingredient(spec):
    """Resolve an ingredient JSON spec into an exact item ID or '#tag' matcher."""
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


def normalize_fluid(spec):
    """Resolve a NeoForge/Create fluid ingredient JSON spec into a fluid ID or '#tag'."""
    if isinstance(spec, str):
        return spec
    if isinstance(spec, dict):
        if "fluid" in spec and isinstance(spec["fluid"], str):
            return spec["fluid"]
        if "tag" in spec and isinstance(spec["tag"], str):
            return "#" + spec["tag"]
        if "fluidTag" in spec and isinstance(spec["fluidTag"], str):
            return "#" + spec["fluidTag"]
        if "fluids" in spec:
            return normalize_fluid(spec["fluids"])
    if isinstance(spec, list) and spec:
        for entry in spec:
            resolved = normalize_fluid(entry)
            if resolved:
                return resolved
    return None


def extract_result(res_obj):
    """Support both MC 1.21.1 ({id, count}) and MC 1.20 ({item, count}) result objects."""
    if isinstance(res_obj, str):
        return res_obj, 1
    if isinstance(res_obj, dict):
        item_id = res_obj.get("id") or res_obj.get("item")
        count = int(res_obj.get("count") or 1)
        return item_id, max(1, count)
    return None, 1


def compute_primary_chance(results_list):
    """Calculate primary result probability from Create ProcessingOutput weights/chances."""
    if not isinstance(results_list, list) or not results_list:
        return 1.0
    first = results_list[0]
    if len(results_list) == 1:
        if isinstance(first, dict) and "chance" in first:
            c = float(first["chance"])
            return round(c, 4) if c <= 1.0 else 1.0
        return 1.0

    weights = []
    for entry in results_list:
        if isinstance(entry, dict) and "chance" in entry:
            weights.append(max(0.0, float(entry["chance"])))
        else:
            weights.append(1.0)
    total_w = sum(weights)
    if total_w <= 0.0:
        return 1.0
    if total_w <= 1.0001:
        return round(weights[0], 4)
    return round(weights[0] / total_w, 4)


def humanize_item_id(item_id):
    short = str(item_id).split(":", 1)[-1]
    words = [w for w in short.replace("-", "_").split("_") if w]
    return " ".join(w[:1].upper() + w[1:] for w in words) if words else str(item_id)


def lua_quote(s):
    escaped = (
        str(s)
        .replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
        .replace("\r", "\\r")
    )
    return f'"{escaped}"'


def parse_mechanical_recipe(data, max_width, max_height):
    pattern = data.get("pattern")
    key_map = data.get("key")
    if not isinstance(pattern, list) or not pattern or not isinstance(key_map, dict):
        return None, "invalid_pattern"

    height = len(pattern)
    width = max((len(str(row)) for row in pattern), default=0)
    if height > max_height or width > max_width:
        return None, f"oversized:{width}x{height}"

    result_id, result_count = extract_result(data.get("result"))
    if not result_id:
        return None, "missing_result"

    layout = {}
    ingredients = {}
    total_count = 0

    for r_idx, row in enumerate(pattern):
        row_str = str(row)
        for c_idx, ch in enumerate(row_str):
            if ch == " ":
                continue
            spec = key_map.get(ch)
            matcher = normalize_ingredient(spec)
            if not matcher:
                return None, f"unresolved_key:{ch}"
            slot_idx = r_idx * max_width + c_idx + 1
            layout[slot_idx] = matcher
            ingredients[matcher] = ingredients.get(matcher, 0) + 1
            total_count += 1

    if total_count == 0:
        return None, "empty_pattern"

    return {
        "name": humanize_item_id(result_id),
        "result": result_id,
        "resultCount": result_count,
        "totalCount": total_count,
        "ingredients": ingredients,
        "layout": layout,
    }, None


def is_installed_item_id(item_id, installed_mods):
    if not installed_mods or not isinstance(item_id, str) or ":" not in item_id:
        return True
    mod_ns = item_id.split(":", 1)[0].lstrip("#")
    return mod_ns in installed_mods


def parse_sequenced_recipe(data, installed_mods=None):
    if not check_mod_conditions(data.get("neoforge:conditions") or data.get("conditions"), installed_mods):
        return None, "unmet_mod_condition"

    base_ing = normalize_ingredient(data.get("ingredient"))
    if not base_ing:
        return None, "missing_base_ingredient"

    trans_raw = data.get("transitional_item") or data.get("transitionalItem")
    trans_id, _ = extract_result(trans_raw)
    if not trans_id:
        return None, "missing_transitional_item"

    results_list = data.get("results")
    if not isinstance(results_list, list) or not results_list:
        return None, "missing_results"
    result_id, result_count = extract_result(results_list[0])
    if not result_id:
        return None, "missing_result_id"
    if not is_installed_item_id(result_id, installed_mods):
        return None, "uninstalled_result_mod"

    loops = max(1, int(data.get("loops") or 1))
    chance = compute_primary_chance(results_list)

    seq_raw = data.get("sequence")
    if not isinstance(seq_raw, list) or not seq_raw:
        return None, "empty_sequence"

    ingredients = {base_ing: 1}
    total_count = 1
    sequence = []

    for step in seq_raw:
        if not isinstance(step, dict):
            return None, "invalid_step"
        stype = str(step.get("type") or "")
        step_ings = step.get("ingredients") or []

        if stype == "create:deploying":
            if len(step_ings) < 2:
                return None, "deploying_missing_held_item"
            held_matcher = normalize_ingredient(step_ings[1])
            if not held_matcher:
                return None, "deploying_unresolved_item"
            keep_held = bool(step.get("keep_held_item") or step.get("keepHeldItem"))
            step_entry = {"type": "deploying", "item": held_matcher}
            if keep_held:
                step_entry["keepHeldItem"] = True
            else:
                ingredients[held_matcher] = ingredients.get(held_matcher, 0) + loops
                total_count += loops
            sequence.append(step_entry)

        elif stype == "create:pressing":
            sequence.append({"type": "pressing"})

        elif stype == "create:cutting":
            sequence.append({"type": "cutting"})

        elif stype == "create:filling":
            fluid_spec = step_ings[1] if len(step_ings) >= 2 else None
            if fluid_spec is None:
                f_ings = step.get("fluidIngredients") or step.get("fluid_ingredients") or []
                fluid_spec = f_ings[0] if f_ings else None
            fluid_id = normalize_fluid(fluid_spec)
            if not fluid_id:
                return None, "filling_unresolved_fluid"
            fluid_amt = max(1, int(fluid_spec.get("amount") or 1000)) if isinstance(fluid_spec, dict) else 1000
            sequence.append({"type": "filling", "fluid": fluid_id, "amount": fluid_amt})

        else:
            return None, f"unsupported_step:{stype}"

    return {
        "name": humanize_item_id(result_id),
        "result": result_id,
        "resultCount": result_count,
        "chance": chance,
        "baseIngredient": base_ing,
        "transitionalItem": trans_id,
        "loops": loops,
        "totalCount": total_count,
        "ingredients": ingredients,
        "sequence": sequence,
    }, None


def parse_standalone_depot_recipe(data, rtype, installed_mods=None):
    """Extract 1-step Create Depot recipes (deploying, item_application, filling, pressing)."""
    if not check_mod_conditions(data.get("neoforge:conditions") or data.get("conditions"), installed_mods):
        return None, "unmet_mod_condition"

    raw_ings = data.get("ingredients") or []
    raw_fluid_ings = data.get("fluid_ingredients") or data.get("fluidIngredients") or []
    results_list = data.get("results")
    if not isinstance(results_list, list) or not results_list:
        return None, "missing_results"

    for obj in list(raw_ings) + list(raw_fluid_ings) + list(results_list):
        if isinstance(obj, dict) and "components" in obj:
            return None, "component_nbt_specific"

    result_id, result_count = extract_result(results_list[0])
    if not result_id:
        return None, "missing_result_id"
    if not is_installed_item_id(result_id, installed_mods):
        return None, "uninstalled_result_mod"

    chance = compute_primary_chance(results_list)

    if rtype in ("create:deploying", "create:item_application"):
        if len(raw_ings) < 2:
            return None, "deploying_missing_held_item"
        base_ing = normalize_ingredient(raw_ings[0])
        held_matcher = normalize_ingredient(raw_ings[1])
        if not base_ing or not held_matcher:
            return None, "deploying_unresolved_item"
        if held_matcher in ("#minecraft:axes", "minecraft:honeycomb", "minecraft:honeycomb_block"):
            return None, "skipped_wax_or_scrape"

        keep_held = bool(data.get("keep_held_item") or data.get("keepHeldItem"))
        ingredients = {base_ing: 1}
        total_count = 1
        step_entry = {"type": "deploying", "item": held_matcher}
        if keep_held:
            step_entry["keepHeldItem"] = True
        else:
            ingredients[held_matcher] = ingredients.get(held_matcher, 0) + 1
            total_count += 1
        sequence = [step_entry]

    elif rtype == "create:filling":
        if not raw_ings:
            return None, "filling_missing_base"
        base_ing = normalize_ingredient(raw_ings[0])
        fluid_spec = raw_ings[1] if len(raw_ings) >= 2 else (raw_fluid_ings[0] if raw_fluid_ings else None)
        fluid_id = normalize_fluid(fluid_spec)
        if not base_ing or not fluid_id:
            return None, "filling_unresolved"
        fluid_amt = max(1, int(fluid_spec.get("amount") or 1000)) if isinstance(fluid_spec, dict) else 1000
        ingredients = {base_ing: 1}
        total_count = 1
        sequence = [{"type": "filling", "fluid": fluid_id, "amount": fluid_amt}]

    elif rtype == "create:pressing":
        if len(raw_ings) != 1:
            return None, "pressing_invalid_ingredients"
        base_ing = normalize_ingredient(raw_ings[0])
        if not base_ing:
            return None, "pressing_unresolved_base"
        ingredients = {base_ing: 1}
        total_count = 1
        sequence = [{"type": "pressing"}]

    else:
        return None, f"unsupported_depot_type:{rtype}"

    return {
        "name": humanize_item_id(result_id),
        "result": result_id,
        "resultCount": result_count,
        "chance": chance,
        "baseIngredient": base_ing,
        "transitionalItem": "",
        "loops": 1,
        "totalCount": total_count,
        "ingredients": ingredients,
        "sequence": sequence,
    }, None


def check_mod_conditions(conds, installed_mods):
    """Evaluate basic neoforge:conditions when installed_mods set is populated."""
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


def is_fluid_ingredient_entry(entry):
    if not isinstance(entry, dict):
        return False
    if "amount" in entry or "fluid" in entry or "fluidTag" in entry or "fluids" in entry:
        return True
    return entry.get("type") in ("fluid_stack", "neoforge:single", "neoforge:compound_fluid")


def parse_basin_recipe(data, installed_mods=None, process_type="mixing"):
    if not check_mod_conditions(data.get("neoforge:conditions") or data.get("conditions"), installed_mods):
        return None, "unmet_mod_condition"

    heat_req = str(data.get("heat_requirement") or data.get("heatRequirement") or "none").lower()
    if heat_req not in ("none", "heated", "superheated"):
        return None, f"unsupported_heat:{heat_req}"

    raw_ings = data.get("ingredients")
    raw_fluid_ings = data.get("fluid_ingredients") or data.get("fluidIngredients") or []
    if not isinstance(raw_ings, list):
        raw_ings = []
    if not raw_ings and not raw_fluid_ings:
        return None, "empty_ingredients"

    raw_results = data.get("results")
    if not isinstance(raw_results, list) or not raw_results:
        return None, "missing_results"

    # Skip NBT/data-component-distinguished recipes (e.g. railways:paint RGB color blends, potions)
    for obj in list(raw_ings) + list(raw_fluid_ings) + list(raw_results):
        if isinstance(obj, dict) and "components" in obj:
            return None, "component_nbt_specific"

    ingredients = {}
    fluid_ingredients = {}
    total_count = 0

    for entry in raw_ings:
        if is_fluid_ingredient_entry(entry):
            fluid_id = normalize_fluid(entry)
            if not fluid_id:
                return None, "unresolved_fluid_ingredient"
            amt = max(1, int(entry.get("amount") or 1000))
            fluid_ingredients[fluid_id] = fluid_ingredients.get(fluid_id, 0) + amt
        else:
            matcher = normalize_ingredient(entry)
            if not matcher:
                return None, "unresolved_solid_ingredient"
            cnt = max(1, int(entry.get("count") or 1)) if isinstance(entry, dict) else 1
            ingredients[matcher] = ingredients.get(matcher, 0) + cnt
            total_count += cnt

    for f_entry in raw_fluid_ings:
        fluid_id = normalize_fluid(f_entry)
        if not fluid_id:
            return None, "unresolved_fluid_ingredient"
        amt = max(1, int(f_entry.get("amount") or 1000)) if isinstance(f_entry, dict) else 1000
        fluid_ingredients[fluid_id] = fluid_ingredients.get(fluid_id, 0) + amt

    if total_count == 0 and not fluid_ingredients:
        return None, "empty_ingredients"

    solid_results = []
    solid_result_index = {}
    fluid_results = {}

    for idx, res_obj in enumerate(raw_results):
        if isinstance(res_obj, dict) and "chance" in res_obj and idx > 0:
            if float(res_obj.get("chance") or 0.0) < 1.0:
                continue
        if isinstance(res_obj, dict) and (
            "fluid" in res_obj
            or ("amount" in res_obj and "count" not in res_obj and int(res_obj.get("amount") or 0) >= 25)
        ):
            f_id = res_obj.get("id") or res_obj.get("fluid")
            if not f_id:
                return None, "missing_fluid_result_id"
            f_amt = max(1, int(res_obj.get("amount") or 1000))
            fluid_results[f_id] = fluid_results.get(f_id, 0) + f_amt
        else:
            item_id, item_cnt = extract_result(res_obj)
            if isinstance(res_obj, dict) and "count" not in res_obj and "amount" in res_obj:
                item_cnt = max(1, int(res_obj.get("amount") or 1))
            if not item_id:
                return None, "missing_solid_result_id"
            if item_id in solid_result_index:
                solid_results[solid_result_index[item_id]]["count"] += item_cnt
            else:
                solid_result_index[item_id] = len(solid_results)
                solid_results.append({"item": item_id, "count": item_cnt})

    if not solid_results and not fluid_results:
        return None, "empty_results"

    primary_id = solid_results[0]["item"] if solid_results else sorted(fluid_results.keys())[0]

    return {
        "name": humanize_item_id(primary_id),
        "result": primary_id,
        "processType": process_type,
        "heatRequirement": heat_req,
        "totalCount": total_count,
        "ingredients": ingredients,
        "fluidIngredients": fluid_ingredients,
        "results": solid_results,
        "fluidResults": fluid_results,
    }, None


def process_raw_json(
    recipe_id, raw_bytes, max_width, max_height, mech_raw, seq_raw, basin_raw, stats, installed_mods=None
):
    data = json.loads(raw_bytes.decode("utf-8-sig", errors="ignore"))
    if not isinstance(data, dict):
        return
    rtype = data.get("type")
    if rtype == "create:mechanical_crafting":
        parsed, reason = parse_mechanical_recipe(data, max_width, max_height)
        if parsed:
            mech_raw[recipe_id] = parsed
        elif reason and reason.startswith("oversized:"):
            stats["skipped_oversized"].append((recipe_id, reason))
        else:
            stats["skipped_invalid"].append((recipe_id, reason))
    elif rtype == "create:sequenced_assembly":
        parsed, reason = parse_sequenced_recipe(data, installed_mods)
        if parsed:
            seq_raw[f"seq::{recipe_id}"] = parsed
        elif reason and reason.startswith("unsupported_step:"):
            stats["skipped_unsupported_seq"].append((recipe_id, reason))
        else:
            stats["skipped_invalid_seq"].append((recipe_id, reason))
    elif rtype in ("create:deploying", "create:item_application", "create:filling", "create:pressing"):
        parsed, reason = parse_standalone_depot_recipe(data, rtype, installed_mods)
        if parsed:
            seq_raw[f"depot::{recipe_id}"] = parsed
        else:
            stats["skipped_invalid_seq"].append((recipe_id, reason))
    elif rtype in ("create:mixing", "create:compacting"):
        proc_type = "compacting" if rtype == "create:compacting" else "mixing"
        parsed, reason = parse_basin_recipe(data, installed_mods, proc_type)
        if parsed:
            basin_raw[f"{proc_type}::{recipe_id}"] = parsed
        elif reason in ("component_nbt_specific", "unmet_mod_condition"):
            stats["skipped_filtered_basin"].append((recipe_id, reason))
        else:
            stats["skipped_invalid_basin"].append((recipe_id, reason))


def scan_zip_archive(
    archive_path, stats, mech_raw, seq_raw, basin_raw, max_width, max_height, installed_mods=None
):
    try:
        with zipfile.ZipFile(archive_path, "r") as zf:
            for member in sorted(zf.namelist()):
                m = RECIPE_PATH_RE.match(member)
                if not m:
                    continue
                namespace, rel_path = m.group(1), m.group(2)
                recipe_id = f"{namespace}:{rel_path}"
                try:
                    process_raw_json(
                        recipe_id,
                        zf.read(member),
                        max_width,
                        max_height,
                        mech_raw,
                        seq_raw,
                        basin_raw,
                        stats,
                        installed_mods,
                    )
                except Exception as exc:
                    stats["skipped_invalid"].append((recipe_id, str(exc)))
    except Exception as exc:
        stats["warnings"].append(f"Failed reading archive {archive_path}: {exc}")


def scan_open_datapack_dir(
    data_dir: Path, stats, mech_raw, seq_raw, basin_raw, max_width, max_height, installed_mods=None
):
    if not data_dir.is_dir():
        return
    for json_path in sorted(data_dir.rglob("*.json")):
        try:
            rel = json_path.relative_to(data_dir)
        except ValueError:
            continue
        parts = rel.parts
        if len(parts) < 3 or parts[1] not in ("recipe", "recipes"):
            continue
        namespace = parts[0]
        rel_recipe = "/".join(parts[2:])[:-5]
        recipe_id = f"{namespace}:{rel_recipe}"
        try:
            process_raw_json(
                recipe_id,
                json_path.read_bytes(),
                max_width,
                max_height,
                mech_raw,
                seq_raw,
                basin_raw,
                stats,
                installed_mods,
            )
        except Exception as exc:
            stats["skipped_invalid"].append((recipe_id, str(exc)))


def scan_datapacks_container(
    container_dir: Path, stats, mech_raw, seq_raw, basin_raw, max_width, max_height, installed_mods=None
):
    if not container_dir.is_dir():
        return
    for entry in sorted(container_dir.iterdir()):
        if entry.is_file() and entry.suffix.lower() == ".zip":
            stats["archives_scanned"] += 1
            scan_zip_archive(entry, stats, mech_raw, seq_raw, basin_raw, max_width, max_height, installed_mods)
        elif entry.is_dir():
            data_sub = entry / "data"
            if data_sub.is_dir():
                scan_open_datapack_dir(
                    data_sub, stats, mech_raw, seq_raw, basin_raw, max_width, max_height, installed_mods
                )


def build_final_db(raw_recipes):
    db = {}
    used_result_counts = {}

    for recipe_id in sorted(raw_recipes.keys()):
        rec = dict(raw_recipes[recipe_id])
        base_key = rec["result"]
        seq = used_result_counts.get(base_key, 0) + 1
        used_result_counts[base_key] = seq
        if seq == 1:
            final_key = base_key
        else:
            final_key = f"{base_key}_{seq}"
            rec["name"] = f"{rec['name']} #{seq}"
        db[final_key] = rec
    return db


def format_lua_db(db):
    lines = ["{"]
    keys = sorted(db.keys())
    for idx, key in enumerate(keys):
        rec = db[key]
        lines.append(f"  [{lua_quote(key)}] = {{")
        lines.append(f"    name = {lua_quote(rec['name'])},")
        lines.append(f"    result = {lua_quote(rec['result'])},")
        lines.append(f"    resultCount = {int(rec['resultCount'])},")
        if "chance" in rec:
            lines.append(f"    chance = {rec['chance']},")
        if "baseIngredient" in rec:
            lines.append(f"    baseIngredient = {lua_quote(rec['baseIngredient'])},")
        if "transitionalItem" in rec:
            lines.append(f"    transitionalItem = {lua_quote(rec['transitionalItem'])},")
        if "loops" in rec:
            lines.append(f"    loops = {int(rec['loops'])},")
        lines.append(f"    totalCount = {int(rec['totalCount'])},")

        ing_parts = []
        for mat in sorted(rec["ingredients"].keys()):
            ing_parts.append(f"[{lua_quote(mat)}] = {int(rec['ingredients'][mat])}")
        lines.append("    ingredients = { " + ", ".join(ing_parts) + " },")

        if "layout" in rec:
            lay_parts = []
            for slot in sorted(rec["layout"].keys()):
                lay_parts.append(f"[{int(slot)}] = {lua_quote(rec['layout'][slot])}")
            lines.append("    layout = { " + ", ".join(lay_parts) + " },")

        if "sequence" in rec:
            seq_parts = []
            for step in rec["sequence"]:
                fields = [f"type = {lua_quote(step['type'])}"]
                if "item" in step:
                    fields.append(f"item = {lua_quote(step['item'])}")
                if "fluid" in step:
                    fields.append(f"fluid = {lua_quote(step['fluid'])}")
                if "amount" in step:
                    fields.append(f"amount = {int(step['amount'])}")
                if step.get("keepHeldItem"):
                    fields.append("keepHeldItem = true")
                seq_parts.append("{ " + ", ".join(fields) + " }")
            lines.append("    sequence = { " + ", ".join(seq_parts) + " },")

        comma = "," if idx < len(keys) - 1 else ""
        lines.append(f"  }}{comma}")
    lines.append("}")
    return "\n".join(lines) + "\n"


def format_lua_sequenced_db(db):
    """Compact 1-line-per-recipe Lua table serializer to stay well within CC:Tweaked 1 MB disk quota."""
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
        if float(rec.get("chance", 1.0)) < 0.9999:
            parts.append(f"chance={rec['chance']}")
        parts.append(f"baseIngredient={lua_quote(rec['baseIngredient'])}")
        if rec.get("transitionalItem"):
            parts.append(f"transitionalItem={lua_quote(rec['transitionalItem'])}")
        if int(rec.get("loops", 1)) != 1:
            parts.append(f"loops={int(rec['loops'])}")
        parts.append(f"totalCount={int(rec['totalCount'])}")

        ing_parts = [
            f"[{lua_quote(mat)}]={int(rec['ingredients'][mat])}"
            for mat in sorted(rec["ingredients"].keys())
        ]
        parts.append("ingredients={" + ",".join(ing_parts) + "}")

        seq_parts = []
        for step in rec["sequence"]:
            fields = [f"type={lua_quote(step['type'])}"]
            if "item" in step:
                fields.append(f"item={lua_quote(step['item'])}")
            if "fluid" in step:
                fields.append(f"fluid={lua_quote(step['fluid'])}")
            if "amount" in step:
                fields.append(f"amount={int(step['amount'])}")
            if step.get("keepHeldItem"):
                fields.append("keepHeldItem=true")
            seq_parts.append("{" + ",".join(fields) + "}")
        parts.append("sequence={" + ",".join(seq_parts) + "}")

        comma = "," if idx < len(keys) - 1 else ""
        lines.append(f"  [{lua_quote(key)}]={{ " + ", ".join(parts) + f" }}{comma}")
    lines.append("}")
    return "\n".join(lines) + "\n"


def dedupe_seq_by_signature(seq_raw):
    """Later datapack/KubeJS recipes with identical inputs + step sequence override shadowed JAR recipes."""
    by_sig = {}
    sig_to_rid = {}
    for rid, rec in seq_raw.items():
        seq_sig = tuple(
            (
                s.get("type", ""),
                s.get("item", ""),
                s.get("fluid", ""),
                int(s.get("amount") or 0),
                bool(s.get("keepHeldItem")),
            )
            for s in rec.get("sequence", [])
        )
        sig = (
            tuple(sorted(rec.get("ingredients", {}).items())),
            seq_sig,
            int(rec.get("loops") or 1),
        )
        if sig in sig_to_rid:
            del by_sig[sig_to_rid[sig]]
        sig_to_rid[sig] = rid
        by_sig[rid] = rec
    return by_sig


def format_lua_basin_db(db):
    lines = ["{"]
    keys = sorted(db.keys())
    for idx, key in enumerate(keys):
        rec = db[key]
        lines.append(f"  [{lua_quote(key)}] = {{")
        lines.append(f"    name = {lua_quote(rec['name'])},")
        lines.append(f"    processType = {lua_quote(rec.get('processType', 'mixing'))},")
        lines.append(f"    heatRequirement = {lua_quote(rec['heatRequirement'])},")
        lines.append(f"    totalCount = {int(rec['totalCount'])},")

        ing_parts = [
            f"[{lua_quote(mat)}] = {int(rec['ingredients'][mat])}"
            for mat in sorted(rec["ingredients"].keys())
        ]
        lines.append("    ingredients = { " + ", ".join(ing_parts) + " },")

        fing_parts = [
            f"[{lua_quote(fl)}] = {int(rec['fluidIngredients'][fl])}"
            for fl in sorted(rec["fluidIngredients"].keys())
        ]
        lines.append("    fluidIngredients = { " + ", ".join(fing_parts) + " },")

        res_parts = [
            f"{{ item = {lua_quote(r['item'])}, count = {int(r['count'])} }}"
            for r in rec["results"]
        ]
        lines.append("    results = { " + ", ".join(res_parts) + " },")

        fres_parts = [
            f"[{lua_quote(fl)}] = {int(rec['fluidResults'][fl])}"
            for fl in sorted(rec["fluidResults"].keys())
        ]
        lines.append("    fluidResults = { " + ", ".join(fres_parts) + " }")

        comma = "," if idx < len(keys) - 1 else ""
        lines.append(f"  }}{comma}")
    lines.append("}")
    return "\n".join(lines) + "\n"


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


def dedupe_basin_by_signature(basin_raw):
    """Later datapack/KubeJS recipes with identical process+heat+inputs override shadowed JAR recipes."""
    by_sig = {}
    sig_to_rid = {}
    for rid, rec in basin_raw.items():
        sig = (
            rec.get("processType", "mixing"),
            rec.get("heatRequirement", "none"),
            tuple(sorted(rec.get("ingredients", {}).items())),
            tuple(sorted(rec.get("fluidIngredients", {}).items())),
        )
        if sig in sig_to_rid:
            del by_sig[sig_to_rid[sig]]
        sig_to_rid[sig] = rid
        by_sig[rid] = rec
    return by_sig


def extract_all_modpack_recipes(modpack_dir: Path, max_width=5, max_height=5):
    stats = {
        "jars_scanned": 0,
        "archives_scanned": 0,
        "skipped_oversized": [],
        "skipped_invalid": [],
        "skipped_unsupported_seq": [],
        "skipped_invalid_seq": [],
        "skipped_filtered_basin": [],
        "skipped_invalid_basin": [],
        "warnings": [],
    }
    mech_raw = {}
    seq_raw = {}
    basin_raw = {}

    mods_dir = modpack_dir / "mods"
    installed_mods = discover_installed_mod_ids(mods_dir)
    if mods_dir.is_dir():
        for jar in sorted(mods_dir.glob("*.jar")):
            stats["jars_scanned"] += 1
            scan_zip_archive(jar, stats, mech_raw, seq_raw, basin_raw, max_width, max_height, installed_mods)

    # Datapacks & KubeJS override mod JAR recipes in order
    scan_datapacks_container(
        modpack_dir / "datapacks", stats, mech_raw, seq_raw, basin_raw, max_width, max_height, installed_mods
    )
    scan_open_datapack_dir(
        modpack_dir / "kubejs" / "data", stats, mech_raw, seq_raw, basin_raw, max_width, max_height, installed_mods
    )

    saves_dir = modpack_dir / "saves"
    if saves_dir.is_dir():
        for world_dir in sorted(saves_dir.iterdir()):
            if world_dir.is_dir():
                scan_datapacks_container(
                    world_dir / "datapacks", stats, mech_raw, seq_raw, basin_raw, max_width, max_height, installed_mods
                )

    return (
        build_final_db(mech_raw),
        build_final_db(dedupe_seq_by_signature(seq_raw)),
        build_final_db(dedupe_basin_by_signature(basin_raw)),
        stats,
    )


def extract_modpack_recipes(modpack_dir: Path, max_width=5, max_height=5):
    """Backward-compatible helper returning (mechanical_db, stats)."""
    mech_db, _, _, stats = extract_all_modpack_recipes(modpack_dir, max_width, max_height)
    return mech_db, stats


def main():
    parser = argparse.ArgumentParser(
        description="Extract Create Mechanical Crafting, Sequenced Assembly, and Basin Mixing recipes into Drunken Crafter Lua DBs."
    )
    parser.add_argument("--modpack-dir", required=True, help="Path to Minecraft modpack instance directory")
    parser.add_argument(
        "--type",
        choices=("all", "mechanical", "sequenced", "basin"),
        default="all",
        help="Recipe category to extract (default: all)",
    )
    parser.add_argument("--output", default="data/crafter_recipes_default.db", help="Mechanical Lua DB output path")
    parser.add_argument(
        "--sequenced-output",
        default="data/sequenced_recipes_default.db",
        help="Sequenced Assembly Lua DB output path",
    )
    parser.add_argument(
        "--basin-output",
        default="data/basin_recipes_default.db",
        help="Basin Mixing Lua DB output path",
    )
    parser.add_argument("--max-width", type=int, default=5, help="Max Crafter grid width (default: 5)")
    parser.add_argument("--max-height", type=int, default=5, help="Max Crafter grid height (default: 5)")
    args = parser.parse_args()

    modpack_dir = Path(args.modpack_dir)
    if not modpack_dir.is_dir():
        print(f"ERROR: Modpack directory not found: {modpack_dir}", file=sys.stderr)
        return 1

    mech_db, seq_db, basin_db, stats = extract_all_modpack_recipes(modpack_dir, args.max_width, args.max_height)

    print("=== Create Recipe Extraction Summary ===")
    print(f"Modpack dir           : {modpack_dir}")
    print(f"JAR files scanned     : {stats['jars_scanned']}")
    print(f"ZIP datapacks         : {stats['archives_scanned']}")

    if args.type in ("all", "mechanical"):
        mech_path = Path(args.output)
        mech_path.parent.mkdir(parents=True, exist_ok=True)
        mech_text = format_lua_db(mech_db)
        mech_path.write_text(mech_text, encoding="utf-8")
        print(f"Mechanical exported   : {len(mech_db)} -> {mech_path} ({len(mech_text.encode('utf-8'))} bytes)")
        print(f"Mechanical oversized  : {len(stats['skipped_oversized'])}")
        for rid, reason in stats["skipped_oversized"][:5]:
            print(f"  [SKIP OVERSIZED] {rid} ({reason})")

    if args.type in ("all", "sequenced"):
        seq_output = args.output if (args.type == "sequenced" and args.output != "data/crafter_recipes_default.db") else args.sequenced_output
        seq_path = Path(seq_output)
        seq_path.parent.mkdir(parents=True, exist_ok=True)
        seq_text = format_lua_sequenced_db(seq_db)
        seq_path.write_text(seq_text, encoding="utf-8")
        print(f"Sequenced exported    : {len(seq_db)} -> {seq_path} ({len(seq_text.encode('utf-8'))} bytes)")
        print(f"Sequenced unsupported : {len(stats['skipped_unsupported_seq'])}")
        for rid, reason in stats["skipped_unsupported_seq"][:5]:
            print(f"  [SKIP UNSUPPORTED] {rid} ({reason})")

    if args.type in ("all", "basin"):
        basin_output = args.output if (args.type == "basin" and args.output != "data/crafter_recipes_default.db") else args.basin_output
        basin_path = Path(basin_output)
        basin_path.parent.mkdir(parents=True, exist_ok=True)
        basin_text = format_lua_basin_db(basin_db)
        basin_path.write_text(basin_text, encoding="utf-8")
        print(f"Basin Mixing exported : {len(basin_db)} -> {basin_path} ({len(basin_text.encode('utf-8'))} bytes)")
        print(f"Basin filtered (NBT)  : {len(stats['skipped_filtered_basin'])}")
        print(f"Basin invalid         : {len(stats['skipped_invalid_basin'])}")

    for w in stats["warnings"]:
        print(f"  [WARN] {w}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
