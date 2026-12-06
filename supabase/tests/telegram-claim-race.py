#!/usr/bin/env python3
"""Real two-session race test for the Telegram account-wide claim limit.

Runs only against the disposable local Supabase database started by CI.
Each iteration seeds one active job and two queued jobs, then releases two
independent PostgreSQL sessions from a barrier to claim the final account slot.
"""
from __future__ import annotations

import hashlib
import os
import threading
import uuid
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone

import psycopg

DATABASE_URL = os.environ.get("TELEGRAM_TEST_DATABASE_URL")
ITERATIONS = int(os.environ.get("TELEGRAM_RACE_ITERATIONS", "10"))


def token_hash() -> str:
    return hashlib.sha256(uuid.uuid4().bytes).hexdigest()


def seed_account(owner_uid: str) -> tuple[uuid.UUID, uuid.UUID, set[uuid.UUID]]:
    device_a = uuid.uuid4()
    device_b = uuid.uuid4()
    queued_ids = {uuid.uuid4(), uuid.uuid4()}
    active_id = uuid.uuid4()

    with psycopg.connect(DATABASE_URL) as conn:
        conn.execute(
            """
            insert into public.pixel_forge_telegram_worker_devices
                (id, owner_uid, label, token_hash)
            values
                (%s, %s, 'race-test-device-a', %s),
                (%s, %s, 'race-test-device-b', %s)
            """,
            (device_a, owner_uid, token_hash(), device_b, owner_uid, token_hash()),
        )
        conn.execute(
            """
            insert into public.pixel_forge_telegram_storage_jobs
                (id, owner_uid, operation, idempotency_key, staging_object_path,
                 status, device_id, lease_token_hash, lease_expires_at)
            values
                (%s, %s, 'upload', %s, %s, 'leased', %s, %s,
                 clock_timestamp() + interval '5 minutes')
            """,
            (active_id, owner_uid, f"active-{uuid.uuid4()}", f"race/{uuid.uuid4()}",
             device_a, token_hash()),
        )
        for job_id in queued_ids:
            conn.execute(
                """
                insert into public.pixel_forge_telegram_storage_jobs
                    (id, owner_uid, operation, idempotency_key, staging_object_path)
                values (%s, %s, 'upload', %s, %s)
                """,
                (job_id, owner_uid, f"queued-{uuid.uuid4()}",
                 f"race/{uuid.uuid4()}"),
            )

    return device_a, device_b, queued_ids


def claim_from_independent_session(
    device_id: uuid.UUID, start_gate: threading.Barrier
) -> tuple[int, list[uuid.UUID]]:
    # A fresh connection per worker is essential: these must be distinct
    # PostgreSQL backends, not two cursors sharing one transaction/session.
    with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
        backend_pid = conn.execute("select pg_backend_pid()").fetchone()[0]
        start_gate.wait(timeout=20)
        rows = conn.execute(
            """
            select job_id
            from private.telegram_claim_job(
                %s, %s, clock_timestamp() + interval '5 minutes'
            )
            """,
            (device_id, token_hash()),
        ).fetchall()
        return backend_pid, [row[0] for row in rows]


def verify_iteration(iteration: int) -> None:
    owner_uid = f"telegram-claim-race-{uuid.uuid4()}"
    device_a, device_b, queued_ids = seed_account(owner_uid)
    try:
        gate = threading.Barrier(2)
        with ThreadPoolExecutor(max_workers=2) as pool:
            futures = [
                pool.submit(claim_from_independent_session, device_a, gate),
                pool.submit(claim_from_independent_session, device_b, gate),
            ]
            outcomes = [future.result(timeout=45) for future in futures]

        backend_pids = {pid for pid, _ in outcomes}
        claimed_ids = [job_id for _, ids in outcomes for job_id in ids]
        if len(backend_pids) != 2:
            raise AssertionError(
                f"iteration {iteration}: sessions were not independent: {backend_pids}"
            )
        if len(claimed_ids) != 1:
            raise AssertionError(
                f"iteration {iteration}: expected exactly one winning claim, got {claimed_ids}"
            )
        if claimed_ids[0] not in queued_ids:
            raise AssertionError(
                f"iteration {iteration}: RPC claimed an unexpected job {claimed_ids[0]}"
            )

        with psycopg.connect(DATABASE_URL) as conn:
            active_count = conn.execute(
                """
                select count(*)::int
                from public.pixel_forge_telegram_storage_jobs
                where owner_uid = %s and status in ('leased', 'running')
                  and lease_expires_at > clock_timestamp()
                """,
                (owner_uid,),
            ).fetchone()[0]
            queued_count = conn.execute(
                """
                select count(*)::int
                from public.pixel_forge_telegram_storage_jobs
                where owner_uid = %s and status in ('queued', 'retry_wait')
                """,
                (owner_uid,),
            ).fetchone()[0]

        if active_count != 2:
            raise AssertionError(
                f"iteration {iteration}: expected 2 active jobs (1 seeded + 1 claim), "
                f"found {active_count}"
            )
        if queued_count != 1:
            raise AssertionError(
                f"iteration {iteration}: expected 1 unclaimed queued job, found {queued_count}"
            )

        print(
            f"PASS iteration {iteration}/{ITERATIONS}: "
            f"2 independent sessions {sorted(backend_pids)}, "
            "exactly 1 claim won, total active jobs = 2"
        )
    finally:
        # All test rows are scoped to a unique owner and removed even on failure.
        with psycopg.connect(DATABASE_URL) as conn:
            conn.execute(
                "delete from public.pixel_forge_telegram_storage_jobs where owner_uid = %s",
                (owner_uid,),
            )
            conn.execute(
                "delete from public.pixel_forge_telegram_worker_devices where owner_uid = %s",
                (owner_uid,),
            )


def main() -> None:
    if not DATABASE_URL:
        raise SystemExit("TELEGRAM_TEST_DATABASE_URL is required")
    if ITERATIONS < 1 or ITERATIONS > 50:
        raise SystemExit("TELEGRAM_RACE_ITERATIONS must be between 1 and 50")

    # Fail early if CI accidentally points this test at a non-local database.
    with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
        server_addr = conn.execute(
            "select coalesce(inet_server_addr()::text, 'local-socket')"
        ).fetchone()[0]
        server_port = conn.execute("select inet_server_port()").fetchone()[0]
        if server_addr not in {"127.0.0.1", "::1", "local-socket"} or server_port != 54322:
            raise SystemExit(
                f"Refusing non-disposable database endpoint: {server_addr}:{server_port}"
            )

    print(f"Running {ITERATIONS} isolated PostgreSQL claim-race iterations")
    for iteration in range(1, ITERATIONS + 1):
        verify_iteration(iteration)
    print(f"PASS: all {ITERATIONS} parallel claim-race iterations preserved the 2-job limit")


if __name__ == "__main__":
    main()
