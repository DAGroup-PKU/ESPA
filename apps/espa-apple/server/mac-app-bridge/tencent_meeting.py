# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
"""Opt-in Tencent Meeting commands for the DAPA Mac application bridge."""
from datetime import datetime, timedelta, timezone
import hashlib
import json
from pathlib import Path
import re
import subprocess
import urllib.request
from urllib.parse import urlsplit


class MeetingError(Exception):
    pass


def time_with_zone(value):
    if not isinstance(value, str) or not re.fullmatch(
        r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2})?(?:Z|[+-]\d{2}:\d{2})", value
    ):
        raise MeetingError("Use an ISO 8601 time with an explicit time zone.")
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        raise MeetingError("Use a valid date and time.") from None


def validate_schedule(args, now=None):
    if not isinstance(args, dict) or set(args) != {"subject", "start", "end", "request_id"}:
        raise MeetingError("Provide the subject, start, end and request ID.")
    if not isinstance(args["request_id"], str) or not re.fullmatch(r"[A-Za-z0-9_-]{8,128}", args["request_id"]):
        raise MeetingError("Use a stable request ID for each intended meeting.")
    subject = args["subject"]
    if not isinstance(subject, str) or not 1 <= len(subject.strip()) <= 120 or any(ord(c) < 32 or ord(c) == 127 for c in subject):
        raise MeetingError("Use a short meeting title on one line.")
    start, end = time_with_zone(args["start"]), time_with_zone(args["end"])
    if start <= (now or datetime.now(timezone.utc)) or not timedelta(minutes=1) <= end - start <= timedelta(hours=12):
        raise MeetingError("Choose a future meeting lasting between one minute and twelve hours.")
    return subject.strip(), start, end


def one_meeting(value):
    rows = value.get("meeting_info_list") if isinstance(value, dict) else None
    if not isinstance(rows, list) or len(rows) != 1 or not isinstance(rows[0], dict):
        raise MeetingError("The provider did not return exactly one meeting.")
    row = rows[0]
    identifier, code = row.get("meeting_id"), row.get("meeting_code")
    if not isinstance(identifier, str) or not re.fullmatch(r"[0-9]{1,30}", identifier):
        raise MeetingError("The provider did not return a usable meeting identifier.")
    if not isinstance(code, str) or not re.fullmatch(r"[0-9]{9,12}", code):
        raise MeetingError("The provider did not return a usable meeting code.")
    return row


def public_join_url(value):
    if not isinstance(value, str) or len(value) > 2048 or any(ord(c) <= 32 for c in value):
        raise MeetingError("The provider did not return a valid Tencent Meeting link.")
    parse = urlsplit(value)
    if (parse.scheme != "https" or parse.netloc not in {"meeting.tencent.com", "wemeet.tencent.com"}
            or not parse.path.startswith(("/dm/", "/j/")) or parse.fragment):
        raise MeetingError("The provider did not return a valid Tencent Meeting link.")
    return value


class TencentMeeting:
    """The executable and credential directory are supplied by the Mac owner, never by an agent."""

    def __init__(self, executable, profile, expected_hash, runner=subprocess.run, launcher=subprocess.Popen):
        self.executable = Path(executable)
        self.profile = Path(profile)
        self.expected_hash = expected_hash
        self.runner = runner
        self.launcher = launcher
        self.authorization = None

    def verify_installation(self):
        if (not self.executable.is_absolute() or not self.profile.is_absolute()
                or self.executable.is_symlink() or self.profile.is_symlink()
                or not self.executable.is_file() or not self.profile.is_dir()
                or self.executable.stat().st_size > 100 * 1024 * 1024):
            raise MeetingError("The Tencent Meeting connection needs setup on the Mac.")
        with self.executable.open("rb") as stream:
            checksum = hashlib.sha256()
            for part in iter(lambda: stream.read(1024 * 1024), b""):
                checksum.update(part)
            if checksum.hexdigest() != self.expected_hash:
                raise MeetingError("The installed Tencent Meeting tool did not match its verified checksum.")

    def _environment(self):
        env = {"HOME": str(Path.home()), "TMEET_CLI_CONFIG_DIR": str(self.profile),
               "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"}
        # Respect the Mac owner's existing proxy configuration; never modify it.
        for key, value in urllib.request.getproxies().items():
            if key in ("http", "https", "no"):
                env[{"no":"NO_PROXY"}.get(key, key.upper()+"_PROXY")] = value
        return env

    def _run(self, *args):
        self.verify_installation()
        try:
            result = self.runner([str(self.executable), *args], env=self._environment(), timeout=25,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
        except (subprocess.TimeoutExpired, OSError):
            raise MeetingError("Tencent Meeting did not respond. Inspect the account before any retry.") from None
        if result.returncode or len(result.stdout) > 512 * 1024:
            raise MeetingError("Tencent Meeting did not complete the operation. Check its authorization and status.")
        return result.stdout

    def status(self):
        if self.authorization is not None and self.authorization.poll() is None:
            return {"provider": "Tencent Meeting", "authorized": False, "authorizing": True}
        output = self._run("auth", "status").decode("utf-8", errors="replace").splitlines()
        return {"provider": "Tencent Meeting", "authorized": any(line.strip() == "Logged in" for line in output)
                and not any("RefreshToken: expired" in " ".join(line.split()) for line in output)}

    def begin_authorization(self):
        current = self.status()
        if current["authorized"]:
            return {"status": "authorized"}
        if current.get("authorizing"):
            return {"status": "waiting"}
        self.verify_installation()
        try:
            # The verified CLI opens its official OAuth page and waits for the user's decision.
            self.authorization = self.launcher([str(self.executable), "auth", "login"], env=self._environment(),
                                               stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except OSError:
            raise MeetingError("The Tencent Meeting authorization page could not be opened.") from None
        return {"status": "waiting"}

    def _meeting(self, *args):
        try:
            response = json.loads(self._run("meeting", *args, "--format", "json"))
        except (ValueError, TypeError):
            raise MeetingError("Tencent Meeting returned an unreadable response.") from None
        if not isinstance(response, dict):
            raise MeetingError("Tencent Meeting returned an unreadable response.")
        return one_meeting(response.get("data"))

    def get(self, args):
        if not isinstance(args, dict) or set(args) != {"meeting_id"} or not isinstance(args["meeting_id"], str) or not re.fullmatch(r"[0-9]{1,30}", args["meeting_id"]):
            raise MeetingError("Provide the exact meeting ID returned by scheduling.")
        row = self._meeting("get", "--meeting-id=" + args["meeting_id"])
        if row["meeting_id"] != args["meeting_id"]:
            raise MeetingError("The provider returned a different meeting.")
        return {"status":"found", "meeting_id":row["meeting_id"], "meeting_code":row["meeting_code"],
                "subject":row.get("subject"), "start":row.get("start_time"), "end":row.get("end_time"),
                "join_url":public_join_url(row.get("join_url"))}

    def schedule(self, args):
        # The caller must approve the exact arguments and reserve the request ID
        # in the Mac bridge's receipt ledger before invoking a provider write.
        subject, start, end = validate_schedule(args)
        if not self.status()["authorized"]:
            return {"status": "authorization_required", "provider": "Tencent Meeting"}
        created = self._meeting("create", "--subject=" + subject, "--start=" + start.isoformat(),
                                "--end=" + end.isoformat(), "--waiting-room", "--auto-record-type=none",
                                "--auto-asr=false")
        pending = {"status": "created_unverified", "provider": "Tencent Meeting", "meeting_code": created["meeting_code"], "meeting_id": created["meeting_id"]}
        try:
            detail = self._meeting("get", "--meeting-id=" + created["meeting_id"])
            if (detail["meeting_id"] != created["meeting_id"] or detail["meeting_code"] != created["meeting_code"]
                    or detail.get("subject") != subject or time_with_zone(detail.get("start_time")) != start
                    or time_with_zone(detail.get("end_time")) != end):
                return pending
            return {**pending, "status": "verified", "subject": subject, "start": start.isoformat(),
                    "end": end.isoformat(), "meeting_id": created["meeting_id"], "join_url": public_join_url(detail.get("join_url"))}
        except (MeetingError, ValueError):
            return pending


OFFICIAL_CLI_SHA256 = "d31edc8902afe9305fd4f28749cf1e7acaa6e094c03353fb20d6b7a0d43a9a11"

def installed_provider():
    base = Path.home()/"Library/Application Support/DAPA/TencentMeeting"
    executable, profile = base/"bin/tmeet", base/"profile"
    if not executable.is_file() or not profile.is_dir():
        return None
    provider = TencentMeeting(executable, profile, OFFICIAL_CLI_SHA256)
    try:
        provider.verify_installation()
    except MeetingError:
        return None  # An unavailable optional service must not stop Calendar/Mail.
    return provider
