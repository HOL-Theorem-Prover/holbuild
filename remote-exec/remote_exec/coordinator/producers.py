"""Resolve write-once run outputs and track runs waiting on another batch."""

from hashlib import sha256
from uuid import UUID

import httpx
import sqlalchemy as sa
from pydantic import BaseModel
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine

from remote_exec.cache import ranked_nodes
from remote_exec.formats import SHA256, RunOutput

from . import records as r

__all__ = ["ProducerUnavailable", "RunProducers", "WaitingRun"]

_batch = sa.bindparam("run_batch", type_=r.uuid)
_keys = sa.bindparam("keys", type_=r.tiers)
_meta = r.action_display_timings["producer"]
_joined = sa.cast(sa.func.jsonb_extract_path_text(_meta, "joined"), r.uuid)
_running = (r.batch_state == "running") & r.action_state.in_(("waiting", "ready", "running"))
_actions = r.batches.join(r.actions, r.batch_id == r.action_batch)
_find = (
    sa.select(
        r.action_key,
        r.action_batch,
        r.action_state,
    )
    .select_from(_actions)
    .where(
        r.action_class == "run",
        r.action_key == sa.any_(_keys),
        _joined.is_(None),
    )
)
_active = _find.where(
    r.action_batch == sa.any_(sa.func.array(sa.select(r.batch_id).where(r.batch_state == "running").scalar_subquery())),
    r.action_state.in_(("waiting", "ready", "running")),
)
_leaders = (
    _active.where(r.action_batch != _batch).distinct(r.action_key).order_by(r.action_key, r.batch_created, r.batch_id)
)

_recent = _find.distinct(r.action_key).order_by(
    r.action_key,
    _running.desc(),
    r.batch_created.desc(),
    r.batch_id,
)
_waiting = (
    sa.select(
        r.action_batch,
        r.action_key,
        _meta.label("producer"),
    )
    .select_from(_actions)
    .where(
        r.batch_state == "running",
        r.action_state == "waiting",
        r.action_class == "run",
        r.action_remaining > 0,
    )
)
_set = (
    r.actions.update()
    .where(
        r.action_batch == _batch,
        r.action_key == sa.bindparam("key", type_=r.string),
    )
    .values(
        display_timings=sa.bindparam("control", type_=sa.JSON()),
        remaining_deps=sa.bindparam("unresolved", type_=r.integer),
    )
)
_unblock = (
    r.actions.update()
    .where(
        r.action_batch == _batch,
        r.action_key == sa.bindparam("key", type_=r.string),
        r.action_state == "waiting",
        r.action_remaining > 0,
    )
    .values(remaining_deps=0)
    .returning(r.action_key)
)
_get_joined = sa.select(r.action_state).where(
    r.action_batch == _batch,
    r.action_key == sa.bindparam("key", type_=r.string),
)


class ProducerUnavailable(ValueError):
    pass


class _Run(BaseModel):
    batch_id: UUID
    input_key: str
    state: str


class _Wait(BaseModel):
    joined: UUID | None = None
    inputs: list[RunOutput] = []


class _Metadata(BaseModel):
    producer: _Wait | None = None
    preferred_host: str | None = None


class WaitingRun(BaseModel):
    batch_id: UUID
    input_key: str
    producer: _Wait

    async def unblock(self, conn: AsyncConnection) -> bool:
        return await conn.scalar(_unblock, dict(run_batch=self.batch_id, key=self.input_key)) is not None


def _manifest(content: bytes, key: str) -> dict[str, str]:
    metadata, marker, manifest = content.partition(b"manifest-text-v1\n")
    properties = metadata.splitlines()
    if (
        not marker
        or properties[:1] != [b"holbuild-remote-cache-action-v2"]
        or b"manifest-sha256 " + sha256(manifest).hexdigest().encode() not in properties
        or b"manifest-size " + str(len(manifest)).encode() not in properties
    ):
        raise ProducerUnavailable(f"invalid cache metadata for producer {key}")
    try:
        header, identity, kind, *files = manifest.decode().splitlines()
    except ValueError as error:
        raise ProducerUnavailable(f"invalid manifest for producer {key}") from error
    if (header, identity, kind) != ("holbuild-cache-action-v4", f"input_key={key}", "kind=run"):
        raise ProducerUnavailable(f"invalid manifest for producer {key}")
    outputs: dict[str, str] = {}
    for line in files:
        match line.split():
            case ["parent", parent] if SHA256.fullmatch(parent):
                continue
            case ["blob", role, digest] if role.startswith("output:") and SHA256.fullmatch(digest):
                name = role.removeprefix("output:")
                if name not in outputs:
                    outputs[name] = digest
                    continue
            case _:
                pass
        raise ProducerUnavailable(f"invalid output in producer manifest {key}")
    return outputs


class RunProducers:
    def __init__(self, engine: AsyncEngine, cache: httpx.AsyncClient, nodes: list[str]) -> None:
        self._engine = engine
        self._cache = cache
        self._nodes = nodes

    @staticmethod
    async def serialize_submissions(conn: AsyncConnection) -> None:
        await conn.execute(sa.select(sa.func.pg_advisory_xact_lock(1752132706, 3)))

    @staticmethod
    async def record(
        conn: AsyncConnection,
        batch_id: UUID,
        keys: list[str],
        inputs: list[RunOutput],
        *,
        join: bool,
        preferred_host: str | None,
    ) -> None:
        leaders: dict[str, UUID] = {}
        if join:
            rows = await conn.execute(_leaders, dict(run_batch=batch_id, keys=keys))
            leaders = {run.input_key: run.batch_id for run in map(_Run.model_validate, rows.mappings())}
        for key in keys:
            leader = leaders.get(key)
            wait = _Wait(joined=leader, inputs=inputs) if leader is not None or inputs else None
            if wait is not None or preferred_host is not None:
                control = _Metadata(producer=wait, preferred_host=preferred_host)
                await conn.execute(
                    _set,
                    dict(
                        run_batch=batch_id,
                        key=key,
                        control=control.model_dump(mode="json", exclude_none=True),
                        unresolved=int(wait is not None),
                    ),
                )

    async def waiting(self) -> list[WaitingRun]:
        async with self._engine.connect() as conn:
            rows = await conn.execute(_waiting)
            return [WaitingRun.model_validate(row) for row in rows.mappings()]

    async def ready(self, run: WaitingRun) -> str | None:
        if run.producer.joined is None:
            return "ready" if await self.resolve(run.producer.inputs) is not None else None
        async with self._engine.connect() as conn:
            state = await conn.scalar(_get_joined, dict(run_batch=run.producer.joined, key=run.input_key))
        if state == "done":
            return "done"
        if state is None or state in ("failed", "cancelled"):
            raise ProducerUnavailable(f"joined run {run.input_key} ended without outputs")
        return None

    async def _outputs(self, key: str) -> dict[str, str] | None:
        ac_key = sha256(f"holbuild-remote-ac-v1\n{key}\n".encode()).hexdigest()
        for node in ranked_nodes(self._nodes, ac_key):
            try:
                response = await self._cache.get(f"{node}/ac/{ac_key}")
            except httpx.RequestError:
                continue
            if response.status_code == 200:
                return _manifest(response.content, key)
        return None

    async def resolve(self, inputs: list[RunOutput]) -> list[str] | None:
        keys = list(dict.fromkeys(ref.key for ref in inputs))
        async with self._engine.connect() as conn:
            active = (await conn.execute(_active.limit(1), dict(keys=keys))).first()
        if active is not None:
            return None
        manifests: dict[str, dict[str, str]] = {}
        for key in keys:
            outputs = await self._outputs(key)
            if outputs is None:
                async with self._engine.connect() as conn:
                    row = (await conn.execute(_recent, dict(keys=[key]))).mappings().one_or_none()
                if row is not None and _Run.model_validate(row).state in ("failed", "cancelled"):
                    raise ProducerUnavailable(f"producer {key} ended without outputs")
                return None
            manifests[key] = outputs
        try:
            return [manifests[ref.key][ref.output] for ref in inputs]
        except KeyError as error:
            raise ProducerUnavailable(f"producer output {error.args[0]} is missing") from error
