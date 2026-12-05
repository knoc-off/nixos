"""Tool inputs and outputs: the MCP contract.

Anything that names a recipe, item, tag or shopping list accepts either its id
(an integer) or its name (a string, matched case-insensitively). Every write
returns the same `WriteResult` shape.
"""

from __future__ import annotations

# Module alias: a field called `date` would otherwise shadow the type inside the
# class body and break pydantic's annotation evaluation.
import datetime as dt
from typing import Any

from pydantic import BaseModel, Field

Ref = int | str


# inputs


class RecipeItemInput(BaseModel):
    name: str = Field(
        description=(
            "Generic ingredient name, matched case-insensitively against the "
            "household catalogue. A name that does not exist is created."
        )
    )
    description: str = Field(
        default="",
        description="Amount, e.g. '200 g'. Scales with servings. Not part of the name.",
    )
    optional: bool = Field(
        default=False,
        description="True only if the recipe works without this ingredient.",
    )


class RecipeInput(BaseModel):
    name: str
    description: str = Field(description="Markdown method, referencing items as @item_name.")
    items: list[RecipeItemInput]
    yields: int = Field(default=1, description="Servings the amounts are written for.")
    tags: list[str] = Field(default_factory=list)
    prep_time: int = Field(default=0, description="Minutes.")
    cook_time: int = Field(default=0, description="Minutes.")
    source: str = Field(default="", description="URL the recipe came from, if any.")


class RecipeItemPatch(BaseModel):
    name: str = Field(description="Item to add, or to change if the recipe already has it.")
    description: str | None = Field(
        default=None, description="New amount. Omit to keep the current one ('' for a new item)."
    )
    optional: bool | None = Field(
        default=None, description="Omit to keep the current value (false for a new item)."
    )


class DescriptionEdit(BaseModel):
    old: str = Field(description="Exact text that occurs exactly once in the description.")
    new: str = Field(description="Replacement text. Edits apply in order.")


class RecipeUpdate(BaseModel):
    """Omitted fields keep their current value. Each list field takes either the
    whole new list or the add/remove form, not both."""

    recipe: Ref = Field(description="Recipe id or name.")
    name: str | None = None
    description: str | None = Field(default=None, description="Replace the whole description.")
    edits: list[DescriptionEdit] | None = Field(
        default=None, description="Find-and-replace edits to the current description."
    )
    items: list[RecipeItemInput] | None = Field(
        default=None, description="Replace the whole item list."
    )
    set_items: list[RecipeItemPatch] | None = Field(
        default=None, description="Add items, or change the amount/optional flag of existing ones."
    )
    remove_items: list[str] | None = Field(default=None, description="Item names to drop.")
    tags: list[str] | None = Field(default=None, description="Replace the whole tag list.")
    add_tags: list[str] | None = None
    remove_tags: list[str] | None = None
    yields: int | None = None
    prep_time: int | None = None
    cook_time: int | None = None
    source: str | None = None


class ItemUpdate(BaseModel):
    """Either change fields, or merge into another item. Not both."""

    item: Ref = Field(description="Catalogue item id or name.")
    name: str | None = Field(default=None, description="Rename. Must not clash with another item.")
    category: str | None = Field(
        default=None, description="Category name (emoji prefix optional); '' clears it."
    )
    icon: str | None = Field(default=None, description="Icon key; '' clears it.")
    merge_into: Ref | None = Field(
        default=None,
        description=(
            "Merge this item into that one: recipes, shopping lists and history "
            "move over, and this item is deleted."
        ),
    )


class TagUpdate(BaseModel):
    """Exactly one of name, merge_into or delete."""

    tag: Ref = Field(description="Tag id or name.")
    name: str | None = Field(default=None, description="Rename.")
    merge_into: Ref | None = Field(
        default=None, description="Move this tag's recipes to that tag and delete this one."
    )
    delete: bool = Field(default=False, description="Delete the tag from every recipe.")


class ShoppingItemInput(BaseModel):
    name: str = Field(description="Item name; reuse catalogue names.")
    description: str = Field(
        default="",
        description="Amount. Replaces the amount if the item is already on the list.",
    )


class RecipeToList(BaseModel):
    recipe: Ref = Field(description="Recipe id or name.")
    include_optional: bool = Field(default=False, description="Also add optional items.")


class PlanAdd(BaseModel):
    recipe: Ref = Field(description="Recipe id or name.")
    date: dt.date | None = Field(
        default=None, description="ISO date. Omit to plan without a date."
    )
    yields: int | None = Field(default=None, description="Servings to cook, if not the recipe's.")


class PlanRemove(BaseModel):
    recipe: Ref = Field(description="Recipe id or name.")
    date: dt.date | None = Field(default=None, description="ISO date. Omit for the undated entry.")


# outputs


class ItemOut(BaseModel):
    id: int
    name: str
    icon: str | None = None
    category: str | None = None


class RecipeSummary(BaseModel):
    id: int
    name: str
    yields: int | None = None
    time: int | None = None
    prep_time: int | None = None
    cook_time: int | None = None
    tags: list[str] = Field(default_factory=list)


class RecipeItemOut(BaseModel):
    name: str
    description: str = ""
    optional: bool = False


class RecipeDetail(RecipeSummary):
    description: str = ""
    source: str = ""
    items: list[RecipeItemOut] = Field(default_factory=list)
    planned_dates: list[dt.date] = Field(default_factory=list)
    planned_undated: bool = False


class TagOut(BaseModel):
    id: int
    name: str
    recipes: int


class ShoppingItemOut(BaseModel):
    name: str
    description: str = ""
    category: str | None = None


class ShoppingListOut(BaseModel):
    id: int
    name: str
    items: list[ShoppingItemOut]
    other_lists: list[str] = Field(default_factory=list)


class PlanEntryOut(BaseModel):
    date: dt.date | None
    recipe_id: int
    recipe: str
    yields: int | None = None


class ViolationOut(BaseModel):
    where: str | None = Field(
        default=None, description="Which batch entry, e.g. 'updates[1]'."
    )
    code: str
    severity: str
    message: str


class Change(BaseModel):
    where: str
    action: str
    target: str
    id: int | None = None
    detail: dict[str, Any] = Field(default_factory=dict)


class WriteResult(BaseModel):
    dry_run: bool
    changes: list[Change]
    new_items: list[str] = Field(
        default_factory=list, description="Catalogue items created (or that would be)."
    )
    warnings: list[ViolationOut] = Field(default_factory=list)
