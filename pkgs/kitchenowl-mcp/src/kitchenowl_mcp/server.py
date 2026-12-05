"""FastMCP server: curated tools over one KitchenOwl household.

Reads return compact, typed projections; KitchenOwl's own `obj_to_full_dict`
carries a lot of noise that would be paid for on every call.

Every write tool takes a batch and `dry_run`, and works in two phases: resolve
and validate every entry first, and refuse the whole batch if any entry has an
error; then write entry by entry, stopping at the first API failure and
reporting what was already written (KitchenOwl has no transactions to roll
back). Errors come back as a ToolError whose text is JSON:
`{"error", "violations": [{where, code, severity, message}], "written": [...]}`.

This server does no authentication of its own: mcp-auth-proxy sits in front of
it and is the only gate. See the binding note in `config.py`.
"""

from __future__ import annotations

import datetime as dt
import json
from dataclasses import dataclass
from importlib import resources
from pathlib import Path
from typing import Annotated, Any, NoReturn, Sequence

from fastmcp import FastMCP
from fastmcp.exceptions import ToolError
from pydantic import Field

from .client import KitchenOwlClient, KitchenOwlError
from .config import Config
from .ops import (
    category_key,
    date_to_ms,
    merge_update,
    ms_to_date,
    payload,
    resolve,
    to_draft,
    validate_batch,
)
from .schema import (
    Change,
    ItemOut,
    ItemUpdate,
    PlanAdd,
    PlanEntryOut,
    PlanRemove,
    RecipeDetail,
    RecipeInput,
    RecipeItemOut,
    RecipeSummary,
    RecipeToList,
    RecipeUpdate,
    Ref,
    ShoppingItemInput,
    ShoppingItemOut,
    ShoppingListOut,
    TagOut,
    TagUpdate,
    ViolationOut,
    WriteResult,
)
from .validator import ERROR, WARNING, Violation, _suggest, clean_item_name

_READ = {"readOnlyHint": True, "idempotentHint": True, "openWorldHint": False}
_WRITE = {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": False}
_DESTROY = {"readOnlyHint": False, "destructiveHint": True, "openWorldHint": False}

DryRun = Annotated[bool, Field(description="Resolve and validate, return the plan, write nothing.")]
ListRef = Annotated[
    Ref | None, Field(description="Shopping list id or name. Default: the household's first list.")
]


@dataclass
class Step:
    where: str
    action: str
    target: str
    method: str
    path: str
    body: Any = None
    id: int | None = None


def _out(where: str | None, violations: Sequence[Violation]) -> list[ViolationOut]:
    return [
        ViolationOut(where=where, code=v.code, severity=v.severity, message=v.message)
        for v in violations
    ]


def _v(where: str, code: str, message: str, severity: str = ERROR) -> ViolationOut:
    return ViolationOut(where=where, code=code, severity=severity, message=message)


def _fail(
    message: str,
    violations: Sequence[ViolationOut] = (),
    written: Sequence[Change] = (),
) -> NoReturn:
    body: dict[str, Any] = {"error": message}
    if violations:
        body["violations"] = [v.model_dump(exclude_none=True) for v in violations]
    if written:
        body["written"] = [c.model_dump(exclude_defaults=True) for c in written]
    raise ToolError(json.dumps(body, indent=1, ensure_ascii=False))


def _refuse(errors: Sequence[ViolationOut], warnings: Sequence[ViolationOut] = ()) -> None:
    if errors:
        _fail("Nothing was written. Fix every error below and retry.", [*errors, *warnings])


def _item(i: dict[str, Any]) -> ItemOut:
    return ItemOut(
        id=i["id"],
        name=i["name"],
        icon=i.get("icon"),
        category=(i.get("category") or {}).get("name"),
    )


def _summary(r: dict[str, Any]) -> RecipeSummary:
    return RecipeSummary(
        id=r["id"],
        name=r["name"],
        yields=r.get("yields"),
        time=r.get("time"),
        prep_time=r.get("prep_time"),
        cook_time=r.get("cook_time"),
        tags=[t.get("name") for t in r.get("tags") or []],
    )


def _detail(r: dict[str, Any]) -> RecipeDetail:
    dates = sorted(d for d in map(ms_to_date, r.get("planned_cooking_dates") or []) if d)
    return RecipeDetail(
        **_summary(r).model_dump(),
        description=r.get("description") or "",
        source=r.get("source") or "",
        items=[
            RecipeItemOut(
                name=i["name"],
                description=i.get("description") or "",
                optional=bool(i.get("optional")),
            )
            for i in r.get("items") or []
        ],
        planned_dates=dates,
        planned_undated=bool(r.get("planned")) and not dates,
    )


def _load_style_guide(config: Config) -> str:
    if config.style_guide_path:
        return Path(config.style_guide_path).read_text(encoding="utf-8")
    return resources.files(__package__).joinpath("style_guide.md").read_text(encoding="utf-8")


def build_server(config: Config, client: KitchenOwlClient) -> FastMCP:
    mcp: FastMCP = FastMCP(
        name="kitchenowl",
        instructions=(
            "One KitchenOwl household: recipes, the item catalogue, tags, shopping "
            "lists and the meal plan. Recipes, items, tags and lists can be named "
            "by id or by name. Read get_style_guide before writing a recipe and "
            "reuse catalogue names (list_items). Every write tool takes a batch, "
            "validates all of it before writing anything, and supports "
            "dry_run=true. Prefer update_recipes' partial forms (edits, set_items, "
            "remove_items, add_tags, remove_tags) over resending whole fields."
        ),
    )

    def tool(title: str, hints: dict[str, bool]):
        return mcp.tool(annotations={"title": title, **hints})

    async def run(
        steps: Sequence[Step],
        dry_run: bool,
        new_items: Sequence[str] = (),
        warnings: Sequence[ViolationOut] = (),
    ) -> WriteResult:
        new = sorted(set(new_items), key=str.lower)
        if dry_run:
            changes = [
                Change(
                    where=s.where,
                    action=s.action,
                    target=s.target,
                    id=s.id,
                    detail={} if s.body is None else {"would_send": s.body},
                )
                for s in steps
            ]
            return WriteResult(dry_run=True, changes=changes, new_items=new, warnings=list(warnings))
        done: list[Change] = []
        for s in steps:
            try:
                result = await client.write(s.method, s.path, s.body)
            except KitchenOwlError as exc:
                _fail(
                    f"{s.where} ({s.action} {s.target!r}) failed: {exc}. The changes "
                    "under `written` were made; nothing after this entry was attempted.",
                    written=done,
                )
            new_id = result.get("id") if isinstance(result, dict) else None
            done.append(
                Change(where=s.where, action=s.action, target=s.target, id=s.id or new_id)
            )
        return WriteResult(dry_run=False, changes=done, new_items=new, warnings=list(warnings))

    async def name_maps() -> tuple[dict[str, str], dict[str, str]]:
        items = await client.raw_items()
        tags = await client.raw_tags()
        return (
            {clean_item_name(i["name"]): i["name"] for i in items},
            {t["name"].lower(): t["name"] for t in tags},
        )

    async def pick_list(ref: Ref | None) -> tuple[dict[str, Any], list[dict[str, Any]]]:
        lists = await client.shopping_lists()
        if not lists:
            raise ToolError("The household has no shopping list.")
        chosen = lists[0] if ref is None else resolve(ref, lists, "shopping list")
        return chosen, lists

    # recipes

    @tool("List recipes", _READ)
    async def list_recipes(
        query: Annotated[str | None, Field(description="Substring of the name.")] = None,
        tags: Annotated[list[str] | None, Field(description="Recipes having all these tags.")] = None,
        uses_item: Annotated[str | None, Field(description="Recipes using this item.")] = None,
    ) -> list[RecipeSummary]:
        """List recipes in the household, optionally filtered. No descriptions."""
        wanted_tags = {t.strip().lower() for t in tags or []}
        item_key = clean_item_name(uses_item) if uses_item else None
        out = []
        for r in await client.raw_recipes():
            if query and query.strip().lower() not in r["name"].lower():
                continue
            if not wanted_tags <= {t["name"].lower() for t in r.get("tags") or []}:
                continue
            if item_key and item_key not in {clean_item_name(i["name"]) for i in r.get("items") or []}:
                continue
            out.append(_summary(r))
        return out

    @tool("Get recipe", _READ)
    async def get_recipe(recipe: Annotated[Ref, Field(description="Recipe id or name.")]) -> RecipeDetail:
        """One recipe in full: markdown description, items with amounts, tags and
        planned dates."""
        rid = resolve(recipe, await client.raw_recipes(), "recipe")["id"]
        return _detail(await client.recipe(rid))

    @tool("Recipe style guide", _READ)
    async def get_style_guide() -> str:
        """The house style for recipes: how to name items, write `@item` pills,
        place quantities so they scale, and structure the method. Read this
        before creating or updating a recipe."""
        return _load_style_guide(config)

    @mcp.resource("kitchenowl://style-guide", mime_type="text/markdown")
    def style_guide_resource() -> str:
        """The recipe style guide (same text as get_style_guide)."""
        return _load_style_guide(config)

    @tool("Create recipes", _WRITE)
    async def create_recipes(
        recipes: list[RecipeInput],
        force_new_items: Annotated[
            bool, Field(description="Create items that look like near-duplicates anyway.")
        ] = False,
        dry_run: DryRun = False,
    ) -> WriteResult:
        """Create one or more recipes, after checking each renders and scales
        correctly.

        Checks that every `@pill` resolves to a declared item, every item is
        referenced, quantities sit where they scale, new ingredient names are
        not near-duplicates of catalogue items, and no recipe name is taken
        (including by an earlier entry in the same batch)."""
        drafts = [to_draft(r) for r in recipes]
        results = validate_batch(
            [(d, None) for d in drafts],
            await client.catalogue(),
            await client.existing_recipes(),
            force_new_items,
        )
        errors, warnings, new_items = [], [], []
        for n, res in enumerate(results):
            errors += _out(f"recipes[{n}]", res.errors)
            warnings += _out(f"recipes[{n}]", res.warnings)
            new_items += res.new_items
        _refuse(errors, warnings)

        item_names, tag_names = await name_maps()
        h = client.household
        steps = [
            Step(
                f"recipes[{n}]",
                "create_recipe",
                d.name.strip(),
                "POST",
                f"/household/{h}/recipe",
                payload(d, r.source, item_names, tag_names),
            )
            for n, (d, r) in enumerate(zip(drafts, recipes))
        ]
        return await run(steps, dry_run, new_items, warnings)

    @tool("Update recipes", _WRITE)
    async def update_recipes(
        updates: list[RecipeUpdate],
        force_new_items: Annotated[
            bool, Field(description="Create items that look like near-duplicates anyway.")
        ] = False,
        dry_run: DryRun = False,
    ) -> WriteResult:
        """Partially update one or more recipes. Omitted fields keep their
        current value.

        Use `edits` to change part of the description, `set_items` /
        `remove_items` to change some ingredients, and `add_tags` /
        `remove_tags` for tags. The validator runs on the merged result, so
        removing an item that is still referenced as a pill is refused."""
        recipes = await client.raw_recipes()
        errors: list[ViolationOut] = []
        warnings: list[ViolationOut] = []
        entries: list[tuple[str, int, Any, str]] = []
        seen: dict[int, str] = {}
        for n, u in enumerate(updates):
            where = f"updates[{n}]"
            try:
                rid = resolve(u.recipe, recipes, "recipe")["id"]
            except ToolError as exc:
                errors.append(_v(where, "not_found", str(exc)))
                continue
            if rid in seen:
                errors.append(
                    _v(where, "duplicate_entry", f"Recipe {rid} is already updated by {seen[rid]}; combine them.")
                )
                continue
            seen[rid] = where
            merged, source, patch_errors = merge_update(await client.recipe(rid), u)
            errors += _out(where, patch_errors)
            entries.append((where, rid, merged, source))

        results = validate_batch(
            [(d, rid) for _, rid, d, _ in entries],
            await client.catalogue(),
            await client.existing_recipes(),
            force_new_items,
        )
        new_items: list[str] = []
        for (where, *_), res in zip(entries, results):
            errors += _out(where, res.errors)
            warnings += _out(where, res.warnings)
            new_items += res.new_items
        _refuse(errors, warnings)

        item_names, tag_names = await name_maps()
        steps = [
            Step(where, "update_recipe", d.name.strip(), "POST", f"/recipe/{rid}",
                 payload(d, source, item_names, tag_names), id=rid)
            for where, rid, d, source in entries
        ]
        return await run(steps, dry_run, new_items, warnings)

    @tool("Delete recipes", _DESTROY)
    async def delete_recipes(
        recipes: Annotated[list[Ref], Field(description="Recipe ids or names.")],
        dry_run: DryRun = False,
    ) -> WriteResult:
        """Delete recipes permanently, including their meal-plan entries."""
        known = await client.raw_recipes()
        errors, steps = [], []
        for n, ref in enumerate(recipes):
            where = f"recipes[{n}]"
            try:
                r = resolve(ref, known, "recipe")
            except ToolError as exc:
                errors.append(_v(where, "not_found", str(exc)))
                continue
            steps.append(Step(where, "delete_recipe", r["name"], "DELETE", f"/recipe/{r['id']}", id=r["id"]))
        _refuse(errors)
        return await run(steps, dry_run)

    # catalogue

    @tool("List catalogue items", _READ)
    async def list_items(
        query: Annotated[str | None, Field(description="Substring of the name.")] = None,
        category: Annotated[str | None, Field(description="Substring of the category name.")] = None,
    ) -> list[ItemOut]:
        """The household's item catalogue. Recipe ingredients and shopping-list
        entries are matched by name against it: reuse an existing name rather
        than inventing a variant."""
        out = []
        for i in await client.raw_items():
            projected = _item(i)
            if query and query.strip().lower() not in projected.name.lower():
                continue
            if category and category_key(category) not in category_key(projected.category or ""):
                continue
            out.append(projected)
        return out

    @tool("Update catalogue items", _DESTROY)
    async def update_items(updates: list[ItemUpdate], dry_run: DryRun = False) -> WriteResult:
        """Rename, recategorise or re-icon catalogue items, or merge duplicates
        (`merge_into`). Renames apply everywhere the item is used, recipes
        included."""
        items = await client.raw_items()
        categories: list[dict[str, Any]] | None = None
        errors: list[ViolationOut] = []
        steps: list[Step] = []
        merged_away: dict[int, str] = {}
        for n, u in enumerate(updates):
            where = f"updates[{n}]"
            before = len(errors)
            try:
                it = resolve(u.item, items, "item")
            except ToolError as exc:
                errors.append(_v(where, "not_found", str(exc)))
                continue
            if it["id"] in merged_away:
                errors.append(_v(where, "merged_away", f"{it['name']!r} is merged away by {merged_away[it['id']]}."))
                continue

            if u.merge_into is not None:
                if u.name is not None or u.category is not None or u.icon is not None:
                    errors.append(_v(where, "conflicting_fields", "merge_into cannot be combined with other changes."))
                    continue
                try:
                    target = resolve(u.merge_into, items, "item")
                except ToolError as exc:
                    errors.append(_v(where, "not_found", str(exc)))
                    continue
                if target["id"] == it["id"]:
                    errors.append(_v(where, "merge_into_self", "An item cannot be merged into itself."))
                    continue
                if target["id"] in merged_away:
                    errors.append(_v(where, "merged_away", f"{target['name']!r} is merged away by {merged_away[target['id']]}."))
                    continue
                merged_away[it["id"]] = where
                steps.append(
                    Step(where, "merge_item", f"{it['name']} -> {target['name']}", "POST",
                         f"/item/{target['id']}", {"merge_item_id": it["id"]}, id=target["id"])
                )
                continue

            body: dict[str, Any] = {}
            if u.name is not None and u.name.strip() != it["name"]:
                new = u.name.strip()
                clash = next(
                    (x for x in items if x["id"] != it["id"] and x["name"].lower() == new.lower()), None
                )
                if not new:
                    errors.append(_v(where, "empty_name", "Item name is empty."))
                elif clash:
                    errors.append(
                        _v(where, "name_taken",
                           f"{clash['name']!r} already exists (id {clash['id']}); KitchenOwl would "
                           "silently keep the old name. Use merge_into to combine them.")
                    )
                else:
                    body["name"] = new
            if u.category is not None:
                if not u.category.strip():
                    body["category"] = None
                else:
                    if categories is None:
                        categories = await client.categories()
                    match = [c for c in categories if category_key(c["name"]) == category_key(u.category)]
                    if match:
                        body["category"] = {"id": match[0]["id"]}
                    else:
                        errors.append(
                            _v(where, "unknown_category",
                               f"No category {u.category!r}. Categories: "
                               + ", ".join(c["name"] for c in categories))
                        )
            if u.icon is not None:
                body["icon"] = u.icon.strip() or None
            if len(errors) > before:
                continue
            if not body:
                errors.append(_v(where, "nothing_to_change", f"No change given for {it['name']!r}."))
                continue
            steps.append(Step(where, "update_item", it["name"], "POST", f"/item/{it['id']}", body, id=it["id"]))
        _refuse(errors)
        return await run(steps, dry_run)

    @tool("Delete catalogue items", _DESTROY)
    async def delete_items(
        items: Annotated[list[Ref], Field(description="Item ids or names.")],
        force: Annotated[
            bool, Field(description="Also delete items that recipes still use.")
        ] = False,
        dry_run: DryRun = False,
    ) -> WriteResult:
        """Delete catalogue items. Items used by a recipe are refused unless
        `force`: deleting one drops it from those recipes and breaks their
        `@pills`. To fold a duplicate into another item, use update_items'
        merge_into instead."""
        known = await client.raw_items()
        used_by: dict[int, list[str]] = {}
        for r in await client.raw_recipes():
            for i in r.get("items") or []:
                used_by.setdefault(i["id"], []).append(r["name"])
        errors, steps = [], []
        for n, ref in enumerate(items):
            where = f"items[{n}]"
            try:
                it = resolve(ref, known, "item")
            except ToolError as exc:
                errors.append(_v(where, "not_found", str(exc)))
                continue
            if used_by.get(it["id"]) and not force:
                errors.append(
                    _v(where, "item_in_use",
                       f"{it['name']!r} is used by: {', '.join(used_by[it['id']])}. Merge it "
                       "into another item instead, or pass force=true.")
                )
                continue
            steps.append(Step(where, "delete_item", it["name"], "DELETE", f"/item/{it['id']}", id=it["id"]))
        _refuse(errors)
        return await run(steps, dry_run)

    @tool("List tags", _READ)
    async def list_tags() -> list[TagOut]:
        """Every tag with the number of recipes carrying it."""
        counts: dict[int, int] = {}
        for r in await client.raw_recipes():
            for t in r.get("tags") or []:
                counts[t["id"]] = counts.get(t["id"], 0) + 1
        return [
            TagOut(id=t["id"], name=t["name"], recipes=counts.get(t["id"], 0))
            for t in sorted(await client.raw_tags(), key=lambda t: t["name"].lower())
        ]

    @tool("Update tags", _DESTROY)
    async def update_tags(updates: list[TagUpdate], dry_run: DryRun = False) -> WriteResult:
        """Rename, merge (`merge_into`) or delete tags."""
        tags = await client.raw_tags()
        errors: list[ViolationOut] = []
        steps: list[Step] = []
        gone: dict[int, str] = {}
        for n, u in enumerate(updates):
            where = f"updates[{n}]"
            try:
                tag = resolve(u.tag, tags, "tag")
            except ToolError as exc:
                errors.append(_v(where, "not_found", str(exc)))
                continue
            if tag["id"] in gone:
                errors.append(_v(where, "already_gone", f"{tag['name']!r} is removed by {gone[tag['id']]}."))
                continue
            chosen = [k for k, v in (("name", u.name), ("merge_into", u.merge_into), ("delete", u.delete or None)) if v is not None]
            if len(chosen) != 1:
                errors.append(_v(where, "conflicting_fields", "Give exactly one of name, merge_into or delete."))
                continue
            if u.delete:
                gone[tag["id"]] = where
                steps.append(Step(where, "delete_tag", tag["name"], "DELETE", f"/tag/{tag['id']}", id=tag["id"]))
            elif u.merge_into is not None:
                try:
                    target = resolve(u.merge_into, tags, "tag")
                except ToolError as exc:
                    errors.append(_v(where, "not_found", str(exc)))
                    continue
                if target["id"] == tag["id"] or target["id"] in gone:
                    errors.append(_v(where, "bad_merge_target", f"Cannot merge into {target['name']!r}."))
                    continue
                gone[tag["id"]] = where
                steps.append(
                    Step(where, "merge_tag", f"{tag['name']} -> {target['name']}", "POST",
                         f"/tag/{target['id']}", {"merge_tag_id": tag["id"]}, id=target["id"])
                )
            else:
                new = (u.name or "").strip()
                clash = next((t for t in tags if t["id"] != tag["id"] and t["name"].lower() == new.lower()), None)
                if not new:
                    errors.append(_v(where, "empty_name", "Tag name is empty."))
                elif clash:
                    errors.append(
                        _v(where, "name_taken", f"Tag {clash['name']!r} already exists; use merge_into.")
                    )
                else:
                    steps.append(Step(where, "rename_tag", f"{tag['name']} -> {new}", "POST",
                                      f"/tag/{tag['id']}", {"name": new}, id=tag["id"]))
        _refuse(errors)
        return await run(steps, dry_run)

    # shopping list

    @tool("Get shopping list", _READ)
    async def get_shopping_list(shopping_list: ListRef = None) -> ShoppingListOut:
        """What is on a shopping list, with amounts and categories."""
        chosen, lists = await pick_list(shopping_list)
        return ShoppingListOut(
            id=chosen["id"],
            name=chosen["name"],
            items=[
                ShoppingItemOut(
                    name=i["name"],
                    description=i.get("description") or "",
                    category=(i.get("category") or {}).get("name"),
                )
                for i in chosen.get("items") or []
            ],
            other_lists=[sl["name"] for sl in lists if sl["id"] != chosen["id"]],
        )

    @tool("Add to shopping list", _WRITE)
    async def shopping_list_add(
        items: list[ShoppingItemInput] | None = None,
        recipes: Annotated[
            list[RecipeToList] | None,
            Field(description="Add these recipes' ingredients, merging amounts with what is listed."),
        ] = None,
        shopping_list: ListRef = None,
        force_new_items: Annotated[
            bool, Field(description="Create items that look like near-duplicates anyway.")
        ] = False,
        dry_run: DryRun = False,
    ) -> WriteResult:
        """Put items, or the ingredients of recipes, on a shopping list.

        A named item already on the list gets its amount replaced (if one is
        given). Recipe ingredients use the recipe's own amounts (for its
        `yields`) and are merged with any amount already listed; optional
        ingredients are skipped unless include_optional."""
        chosen, _ = await pick_list(shopping_list)
        lid = chosen["id"]
        listed = {clean_item_name(i["name"]): i for i in chosen.get("items") or []}
        catalogue = {clean_item_name(i["name"]): i for i in await client.raw_items()}
        errors: list[ViolationOut] = []
        warnings: list[ViolationOut] = []
        new_items: list[str] = []
        steps: list[Step] = []
        seen: dict[str, str] = {}

        for n, entry in enumerate(items or []):
            where = f"items[{n}]"
            name = entry.name.strip()
            key = clean_item_name(name)
            if not name:
                errors.append(_v(where, "empty_item_name", "Item name is empty."))
                continue
            if key in seen:
                errors.append(_v(where, "duplicate_entry", f"{name!r} is already given at {seen[key]}."))
                continue
            seen[key] = where
            known = catalogue.get(key)
            if known is None:
                near = _suggest(key, catalogue)
                if near and not force_new_items:
                    errors.append(
                        _v(where, "possible_duplicate_item",
                           f"{name!r} is not in the catalogue, but these look similar: "
                           f"{', '.join(catalogue[k]['name'] for k in near)}. Reuse one, or pass "
                           "force_new_items=true.")
                    )
                    continue
                new_items.append(name)
            on_list = listed.get(key)
            if on_list is None:
                steps.append(
                    Step(where, "add_to_list", known["name"] if known else name, "POST",
                         f"/shoppinglist/{lid}/add-item-by-name",
                         {"name": known["name"] if known else name, "description": entry.description},
                         id=known["id"] if known else None)
                )
            elif entry.description and entry.description != (on_list.get("description") or ""):
                steps.append(
                    Step(where, "set_list_amount", on_list["name"], "POST",
                         f"/shoppinglist/{lid}/item/{on_list['id']}",
                         {"description": entry.description}, id=on_list["id"])
                )
            else:
                warnings.append(_v(where, "already_listed", f"{on_list['name']!r} is already on the list.", WARNING))

        if recipes:
            known_recipes = await client.raw_recipes()
            for n, entry in enumerate(recipes):
                where = f"recipes[{n}]"
                try:
                    rid = resolve(entry.recipe, known_recipes, "recipe")["id"]
                except ToolError as exc:
                    errors.append(_v(where, "not_found", str(exc)))
                    continue
                full = await client.recipe(rid)
                wanted = [
                    {"id": i["id"], "name": i["name"], "description": i.get("description") or ""}
                    for i in full.get("items") or []
                    if entry.include_optional or not i.get("optional")
                ]
                if not wanted:
                    warnings.append(_v(where, "nothing_to_add", f"{full['name']!r} has no (non-optional) items.", WARNING))
                    continue
                steps.append(
                    Step(where, "add_recipe_items", full["name"], "POST",
                         f"/shoppinglist/{lid}/recipeitems", {"items": wanted}, id=rid)
                )

        if not items and not recipes:
            errors.append(_v("", "nothing_to_add", "Give items, recipes or both."))
        _refuse(errors, warnings)
        return await run(steps, dry_run, new_items, warnings)

    # Removing from a list is ticking items off (KitchenOwl keeps it in the
    # list history), so it is not flagged destructive.
    @tool("Remove from shopping list", _WRITE)
    async def shopping_list_remove(
        items: Annotated[list[str], Field(description="Names of items on the list.")],
        shopping_list: ListRef = None,
        dry_run: DryRun = False,
    ) -> WriteResult:
        """Take items off a shopping list (tick them off)."""
        chosen, _ = await pick_list(shopping_list)
        lid = chosen["id"]
        on_list = chosen.get("items") or []
        errors, steps = [], []
        for n, name in enumerate(items):
            where = f"items[{n}]"
            try:
                it = resolve(name, on_list, f"item on {chosen['name']!r}")
            except ToolError as exc:
                errors.append(_v(where, "not_on_list", str(exc)))
                continue
            steps.append(
                Step(where, "remove_from_list", it["name"], "DELETE",
                     f"/shoppinglist/{lid}/item", {"item_id": it["id"]}, id=it["id"])
            )
        _refuse(errors)
        return await run(steps, dry_run)

    # meal plan

    @tool("Get meal plan", _READ)
    async def get_meal_plan() -> list[PlanEntryOut]:
        """Planned recipes, undated ones first, then by date."""
        entries = [
            PlanEntryOut(
                date=ms_to_date(e.get("cooking_date")),
                recipe_id=e["recipe_id"],
                recipe=(e.get("recipe") or {}).get("name", ""),
                yields=e.get("yields"),
            )
            for e in await client.planner()
        ]
        return sorted(entries, key=lambda e: (e.date is not None, e.date or dt.date.min, e.recipe))

    @tool("Plan meals", _WRITE)
    async def plan_meals(
        add: list[PlanAdd] | None = None,
        remove: list[PlanRemove] | None = None,
        dry_run: DryRun = False,
    ) -> WriteResult:
        """Add recipes to the meal plan or take them off. Removals run first, so
        moving a recipe is a remove plus an add. Planning a recipe for a date
        replaces its undated entry."""
        recipes = await client.raw_recipes()
        plan = await client.planner()
        planned = {(e["recipe_id"], ms_to_date(e.get("cooking_date"))) for e in plan}
        h = client.household
        errors: list[ViolationOut] = []
        warnings: list[ViolationOut] = []
        steps: list[Step] = []

        def label(name: str, day: dt.date | None) -> str:
            return f"{name} on {day.isoformat()}" if day else f"{name} (no date)"

        for n, r in enumerate(remove or []):
            where = f"remove[{n}]"
            try:
                rec = resolve(r.recipe, recipes, "recipe")
            except ToolError as exc:
                errors.append(_v(where, "not_found", str(exc)))
                continue
            if (rec["id"], r.date) not in planned:
                when = sorted((d.isoformat() if d else "no date") for rid, d in planned if rid == rec["id"])
                errors.append(
                    _v(where, "not_planned",
                       f"{label(rec['name'], r.date)} is not planned. Planned: {', '.join(when) or 'never'}.")
                )
                continue
            body = {"cooking_date": date_to_ms(r.date)} if r.date else {}
            steps.append(Step(where, "unplan", label(rec["name"], r.date), "DELETE",
                              f"/household/{h}/planner/recipe/{rec['id']}", body, id=rec["id"]))

        today = dt.date.today()
        for n, a in enumerate(add or []):
            where = f"add[{n}]"
            try:
                rec = resolve(a.recipe, recipes, "recipe")
            except ToolError as exc:
                errors.append(_v(where, "not_found", str(exc)))
                continue
            if (rec["id"], a.date) in planned:
                warnings.append(
                    _v(where, "already_planned",
                       f"{label(rec['name'], a.date)} is already planned; KitchenOwl leaves it (and its "
                       "yields) unchanged. Remove and re-add it to change yields.", WARNING)
                )
            elif a.date is None and any(rid == rec["id"] for rid, _ in planned):
                warnings.append(
                    _v(where, "already_planned",
                       f"{rec['name']!r} is already planned on a date; KitchenOwl ignores an undated add.", WARNING)
                )
            if a.date and a.date < today:
                warnings.append(_v(where, "date_in_past", f"{a.date.isoformat()} is in the past.", WARNING))
            body: dict[str, Any] = {"recipe_id": rec["id"]}
            if a.date:
                body["cooking_date"] = date_to_ms(a.date)
            if a.yields is not None:
                body["yields"] = a.yields
            steps.append(Step(where, "plan", label(rec["name"], a.date), "POST",
                              f"/household/{h}/planner/recipe", body, id=rec["id"]))

        if not add and not remove:
            errors.append(_v("", "nothing_to_change", "Give add, remove or both."))
        _refuse(errors, warnings)
        return await run(steps, dry_run, warnings=warnings)

    # escape hatch

    if config.enable_raw_get:

        @tool("Raw KitchenOwl GET", _READ)
        async def kitchenowl_get(path: str) -> Any:
            """GET an arbitrary KitchenOwl API path, for reads the other tools
            do not cover.

            `path` is relative to `/api`, e.g. `/household/1/expense`,
            `/recipe/12`, `/household/1/category`. Read-only; there is no
            corresponding write escape hatch.
            """
            if not path.startswith("/") or "://" in path or ".." in path:
                raise ToolError(
                    f"path must be an /api-relative path such as '/household/"
                    f"{config.household_id}/planner'; got {path!r}"
                )
            return await client.get(path)

    return mcp


def main() -> None:
    import uvicorn

    config = Config.from_env()
    client = KitchenOwlClient(config)
    mcp = build_server(config, client)

    app = mcp.http_app(path="/mcp", stateless_http=True)
    uvicorn.run(app, host=config.host, port=config.port, access_log=False)
