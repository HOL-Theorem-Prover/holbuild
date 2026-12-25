"""Resolve write-once run outputs and track runs waiting on another batch."""

from hashlib import sha256
from uuid import UUID

import httpx
import sqlalchemy as sa
from pydantic import BaseModel
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine

from remote_exec.cache import ranked_nodes
from remote_exec.formats import SHA256, RunOutput, action_cache_key

from . import records as r

__all__ = ["ProducerUnavailable", "RunOutcome", "RunProducers", "WaitingRun"]

_batch = sa.bindparam("run_batch", type_=r.uuid)
_keys = sa.bindparam("keys", type_=r.tiers)
_key = sa.bindparam("key", type_=r.string)
_meta = r.action_display_timings["producer"]
_joined = sa.cast(sa.func.jsonb_extract_path_text(_meta, "joined"), r.uuid)
_running = (r.batch_state == "running") & r.action_state.in_(("waiting", "ready", "running"))
_actions = r.batches.join(r.actions, r.batch_id == r.action_batch)
# Generic prepared plans need the literal to prove the partial index predicate.
_find = (
    sa.select(
        r.action_key,
        r.action_batch,
        r.action_state,
    )
    .select_from(_actions)
    .where(
        r.action_class == sa.literal("run", literal_execute=True),
        r.action_key == sa.any_(_keys),
    )
)
_active = _find.where(
    r.action_batch == sa.any_(sa.func.array(sa.select(r.batch_id).where(r.batch_state == "running").scalar_subquery())),
    r.action_state.in_(("waiting", "ready", "running")),
)
_leaders = (
    _active.where(r.action_batch != _batch, _joined.is_(None))
    .distinct(r.action_key)
    .order_by(r.action_key, r.batch_created, r.batch_id)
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
        r.action_key == _key,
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
        r.action_key == _key,
        r.action_state == "waiting",
        r.action_remaining > 0,
    )
    .values(
        remaining_deps=0,
        last_failure=sa.bindparam("last_failure", type_=r.string),
        failure_detail=sa.bindparam("failure_detail", type_=r.string),
        log_sha256=sa.bindparam("log_sha256", type_=r.string),
        display_log=sa.bindparam("display_log", type_=sa.LargeBinary()),
        finished_at=sa.case((sa.bindparam("terminal", type_=r.boolean), sa.func.now()), else_=r.action_finished),
    )
    .returning(r.action_key)
)
_joined_result = sa.select(
    r.action_state, r.action_failure, r.action_failure_detail, r.action_log, r.action_display_log
).where(r.action_batch == _batch, r.action_key == _key)
_follows = sa.select(_joined).where(r.action_batch == _batch, r.action_key == _key, r.action_state == "waiting")
_new_leader = sa.bindparam("new_leader", type_=r.uuid)
_rejoin = (
    r.actions.update()
    .where(r.action_key == _key, r.action_state == "waiting", _joined == sa.bindparam("old_leader", type_=r.uuid))
    .values(
        display_timings=sa.func.jsonb_set(
            r.action_display_timings,
            sa.literal(["producer", "joined"], type_=r.tiers),
            sa.case(
                (r.action_batch == _new_leader, sa.cast(sa.literal("null"), r.action_display_timings.type)),
                else_=sa.func.to_jsonb(sa.cast(_new_leader, r.string)),
            ),
        ),
    )
)


class ProducerUnavailable(ValueError):
    pass


class _CacheUnavailable(Exception):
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


class RunOutcome(BaseModel):
    state: str
    last_failure: str | None = None
    failure_detail: str | None = None
    log_sha256: str | None = None
    display_log: bytes | None = None


class WaitingRun(BaseModel):
    batch_id: UUID
    input_key: str
    producer: _Wait

    async def unblock(self, conn: AsyncConnection, outcome: RunOutcome) -> bool:
        params = dict(
            run_batch=self.batch_id,
            key=self.input_key,
            terminal=outcome.state != "ready",
            last_failure=outcome.last_failure,
            failure_detail=outcome.failure_detail,
            log_sha256=outcome.log_sha256,
            display_log=outcome.display_log,
        )
        return await conn.scalar(_unblock, params) is not None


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

    async def ready(self, run: WaitingRun) -> RunOutcome | None:
        if run.producer.joined is None:
            return RunOutcome(state="ready") if await self.resolve(run.producer.inputs) is not None else None
        async with self._engine.connect() as conn:
            row = (
                await conn.execute(_joined_result, dict(run_batch=run.producer.joined, key=run.input_key))
            ).mappings()
            result = row.one_or_none()
        if result is None:
            return RunOutcome(state="cancelled")
        outcome = RunOutcome.model_validate(result)
        return outcome if outcome.state in ("done", "failed", "cancelled") else None

    @staticmethod
    async def handoff(conn: AsyncConnection, run: WaitingRun) -> bool:
        old_leader = run.producer.joined
        params = dict(run_batch=run.batch_id, key=run.input_key)
        if old_leader is None or await conn.scalar(_follows, params) != old_leader:
            return False
        rows = (await conn.execute(_leaders, dict(run_batch=run.batch_id, keys=[run.input_key]))).mappings()
        current = rows.one_or_none()
        new_leader = run.batch_id if current is None else _Run.model_validate(current).batch_id
        await conn.execute(_rejoin, dict(key=run.input_key, old_leader=old_leader, new_leader=new_leader))
        return True

    async def _outputs(self, key: str) -> dict[str, str] | None:
        ac_key = action_cache_key(key)
        failed = False
        missing = False
        for node in ranked_nodes(self._nodes, ac_key):
            try:
                response = await self._cache.get(f"{node}/ac/{ac_key}", headers={"Cache-Control": "no-cache"})
            except httpx.HTTPError:
                failed = True
                continue
            if response.status_code == 200:
                return _manifest(response.content, key)
            if response.status_code == 404:
                missing = True
            else:
                failed = True
        if failed or not missing:
            raise _CacheUnavailable
        return None

    async def resolve(self, inputs: list[RunOutput]) -> list[str] | None:
        if not inputs:
            return []
        keys = list(dict.fromkeys(ref.key for ref in inputs))
        async with self._engine.connect() as conn:
            active = (await conn.execute(_active.limit(1), dict(keys=keys))).first()
        if active is not None:
            return None
        manifests: dict[str, dict[str, str]] = {}
        for key in keys:
            try:
                outputs = await self._outputs(key)
            except _CacheUnavailable:
                return None
            if outputs is None:
                async with self._engine.connect() as conn:
                    row = (await conn.execute(_recent, dict(keys=[key]))).mappings().one_or_none()
                if row is not None and _Run.model_validate(row).state in ("done", "failed", "cancelled"):
                    raise ProducerUnavailable(f"producer {key} has no cached outputs")
                return None
            manifests[key] = outputs
        try:
            return [manifests[ref.key][ref.output] for ref in inputs]
        except KeyError as error:
            raise ProducerUnavailable(f"producer output {error.args[0]} is missing") from error
