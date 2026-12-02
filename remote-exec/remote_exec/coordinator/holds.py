"""Build holds and their pending publications, in one coordinator process."""

from collections.abc import Iterable
from uuid import UUID

from .models import MAX_LEASE_HOSTS, Hold, Publication

# How long a build is left for a kept holder after a claim from a host holding less first found it (see _held).
LOCALITY_HOLD_SECONDS = 0.5
# How long at most a build is left for the host whose upload of its theory's newest saved state is pending (see
# Coordinator._held): the p99 of the `share` phase of failing builds measured on a fleet, 9.3 s over 3,070 of them
# (10.3 s over the 2,048 of one release), rounded up.
PUBLICATION_CAP_SECONDS = 11.0
DEPS_PUBLICATION_CAP_SECONDS = 28.0


def publication_cap(key: str) -> float:
    # A theory key contains its package separator. A dependency key is a SHA-256.
    return PUBLICATION_CAP_SECONDS if ":" in key else DEPS_PUBLICATION_CAP_SECONDS


class Holds:
    def __init__(self) -> None:
        self.builds: dict[tuple[UUID, str], Hold] = {}
        # The builds held for a pending publication during their current hold, counted once leased.
        self.extended: set[tuple[UUID, str]] = set()
        # Pending uploads by theory and checkout, or by dependency context.
        self.publications: dict[str, dict[UUID, Publication]] = {}

    def update(
        self, head: tuple[UUID, str], theory: str, now: float, pending: Publication | None
    ) -> tuple[Hold, bool]:
        """Keep or start the hold and report whether its record changed."""
        # A hold another process's claim ended leaves the batch's next build, of another theory, a hold of its own.
        previous = self.builds.get(head)
        if previous is None or previous.theory != theory:
            hold = Hold(now, now + LOCALITY_HOLD_SECONDS, theory)
            self.extended.discard(head)
        else:
            hold = previous
        if pending is not None:
            deadline = pending.deadline
            cap = publication_cap(pending.key)
            # An ordinary hold can be extended if it was still live when the upload registered.
            if hold.until > now or (
                hold.publication is None and hold.until > deadline - cap and now < hold.start + cap
            ):
                hold = Hold(hold.start, min(hold.start + cap, deadline), theory, pending)
                self.extended.add(head)
        elif hold.publication is not None and now < hold.until:
            # The publisher left the scale-in line or is no longer the best holder.
            hold = Hold(hold.start, min(hold.until, hold.start + LOCALITY_HOLD_SECONDS), theory)
        changed = hold != previous
        if changed:
            self.builds[head] = hold
            if len(self.builds) > MAX_LEASE_HOSTS:  # those of batches that ended unclaimed
                self.extended.discard(evicted := next(iter(self.builds)))
                del self.builds[evicted]
        return hold, changed

    def register(self, key: str, token: UUID, host_id: str, deadline: float) -> Publication:
        publication = Publication(key, token, host_id, deadline)
        self.publications.setdefault(key, {})[token] = publication
        return publication

    def prefix_publication(self, theory: str) -> Publication | None:
        return next(iter(self.publications.get(theory, {}).values()), None)

    def publication_attempts(self) -> Iterable[Publication]:
        for uploads in self.publications.values():
            yield from uploads.values()

    def finish(self, publication: Publication) -> bool:
        uploads = self.publications.get(publication.key)
        if uploads is None or uploads.pop(publication.token, None) is None:
            return False
        if not uploads:
            del self.publications[publication.key]
        return True

    def awaiting(self, publication: Publication, now: float) -> list[tuple[UUID, str]]:
        return [head for head, hold in self.builds.items() if hold.publication == publication and now <= hold.until]
