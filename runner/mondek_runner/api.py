# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Small ordinary-Python authoring API supporting sync and async consumers."""

from __future__ import annotations

import inspect
import re
from collections.abc import AsyncIterator, Callable, Iterable, Mapping
from dataclasses import asdict, dataclass, fields
from datetime import UTC, datetime
from types import MappingProxyType
from typing import TYPE_CHECKING, Any, Literal, TypeVar

from ._text import DETAIL_OMISSION
from ._text import truncate_utf8 as truncate_utf8
from .output_context import ContextError, ContextValue, serialize_context

if TYPE_CHECKING:
    from .authoring import Environment, Output, Parameter, Placement, Urgency
    from .discovery import Discovery

_CheckFunction = TypeVar("_CheckFunction", bound=Callable[..., Any])

Health = Literal["OK", "WARN", "CRIT", "UNKNOWN"]
MAX_DETAILS_BYTES = 16 * 1024
MAX_FINDINGS = 128
MAX_IMPACTS = 16
_HEALTH_ORDER: dict[Health, int] = {"OK": 0, "WARN": 1, "UNKNOWN": 2, "CRIT": 3}


class _CollectionTime:
    pass


_COLLECTION_TIME = _CollectionTime()


def _source_time(value: str | None | _CollectionTime) -> str | None:
    return timestamp() if isinstance(value, _CollectionTime) else value


def timestamp() -> str:
    return datetime.now(UTC).isoformat(timespec="microseconds").replace("+00:00", "Z")


def validate_source_at(source_at: str | None, now: str) -> None:
    """Reject unusable source evidence before it can invalidate the whole report."""
    if source_at is None:
        return
    if not isinstance(source_at, str) or not re.fullmatch(
        r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}(?:Z|\+00:00)", source_at
    ):
        raise ValueError("source_at must be a UTC timestamp with six fractional digits")
    source = datetime.fromisoformat(source_at)
    if source.year < 2000 or source > datetime.fromisoformat(now):
        raise ValueError("source_at must be between year 2000 and collection time")


def validate_summary(summary: str) -> None:
    """Authored summaries must match the controller's bounded text contract."""
    if not isinstance(summary, str) or "\x00" in summary:
        raise ValueError("result summary must be text within 2048 bytes without NUL")
    try:
        size = len(summary.encode("utf-8"))
    except UnicodeEncodeError as error:
        raise ValueError("result summary must be valid UTF-8 text") from error
    if size > 2048:
        raise ValueError("result summary exceeds 2048-byte output cap")


def validate_details(details: str | None) -> None:
    """Details are bounded plain text, never interpreted markup or binary data."""
    if details is None:
        return
    if not isinstance(details, str) or "\x00" in details:
        raise ValueError("result details must be plain text without NUL")
    try:
        size = len(details.encode("utf-8"))
    except UnicodeEncodeError as error:
        raise ValueError("result details must be valid UTF-8 text") from error
    if size > MAX_DETAILS_BYTES:
        raise ValueError("result details exceeds 16384-byte output cap")


def bounded_details(lines: Iterable[str]) -> str:
    """Join a bounded prefix of plain text lines and mark omitted evidence."""
    parts: list[str] = []
    remaining = MAX_DETAILS_BYTES
    for line in lines:
        if not isinstance(line, str) or "\x00" in line:
            raise ValueError("result details must be plain text without NUL")
        separator = "\n" if parts else ""
        prefix = line[: remaining + 1]
        try:
            size = len(separator) + len(prefix.encode("utf-8"))
        except UnicodeEncodeError as error:
            raise ValueError("result details must be valid UTF-8 text") from error
        if size > remaining:
            suffix = "\n\n" + DETAIL_OMISSION
            leading = "".join(parts) + separator + prefix
            return truncate_utf8(leading, MAX_DETAILS_BYTES - len(suffix)) + suffix
        parts.append(separator + prefix)
        remaining -= size
    return "".join(parts)


def validate_invocation_scope(value: Mapping[str, Any]) -> None:
    """Output/result extensions cannot silently override their declared scope."""
    if "environment" in value or "environment_label" in value:
        raise ValueError(
            "one monitored environment per invocation; "
            "use separate environment bindings, not output/result environment fields"
        )


@dataclass(frozen=True)
class Impact:
    """A consumer-declared material consequence with a stable identity."""

    key: str
    label: str

    def __post_init__(self) -> None:
        from .authoring import label, stable_key

        stable_key(self.key, "impact key")
        label(self.label, "impact label")


def validate_impacts(impacts: tuple[Impact, ...]) -> None:
    if not isinstance(impacts, tuple) or len(impacts) > MAX_IMPACTS:
        raise ValueError("result impacts require a tuple of at most 16 Impact values")
    seen: set[str] = set()
    for impact in impacts:
        if not isinstance(impact, Impact):
            raise ValueError("result impacts require Impact values")
        # Recheck even frozen values at the serialization boundary.
        impact.__post_init__()
        if impact.key in seen:
            raise ValueError("result impact keys must be distinct")
        seen.add(impact.key)


@dataclass(frozen=True)
class DeferredOwner:
    """The exact check and output that can evaluate a deferred result."""

    check_key: str
    output_key: str

    def __post_init__(self) -> None:
        for key in (self.check_key, self.output_key):
            if not isinstance(key, str) or not key.strip() or "\0" in key:
                raise ValueError("Deferral requires exact owner check and output keys")
            if len(key.encode()) > 200:
                raise ValueError("Deferral owner keys may contain at most 200 bytes")


def validate_deferral(result: Mapping[str, Any]) -> None:
    if "deferral" not in result:
        return
    owner = result["deferral"]
    if not isinstance(owner, dict) or set(owner) != {"check_key", "output_key"}:
        raise ValueError("Invalid deferred output owner")
    DeferredOwner(**owner)
    reason = result.get("summary")
    if (
        result.get("health") != "UNKNOWN"
        or result.get("value") is not None
        or result.get("source_at") is not None
        or result.get("impacts")
        or "discovery" in result
        or not isinstance(reason, str)
        or not reason.strip()
    ):
        raise ValueError("Deferral requires a reason and carries no measurement")


@dataclass(frozen=True)
class Result:
    key: str
    health: Health
    summary: str
    value: float | int | None = None
    source_at: str | None = None
    details: str | None = None
    impacts: tuple[Impact, ...] = ()
    discovery: Discovery | None = None
    deferral: DeferredOwner | None = None
    context: Mapping[str, ContextValue] | None = None

    def __post_init__(self) -> None:
        validate_summary(self.summary)
        validate_details(self.details)
        validate_impacts(self.impacts)
        if isinstance(self.context, Mapping):
            object.__setattr__(self, "context", MappingProxyType(dict(self.context)))
        if self.discovery is not None:
            from .discovery import Discovery

            if not isinstance(self.discovery, Discovery):
                raise ValueError("result discovery requires a Discovery value")
            self.discovery.to_dict()
        if self.health == "OK" and self.impacts:
            raise ValueError("OK results cannot declare failure impacts")
        if self.deferral is not None:
            if not isinstance(self.deferral, DeferredOwner):
                raise ValueError("deferral requires a DeferredOwner")
            value = {
                "health": self.health,
                "summary": self.summary,
                "value": self.value,
                "source_at": self.source_at,
                "impacts": self.impacts,
                "deferral": asdict(self.deferral),
            }
            if self.discovery is not None:
                value["discovery"] = self.discovery
            validate_deferral(value)

    def to_dict(self) -> dict[str, Any]:
        self.__post_init__()
        result = {
            field.name: getattr(self, field.name)
            for field in fields(self)
            if field.name not in ("discovery", "deferral", "context")
        }
        if self.discovery is not None:
            result["discovery"] = self.discovery.to_dict()
        if self.deferral is not None:
            result["deferral"] = asdict(self.deferral)
        if self.context is not None:
            if self.deferral is not None:
                raise ContextError("deferred outputs cannot have context")
            result["context"] = serialize_context(self.context)
        validate_invocation_scope(result)
        if self.details is None:
            del result["details"]
        if self.impacts:
            result["impacts"] = [asdict(impact) for impact in self.impacts]
        else:
            del result["impacts"]
        return result


class ResultBuilder:
    """Accumulate bounded findings about one fixed output into a frozen result.

    Builder-level impacts describe the failed check and apply only to non-OK
    snapshots. Findings add explicit impacts; their prose never creates identities.
    """

    def __init__(
        self,
        key: str,
        *,
        ok_summary: str,
        fail_summary: str,
        base_details: str | None = None,
        value: float | int | None = None,
        source_at: str | None | _CollectionTime = _COLLECTION_TIME,
        impacts: tuple[Impact, ...] = (),
        discovery: Discovery | None = None,
        context: Mapping[str, ContextValue] | None = None,
    ) -> None:
        validate_summary(ok_summary)
        validate_summary(fail_summary)
        validate_details(base_details)
        validate_impacts(impacts)
        self._discovery = discovery
        self._context = context
        self._key = key
        self._ok_summary = ok_summary
        self._fail_summary = fail_summary
        self._details = base_details
        self._value = value
        self._source_at = _source_time(source_at)
        self._health: Health = "OK"
        self._count = 0
        self._failure: str | None = None
        self._impacts = {impact.key: impact for impact in impacts}

    def add(
        self,
        health: Health,
        summary: str,
        *,
        details: str | None = None,
        impacts: tuple[Impact, ...] = (),
    ) -> ResultBuilder:
        """Append a finding in call order; bounds failures invalidate the builder."""
        if self._failure is not None:
            raise ValueError(self._failure)
        try:
            if health not in _HEALTH_ORDER:
                raise ValueError("invalid finding health")
            if self._count >= MAX_FINDINGS:
                raise ValueError("result builder exceeds 128 findings")
            validate_summary(summary)
            validate_details(details)
            validate_impacts(impacts)
            if health == "OK" and impacts:
                raise ValueError("OK findings cannot declare failure impacts")
            merged_impacts = self._impacts.copy()
            for impact in impacts:
                if (
                    impact.key in merged_impacts
                    and merged_impacts[impact.key] != impact
                ):
                    raise ValueError(
                        "conflicting labels for result impact " + impact.key
                    )
                merged_impacts[impact.key] = impact
            if len(merged_impacts) > MAX_IMPACTS:
                raise ValueError("result builder exceeds 16 impacts")
            finding = f"[{health}] {summary}"
            if details is not None:
                finding += "\n" + details
            combined = (
                self._details + "\n\n" + finding
                if self._details is not None
                else finding
            )
            validate_details(combined)
        except ValueError as error:
            self._failure = str(error)
            raise
        self._details = combined
        self._impacts = merged_impacts
        self._count += 1
        if _HEALTH_ORDER[health] > _HEALTH_ORDER[self._health]:
            self._health = health
        return self

    def ok(self, summary: str, *, details: str | None = None) -> ResultBuilder:
        return self.add("OK", summary, details=details)

    def warn(
        self,
        summary: str,
        *,
        details: str | None = None,
        impacts: tuple[Impact, ...] = (),
    ) -> ResultBuilder:
        return self.add("WARN", summary, details=details, impacts=impacts)

    def crit(
        self,
        summary: str,
        *,
        details: str | None = None,
        impacts: tuple[Impact, ...] = (),
    ) -> ResultBuilder:
        return self.add("CRIT", summary, details=details, impacts=impacts)

    def unknown(
        self,
        summary: str,
        *,
        details: str | None = None,
        impacts: tuple[Impact, ...] = (),
    ) -> ResultBuilder:
        return self.add("UNKNOWN", summary, details=details, impacts=impacts)

    def finalize(self) -> Result:
        """Snapshot current findings without changing their original source time."""
        if self._failure is not None:
            raise ValueError(self._failure)
        return Result(
            self._key,
            self._health,
            self._ok_summary if self._health == "OK" else self._fail_summary,
            self._value,
            self._source_at,
            self._details,
            tuple(self._impacts.values()) if self._health != "OK" else (),
            self._discovery,
            context=self._context,
        )


def build_result(
    key: str,
    *,
    ok_summary: str,
    fail_summary: str,
    base_details: str | None = None,
    value: float | int | None = None,
    source_at: str | None | _CollectionTime = _COLLECTION_TIME,
    impacts: tuple[Impact, ...] = (),
    discovery: Discovery | None = None,
    context: Mapping[str, ContextValue] | None = None,
) -> ResultBuilder:
    return ResultBuilder(
        key,
        ok_summary=ok_summary,
        fail_summary=fail_summary,
        base_details=base_details,
        value=value,
        source_at=source_at,
        impacts=impacts,
        discovery=discovery,
        context=context,
    )


def check(
    *,
    expected_keys: tuple[str, ...] = (),
    id: str | None = None,
    name: str | None = None,
    outputs: tuple[Output, ...] = (),
    urgency: Urgency | None = None,
    params: Mapping[str, Any] | None = None,
    parameters: Mapping[str, Parameter] | None = None,
    parameter_contract: str | None = None,
    comparisons: tuple[tuple[str, Literal["lt", "lte"], str], ...] = (),
    interval_seconds: float = 30,
    timeout_seconds: float = 5,
    freshness_seconds: float = 90,
    placement: Placement | None = None,
    environments: tuple[Environment, ...] = (),
) -> Callable[[_CheckFunction], _CheckFunction]:
    """Declare fixed coverage; a missing output never removes an expectation."""
    if urgency is not None:
        from .authoring import urgency_metadata

        urgency_metadata(urgency)
    if parameter_contract is not None:
        from .authoring import stable_key

        stable_key(parameter_contract, "parameter contract")
        if not parameters:
            raise ValueError(
                "parameter contracts require explicit UI-delegated parameters"
            )
    if outputs:
        if expected_keys:
            raise ValueError("declare outputs or expected_keys, not both")
        expected_keys = tuple(output.key for output in outputs)
    if not expected_keys or len(expected_keys) > 16:
        raise ValueError("checks require between 1 and 16 expected keys")
    if len(set(expected_keys)) != len(expected_keys):
        raise ValueError("expected keys must be unique")
    if placement is not None:
        from .authoring import Placement

        if not isinstance(placement, Placement):
            raise ValueError("placement requires a Placement declaration")
    if not isinstance(environments, tuple):
        raise ValueError("environments requires a tuple of distinct Environment values")
    if environments:
        from .authoring import Environment

        if (
            len(environments) > 512
            or any(
                not isinstance(environment, Environment) for environment in environments
            )
            or len({environment.id for environment in environments})
            != len(environments)
        ):
            raise ValueError(
                "environments requires a tuple of distinct Environment values"
            )

    def decorate(function: _CheckFunction) -> _CheckFunction:
        definition: dict[str, Any] = {
            "id": id,
            "name": name,
            "outputs": outputs,
            "params": dict(params or {}),
            "parameters": dict(parameters or {}),
            "comparisons": comparisons,
            "interval_seconds": interval_seconds,
            "timeout_seconds": timeout_seconds,
            "freshness_seconds": freshness_seconds,
        }
        if urgency is not None:
            definition["urgency"] = urgency
        if parameter_contract is not None:
            definition["parameter_contract"] = parameter_contract
        if placement is not None:
            definition["placement"] = placement
        if environments:
            definition["environments"] = environments
        # Metadata does not change the callable's public signature or identity.
        setattr(function, "expected_keys", expected_keys)  # noqa: B010
        setattr(function, "mondek_definition", definition)  # noqa: B010
        return function

    return decorate


async def evaluate(function: Callable, **kwargs: Any) -> AsyncIterator[Result]:
    """Evaluate a result, iterable, coroutine or async generator without caching."""
    output = function(**kwargs)
    if inspect.isawaitable(output):
        output = await output
    if isinstance(output, (Result, ResultBuilder)):
        yield output.finalize() if isinstance(output, ResultBuilder) else output
    elif hasattr(output, "__aiter__"):
        async for result in output:
            yield result.finalize() if isinstance(result, ResultBuilder) else result
    else:
        for result in output:
            yield result.finalize() if isinstance(result, ResultBuilder) else result


def ok(
    key: str,
    summary: str,
    *,
    value: float | int | None = None,
    source_at: str | None | _CollectionTime = _COLLECTION_TIME,
    details: str | None = None,
    discovery: Discovery | None = None,
    context: Mapping[str, ContextValue] | None = None,
) -> Result:
    return Result(
        key,
        "OK",
        summary,
        value,
        _source_time(source_at),
        details,
        discovery=discovery,
        context=context,
    )


def warn(
    key: str,
    summary: str,
    *,
    value: float | int | None = None,
    source_at: str | None | _CollectionTime = _COLLECTION_TIME,
    details: str | None = None,
    impacts: tuple[Impact, ...] = (),
    discovery: Discovery | None = None,
    context: Mapping[str, ContextValue] | None = None,
) -> Result:
    return Result(
        key,
        "WARN",
        summary,
        value,
        _source_time(source_at),
        details,
        impacts,
        discovery,
        context=context,
    )


def crit(
    key: str,
    summary: str,
    *,
    value: float | int | None = None,
    source_at: str | None | _CollectionTime = _COLLECTION_TIME,
    details: str | None = None,
    impacts: tuple[Impact, ...] = (),
    discovery: Discovery | None = None,
    context: Mapping[str, ContextValue] | None = None,
) -> Result:
    return Result(
        key,
        "CRIT",
        summary,
        value,
        _source_time(source_at),
        details,
        impacts,
        discovery,
        context=context,
    )


def defer(key: str, reason: str, *, owner_check: str, owner_output: str) -> Result:
    """Report an output deferred to another check in this runner and environment."""
    return Result(
        key, "UNKNOWN", reason, deferral=DeferredOwner(owner_check, owner_output)
    )


def unknown(
    key: str,
    summary: str,
    *,
    value: float | int | None = None,
    source_at: str | None | _CollectionTime = _COLLECTION_TIME,
    details: str | None = None,
    impacts: tuple[Impact, ...] = (),
    discovery: Discovery | None = None,
    context: Mapping[str, ContextValue] | None = None,
) -> Result:
    return Result(
        key,
        "UNKNOWN",
        summary,
        value,
        _source_time(source_at),
        details,
        impacts,
        discovery,
        context=context,
    )
