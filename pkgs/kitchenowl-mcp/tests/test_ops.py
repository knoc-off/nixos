"""Unit tests for the pure helpers behind the tools."""

from __future__ import annotations

import datetime as dt

import pytest
from fastmcp.exceptions import ToolError

from kitchenowl_mcp.ops import (
    apply_edits,
    category_key,
    date_to_ms,
    merge_update,
    ms_to_date,
    payload,
    resolve,
    validate_batch,
)
from kitchenowl_mcp.schema import DescriptionEdit, RecipeItemPatch, RecipeUpdate
from kitchenowl_mcp.validator import CatalogueItem, ExistingRecipe, RecipeDraft, RecipeItemDraft

RAW = {
    "id": 7,
    "name": "Omelette",
    "description": "1. Beat the @egg{3} with @salt.\n2. Cook in @butter.\n",
    "items": [
        {"id": 1, "name": "Egg", "description": "3", "optional": False},
        {"id": 2, "name": "Salt", "description": "1 pinch", "optional": False},
        {"id": 3, "name": "Butter", "description": "10 g", "optional": False},
    ],
    "tags": [{"id": 1, "name": "Breakfast"}],
    "yields": 1,
    "prep_time": 5,
    "cook_time": 5,
    "source": "https://example.org",
}


def codes(violations) -> set[str]:
    return {v.code for v in violations}


def test_dates_round_trip_and_undated_sentinel():
    day = dt.date(2026, 12, 24)
    assert ms_to_date(date_to_ms(day)) == day
    assert ms_to_date(-62135596800000) is None
    assert ms_to_date(None) is None
    # Midnight in UTC+1 serialised as epoch ms is 23:00 the day before in UTC.
    assert ms_to_date(date_to_ms(day) - 3_600_000) == day


def test_resolve_by_id_name_and_digit_string():
    records = [{"id": 1, "name": "Spring onion"}, {"id": 2, "name": "Onion"}]
    assert resolve(1, records, "item")["name"] == "Spring onion"
    assert resolve("  spring ONION ", records, "item")["id"] == 1
    assert resolve("2", records, "item")["name"] == "Onion"
    with pytest.raises(ToolError, match="Did you mean.*Onion"):
        resolve("onions", records, "item")
    with pytest.raises(ToolError, match="id 9"):
        resolve(9, records, "item")


def test_category_key_ignores_emoji_prefix():
    assert category_key("🥛 Dairy") == category_key("dairy") == "dairy"


def test_apply_edits_requires_exactly_one_match():
    text, errors = apply_edits("a b a", [DescriptionEdit(old="b", new="c")])
    assert text == "a c a" and not errors
    _, errors = apply_edits("a b a", [DescriptionEdit(old="a", new="x")])
    assert codes(errors) == {"edit_not_unique"}
    _, errors = apply_edits("a b a", [DescriptionEdit(old="zzz", new="x")])
    assert codes(errors) == {"edit_not_found"}
    # Later edits see earlier ones.
    text, errors = apply_edits("one", [DescriptionEdit(old="one", new="two"), DescriptionEdit(old="two", new="three")])
    assert text == "three" and not errors


def test_merge_update_patches_items_tags_and_description():
    u = RecipeUpdate(
        recipe=7,
        edits=[DescriptionEdit(old="@butter", new="@ghee")],
        set_items=[RecipeItemPatch(name="ghee", description="10 g"), RecipeItemPatch(name="egg", description="4")],
        remove_items=["butter"],
        add_tags=["quick"],
        remove_tags=["breakfast"],
    )
    draft, source, errors = merge_update(RAW, u)
    assert not errors
    assert "@ghee" in draft.description and "@butter" not in draft.description
    by_name = {i.name: i for i in draft.items}
    assert set(by_name) == {"Egg", "Salt", "ghee"}
    assert by_name["Egg"].description == "4"
    assert by_name["Salt"].description == "1 pinch"
    assert draft.tags == ("quick",)
    assert source == "https://example.org"
    assert draft.name == "Omelette" and draft.yields == 1


def test_merge_update_rejects_conflicts_and_missing_removals():
    u = RecipeUpdate(
        recipe=7,
        description="x",
        edits=[DescriptionEdit(old="a", new="b")],
        items=[],
        set_items=[],
        remove_tags=["dinner"],
    )
    _, _, errors = merge_update(RAW, u)
    assert codes(errors) == {"conflicting_fields", "remove_missing_tag"}
    _, _, errors = merge_update(RAW, RecipeUpdate(recipe=7, remove_items=["flour"]))
    assert codes(errors) == {"remove_missing_item"}


def _draft(name: str, item: str) -> RecipeDraft:
    return RecipeDraft(
        name=name,
        description=f"1. Use @{item.replace(' ', '_')}.",
        items=[RecipeItemDraft(item, "1")],
        tags=("dinner",),
        prep_time=1,
    )


def test_validate_batch_sees_earlier_entries():
    catalogue = [CatalogueItem(1, "Onion")]
    results = validate_batch(
        [(_draft("A", "shallot"), None), (_draft("A", "shallots"), None)],
        catalogue,
        [ExistingRecipe(5, "B")],
        force_new_items=False,
    )
    assert results[0].ok and results[0].new_items == ["shallot"]
    assert {"duplicate_recipe", "possible_duplicate_item"} <= codes(results[1].errors)


def test_validate_batch_lets_an_update_keep_its_own_name():
    results = validate_batch(
        [(_draft("B", "onion"), 5)], [CatalogueItem(1, "Onion")], [ExistingRecipe(5, "B")], False
    )
    assert results[0].ok


def test_payload_uses_existing_spelling():
    body = payload(
        RecipeDraft(
            name=" Soup ",
            description="",
            items=[RecipeItemDraft("spring onion", "2")],
            tags=("dinner", "new"),
        ),
        "",
        item_names={"spring onion": "Spring onion"},
        tag_names={"dinner": "Dinner"},
    )
    assert body["name"] == "Soup"
    assert body["items"] == [{"name": "Spring onion", "description": "2", "optional": False}]
    assert body["tags"] == ["Dinner", "new"]
    assert "source" not in body
