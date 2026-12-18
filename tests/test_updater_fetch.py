"""The dashboard must not fetch into its own folder while update.sh (the update timer) does: two
fetches at once collided on git's ref locks and failed update runs."""

import updater


def _record_git(monkeypatch):
    calls = []

    def fake(args, timeout=15):
        calls.append(args[0])
        return 1, ""
    monkeypatch.setattr(updater, "run_git", fake)
    monkeypatch.setattr(updater.os.path, "exists", lambda p: True)   # .git and the timer unit
    return calls


def test_no_fetch_with_update_timer(monkeypatch):
    calls = _record_git(monkeypatch)
    monkeypatch.setattr(updater, "timer_fetches", lambda: True)
    updater.check_for_updates()
    assert "fetch" not in calls


def test_fetch_without_update_timer(monkeypatch):
    calls = _record_git(monkeypatch)
    monkeypatch.setattr(updater, "timer_fetches", lambda: False)
    updater.check_for_updates()
    assert "fetch" in calls
