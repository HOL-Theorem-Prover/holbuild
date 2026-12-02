"""The coordinator's in-memory index of warm theories and dependency contexts."""

from collections.abc import Callable, Iterable
from datetime import datetime
from uuid import UUID

from .models import LocalityCounts

HOST_LOCALITY_KEYS = 2048
HOST_KEYS_SECONDS = 1800
MAX_THEORY_DEPS = 10_000


class LocalityIndex:
    def __init__(self) -> None:
        self.theory_deps: dict[str, str] = {}
        self.host_keys: dict[str, dict[str, None]] = {}
        # The host of each theory's latest finished action that saved state, least recent first.
        self.last_host: dict[str, str] = {}
        # The checkout each batch named, least recent first.
        self.batch_checkout: dict[UUID, str] = {}
        self.keys_seen: dict[str, datetime] = {}

    def theory_key(self, batch_id: UUID, theory: str) -> str:
        """The key ``theory`` of batch ``batch_id`` has in locality (host_keys, last_host, holds, wakes, the ranking's
        theories): the theory and, when the batch named one, its checkout, so that a checkout's checks of a theory
        follow its own last host rather than that of any checkout of the theory. Its dependency context (theory_deps)
        is the theory's, whatever the checkout."""
        checkout = self.batch_checkout.get(batch_id)
        return theory if checkout is None else f"{theory} {checkout}"

    def level(self, host_id: str, theory: str) -> int:
        """What ``host_id`` holds of ``theory``: 3 its newest checkpoints, as the theory's latest finished action that
        saved them ran there; 2 its checkpoints, as the theory ran there; 1 only its dependency context, as a
        theory sharing it ran there; 0 neither (or the context isn't known yet)."""
        keys = self.host_keys.get(host_id)
        if not keys:
            return 0
        if theory in keys:
            return 3 if self.last_host.get(theory) == host_id else 2
        deps = self.deps_key(theory)
        return 1 if deps is not None and deps in keys else 0

    def remember_checkout(self, batch_id: UUID, checkout: str) -> None:
        self.batch_checkout.pop(batch_id, None)
        self.batch_checkout[batch_id] = checkout
        if len(self.batch_checkout) > MAX_THEORY_DEPS:
            del self.batch_checkout[next(iter(self.batch_checkout))]

    def deps_key(self, theory: str) -> str | None:
        return self.theory_deps.get(theory.split(" ", 1)[0])

    def remember_deps(self, theory: str, deps_key: str | None) -> str | None:
        """Learn the reported dependency context and return the previously known one."""
        plain = theory.split(" ", 1)[0]
        learned = self.theory_deps.get(plain)
        if deps_key is not None:
            self.theory_deps.pop(plain, None)
            self.theory_deps[plain] = deps_key
            if len(self.theory_deps) > MAX_THEORY_DEPS:
                del self.theory_deps[next(iter(self.theory_deps))]
        return learned

    def ran_on(self, host_id: str, theory: str) -> None:
        """Note that ``host_id`` runs an action of ``theory``, so holds its checkpoints and its dependency context, if
        known, from now on."""
        keys = self.host_keys.setdefault(host_id, {})
        for key in (self.deps_key(theory), theory):
            if key is not None:
                keys.pop(key, None)
                keys[key] = None
        while len(keys) > HOST_LOCALITY_KEYS:
            del keys[next(iter(keys))]

    def remember_saver(self, host_id: str, theory: str) -> None:
        self.last_host.pop(theory, None)
        self.last_host[theory] = host_id
        if len(self.last_host) > MAX_THEORY_DEPS:
            del self.last_host[next(iter(self.last_host))]

    def forget_saver(self, host_id: str, theory: str) -> None:
        if self.last_host.get(theory) == host_id:
            del self.last_host[theory]

    def forget_silent(
        self, now: datetime, live_hosts: Iterable[str], kept_hosts: Callable[[], set[str]], counts: LocalityCounts
    ) -> None:
        # A host's theories and contexts outlast a quiet spell of its workers, as when they are replaced on the same
        # host, for HOST_KEYS_SECONDS; meanwhile it isn't below the scale-in line, so no work is left for it.
        for host in live_hosts:
            self.keys_seen[host] = now
        if gone := [
            host for host in self.host_keys
            if (now - self.keys_seen.setdefault(host, now)).total_seconds() >= HOST_KEYS_SECONDS
        ]:
            # Counted for the drain handoff's case: contexts that leave with their host while no host below the
            # scale-in line holds them.
            kept = set().union(*(self.host_keys.get(host, {}).keys() for host in kept_hosts()))
            for host in gone:
                keys = self.host_keys.pop(host)
                counts.hosts_left += 1
                counts.keys_left += len(keys)
                counts.keys_lost += sum(key not in kept for key in keys)
        self.keys_seen = {host: at for host, at in self.keys_seen.items() if host in self.host_keys}
