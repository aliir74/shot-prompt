#!/usr/bin/env python3
"""Generate deterministic, isolated macOS ShotPrompt benchmark fixtures.

Fixtures (all synthetic demo names, zero user data):
- 2560x1440 realistic PNG screenshot (~1.5-2.5 MB compressed)
- 120 real project directories on disk
- 2,000 active open threads + 20 snoozed + 200 settled + 150 excluded rows in SQLite
  using T3's production table schema and indexes
- Compiled fast fake `t3-dispatch` C binary
"""
from __future__ import annotations

import datetime
import json
import os
import random
import sqlite3
import struct
import subprocess
import sys
import zlib
from pathlib import Path

PROJECT_BASES = [
    "checkout-web", "billing-api", "storefront-ui", "search-engine", "design-system",
    "edge-worker", "analytics-pipe", "inventory-sync", "shipping-calc", "auth-gateway",
    "ledger-core", "notify-hub", "catalog-admin", "pricing-rules", "tax-engine",
    "media-cdn", "mobile-shell", "desktop-bridge", "metrics-sink", "audit-trail",
    "fraud-guard", "promo-service", "cart-state", "order-router", "support-desk",
    "docs-portal", "release-bot", "infra-mesh", "queue-runner", "cache-proxy",
]

PARENTS = ["alpha", "beta", "gamma", "delta"]

VERBS = [
    "Fix", "Refactor", "Investigate", "Optimize", "Audit", "Review", "Migrate",
    "Stabilize", "Document", "Simplify", "Profile", "Debug", "Verify", "Update",
]

TOPICS = [
    "rate limiter retry window", "session cookie expiry", "pagination cursor drift",
    "webhook signature check", "dark mode contrast tokens", "CSV export streaming",
    "database pool saturation", "keyboard focus trap", "layout shift on resize",
    "invoice rounding precision", "image thumbnail aspect ratio", "worker cold start",
    "search ranking weights", "cache invalidation race", "modal dismiss animation",
    "GraphQL batch timeout", "audit log schema", "feature flag evaluation",
    "notification badge count", "OAuth refresh loop", "memory retention graph",
    "CI artifact caching", "scroll momentum jitter", "font fallback alignment",
]

DDL = [
    """CREATE TABLE projection_projects (
        project_id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        workspace_root TEXT NOT NULL,
        scripts_json TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        deleted_at TEXT,
        default_model_selection_json TEXT,
        default_thread_env_mode TEXT,
        favicon_path TEXT,
        auto_pull INTEGER NOT NULL DEFAULT 0,
        project_icon_json TEXT,
        pinned_at TEXT,
        archived_at TEXT,
        has_custom_title INTEGER NOT NULL DEFAULT 0,
        tracked_folders_json TEXT NOT NULL DEFAULT '[]'
    )""",
    """CREATE TABLE orchestration_v2_projection_threads (
        thread_id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL,
        title TEXT NOT NULL,
        default_provider TEXT NOT NULL,
        runtime_mode TEXT NOT NULL,
        interaction_mode TEXT NOT NULL,
        active_provider_thread_id TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        archived_at TEXT,
        deleted_at TEXT,
        payload_json TEXT NOT NULL,
        provider_instance_id TEXT,
        fork_run_ids_json TEXT
    )""",
    """CREATE TABLE orchestration_v2_projection_messages (
        message_id TEXT PRIMARY KEY,
        thread_id TEXT,
        run_id TEXT,
        role TEXT,
        created_at TEXT,
        payload_json TEXT
    )""",
    """CREATE TABLE orchestration_v2_projection_turn_items (
        turn_item_id TEXT PRIMARY KEY,
        thread_id TEXT,
        run_id TEXT,
        ordinal INTEGER,
        type TEXT,
        status TEXT,
        updated_at TEXT,
        payload_json TEXT
    )""",
    """CREATE TABLE orchestration_v2_projection_runs (
        run_id TEXT PRIMARY KEY,
        thread_id TEXT,
        status TEXT
    )""",
    # Real T3 production indexes
    "CREATE INDEX idx_projection_projects_updated_at ON projection_projects(updated_at)",
    "CREATE INDEX idx_projection_projects_workspace_root_deleted_at ON projection_projects(workspace_root, deleted_at)",
    "CREATE INDEX orchestration_v2_projection_threads_project_updated_idx ON orchestration_v2_projection_threads(project_id, updated_at)",
    """CREATE INDEX orchestration_v2_projection_threads_active_shell_idx
        ON orchestration_v2_projection_threads(
            updated_at,
            thread_id,
            project_id,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.lineage.relationshipToParent') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.lineage.parentThreadId') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.lineage.rootThreadId') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.lineage.sideChat') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.lineage.workflowStep') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.delegatedFrom.environmentId') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.delegatedFrom.threadId') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.delegatedFrom.title') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.settledOverride') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.settledAt') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.pinnedAt') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.pinOrderKey') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.snoozedUntil') END,
            CASE WHEN json_valid(payload_json) THEN json_type(payload_json, '$.pullRequests[0]') END
        )
        WHERE deleted_at IS NULL AND archived_at IS NULL""",
    "CREATE INDEX orchestration_v2_messages_thread_created_idx ON orchestration_v2_projection_messages(thread_id, created_at)",
    "CREATE INDEX orchestration_v2_turn_items_run_ordinal_idx ON orchestration_v2_projection_turn_items(run_id, thread_id, ordinal)",
]


def _png_chunk(tag: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(tag + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)


def generate_realistic_png(path: Path, width: int = 2560, height: int = 1440) -> None:
    """Create a deterministic 2560x1440 RGBA PNG with UI panels and realistic detail (~2 MB)."""
    if path.exists() and path.stat().st_size > 1_000_000:
        return
    # Deterministic xorshift-like pattern mixed with crisp desktop UI layout blocks
    # so zlib compression yields ~1.5-2.5 MB (like a real Retina screenshot, not a flat solid).
    raw = bytearray()
    row_len = width * 4
    # Precompute 32 distinct textured stripe templates to generate 1440 rows quickly in pure Python.
    rng = random.Random(20261223)
    noise_strip = bytes(rng.getrandbits(8) for _ in range(row_len))
    for y in range(height):
        raw.append(0)  # filter type 0
        row = bytearray(row_len)
        # Background gradient + UI sidebar (0..420) + main card grid
        bg_r = 24 + (y * 28) // height
        bg_g = 28 + (y * 34) // height
        bg_b = 38 + (y * 44) // height
        # Fill in 4-byte chunks fast via slicing from a base tile, then modulate with deterministic noise
        in_topbar = y < 72
        in_card_band = (y % 180) > 24 and (y % 180) < 164
        # Build row in blocks of 64px for speed while maintaining fine per-pixel texture
        shift = ((y * 131) ^ (y >> 2)) % 997
        for x in range(width):
            idx = x * 4
            n = noise_strip[(idx + shift) % row_len] & 0x1F
            if in_topbar:
                r, g, b = 36 + (n >> 2), 40 + (n >> 2), 52 + (n >> 1)
            elif x < 360:
                # Sidebar with subtle list rows
                row_hl = 14 if ((y // 44) % 2 == 0) else 0
                r = 30 + row_hl + (n >> 2)
                g = 34 + row_hl + (n >> 2)
                b = 46 + row_hl + (n >> 1)
            elif in_card_band and ((x - 360) % 540) > 24 and ((x - 360) % 540) < 516:
                # Card interior with simulated code/text lines
                in_line = ((y % 180) % 18) in (4, 5, 6, 7) and ((x + y * 3) % 19) > 3
                if in_line:
                    r = 185 + n
                    g = 195 + n
                    b = 212 + (n >> 1)
                else:
                    r = 44 + (x * 20 // width) + (n >> 1)
                    g = 48 + (y * 18 // height) + (n >> 1)
                    b = 62 + (n >> 1)
            else:
                r = bg_r + (n >> 1)
                g = bg_g + (n >> 1)
                b = bg_b + (n >> 1)
            row[idx] = r & 0xFF
            row[idx + 1] = g & 0xFF
            row[idx + 2] = b & 0xFF
            row[idx + 3] = 255
        raw.extend(row)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    compressed = zlib.compress(bytes(raw), level=6)
    png = b"\x89PNG\r\n\x1a\n" + _png_chunk(b"IHDR", ihdr) + _png_chunk(b"IDAT", compressed) + _png_chunk(b"IEND", b"")
    path.write_bytes(png)


def build_fixtures(root: Path, *, num_projects: int = 120, num_threads: int = 2000, num_settled: int = 200) -> dict:
    root.mkdir(parents=True, exist_ok=True)
    projects_dir = root / "projects"
    projects_dir.mkdir(exist_ok=True)
    bin_dir = root / "bin"
    bin_dir.mkdir(exist_ok=True)
    capture_dir = root / "captures"
    capture_dir.mkdir(exist_ok=True)

    # 1. Compile fake t3-dispatch
    fake_src = Path(__file__).resolve().parent / "fake_t3_dispatch.c"
    fake_bin = bin_dir / "t3-dispatch"
    if not fake_bin.exists() or fake_bin.stat().st_mtime < fake_src.stat().st_mtime:
        subprocess.run(["clang", "-O2", str(fake_src), "-o", str(fake_bin)], check=True)
        fake_bin.chmod(0o755)

    # 2. Generate 2560x1440 PNG
    png_path = root / "capture_2560x1440.png"
    generate_realistic_png(png_path)

    # 3. Create 120 real project directories
    rng = random.Random(42)
    project_rows = []
    base_time = datetime.datetime(2026, 12, 23, 18, 0, 0, tzinfo=datetime.timezone.utc)

    # Special named projects for realistic collision & chip-fitting scenarios
    special_projects = [
        ("proj-001", "storefront-checkout-service-production-us-east-1-cluster-a", "infra/storefront-checkout-service-production-us-east-1-cluster-a"),
        ("proj-002", "storefront-checkout-service-production-us-east-1-cluster-b", "infra/storefront-checkout-service-production-us-east-1-cluster-b"),
        ("proj-003", "storefront-checkout-service-staging-us-east-1-cluster-a", "infra/storefront-checkout-service-staging-us-east-1-cluster-a"),
        ("proj-004", "checkout-web", "alpha/checkout-web"),
        ("proj-005", "checkout-web", "beta/checkout-web"),
        ("proj-006", "billing-api", "alpha/billing-api"),
    ]
    for i in range(len(special_projects), num_projects):
        base = PROJECT_BASES[i % len(PROJECT_BASES)]
        parent = PARENTS[(i // len(PROJECT_BASES)) % len(PARENTS)]
        suffix = f"-{i + 1:03d}" if i >= len(PROJECT_BASES) else ""
        title = f"{base}{suffix}"
        rel = f"{parent}/{title}"
        special_projects.append((f"proj-{i + 1:03d}", title, rel))

    for idx, (pid, title, rel) in enumerate(special_projects):
        pdir = projects_dir / rel
        pdir.mkdir(parents=True, exist_ok=True)
        pinned = (base_time - datetime.timedelta(days=1)).isoformat(timespec="milliseconds").replace("+00:00", "Z") if idx < 5 else None
        created = (base_time - datetime.timedelta(days=100 + idx)).isoformat(timespec="milliseconds").replace("+00:00", "Z")
        updated = (base_time - datetime.timedelta(minutes=idx * 7)).isoformat(timespec="milliseconds").replace("+00:00", "Z")
        project_rows.append((pid, title, str(pdir), "[]", created, updated, None, pinned, None))

    # 4. Build SQLite DB with exact T3 schema & indexes
    db_path = root / "statev2.sqlite"
    if db_path.exists():
        db_path.unlink()
    for ext in ("-wal", "-shm"):
        p = Path(str(db_path) + ext)
        if p.exists():
            p.unlink()

    conn = sqlite3.connect(str(db_path))
    conn.execute("PRAGMA journal_mode=DELETE")
    for stmt in DDL:
        conn.execute(stmt)

    conn.executemany(
        """INSERT INTO projection_projects
           (project_id, title, workspace_root, scripts_json, created_at, updated_at, deleted_at, pinned_at, archived_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)""",
        project_rows,
    )
    # Add 5 archived/deleted projects to verify filtering
    for i in range(5):
        ts = base_time.isoformat(timespec="milliseconds").replace("+00:00", "Z")
        conn.execute(
            """INSERT INTO projection_projects
               (project_id, title, workspace_root, scripts_json, created_at, updated_at, deleted_at, pinned_at, archived_at)
               VALUES (?, ?, ?, '[]', ?, ?, ?, NULL, ?)""",
            (f"proj-ignored-{i}", f"ignored-{i}", str(projects_dir / f"ignored-{i}"), ts, ts, ts if i % 2 == 0 else None, ts if i % 2 == 1 else None),
        )

    thread_rows = []
    # Fixed deterministic hero threads for repeatable query & chip benchmarks
    hero_threads = [
        ("thread-0001", "proj-004", "Fix checkout total calculation for wholesale orders", "active"),
        ("thread-0002", "proj-004", "Fix checkout total calculation for retail orders", "active"),
        ("thread-0003", "proj-004", "Fix checkout tax calculation for wholesale regions", "active"),
        ("thread-0004", "proj-001", "Deploy", "active"),
        ("thread-0005", "proj-002", "Deploy", "active"),
        ("thread-0006", "proj-003", "Deploy", "active"),
        ("thread-0007", "proj-006", "Review Réza’s quarterly billing proposal", "active"),
        ("thread-0008", "proj-006", "Urgent: Review and challenge Reza’s proposal", "active"),
    ]

    def make_payload(*, settled_at=None, snoozed_until=None, extra_lineage=None, delegated=False, departed=False) -> str:
        obj = {
            "version": 2,
            "worktreePath": "/tmp/demo-worktree/feature-branch",
            "branch": "feat/demo-branch",
            "modelSelection": {"provider": "demo-claude", "model": "demo-sonnet-4", "effort": "medium"},
            "pullRequests": [],
            "issues": [],
            "tags": ["mac", "perf", "demo"],
            "metadata": {"source": "fixture", "padding": "x" * 240},
        }
        if settled_at is not None:
            obj["settledAt"] = settled_at
        if snoozed_until is not None:
            obj["snoozedUntil"] = snoozed_until
        if extra_lineage is not None:
            obj["lineage"] = extra_lineage
        if delegated:
            obj["delegatedFrom"] = {"environmentId": "demo-local", "threadId": "thread-0001", "title": "parent"}
        if departed:
            obj["handoff"] = {"state": "departed"}
        return json.dumps(obj, separators=(",", ":"))

    for i, (tid, pid, title, state) in enumerate(hero_threads):
        ts = (base_time - datetime.timedelta(seconds=30 + i * 45)).isoformat(timespec="milliseconds").replace("+00:00", "Z")
        thread_rows.append((tid, pid, title, "claude", "auto", "default", None, ts, ts, None, None, make_payload()))

    # Fill remaining up to num_threads active/snoozed threads (so loadThreads(limit=2000) loads 2000)
    active_pids = [row[0] for row in project_rows[: max(1, num_projects - 5)]]
    for i in range(len(hero_threads), num_threads):
        tid = f"thread-{i + 1:04d}"
        pid = active_pids[i % len(active_pids)]
        verb = VERBS[rng.randrange(len(VERBS))]
        topic = TOPICS[rng.randrange(len(TOPICS))]
        title = f"{verb} {topic} #{i + 1}"
        ts = (base_time - datetime.timedelta(minutes=10 + i * 11, milliseconds=(i * 37) % 1000)).isoformat(timespec="milliseconds").replace("+00:00", "Z")
        snoozed = "2099-01-01T00:00:00.000Z" if (i >= 50 and i < 70) else None
        thread_rows.append((tid, pid, title, "claude", "auto", "default", None, ts, ts, None, None, make_payload(snoozed_until=snoozed)))

    # Add settled threads (included in full catalog search)
    for i in range(num_settled):
        tid = f"thread-settled-{i + 1:04d}"
        pid = active_pids[i % len(active_pids)]
        if i == 0:
            title = "Archived checkout migration notes"
        elif i == 1:
            title = "Wholesale discount rules audit"
        else:
            title = f"{VERBS[i % len(VERBS)]} settled {TOPICS[i % len(TOPICS)]} #{i + 1}"
        ts = (base_time - datetime.timedelta(days=20 + i)).isoformat(timespec="milliseconds").replace("+00:00", "Z")
        thread_rows.append((tid, pid, title, "claude", "auto", "default", None, ts, ts, None, None, make_payload(settled_at=ts)))

    # Add 150 excluded rows (subagents, sideChat, workflowStep, delegated, departed, deleted, archived)
    for i in range(150):
        tid = f"thread-excluded-{i + 1:04d}"
        pid = active_pids[i % len(active_pids)]
        ts = (base_time - datetime.timedelta(minutes=i + 1)).isoformat(timespec="milliseconds").replace("+00:00", "Z")
        kind = i % 7
        archived = ts if kind == 5 else None
        deleted = ts if kind == 6 else None
        payload = make_payload(
            extra_lineage={"relationshipToParent": "subagent"} if kind == 0 else (
                {"sideChat": True} if kind == 1 else ({"workflowStep": 1} if kind == 2 else None)
            ),
            delegated=(kind == 3),
            departed=(kind == 4),
        )
        thread_rows.append((tid, pid, f"Excluded internal thread {i}", "claude", "auto", "default", None, ts, ts, archived, deleted, payload))

    conn.executemany(
        """INSERT INTO orchestration_v2_projection_threads
           (thread_id, project_id, title, default_provider, runtime_mode, interaction_mode,
            active_provider_thread_id, created_at, updated_at, archived_at, deleted_at, payload_json)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
        thread_rows,
    )

    # Reply mirror fixture for thread-0001
    msg_ts = "2026-12-23T18:01:00.000Z"
    conn.execute(
        "INSERT INTO orchestration_v2_projection_messages VALUES (?, ?, ?, 'user', ?, ?)",
        ("msg-u1", "thread-0001", "run-r1", msg_ts, json.dumps({"text": "Fix checkout total", "createdBy": "user"})),
    )
    conn.execute("INSERT INTO orchestration_v2_projection_runs VALUES ('run-r1', 'thread-0001', 'completed')")
    conn.execute(
        "INSERT INTO orchestration_v2_projection_turn_items VALUES (?, 'thread-0001', 'run-r1', 1, 'user_message', 'completed', ?, ?)",
        ("ti-0", msg_ts, json.dumps({"messageId": "msg-u1"})),
    )
    for k in range(2, 22):
        conn.execute(
            "INSERT INTO orchestration_v2_projection_turn_items VALUES (?, 'thread-0001', 'run-r1', ?, 'command_execution', 'completed', ?, ?)",
            (f"ti-{k}", k, msg_ts, json.dumps({"input": f"swift test --filter CheckoutTests_{k}"})),
        )
    conn.execute(
        "INSERT INTO orchestration_v2_projection_turn_items VALUES ('ti-99', 'thread-0001', 'run-r1', 99, 'assistant_message', 'completed', ?, ?)",
        (msg_ts, json.dumps({"text": "Updated the checkout total rounding helper and verified all 14 cases."})),
    )

    conn.commit()
    conn.close()

    meta = {
        "root": str(root),
        "png_path": str(png_path),
        "png_bytes": png_path.stat().st_size,
        "db_path": str(db_path),
        "db_bytes": db_path.stat().st_size,
        "fake_dispatch": str(fake_bin),
        "capture_dir": str(capture_dir),
        "default_cwd": str(projects_dir / "alpha/checkout-web"),
        "num_projects": num_projects,
        "num_threads": num_threads,
        "num_settled": num_settled,
    }
    (root / "meta.json").write_text(json.dumps(meta, indent=2))
    return meta


if __name__ == "__main__":
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("/tmp/shotprompt-bench-fixtures")
    info = build_fixtures(out)
    print(json.dumps(info, indent=2))
