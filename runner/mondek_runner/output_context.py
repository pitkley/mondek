# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Bounded declarations and evidence for the output context v1 protocol."""

import json
import re
from collections.abc import Mapping
from dataclasses import dataclass
from datetime import datetime, timedelta
from typing import Any

_CODE = re.compile(r"[a-z][a-z0-9_]{0,31}")
_END = re.compile(
    r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?Z"
)


class ContextError(ValueError):
    """The worker can preserve the measurement without its optional context."""


def _code(value: Any) -> bool:
    return type(value) is str and value != "unknown" and bool(_CODE.fullmatch(value))


def _keys(value: Any) -> None:
    if (
        not isinstance(value, Mapping)
        or not 1 <= len(value) <= 8
        or not all(map(_code, value))
    ):
        raise ContextError("context requires 1–8 named fields")


def validate_context_schema(schema: Any) -> None:
    _keys(schema)
    for field in schema.values():
        if not isinstance(field, dict) or field.keys() != {
            "values",
            "max_age_seconds",
            "transitions",
        }:
            raise ContextError("invalid context field")
        values = field["values"]
        age = field["max_age_seconds"]
        transitions = field["transitions"]
        if not (
            isinstance(values, list)
            and 1 <= len(values) <= 16
            and all(map(_code, values))
            and len(set(values)) == len(values)
            and type(age) is int
            and 1 <= age <= 86400
            and isinstance(transitions, list)
            and len(transitions) <= len(values) * (len(values) - 1)
        ):
            raise ContextError("invalid context codes, age or transition count")
        seen = set()
        for pair in transitions:
            if not (
                isinstance(pair, list)
                and len(pair) == 2
                and pair[0] != pair[1]
                and all(code in values for code in pair)
                and tuple(pair) not in seen
            ):
                raise ContextError("invalid context transition")
            seen.add(tuple(pair))


@dataclass(frozen=True)
class ContextField:
    values: tuple[str, ...]
    max_age_seconds: int
    transitions: tuple[tuple[str, str], ...] = ()

    def __post_init__(self) -> None:
        validate_context_schema({"field": self.to_dict()})

    def to_dict(self) -> dict[str, Any]:
        if not (
            isinstance(self.values, tuple)
            and isinstance(self.transitions, tuple)
            and all(isinstance(pair, tuple) for pair in self.transitions)
        ):
            raise ContextError("use tuples for context codes and transitions")
        return {
            "values": list(self.values),
            "max_age_seconds": self.max_age_seconds,
            "transitions": [list(pair) for pair in self.transitions],
        }


def context_metadata(fields: Mapping[str, ContextField] | None) -> dict[str, Any]:
    if fields is None:
        return {}
    _keys(fields)
    if not all(isinstance(field, ContextField) for field in fields.values()):
        raise ContextError("output context requires ContextField declarations")
    schema = {key: field.to_dict() for key, field in fields.items()}
    validate_context_schema(schema)
    return {"context": schema}


@dataclass(frozen=True)
class ContextValue:
    """Validated at serialization so invalid context cannot hide a failure."""

    value: str
    valid_until: str


def _validate_values(values: Any) -> None:
    _keys(values)
    for entry in values.values():
        if not (
            isinstance(entry, dict)
            and entry.keys() == {"value", "valid_until"}
            and _code(entry["value"])
            and type(entry["valid_until"]) is str
            and _END.fullmatch(entry["valid_until"])
        ):
            raise ContextError("invalid context value or validity end")
        try:
            datetime.fromisoformat(entry["valid_until"])
        except ValueError:
            raise ContextError("invalid context validity end") from None
    if len(json.dumps(values, separators=(",", ":"))) > 1024:
        raise ContextError("context exceeds 1024 bytes")


def serialize_context(context: Mapping[str, ContextValue]) -> dict[str, Any]:
    _keys(context)
    if not all(isinstance(value, ContextValue) for value in context.values()):
        raise ContextError("result context requires ContextValue entries")
    values = {
        key: {"value": item.value, "valid_until": item.valid_until}
        for key, item in context.items()
    }
    _validate_values(values)
    return values


def strip_invalid_context(
    report: dict[str, Any], outputs: list[dict[str, Any]]
) -> bool:
    """Recheck worker frames against the frozen assignment before spooling."""
    schemas = {row["key"]: row["context"] for row in outputs if "context" in row}
    stripped = False
    for result in report["results"]:
        if "context" not in result:
            continue
        try:
            if "deferral" in result:
                raise ContextError("deferred output")
            values = result["context"]
            _validate_values(values)
            schema = schemas[result["key"]]
            # A null source uses evaluation time, unknown until collection ends.
            # The worker can still check membership before emitting that frame.
            source = result.get("source_at") or report.get("evaluated_at")
            for key, entry in values.items():
                field = schema[key]
                if entry["value"] not in field["values"]:
                    raise ContextError("context outside declaration")
                if source is not None:
                    age = datetime.fromisoformat(
                        entry["valid_until"]
                    ) - datetime.fromisoformat(source)
                    if (
                        not timedelta(0)
                        < age
                        <= timedelta(seconds=field["max_age_seconds"])
                    ):
                        raise ContextError("context outside validity range")
        except (ValueError, KeyError, TypeError):
            del result["context"]
            stripped = True
    return stripped


def validate_output_context(schemas: dict[str, Any]) -> None:
    for schema in schemas.values():
        validate_context_schema(schema)
    if (
        schemas
        and len(json.dumps(schemas, ensure_ascii=False, separators=(",", ":")).encode())
        > 16384
    ):
        raise ContextError("output context schemas exceed 16384 bytes per check")
