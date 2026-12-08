import argparse
import asyncio
import os
from datetime import datetime
from typing import cast

from sqlalchemy.ext.asyncio import create_async_engine

from .export import export_attempts


async def run(since: datetime, until: datetime) -> None:
    engine = create_async_engine(os.environ["REMOTE_EXEC_DATABASE_URL"])
    try:
        async for row in export_attempts(engine, since, until):
            print(row.model_dump_json(by_alias=True))
    finally:
        await engine.dispose()


def main() -> None:
    parser = argparse.ArgumentParser(prog="export-attempts")
    parser.add_argument("--since", required=True, type=datetime.fromisoformat)
    parser.add_argument("--until", required=True, type=datetime.fromisoformat)
    args = parser.parse_args()
    since = cast(datetime, args.since)
    until = cast(datetime, args.until)
    if since.tzinfo is None or until.tzinfo is None or since >= until:
        parser.error("--since and --until must be increasing ISO 8601 instants with time zones")
    asyncio.run(run(since, until))


if __name__ == "__main__":
    main()
