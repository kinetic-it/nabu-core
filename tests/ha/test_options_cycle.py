"""R33: Pegelzyklus ist wieder einstellbar (alarm_cycle_on/alarm_cycle_off).

Der Zyklus existiert seit R32 als Option, war aber in keinem Dialog erreichbar:
`alarm_bridge` liest `alarm_cycle_on`/`alarm_cycle_off`, der Options-Flow kannte
beide Schluessel nicht. Fuer die dateibasierte Klingelpause (Stufe B) muessen
beide auf 0 stehen, weil die 0.0-Phase des Zyklus am Echo 2 die Wiedergabe beendet.

Diese Tests halten drei Zusagen fest:
1. Beide Werte 0 schalten den softwareseitigen Zyklus ab.
2. Ein fehlendes Feld verliert seinen bisherigen Wert nicht (Options ersetzen das
   ganze Woerterbuch, deshalb ist das die eigentliche Migrationsfalle).
3. Ungueltige Kombinationen werden abgelehnt, statt den Wecker beim naechsten
   Reload mit einem ValueError zu zerstoeren.
"""

from __future__ import annotations

import pytest
from conftest import ConfigEntry, FakeHass
from test_options_flow import options_flow, schema_default, set_up

ALARM_OPTIONS = {
    "alarm_db": "alarm.sqlite",
    "alarm_targets": ["media_player.echo"],
    "alarm_ring_seconds": 60,
    "alarm_volume": 0.3,
    "alarm_media": "media-source://media_source/local/nabu_audio_test_2s.wav",
    "alarm_media_type": "audio/wav",
    "alarm_cycle_on": 4,
    "alarm_cycle_off": 3,
    "alarm_pilot": "Pilot",
    "alarm_denied": ["media_player.kuchendot"],
}

FORM_FIELDS = (
    "alarm_satellite",
    "alarm_music_entity",
    "alarm_ring_seconds",
    "alarm_volume",
    "alarm_media",
    "alarm_media_type",
    "alarm_cycle_on",
    "alarm_cycle_off",
)


async def alarm_entry(hass: FakeHass) -> ConfigEntry:
    return await set_up(hass, dict(ALARM_OPTIONS))


async def test_cycle_fields_show_the_current_values(hass: FakeHass) -> None:
    entry = await alarm_entry(hass)
    page = await options_flow(hass, entry).async_step_alarms()

    assert page["type"] == "form"
    assert page["step_id"] == "alarms"
    assert schema_default(page, "alarm_cycle_on") == 4
    assert schema_default(page, "alarm_cycle_off") == 3
    present = {str(marker) for marker in page["data_schema"].schema}
    for field in FORM_FIELDS:
        assert field in present, f"{field} fehlt im Wecker-Formular"


async def test_both_zero_disable_the_volume_cycle(hass: FakeHass) -> None:
    entry = await alarm_entry(hass)
    result = await options_flow(hass, entry).async_step_alarms(
        {
            "alarm_ring_seconds": 60,
            "alarm_volume": 0.3,
            "alarm_media": "media-source://media_source/local/nabu_audio_loop7s.wav",
            "alarm_media_type": "audio/wav",
            "alarm_cycle_on": 0,
            "alarm_cycle_off": 0,
        }
    )

    assert result["type"] == "create_entry"
    data = result["data"]
    assert data["alarm_cycle_on"] == 0
    assert data["alarm_cycle_off"] == 0
    assert data["alarm_media"].endswith("nabu_audio_loop7s.wav")
    # Alles andere bleibt, wie es war.
    for key, value in ALARM_OPTIONS.items():
        if key in ("alarm_cycle_on", "alarm_cycle_off", "alarm_media"):
            continue
        assert data[key] == value, f"{key} wurde veraendert"


async def test_omitted_cycle_fields_keep_their_values(hass: FakeHass) -> None:
    """Nur die Alarmdatei aendern darf den Zyklus nicht auf 0 zuruecksetzen."""
    entry = await alarm_entry(hass)
    result = await options_flow(hass, entry).async_step_alarms(
        {
            "alarm_ring_seconds": 60,
            "alarm_volume": 0.3,
            "alarm_media": "media-source://media_source/local/nabu_audio_loop7s.wav",
        }
    )

    assert result["type"] == "create_entry"
    assert result["data"]["alarm_cycle_on"] == 4
    assert result["data"]["alarm_cycle_off"] == 3


async def test_stored_values_survive_an_update(hass: FakeHass) -> None:
    entry = await alarm_entry(hass)
    result = await options_flow(hass, entry).async_step_alarms(
        {
            "alarm_ring_seconds": 60,
            "alarm_volume": 0.3,
            "alarm_media": "media-source://media_source/local/nabu_audio_loop7s.wav",
            "alarm_cycle_on": 0,
            "alarm_cycle_off": 0,
        }
    )
    await hass.config_entries.async_update_options(entry, result["data"])

    assert entry.options["alarm_cycle_on"] == 0
    assert entry.options["alarm_cycle_off"] == 0
    assert entry.options["alarm_ring_seconds"] == 60

    # Ein zweiter Besuch des Formulars zeigt die neuen Werte, nicht die alten.
    page = await options_flow(hass, entry).async_step_alarms()
    assert schema_default(page, "alarm_cycle_on") == 0
    assert schema_default(page, "alarm_cycle_off") == 0


async def test_pause_without_tone_is_rejected(hass: FakeHass) -> None:
    """`cycle_off` ohne `cycle_on` laesst den Adapter mit ValueError abbrechen."""
    entry = await alarm_entry(hass)
    result = await options_flow(hass, entry).async_step_alarms(
        {
            "alarm_ring_seconds": 60,
            "alarm_volume": 0.3,
            "alarm_media": "media-source://media_source/local/nabu_audio_loop7s.wav",
            "alarm_cycle_on": 0,
            "alarm_cycle_off": 3,
        }
    )

    assert result["type"] == "form"
    assert result["errors"] == {"base": "cycle_off_without_on"}
    assert entry.options["alarm_cycle_off"] == 3  # unveraendert


@pytest.mark.parametrize(
    ("cycle_on", "cycle_off", "error"),
    [
        (400, 0, "cycle_out_of_range"),
        (0, 400, "cycle_out_of_range"),
        (-5, 0, "cycle_out_of_range"),
        ("abc", 0, "cycle_not_a_number"),
        (0, "abc", "cycle_not_a_number"),
    ],
)
async def test_invalid_values_are_rejected(
    hass: FakeHass, cycle_on: object, cycle_off: object, error: str
) -> None:
    entry = await alarm_entry(hass)
    result = await options_flow(hass, entry).async_step_alarms(
        {
            "alarm_ring_seconds": 60,
            "alarm_volume": 0.3,
            "alarm_media": "media-source://media_source/local/nabu_audio_loop7s.wav",
            "alarm_cycle_on": cycle_on,
            "alarm_cycle_off": cycle_off,
        }
    )

    assert result["type"] == "form"
    assert result["errors"] == {"base": error}


@pytest.mark.parametrize("value", [0, 1, 4, 300])
async def test_boundary_values_are_accepted(hass: FakeHass, value: int) -> None:
    entry = await alarm_entry(hass)
    result = await options_flow(hass, entry).async_step_alarms(
        {
            "alarm_ring_seconds": 60,
            "alarm_volume": 0.3,
            "alarm_media": "media-source://media_source/local/nabu_audio_loop7s.wav",
            "alarm_cycle_on": value,
            "alarm_cycle_off": value,
        }
    )

    assert result["type"] == "create_entry"
    assert result["data"]["alarm_cycle_on"] == value
    assert result["data"]["alarm_cycle_off"] == value
