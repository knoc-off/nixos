"""Pure helpers behind the tools: reference resolution, recipe patching, batch
validation and KitchenOwl's date encoding. No I/O, so all of it is unit tested.
"""

from __future__ import annotations

import datetime as dt
import re
from dataclasses import replace
from typing import Any, Sequence

from fastmcp.exceptions import ToolError

from .schema import RecipeInput, RecipeItemInput, RecipeUpdate
from .validator import (
    ERROR,
    CatalogueItem,
    ExistingRecipe,
    RecipeDraft,
    RecipeItemDraft,
    ValidationResult,
    Violation,
    _suggest,
    clean_item_name,
    validate_recipe,
)

# KitchenOwl serialises datetimes as epoch milliseconds. A planner entry with no
# date is stored as datetime.min.
_DAY_MS = 86_400_000
_EPOCH = dt.date(1970, 1, 1)
_UNDATED_MS = -62_135_596_800_000


def date_to_ms(day: dt.date) -> int:
    """Midnight UTC, which is what the planner reads back with `.date()`."""
    return (day - _EPOCH).days * _DAY_MS


def ms_to_date(ms: int | None) -> dt.date | None:
    """None for the undated sentinel. Rounds to the nearest day so a container
    running off UTC cannot shift a stored midnight onto the previous date."""
    if ms is None or ms <= _UNDATED_MS + _DAY_MS:
        return None
    return _EPOCH + dt.timedelta(days=(ms + _DAY_MS // 2) // _DAY_MS)


def resolve(ref: int | str, records: Sequence[dict[str, Any]], kind: str) -> dict[str, Any]:
    """Find a record by id (int) or case-insensitive name (str)."""
    if isinstance(ref, int):
        for r in records:
            if r.get("id") == ref:
                return r
        raise ToolError(f"No {kind} with id {ref}.")
    wanted = ref.strip().lower()
    for r in records:
        if (r.get("name") or "").strip().lower() == wanted:
            return r
    if wanted.isdigit():
        return resolve(int(wanted), records, kind)
    names = {(r.get("name") or "").lower(): r.get("name") for r in records}
    hints = [names[n] for n in _suggest(wanted, names)]
    detail = f" Did you mean: {', '.join(hints)}?" if hints else ""
    raise ToolError(f"No {kind} named {ref!r}.{detail}")


def category_key(name: str) -> str:
    """Category names carry an emoji prefix ('🥛 Dairy'); match without it."""
    return re.sub(r"^\W+", "", name).strip().lower()


def to_draft(r: RecipeInput) -> RecipeDraft:
    return RecipeDraft(
        name=r.name,
        description=r.description,
        items=drafts(r.items),
        yields=r.yields,
        tags=tuple(r.tags),
        prep_time=r.prep_time,
        cook_time=r.cook_time,
    )


def drafts(items: Sequence[RecipeItemInput]) -> list[RecipeItemDraft]:
    return [RecipeItemDraft(i.name, i.description, i.optional) for i in items]


def current_draft(raw: dict[str, Any]) -> RecipeDraft:
    """A KitchenOwl recipe (`obj_to_full_dict`) as a draft."""
    return RecipeDraft(
        name=raw.get("name") or "",
        description=raw.get("description") or "",
        items=[
            RecipeItemDraft(
                name=i.get("name", ""),
                description=i.get("description") or "",
                optional=bool(i.get("optional", False)),
            )
            for i in raw.get("items") or []
        ],
        yields=raw.get("yields") or 1,
        tags=tuple(t.get("name") for t in raw.get("tags") or []),
        prep_time=raw.get("prep_time") or 0,
        cook_time=raw.get("cook_time") or 0,
    )


def apply_edits(text: str, edits: Sequence[Any]) -> tuple[str, list[Violation]]:
    """Apply find-and-replace edits in order. Each `old` must match exactly once,
    so an edit can never land somewhere the caller did not mean."""
    errors: list[Violation] = []
    for n, edit in enumerate(edits):
        count = text.count(edit.old) if edit.old else 0
        if count == 1:
            text = text.replace(edit.old, edit.new, 1)
            continue
        problem = "does not occur" if count == 0 else f"occurs {count} times"
        errors.append(
            Violation(
                "edit_not_unique" if count else "edit_not_found",
                ERROR,
                f"edits[{n}].old {problem} in the description"
                + (" (after the earlier edits)" if n else "")
                + "; it must match exactly once. Include more surrounding text.",
            )
        )
    return text, errors


def _conflict(field: str, *alternatives: str) -> Violation:
    return Violation(
        "conflicting_fields",
        ERROR,
        f"Pass either `{field}` or {' / '.join(f'`{a}`' for a in alternatives)}, not both.",
    )


def merge_update(
    raw: dict[str, Any], u: RecipeUpdate
) -> tuple[RecipeDraft, str, list[Violation]]:
    """Apply a partial update to the current recipe. Returns the merged draft,
    the effective source, and any errors in the patch itself."""
    cur = current_draft(raw)
    errors: list[Violation] = []

    description = cur.description if u.description is None else u.description
    if u.edits is not None:
        if u.description is not None:
            errors.append(_conflict("description", "edits"))
        else:
            description, edit_errors = apply_edits(description, u.edits)
            errors += edit_errors

    items = list(cur.items)
    if u.items is not None:
        if u.set_items is not None or u.remove_items is not None:
            errors.append(_conflict("items", "set_items", "remove_items"))
        items = drafts(u.items)
    elif u.set_items is not None or u.remove_items is not None:
        by_key = {clean_item_name(i.name): i for i in items}
        for name in u.remove_items or []:
            key = clean_item_name(name)
            if by_key.pop(key, None) is None:
                hints = _suggest(key, by_key)
                errors.append(
                    Violation(
                        "remove_missing_item",
                        ERROR,
                        f"remove_items: the recipe has no item {name!r}."
                        + (f" It has: {', '.join(hints)}." if hints else ""),
                    )
                )
        for patch in u.set_items or []:
            key = clean_item_name(patch.name)
            existing = by_key.get(key)
            if existing is None:
                by_key[key] = RecipeItemDraft(
                    patch.name, patch.description or "", bool(patch.optional)
                )
            else:
                by_key[key] = replace(
                    existing,
                    description=existing.description
                    if patch.description is None
                    else patch.description,
                    optional=existing.optional if patch.optional is None else patch.optional,
                )
        items = list(by_key.values())

    tags = list(cur.tags)
    if u.tags is not None:
        if u.add_tags is not None or u.remove_tags is not None:
            errors.append(_conflict("tags", "add_tags", "remove_tags"))
        tags = list(u.tags)
    else:
        for name in u.remove_tags or []:
            match = [t for t in tags if t.lower() == name.strip().lower()]
            if not match:
                errors.append(
                    Violation(
                        "remove_missing_tag",
                        ERROR,
                        f"remove_tags: the recipe has no tag {name!r}. It has: "
                        f"{', '.join(tags) or 'no tags'}.",
                    )
                )
            tags = [t for t in tags if t not in match]
        for name in u.add_tags or []:
            if name.strip().lower() not in {t.lower() for t in tags}:
                tags.append(name.strip())

    merged = RecipeDraft(
        name=cur.name if u.name is None else u.name,
        description=description,
        items=items,
        yields=cur.yields if u.yields is None else u.yields,
        tags=tuple(tags),
        prep_time=cur.prep_time if u.prep_time is None else u.prep_time,
        cook_time=cur.cook_time if u.cook_time is None else u.cook_time,
    )
    source = (raw.get("source") or "") if u.source is None else u.source
    return merged, source, errors


def validate_batch(
    entries: Sequence[tuple[RecipeDraft, int | None]],
    catalogue: Sequence[CatalogueItem],
    existing: Sequence[ExistingRecipe],
    force_new_items: bool,
) -> list[ValidationResult]:
    """Validate drafts in order, each against the state the earlier ones would
    leave: items they create count as catalogue items, names they take count as
    existing recipes. So two entries cannot both create 'spring onion', or
    both claim one recipe name."""
    catalogue = list(catalogue)
    existing = list(existing)
    results = []
    for n, (draft, recipe_id) in enumerate(entries):
        result = validate_recipe(
            draft,
            catalogue=catalogue,
            existing_recipes=existing,
            force_new_items=force_new_items,
            recipe_id=recipe_id,
        )
        results.append(result)
        catalogue += [CatalogueItem(id=-1, name=name) for name in result.new_items]
        stand_in = recipe_id if recipe_id is not None else -(n + 1)
        existing = [e for e in existing if e.id != stand_in]
        existing.append(ExistingRecipe(id=stand_in, name=draft.name))
    return results


def payload(
    draft: RecipeDraft,
    source: str,
    item_names: dict[str, str],
    tag_names: dict[str, str],
) -> dict[str, Any]:
    """The REST body for a draft, with item and tag names in their existing
    spelling. KitchenOwl drops a recipe's item/tag links whose name is not an
    exact, case-sensitive match on update, and looks tags up case-sensitively,
    so 'dinner' against an existing 'Dinner' would otherwise create a second tag.

    `item_names` maps clean_item_name -> catalogue name; `tag_names` maps
    lower-case -> tag name."""
    body: dict[str, Any] = {
        "name": draft.name.strip(),
        "description": draft.description,
        "yields": draft.yields,
        "prep_time": draft.prep_time,
        "cook_time": draft.cook_time,
        "time": draft.prep_time + draft.cook_time,
        "tags": [tag_names.get(t.strip().lower(), t.strip()) for t in draft.tags],
        # `optional` defaults to True in KitchenOwl's marshmallow schema, so it
        # is always sent explicitly.
        "items": [
            {
                "name": item_names.get(clean_item_name(i.name), i.name.strip()),
                "description": i.description,
                "optional": i.optional,
            }
            for i in draft.items
        ],
    }
    if source:
        body["source"] = source
    return body
