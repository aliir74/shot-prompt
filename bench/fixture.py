"""Builds the benchmark's data: made-up projects and threads in the shape of T3's database."""
import json, random, sqlite3
from datetime import datetime, timedelta, timezone
from pathlib import Path

# T3 stores about 1.3 KB of JSON per thread, which the picker's query parses.
PAYLOAD_BYTES = 1300
VERBS = "Fix Review Tune Draft Check Rename Split Document Compare Simplify Test Update".split()
THINGS = ["checkout total", "invoice export", "sync retries", "welcome email", "search filters", "coupon rules",
          "receipt layout", "parcel tracking", "refund queue", "basket badge", "login redirect", "image upload"]
PLACES = ["on mobile", "for the demo", "in settings", "after sign-in", "on slow networks", "in dark mode",
          "for large orders", "without cookies", "on the staging site", "in the admin page"]
# Titles that only one query finds. The number is the thread's place by age, newest first.
OPEN_TITLE, SETTLED_TITLE = "Tune marigold sync retries", "Repair lavender onboarding checklist"
MESSAGE_TITLE = "Weekly notes for the demo"
LINKED_TITLE = "Polish saffron landing page"
# A project with two threads, so its own row shows under them; the others have about 17 each.
QUIET, QUIET_PROJECT = 7, "demo-bluebell"


def stamp(t):
    return t.strftime("%Y-%m-%dT%H:%M:%S.") + f"{t.microsecond // 1000:03d}Z"


def payload(i, project, title, updated, settled):
    p = {
        "createdBy": "user", "creationSource": "web", "id": f"thread-{i:05d}", "projectId": project, "title": title,
        "providerInstanceId": "demo", "modelSelection": {"instanceId": "demo", "model": "demo-large"},
        "runtimeMode": "full-access", "interactionMode": "default", "branch": f"demo/branch-{i}",
        "worktreePath": f"/tmp/demo/worktrees/{project}/branch-{i}", "linkedPullRequest": None, "pullRequests": [],
        "activeProviderThreadId": f"provider-{i:05d}", "historyOrigin": "native",
        "lineage": {"rootThreadId": f"thread-{i:05d}", "parentThreadId": None, "relationshipToParent": None},
        "createdAt": stamp(updated - timedelta(hours=2)), "updatedAt": stamp(updated), "archivedAt": None,
        "settledAt": stamp(updated) if settled else None, "snoozedUntil": None, "pinnedAt": None, "deletedAt": None,
    }
    p["notes"] = "x" * max(0, PAYLOAD_BYTES - len(json.dumps(p)) - 14)
    return json.dumps(p)


def build(folder: Path, projects=120, threads=2000, open_threads=2000, now=None):
    """Writes state.sqlite, the project folders and the fake dispatcher's answers. Same input, same rows."""
    rng = random.Random(7)
    now = now or datetime.now(timezone.utc)
    folder.mkdir(parents=True, exist_ok=True)
    db = folder / "state.sqlite"
    db.unlink(missing_ok=True)
    c = sqlite3.connect(db)
    c.execute("PRAGMA journal_mode = WAL")
    c.executescript("""
        CREATE TABLE projection_projects (project_id TEXT PRIMARY KEY, title TEXT NOT NULL, workspace_root TEXT NOT NULL,
            pinned_at TEXT, archived_at TEXT, deleted_at TEXT);
        CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT NOT NULL,
            title TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, archived_at TEXT, deleted_at TEXT,
            payload_json TEXT NOT NULL);
        CREATE INDEX threads_project_updated ON orchestration_v2_projection_threads(project_id, updated_at);
    """)
    names = []
    for i in range(projects):
        name = QUIET_PROJECT if i == QUIET else f"demo-{THINGS[i % len(THINGS)].split()[0]}-{i:03d}"
        root = folder / "projects" / name
        root.mkdir(parents=True, exist_ok=True)
        names.append(name)
        c.execute("INSERT INTO projection_projects VALUES (?,?,?,NULL,NULL,NULL)", (f"p{i:03d}", name, str(root)))
    special = {threads * 3 // 4: (OPEN_TITLE, False), threads * 9 // 10: (SETTLED_TITLE, True), threads // 2: (MESSAGE_TITLE, True)}
    if open_threads < threads:  # the open ones are the newest, so the open title moves up among them
        special = {open_threads * 3 // 4: (OPEN_TITLE, False), threads * 9 // 10: (SETTLED_TITLE, True), threads // 2: (MESSAGE_TITLE, True)}
    ids = {}
    for i in range(threads):
        title = f"{rng.choice(VERBS)} {rng.choice(THINGS)} {rng.choice(PLACES)}"
        settled = i >= open_threads
        if i in special:
            title, settled = special[i]
            ids[title] = f"thread-{i:05d}"
        updated = now - timedelta(minutes=5 + i * 11)
        place = rng.randrange(projects)
        quiet = i in (open_threads // 3, open_threads // 2 + 1)
        project = f"p{QUIET if quiet else place + 1 if place == QUIET else place:03d}"
        c.execute("INSERT INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,NULL,NULL,?)",
                  (f"thread-{i:05d}", project, title, stamp(updated - timedelta(hours=2)), stamp(updated),
                   payload(i, project, title, updated, settled)))
    c.commit()
    c.close()
    answers = folder / "answers"
    answers.mkdir(exist_ok=True)
    linked = [{"environmentId": "env-mini", "environment": "Demo Mini", "id": f"linked-{i}", "project": "demo-mini",
               "title": LINKED_TITLE if i == 3 else f"{VERBS[i]} {THINGS[-i - 1]} on the mini",
               "updatedAt": stamp(now - timedelta(hours=30 + i))} for i in range(8)]
    (answers / "linked.json").write_text(json.dumps(linked) + "\n")
    (answers / "messages-quokka.json").write_text(json.dumps([ids[MESSAGE_TITLE]]) + "\n")
    # Hits in messages: here, for a word that is in titles too, and on the other Mac.
    (answers / "messages-refund.json").write_text(json.dumps([ids[MESSAGE_TITLE], ids[OPEN_TITLE]]) + "\n")
    (answers / "linked-quokka.json").write_text(json.dumps([linked[5], linked[2]]) + "\n")
    efforts = [{"id": e, "label": e.title()} for e in ("low", "medium", "high")]
    models = [{"instance": "demo", "provider": "Demo", "id": f"demo-{m}", "name": f"Demo {m.title()}", "efforts": efforts,
               "effort": "medium"} for m in ("large", "small", "mini")]
    (answers / "models.json").write_text(json.dumps({"models": models, "instance": "demo", "model": "demo-large"}) + "\n")
    return {"db": str(db), "answers": str(answers), "default": str(folder / "projects" / names[0]), "ids": ids,
            "projects": [str(folder / "projects" / n) for n in names]}
