from collections.abc import Iterable
from uuid import UUID

from .models import MAX_LEASE_HOSTS, Hold, Publication

LOCALITY_HOLD_SECONDS = 0.5
# The prefix cap rounds up the 10.3 s p99 share time from 2,048 failing builds in one release.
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
        self.publications: dict[str, dict[UUID, Publication]] = {}

    def update(
        self, head: tuple[UUID, str], theory: str, now: float, pending: Publication | None
    ) -> tuple[Hold, bool]:
        # A hold another process's claim ended leaves the batch's next build, of another theory, a hold of its own.
        previous = hold = self.builds.get(head)
        if hold is None or hold.theory != theory:
            hold = Hold(now, now + LOCALITY_HOLD_SECONDS, theory)
            self.extended.discard(head)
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
