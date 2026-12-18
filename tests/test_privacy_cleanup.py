"""Privacy: what ends with an account (private files, share links, favorites, recycle bin) and the
retention limits of stores that carry addresses."""

import os
import time

import auth
import cloud
import retention
import settings_store
import websec
from conftest import ADMIN, PASSWORD, _client


def _put(c, name, space="me"):
    r = c.put("/api/cloud/upload", params={"space": space, "path": "", "name": name}, content=b"geheim")
    assert r.status_code == 200, r.text


def test_deleted_account_files_go_to_admin_not_to_namesake(app_module, admin, monkeypatch):
    monkeypatch.setattr(websec, "needs_reauth", lambda *a, **k: False)
    auth.create_user("dora", PASSWORD, "user")
    dora = _client(app_module, "dora")
    _put(dora, "tagebuch.txt")
    cloud.create_share("u/dora", "tagebuch.txt", 24, "dora")
    cloud.set_favorite("dora", "u/dora", "tagebuch.txt", True)
    assert any(s["user"] == "dora" for s in settings_store.get("cloud_shares").values())

    r = admin.post("/api/users/dora/delete", json={})
    assert r.status_code == 200, r.text
    moved = r.json()["cloud"]["moved"]
    assert moved.startswith("Übernommen von dora")
    assert os.path.isfile(os.path.join(cloud.key_dir(f"u/{ADMIN}"), moved, "tagebuch.txt"))
    assert not os.path.exists(os.path.join(cloud.root(), "users", "dora"))
    assert not any(s["user"] == "dora" for s in (settings_store.get("cloud_shares") or {}).values())
    assert "dora" not in (settings_store.get("cloud_favorites") or {})

    # A new account with the same name starts empty
    auth.create_user("dora", PASSWORD, "user")
    r = _client(app_module, "dora").get("/api/cloud/list", params={"space": "me", "path": ""})
    assert r.status_code == 200 and r.json()["entries"] == []


def test_orphan_folder_of_earlier_deletion_not_inherited(app_module, admin, monkeypatch):
    monkeypatch.setattr(websec, "needs_reauth", lambda *a, **k: False)
    # Deleted before the fix: the folder stayed behind
    orphan = os.path.join(cloud.root(), "users", "emil")
    os.makedirs(orphan)
    with open(os.path.join(orphan, "alt.txt"), "w") as f:
        f.write("x")
    r = admin.post("/api/users", json={"username": "emil", "password": PASSWORD, "group": "user"})
    assert r.status_code == 200, r.text
    assert not os.path.exists(os.path.join(orphan, "alt.txt"))
    assert any(n.startswith("Übernommen von emil") for n in os.listdir(cloud.key_dir(f"u/{ADMIN}")))


def test_security_events_follow_retention():
    old = {"ts": int(time.time()) - 400 * 86400, "level": "info", "title": "alt", "detail": "203.0.113.9"}
    settings_store.set(websec.EVENTS_KEY, [old])
    websec.record_event("info", "neu", "198.51.100.1")
    titles = [e["title"] for e in settings_store.get(websec.EVENTS_KEY)]
    assert titles == ["neu"]


def test_recording_days_from_old_setting_until_saved_here():
    settings_store.set(retention.KEY, {})
    settings_store.set("terminal_recording", {"enabled": True, "days": 12})
    assert retention.get("terminal_recordings") == 12
    retention.save({"terminal_recordings": 5})
    import recordings
    assert recordings.config()["days"] == 5
