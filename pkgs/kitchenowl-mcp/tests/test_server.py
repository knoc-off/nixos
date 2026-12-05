"""Tools end to end through an in-memory MCP client, against a fake KitchenOwl
that records every request. Covers the batch contract: refuse-all on a
validation error, stop-and-report on an API failure."""

from __future__ import annotations

import asyncio
import json
from typing import Any

import httpx
import pytest
from fastmcp import Client
from fastmcp.exceptions import ToolError

from kitchenowl_mcp.client import KitchenOwlClient
from kitchenowl_mcp.config import Config
from kitchenowl_mcp.server import build_server

ITEMS = [
    {"id": 1, "name": "Egg", "icon": None, "category": {"name": "🥚 Eggs"}},
    {"id": 2, "name": "Salt", "icon": None, "category": None},
    {"id": 3, "name": "Butter", "icon": None, "category": None},
    {"id": 4, "name": "Spring onion", "icon": None, "category": None},
]
OMELETTE = {
    "id": 7,
    "name": "Omelette",
    "description": "1. Beat the @egg{3} with @salt.\n2. Cook in @butter.\n",
    "items": [
        {"id": 1, "name": "Egg", "description": "3", "optional": False},
        {"id": 2, "name": "Salt", "description": "1 pinch", "optional": False},
        {"id": 3, "name": "Butter", "description": "10 g", "optional": True},
    ],
    "tags": [{"id": 1, "name": "Breakfast"}],
    "yields": 1,
    "prep_time": 5,
    "cook_time": 5,
    "planned": False,
    "planned_cooking_dates": [],
}


class FakeKitchenOwl:
    def __init__(self) -> None:
        self.writes: list[tuple[str, str, Any]] = []

    def __call__(self, request: httpx.Request) -> httpx.Response:
        method, path = request.method, request.url.path.removeprefix("/api")
        body = json.loads(request.content) if request.content else None
        if method != "GET":
            self.writes.append((method, path, body))
            return httpx.Response(200, json={"id": 100 + len(self.writes), **(body or {})})
        routes = {
            "/household/1/item": ITEMS,
            "/household/1/recipe": [OMELETTE],
            "/household/1/tag": [{"id": 1, "name": "Breakfast"}, {"id": 2, "name": "Dinner"}],
            "/recipe/7": OMELETTE,
            "/household/1/shoppinglist": [
                {"id": 2, "name": "Hardware", "items": []},
                {"id": 1, "name": "Default", "items": [{"id": 2, "name": "Salt", "description": "1 kg"}]},
            ],
            "/household/1/planner": [
                {"recipe_id": 7, "cooking_date": 1798070400000, "yields": 2, "recipe": OMELETTE},
            ],
        }
        return httpx.Response(200, json=routes[path])


def call(tool: str, args: dict[str, Any], fake: FakeKitchenOwl) -> Any:
    config = Config("http://ko", "token", 1, "127.0.0.1", 0, None, True, 60)
    client = KitchenOwlClient(config)
    client._client = httpx.AsyncClient(base_url="http://ko/api", transport=httpx.MockTransport(fake))

    async def go():
        async with Client(build_server(config, client)) as c:
            return (await c.call_tool(tool, args)).structured_content

    return asyncio.run(go())


def error_body(exc: pytest.ExceptionInfo) -> dict[str, Any]:
    text = str(exc.value)
    return json.loads(text[text.index("{"):])


def test_update_recipes_partial_writes_merged_recipe():
    fake = FakeKitchenOwl()
    result = call(
        "update_recipes",
        {"updates": [{
            "recipe": "omelette",
            "edits": [{"old": "@butter", "new": "@spring_onion"}],
            "set_items": [{"name": "spring onion", "description": "1"}],
            "remove_items": ["butter"],
            "add_tags": ["dinner"],
        }]},
        fake,
    )
    assert result["dry_run"] is False and result["changes"][0]["id"] == 7
    [(method, path, body)] = fake.writes
    assert (method, path) == ("POST", "/recipe/7")
    assert "@spring_onion" in body["description"]
    assert {i["name"] for i in body["items"]} == {"Egg", "Salt", "Spring onion"}
    assert body["tags"] == ["Breakfast", "Dinner"]


def test_update_recipes_refuses_whole_batch_on_one_error():
    fake = FakeKitchenOwl()
    with pytest.raises(ToolError) as exc:
        call(
            "update_recipes",
            {"updates": [
                {"recipe": 7, "yields": 2},
                {"recipe": "Pancakes", "yields": 2},
            ]},
            fake,
        )
    assert fake.writes == []
    body = error_body(exc)
    assert [v["where"] for v in body["violations"] if v["severity"] == "error"] == ["updates[1]"]


def test_create_recipes_reports_what_was_written_before_a_failure():
    recipe = {
        "description": "1. Fry the @egg.",
        "items": [{"name": "egg", "description": "2"}],
        "tags": ["breakfast"],
        "prep_time": 1,
    }
    fake = FakeKitchenOwl()
    batch = {"recipes": [{**recipe, "name": "Fried egg"}, {**recipe, "name": "Egg again"}]}
    dry = call("create_recipes", {**batch, "dry_run": True}, fake)
    assert fake.writes == [] and len(dry["changes"]) == 2
    assert dry["changes"][0]["detail"]["would_send"]["tags"] == ["Breakfast"]

    calls = {"n": 0}

    def fail_second(request: httpx.Request) -> httpx.Response:
        if request.method == "POST":
            calls["n"] += 1
            if calls["n"] == 2:
                return httpx.Response(500, text="boom")
        return fake(request)

    with pytest.raises(ToolError) as exc:
        call("create_recipes", batch, fail_second)
    body = error_body(exc)
    assert "recipes[1]" in body["error"]
    assert [c["target"] for c in body["written"]] == ["Fried egg"]


def test_shopping_list_add_routes_and_dedup_guard():
    fake = FakeKitchenOwl()
    result = call(
        "shopping_list_add",
        {
            "items": [{"name": "egg", "description": "6"}, {"name": "salt", "description": "500 g"}],
            "recipes": [{"recipe": "Omelette"}],
        },
        fake,
    )
    assert [c["action"] for c in result["changes"]] == ["add_to_list", "set_list_amount", "add_recipe_items"]
    assert fake.writes[0] == ("POST", "/shoppinglist/1/add-item-by-name", {"name": "Egg", "description": "6"})
    assert fake.writes[1] == ("POST", "/shoppinglist/1/item/2", {"description": "500 g"})
    # Optional butter is skipped.
    assert [i["name"] for i in fake.writes[2][2]["items"]] == ["Egg", "Salt"]

    with pytest.raises(ToolError) as exc:
        call("shopping_list_add", {"items": [{"name": "eggs"}]}, FakeKitchenOwl())
    assert error_body(exc)["violations"][0]["code"] == "possible_duplicate_item"


def test_plan_meals_dates_and_unknown_entries():
    fake = FakeKitchenOwl()
    result = call(
        "plan_meals",
        {"remove": [{"recipe": 7, "date": "2026-12-24"}], "add": [{"recipe": 7, "date": "2026-12-26", "yields": 3}]},
        fake,
    )
    assert [c["action"] for c in result["changes"]] == ["unplan", "plan"]
    assert fake.writes[0] == ("DELETE", "/household/1/planner/recipe/7", {"cooking_date": 1798070400000})
    assert fake.writes[1][2] == {"recipe_id": 7, "cooking_date": 1798243200000, "yields": 3}

    with pytest.raises(ToolError) as exc:
        call("plan_meals", {"remove": [{"recipe": 7}]}, FakeKitchenOwl())
    assert "2026-12-24" in error_body(exc)["violations"][0]["message"]


def test_reads_are_compact():
    plan = call("get_meal_plan", {}, FakeKitchenOwl())["result"]
    assert plan == [{"date": "2026-12-24", "recipe_id": 7, "recipe": "Omelette", "yields": 2}]
    sl = call("get_shopping_list", {}, FakeKitchenOwl())
    assert sl["name"] == "Default" and sl["other_lists"] == ["Hardware"]
    items = call("list_items", {"category": "eggs"}, FakeKitchenOwl())["result"]
    assert [i["name"] for i in items] == ["Egg"]
