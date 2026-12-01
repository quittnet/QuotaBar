"""Exercise overlapping status-line captures through QuotaBar's command-line entry point."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory


def payload(used):
    return json.dumps({
        "session_id": f"session-{used}",
        "rate_limits": {"five_hour": {"used_percentage": used}},
    }).encode()


def timed_out(_signal, _frame):
    raise TimeoutError("Timed out waiting for the overlapping Claude captures")


def check_overlap(binary, root, older_payload, expected_status):
    env = {
        "HOME": str(root), "CFFIXED_USER_HOME": str(root), "PATH": os.defpath,
        "CLAUDE_CONFIG_DIR": str(root / ".claude"), "CODEX_HOME": str(root / ".codex"),
    }
    command = [binary, "--capture-claude-quota"]
    with subprocess.Popen(command, env=env, stdin=subprocess.PIPE) as older:
        try:
            # Exceed the pipe capacity to ensure the first process is reading before starting the second.
            older.stdin.write(b" " * 262144)
            older.stdin.flush()
            subprocess.run(command, input=payload(36), env=env, timeout=10, check=True)
            try:
                older.stdin.write(older_payload)
                older.stdin.close()
            except BrokenPipeError:
                pass
            assert older.wait(timeout=10) == expected_status
        finally:
            if older.poll() is None:
                older.kill()
    cache, = (root / "Library/Caches/app.quotabar.QuotaBar/claude").glob("*.json")
    assert json.loads(cache.read_bytes())["limits"]["five_hour"]["used_percentage"] == 36


def check_sign_ins(binary, root, first, second, capture_profile=None):
    env = {"HOME": str(root), "CFFIXED_USER_HOME": str(root), "CODEX_HOME": str(root / ".codex"), "PATH": os.defpath}
    command = [binary, "--capture-claude-quota"]
    cache_dir = root / "Library/Caches/app.quotabar.QuotaBar/claude"

    def capture(config, used):
        if config is not None:
            env["CLAUDE_CONFIG_DIR"] = str(config)
        else:
            env.pop("CLAUDE_CONFIG_DIR", None)
        subprocess.run(command, input=payload(used), env=env, check=True, timeout=10)

    # Identify each sign-in's own cache before running a wrapper with an installation-time tag.
    capture(first, 12)
    first_cache, = cache_dir.glob("*.json")
    capture(second, 24)
    second_cache, = set(cache_dir.glob("*.json")) - {first_cache}
    if capture_profile is not None:
        env["QUOTABAR_CAPTURE_PROFILE"] = str(capture_profile)
    capture(second, 36)
    capture(first, 48)
    amounts = {p: json.loads(p.read_bytes())["limits"]["five_hour"]["used_percentage"]
               for p in cache_dir.glob("*.json")}
    assert amounts == {first_cache: 48, second_cache: 36}, f"Incorrect Claude sign-in caches: {amounts}"


if __name__ == "__main__":
    signal.signal(signal.SIGALRM, timed_out)
    for data, status in ((payload(12), 0), (b"{", 1), (b" " * 1024 * 1024, 1)):
        with TemporaryDirectory(prefix="quotabar-capture-") as directory:
            root = Path(directory)
            (root / ".claude" / "projects").mkdir(parents=True)
            signal.alarm(25)
            try:
                check_overlap(sys.argv[1], root, data, status)
            finally:
                signal.alarm(0)
    print("Overlapping older valid, malformed and oversized inputs preserved the newer Claude percentage.")
    with TemporaryDirectory(prefix="quotabar-sign-in-") as directory:
        root = Path(directory)
        (root / ".claude").mkdir()
        check_sign_ins(sys.argv[1], root, None, root / ".claude")
    print("Implicit and explicit sign-ins sharing the normal Claude folder kept independent percentages.")
    with TemporaryDirectory(prefix="quotabar-custom-sign-in-") as directory:
        root = Path(directory)
        profile = root / "profile"
        profile.mkdir()
        aliases = [root / "first", root / "second"]
        for alias in aliases:
            alias.symlink_to(profile, target_is_directory=True)
        # Both sessions run the same installed wrapper, tagged with the same profile directory.
        check_sign_ins(sys.argv[1], root, *aliases, capture_profile=profile)
    print("Two aliases for one custom Claude folder kept independent percentages.")
    for implicit_default in (False, True):
        with TemporaryDirectory(prefix="quotabar-copied-profile-") as directory:
            root = Path(directory)
            original = root / "original"
            original.mkdir()
            copied = root / (".claude" if implicit_default else "copy")
            copied.mkdir()
            # Copied settings still run the original wrapper, which tags captures with its own directory.
            check_sign_ins(sys.argv[1], root, None if implicit_default else copied, original, capture_profile=original)
    print("Custom and default profiles running the original profile's wrapper updated their own caches.")
