"""Alarm lifecycle ownership stays singular across entry changes.

The Home Assistant objects here are contract doubles.  The tick helper is installed
explicitly because the shared laboratory intentionally does not ship it.
"""

from __future__ import annotations

import asyncio
import sys
from datetime import UTC, datetime, timedelta
from pathlib import Path
from types import ModuleType, SimpleNamespace

from conftest import TOKEN, ConfigEntry, FakeHass

from custom_components.kinetic_voice_router import ALARM_REGISTRY_KEY
from custom_components.kinetic_voice_router.alarm_bridge import (
    ALARM_DOMAIN,
    CONF_ALARM_DB,
    CONF_ALARM_SATELLITE,
    CONF_ALARM_TARGETS,
    SERVICE_FIELDS,
)
from custom_components.kinetic_voice_router.const import (
    CONF_MODE,
    CONF_TOKEN,
    CONF_URL,
    CONF_VERIFY_TLS,
    DOMAIN,
)
from nabu_core.alarm_engine import AlarmStore
from nabu_core.dispatch import DispatchResult
from nabu_core.scheduler import Scheduler

TARGET = "media_player.lab"
SATELLITE = "assist_satellite.lab"


class ServiceBook:
    def __init__(self) -> None:
        self.registered: dict[tuple[str, str], object] = {}
        self.removed: list[tuple[str, str]] = []
        self.plays = 0
        self.stops = 0
        self.played = asyncio.Event()
        self.stopped = asyncio.Event()
        self.states: StateBook | None = None

    def async_register(self, domain, name, handler, **kwargs) -> None:
        assert (domain, name) not in self.registered, f"duplicate service {domain}.{name}"
        self.registered[(domain, name)] = handler

    def async_remove(self, domain, name) -> None:
        self.removed.append((domain, name))
        self.registered.pop((domain, name), None)

    async def async_call(self, domain, name, data, **kwargs) -> None:
        assert domain == "media_player"
        assert self.states is not None
        entity = data["entity_id"]
        if name == "play_media":
            self.plays += 1
            self.states.values[entity] = SimpleNamespace(
                state="playing", attributes={"media_content_id": data["media_content_id"]}
            )
            self.played.set()
        elif name == "media_stop":
            self.stops += 1
            previous = self.states.values[entity]
            self.states.values[entity] = SimpleNamespace(
                state="idle", attributes=previous.attributes
            )
            self.stopped.set()
        else:
            raise AssertionError(f"unexpected media service {name}")


class StateBook:
    def __init__(self) -> None:
        self.values: dict[str, object] = {}

    def get(self, entity_id):
        return self.values.get(entity_id)


class Bus:
    def __init__(self) -> None:
        self.callbacks: dict[str, list[object]] = {}

    def async_listen(self, event, callback):
        self.callbacks.setdefault(event, []).append(callback)

        def unsubscribe() -> None:
            self.callbacks[event].remove(callback)

        return unsubscribe


class TickClock:
    def __init__(self) -> None:
        self.records: list[dict[str, object]] = []

    def install(self, monkeypatch) -> None:
        module = ModuleType("homeassistant.helpers.event")

        def track(_hass, callback, _interval):
            record = {"callback": callback, "active": True, "unsubscribes": 0}
            self.records.append(record)

            def unsubscribe() -> None:
                record["active"] = False
                record["unsubscribes"] = int(record["unsubscribes"]) + 1

            return unsubscribe

        module.async_track_time_interval = track
        monkeypatch.setitem(sys.modules, "homeassistant.helpers.event", module)

    @property
    def active(self) -> list[dict[str, object]]:
        return [record for record in self.records if record["active"]]


def configure_hass(hass: FakeHass, tmp_path) -> ServiceBook:
    services = ServiceBook()
    states = StateBook()
    states.values[TARGET] = SimpleNamespace(state="idle", attributes={})
    states.values[SATELLITE] = SimpleNamespace(state="idle", attributes={})
    services.states = states
    hass.services = services
    hass.states = states
    hass.bus = Bus()
    hass.config.time_zone = "UTC"
    hass.config.path = lambda name: str(tmp_path / name)
    hass.background: list[asyncio.Task] = []

    def create_task(coro):
        task = asyncio.create_task(coro)
        hass.background.append(task)
        return task

    hass.async_create_task = create_task
    return services


def options(*, enabled: bool = True, satellite: bool = False) -> dict:
    result = {CONF_MODE: "active"}
    if enabled:
        result.update({CONF_ALARM_DB: "alarms.sqlite", CONF_ALARM_TARGETS: [TARGET]})
    if satellite:
        result[CONF_ALARM_SATELLITE] = SATELLITE
    return result


def add_entry(hass: FakeHass, opts: dict) -> ConfigEntry:
    return hass.config_entries.add(
        ConfigEntry(
            domain=DOMAIN,
            entry_id="alarm-entry",
            data={
                CONF_URL: hass.companion.base_url,
                CONF_TOKEN: TOKEN,
                CONF_VERIFY_TLS: True,
            },
            options=opts,
            minor_version=3,
        )
    )


def service_names(services: ServiceBook) -> set[str]:
    return {name for domain, name in services.registered if domain == ALARM_DOMAIN}


async def settle_background(hass: FakeHass) -> None:
    if hass.background:
        await asyncio.wait_for(asyncio.gather(*hass.background), 10)


async def test_alarm_setup_then_unload_owns_one_clock_and_service_set(
    hass, tmp_path, monkeypatch
) -> None:
    clock = TickClock()
    clock.install(monkeypatch)
    services = configure_hass(hass, tmp_path)
    entry = add_entry(hass, options())

    assert await hass.config_entries.async_setup(entry.entry_id) is True
    assert len(clock.active) == 1
    assert service_names(services) == {f"alarm_{name}" for name in SERVICE_FIELDS}
    assert ALARM_REGISTRY_KEY in hass.data

    assert await hass.config_entries.async_unload(entry.entry_id) is True
    assert clock.active == []
    assert all(record["unsubscribes"] == 1 for record in clock.records)
    assert service_names(services) == set()
    assert ALARM_REGISTRY_KEY not in hass.data
    await settle_background(hass)


async def test_reloads_leave_only_the_new_clock_and_can_disable_alarms(
    hass, tmp_path, monkeypatch
) -> None:
    clock = TickClock()
    clock.install(monkeypatch)
    services = configure_hass(hass, tmp_path)
    entry = add_entry(hass, options())
    assert await hass.config_entries.async_setup(entry.entry_id)

    for _ in range(4):
        assert await hass.config_entries.async_reload(entry.entry_id)
    await hass.config_entries.async_update_options(entry, options())

    assert len(clock.records) == 6  # first setup plus four direct reloads and one option reload
    assert len(clock.active) == 1
    assert all(record["unsubscribes"] == 1 for record in clock.records[:-1])
    assert service_names(services) == {f"alarm_{name}" for name in SERVICE_FIELDS}

    await hass.config_entries.async_update_options(entry, options(enabled=False))
    assert clock.active == []
    assert service_names(services) == set()
    assert ALARM_REGISTRY_KEY not in hass.data
    await settle_background(hass)


async def test_failed_unload_keeps_the_complete_old_alarm_layer(
    hass, tmp_path, monkeypatch
) -> None:
    clock = TickClock()
    clock.install(monkeypatch)
    services = configure_hass(hass, tmp_path)
    entry = add_entry(hass, options())
    assert await hass.config_entries.async_setup(entry.entry_id)

    async def refuse(*_args) -> bool:
        return False

    monkeypatch.setattr(hass.config_entries, "async_unload_platforms", refuse)
    assert await hass.config_entries.async_unload(entry.entry_id) is False

    assert len(clock.active) == 1
    assert service_names(services) == {f"alarm_{name}" for name in SERVICE_FIELDS}
    assert ALARM_REGISTRY_KEY in hass.data
    await settle_background(hass)


class HoldingPlayer:
    def __init__(self) -> None:
        self.calls = 0
        self.started = asyncio.Event()
        self.release = asyncio.Event()

    async def ring(self, _target: str) -> DispatchResult:
        self.calls += 1
        self.started.set()
        await self.release.wait()
        return DispatchResult("completed")


async def test_concurrent_tick_sources_share_one_database_writer(tmp_path, monkeypatch) -> None:
    path = Path(tmp_path) / "shared.sqlite"
    store = AlarmStore(path, timezone_name="UTC")
    now = datetime.now(UTC)
    store.create(now, now=now - timedelta(seconds=1))
    player = HoldingPlayer()
    first = Scheduler(store, player, TARGET)
    second = Scheduler(AlarmStore(path, timezone_name="UTC"), player, TARGET)
    second_entered = asyncio.Event()
    original_recover = second._recover_locked

    def observe_second(*args, **kwargs):
        second_entered.set()
        return original_recover(*args, **kwargs)

    monkeypatch.setattr(second, "_recover_locked", observe_second)
    first_task = asyncio.create_task(first.tick(now))
    await asyncio.wait_for(player.started.wait(), 10)
    assert await asyncio.wait_for(second.tick(now), 10) == []
    assert second_entered.is_set() is False, (
        "the second source must be rejected at the database lock"
    )
    player.release.set()
    result = await asyncio.wait_for(first_task, 10)
    assert len(result) == 1 and player.calls == 1


async def test_reload_during_a_ring_preserves_one_occurrence_and_new_stop_ends_it(
    hass, tmp_path, monkeypatch
) -> None:
    clock = TickClock()
    clock.install(monkeypatch)
    services = configure_hass(hass, tmp_path)
    entry = add_entry(hass, options(satellite=True))
    assert await hass.config_entries.async_setup(entry.entry_id)
    old_registry = hass.data[ALARM_REGISTRY_KEY]
    now = datetime.now(UTC)
    old_registry.layer.store.create(now, now=now - timedelta(seconds=1))

    old_tick = clock.active[0]["callback"]
    old_task = asyncio.create_task(old_tick(now))
    await asyncio.wait_for(services.played.wait(), 10)
    assert services.plays == 1

    assert await hass.config_entries.async_reload(entry.entry_id)
    assert len(clock.active) == 1
    new_tick = clock.active[0]["callback"]
    await asyncio.wait_for(new_tick(now), 10)
    assert services.plays == 1

    handler = services.registered[(ALARM_DOMAIN, "alarm_stop")]
    stopped = await handler(SimpleNamespace(data={}))
    assert stopped["code"] == "STOP_REQUESTED"
    await asyncio.wait_for(services.stopped.wait(), 10)
    await asyncio.wait_for(old_task, 10)
    assert services.plays == 1
    assert old_registry.layer.scheduler.occurrences()[0].status == "skipped"
    await settle_background(hass)
