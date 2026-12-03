from collections.abc import Callable, Iterable
from datetime import datetime
from uuid import UUID

from .models import LocalityCounts

HOST_LOCALITY_KEYS = 2048
HOST_KEYS_SECONDS = 1800
MAX_THEORY_DEPS = 10_000


def _remember_recent[Key, Value](entries: dict[Key, Value], key: Key, value: Value) -> Value | None:
    previous = entries.pop(key, None)
    entries[key] = value
    if len(entries) > MAX_THEORY_DEPS:
        del entries[next(iter(entries))]
    return previous


class LocalityIndex:
    def __init__(self) -> None:
        self.theory_deps: dict[str, str] = {}
        self.host_keys: dict[str, dict[str, None]] = {}
        self.last_host: dict[str, str] = {}
        self.batch_checkout: dict[UUID, str] = {}
        self.keys_seen: dict[str, datetime] = {}

    def theory_key(self, batch_id: UUID, theory: str) -> str:
        """Checkouts distinguish saved checkpoints, while dependency contexts are shared."""
        checkout = self.batch_checkout.get(batch_id)
        return theory if checkout is None else f"{theory} {checkout}"

    def level(self, host_id: str, theory: str) -> int:
        """Score the last saver 3, other hosts that ran the theory 2, shared dependencies 1 and a cold host 0."""
        keys = self.host_keys.get(host_id)
        if not keys:
            return 0
        if theory in keys:
            return 3 if self.last_host.get(theory) == host_id else 2
        deps = self.deps_key(theory)
        return 1 if deps is not None and deps in keys else 0

    def remember_checkout(self, batch_id: UUID, checkout: str) -> None:
        _remember_recent(self.batch_checkout, batch_id, checkout)

    def deps_key(self, theory: str) -> str | None:
        return self.theory_deps.get(theory.split(" ", 1)[0])

    def remember_deps(self, theory: str, deps_key: str | None) -> str | None:
        plain = theory.split(" ", 1)[0]
        if deps_key is None:
            return self.theory_deps.get(plain)
        return _remember_recent(self.theory_deps, plain, deps_key)

    def ran_on(self, host_id: str, theory: str) -> None:
        keys = self.host_keys.setdefault(host_id, {})
        for key in (self.deps_key(theory), theory):
            if key is not None:
                keys.pop(key, None)
                keys[key] = None
        while len(keys) > HOST_LOCALITY_KEYS:
            del keys[next(iter(keys))]

    def remember_saver(self, host_id: str, theory: str) -> None:
        _remember_recent(self.last_host, theory, host_id)

    def forget_saver(self, host_id: str, theory: str) -> None:
        if self.last_host.get(theory) == host_id:
            del self.last_host[theory]

    def forget_silent(
        self, now: datetime, live_hosts: Iterable[str], kept_hosts: Callable[[], set[str]], counts: LocalityCounts
    ) -> None:
        # Workers may restart without losing their host's checkpoints.
        for host in live_hosts:
            self.keys_seen[host] = now
        if gone := [
            host for host in self.host_keys
            if (now - self.keys_seen.setdefault(host, now)).total_seconds() >= HOST_KEYS_SECONDS
        ]:
            kept = set().union(*(self.host_keys.get(host, {}).keys() for host in kept_hosts()))
            for host in gone:
                keys = self.host_keys.pop(host)
                counts.hosts_left += 1
                counts.keys_left += len(keys)
                counts.keys_lost += sum(key not in kept for key in keys)
        self.keys_seen = {host: at for host, at in self.keys_seen.items() if host in self.host_keys}
