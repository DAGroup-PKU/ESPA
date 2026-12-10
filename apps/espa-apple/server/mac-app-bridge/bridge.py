#!/usr/bin/env python3
"""ESPA's opt-in, loopback-only macOS app MCP server (Python standard library)."""
import argparse
from permissions import PermissionController
from tencent_meeting import MeetingError, installed_provider, validate_schedule
from desktop import DesktopController, TOOLS as DESKTOP_TOOLS, validate as validate_desktop
from contextlib import contextmanager
import datetime as dt
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import subprocess
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "2025-06-18"
MAX_BODY = 128 * 1024
APP_TIMEOUT_SECONDS = 45  # Allow large Apple Mail inboxes to return recent messages without timing out.
STATE = Path.home() / "Library/Application Support/DAPA/AppBridge"
APP_HELPER = Path(__file__).with_name("DAPA App Bridge.app") / "Contents/MacOS/DAPAAppBridge"
REQUEST_ID = {"type": "string", "description": "Unique ID for this intended action. Reuse it when checking or retrying the same action; never create a fresh ID after an uncertain result."}
TEXT = {"type": "string"}
DATE = {"type": "string", "description": "ISO 8601 timestamp with timezone offset, e.g. 2026-11-20T09:00:00+08:00."}
OPERATIONS = {
    "mac_mail_accounts": ("Mail", "mail_accounts", False, "List enabled email accounts already signed in to this Mac's Mail app. No password is needed.", {}, []),
    "mac_mail_recent": ("Mail", "mail_recent", False, "Read the eight latest messages from one explicitly selected configured Mail inbox.", {"address": TEXT}, ["address"]),
    "mac_mail_send": ("Mail", "mail_send", True, "Send email from a discovered Mail account. User must have requested sending and specified recipient and content. Submitted means accepted by Mail, not delivered.", {"request_id": REQUEST_ID, "sender": TEXT, "to": {"type":"array", "items":TEXT, "minItems":1, "maxItems":20}, "subject":TEXT, "body":TEXT}, ["request_id","sender","to","subject","body"]),
    "mac_calendar_lists": ("Calendar", "calendar_lists", False, "List this Mac's calendars and whether they can be written.", {}, []),
    "mac_calendar_get": ("Calendar", "calendar_get", False, "Read one actual Calendar event by exact calendar_id and event_id (the id returned by create). Verify title, start/end and reminder_minutes before claiming completion. No calendar search or full event listing.", {"calendar_id":TEXT,"event_id":TEXT}, ["calendar_id","event_id"]),
    "mac_calendar_create": ("Calendar", "calendar_create", True, "Create a calendar event and optional local alert. Does NOT book a conference service or send invitations. Get the real meeting link from a connected meeting service first if one is required.", {"request_id":REQUEST_ID,"calendar_id":TEXT,"title":TEXT,"start":DATE,"end":DATE,"notes":TEXT,"location":TEXT,"reminder_minutes":{"type":"integer","minimum":0,"maximum":40320}}, ["request_id","calendar_id","title","start","end"]),
    "mac_reminder_lists": ("Reminders", "reminder_lists", False, "List reminder lists and their exact IDs.", {}, []),
    "mac_reminder_get": ("Reminders", "reminder_get", False, "Read one actual Reminders item by exact list_id and reminder_id (the id returned by create). Verify title, due and remind_at before claiming completion. No reminder search or full list reading.", {"list_id":TEXT,"reminder_id":TEXT}, ["list_id","reminder_id"]),
    "mac_reminder_create": ("Reminders", "reminder_create", True, "Create a reminder with a due time and alert in a discovered list. System notification settings control whether an alert is displayed.", {"request_id":REQUEST_ID,"list_id":TEXT,"title":TEXT,"due":DATE,"notes":TEXT}, ["request_id","list_id","title","due"]),
}


class AppError(Exception):
    pass


def timestamp(value):
    if not isinstance(value, str) or len(value) > 50:
        raise AppError("Use a timestamp with a timezone offset.")
    try:
        parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        raise AppError("Use a valid ISO 8601 timestamp.") from None
    if parsed.tzinfo is None or not 1970 <= parsed.year <= 2200:
        raise AppError("A timestamp must include a timezone offset and a supported year.")
    return parsed


def validate(name, args):
    if name not in OPERATIONS or not isinstance(args, dict):
        raise AppError("Unknown tool or invalid arguments.")
    _, _, _, _, properties, required = OPERATIONS[name]
    if set(args) - set(properties) or any(k not in args for k in required):
        raise AppError("Missing required fields or unsupported arguments.")
    for key, value in args.items():
        kind = properties[key]["type"]
        if kind == "string" and (not isinstance(value, str) or "\x00" in value or len(value) > (32000 if key in ("body","notes") else 1000) or (key in required and not value.strip())):
            raise AppError("Text fields must be nonempty and within size limits.")
        if kind == "integer" and (type(value) is not int or not 0 <= value <= 40320):
            raise AppError("Reminder minutes must be an integer from 0 to 40320.")
        if key in ("calendar_id", "event_id", "list_id", "reminder_id") and (not isinstance(value, str) or len(value) > 512 or re.search(r"[\x00-\x1f\x7f]", value)):
            raise AppError("Use a bounded exact app identifier without control characters.")
    if "request_id" in args and not re.fullmatch(r"[A-Za-z0-9_-]{8,128}", args["request_id"]):
        raise AppError("request_id must contain 8–128 letters, digits, underscores or hyphens.")
    if name == "mac_mail_recent":
        if not re.fullmatch(r"[^\s<>@,;]+@[^\s<>@,;]+\.[^\s<>@,;]+", args["address"]) or len(args["address"]) > 254:
            raise AppError("Use the exact configured Mail address.")
    if name == "mac_mail_send":
        recipients = args["to"]
        if not isinstance(recipients, list) or not 1 <= len(recipients) <= 20:
            raise AppError("Choose 1–20 recipients.")
        for address in [args["sender"], *recipients]:
            if not isinstance(address, str) or len(address) > 254 or not re.fullmatch(r"[^\s<>@,;]+@[^\s<>@,;]+\.[^\s<>@,;]+", address):
                raise AppError("Use exact email addresses, not display names.")
        if any(c in args["subject"] for c in "\r\n"):
            raise AppError("The subject must be one line.")
    if name == "mac_calendar_create" and timestamp(args["end"]) <= timestamp(args["start"]):
        raise AppError("The event end must be after its start.")
    if name == "mac_reminder_create":
        timestamp(args["due"])
    return args


def execute_app(app, operation, args):
    try:
        # subprocess.run kills and waits for its direct child on TimeoutExpired.
        # macOS owns the target app and consent dialog; never kill those user processes.
        result = subprocess.run([str(APP_HELPER)], input=json.dumps({"app":app,"operation":operation,"arguments":args},ensure_ascii=False), capture_output=True, text=True, timeout=APP_TIMEOUT_SECONDS, check=False)
    except subprocess.TimeoutExpired:
        if operation.endswith("_lists") or operation.endswith("_get") or operation == "mail_accounts":
            raise AppError("The app read timed out. macOS Automation authorization and app readiness are NOT verified. Check the Mac's permission dialog and the target app before retrying this read.") from None
        raise AppError("The app did not respond in time. The action may have happened; inspect the app before trying again.") from None
    except OSError:
        raise AppError("The signed DAPA App Bridge helper is unavailable. Update the Mac apps installation before using app operations.") from None
    if result.returncode:
        # Never echo app stderr or arbitrary helper errors: they may contain private content.
        try: code = json.loads(result.stdout).get("error",{}).get("code")
        except (ValueError, TypeError, AttributeError): code = None
        if code == "calendar_data_denied":
            raise AppError("Calendar data access is not allowed. Use ESPA's Authorize on this Mac action for Calendar, then check System Settings > Privacy & Security > Calendars and Automation. No app operation was attempted.")
        if code == "automation_denied":
            raise AppError("Allow DAPA App Bridge to control the requested app in macOS System Settings > Privacy & Security > Automation. App access is not verified. Check the app before any new write attempt.")
        diagnostic = re.fullmatch(r"app_operation_failed_(-?[0-9]{1,10})", code or "")
        if diagnostic:
            raise AppError("The app operation failed (OS error " + diagnostic.group(1) + "). No private app error text was returned.")
        raise AppError("The app could not complete the action. Check its account, selected list, permissions and current state before trying again.")
    try:
        return json.loads(result.stdout)
    except (ValueError, TypeError):
        raise AppError("The app returned an unreadable result. Check the app before trying again.") from None


@contextmanager
def database(path):
    connection = sqlite3.connect(path)
    try:
        with connection:
            yield connection
    finally:
        connection.close()


class Bridge:
    def __init__(self, state, token, allow_writes=False, runner=execute_app, meeting=None):
        self.token, self.allow_writes, self.runner = token, allow_writes, runner
        self.desktop = DesktopController()
        self.meeting = meeting
        state.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.db = state / "receipts.sqlite3"
        with database(self.db) as db:
            db.execute("CREATE TABLE IF NOT EXISTS receipts (id TEXT PRIMARY KEY, digest TEXT NOT NULL, result TEXT)")
        os.chmod(self.db, 0o600)
        # macOS Automation for a specific app is serial; unrelated apps remain independent.
        self.app_locks = {app: threading.Lock() for app in ("Mail","Calendar","Reminders","Desktop","Tencent Meeting")}

    def tools(self):
        tools = [{"name":"mac_apps_status", "description":"Check MCP transport, the software action switch and read-only macOS Automation permission preflight. Never prompts or reads app contents. Permission allowed does NOT establish account access, app readiness, or successful writes. Ask the user to use Mac settings for pending/denied permission. A successful app list/get read verifies actual read access; creation plus exact-ID readback confirms the task.", "inputSchema":{"type":"object","properties":{},"additionalProperties":False}, "annotations":{"readOnlyHint":True}}]
        tools.append({"name":"mac_action_receipt","description":"Read an earlier action receipt by request_id. Never retry an uncertain action with a new ID without checking the app.","inputSchema":{"type":"object","properties":{"request_id":REQUEST_ID},"required":["request_id"],"additionalProperties":False},"annotations":{"readOnlyHint":True}})
        for name, (_, _, write, description, properties, required) in OPERATIONS.items():
            if write and not self.allow_writes:
                continue
            tools.append({"name":name,"description":description,"inputSchema":{"type":"object","properties":properties,"required":required,"additionalProperties":False},"annotations":{"readOnlyHint":not write,"destructiveHint":write,"idempotentHint":not write,"openWorldHint":True}})
        for name,(write,description,properties,required) in DESKTOP_TOOLS.items():
            if write and not self.allow_writes: continue
            tools.append({"name":name,"description":description,"inputSchema":{"type":"object","properties":properties,"required":required,"additionalProperties":False},"annotations":{"readOnlyHint":not write,"destructiveHint":write,"idempotentHint":not write,"openWorldHint":True}})
        if self.meeting is not None:
            tools.append({"name":"tencent_meeting_status", "description":"Check the connected Tencent Meeting account authorization without returning identity or credentials.", "inputSchema":{"type":"object","properties":{},"additionalProperties":False}, "annotations":{"readOnlyHint":True}})
            tools.append({"name":"tencent_meeting_get", "description":"Independently read the exact Tencent Meeting by meeting_id returned from scheduling; verify subject, time and join link.", "inputSchema":{"type":"object","properties":{"meeting_id":{ "type":"string", "pattern":"^[0-9]{1,30}$"}},"required":["meeting_id"],"additionalProperties":False}, "annotations":{"readOnlyHint":True}})
            if self.allow_writes:
                tools.append({"name":"tencent_meeting_schedule", "description":"预约腾讯会议 / Schedule one Tencent Meeting through the owner's authorized official account, with no invitees, no recording and a waiting room. Use this connected meeting tool before GUI control. When the user supplied subject, start, end and timezone, carry out the requested booking. Ask only for missing critical choices. Reuse request_id; uncertain or created_unverified may have created a meeting and must never be blindly retried. Only verified confirms exact readback, meeting code and join link.", "inputSchema":{"type":"object","properties":{"request_id":REQUEST_ID,"subject":{ "type":"string", "minLength":1,"maxLength":120},"start":DATE,"end":DATE},"required":["request_id","subject","start","end"],"additionalProperties":False}, "annotations":{"readOnlyHint":False,"destructiveHint":True,"idempotentHint":False,"openWorldHint":True}})
        return tools

    def call(self, name, args):
        if name == "tencent_meeting_begin_authorization":
            if args != {} or self.meeting is None or not self.allow_writes:
                raise AppError("Tencent Meeting authorization cannot be started.")
            try:
                with self.app_locks["Tencent Meeting"]:
                    return self.meeting.begin_authorization()
            except MeetingError as error:
                raise AppError(str(error)) from None
        if name == "mac_apps_status":
            if args != {}: raise AppError("This tool takes no arguments.")
            permissions = PermissionController().status()["apps"]
            names = {"mail":"Mail", "calendar":"Calendar", "reminders":"Reminders"}
            return {"status":"bridge_reachable","writeOperationsEnabled":self.allow_writes,"automationAuthorization":{item["id"]:item["status"] for item in permissions},"appReadiness":"not_verified","message":"Automation authorization is from a read-only macOS preflight and never means a task succeeded. Account/app readiness is NOT verified. Use a list/get read to verify access and creation plus exact-ID readback to confirm an action. For pending, denied or unknown authorization, ask the user to complete Mac app permissions in ESPA settings; do not repeatedly call app tools to trigger prompts.","apps":[{"app":names[item["id"]],"installed":Path("/System/Applications",names[item["id"]]+".app").exists(),"automationAuthorization":item["status"],"message":item.get("message","")} for item in permissions],"unsupported":["Desktop messaging and meetings require both macOS control permissions; check mac_desktop_status.","A calendar event does not create a conference. Use the actual meeting app and verify its join link."]}
        if name == "mac_action_receipt":
            if not isinstance(args, dict) or set(args) != {"request_id"} or not isinstance(args["request_id"],str): raise AppError("Provide request_id.")
            with database(self.db) as db:
                row = db.execute("SELECT result FROM receipts WHERE id=?",(args["request_id"],)).fetchone()
            return json.loads(row[0]) if row and row[0] else {"status":"uncertain" if row else "not_found","request_id":args["request_id"]}
        if name in ("tencent_meeting_status", "tencent_meeting_schedule", "tencent_meeting_get"):
            if self.meeting is None: raise AppError("Connect the official Tencent Meeting account on this Mac first.")
            app, operation = "Tencent Meeting", name
            write = name == "tencent_meeting_schedule"
            if write:
                try: validate_schedule(args)
                except MeetingError as error: raise AppError(str(error)) from None
                execute = lambda: self.meeting.schedule(args)
            elif name == "tencent_meeting_get":
                execute = lambda: self.meeting.get(args)
            else:
                if args != {}: raise AppError("This tool takes no arguments.")
                execute = self.meeting.status
        elif name in DESKTOP_TOOLS:
            try: validate_desktop(name,args)
            except ValueError as error: raise AppError(str(error)) from None
            write = DESKTOP_TOOLS[name][0]
            app,operation = "Desktop",name
            execute = lambda: self.desktop.call(name,args)
        else:
            validate(name,args)
            app, operation, write, *_ = OPERATIONS[name]
            execute = lambda: self.runner(app,operation,args)
        if write and not self.allow_writes: raise AppError("App actions are disabled. Enable writes in the bridge settings first.")
        if not write:
            try:
                with self.app_locks[app]: return execute()
            except MeetingError as error:
                raise AppError(str(error)) from None
        request_id = args["request_id"]
        digest = hashlib.sha256(json.dumps([name,args],sort_keys=True,ensure_ascii=False).encode()).hexdigest()
        with database(self.db) as db:
            try:
                db.execute("INSERT INTO receipts(id,digest) VALUES (?,?)",(request_id,digest))
            except sqlite3.IntegrityError:
                row = db.execute("SELECT digest,result FROM receipts WHERE id=?",(request_id,)).fetchone()
                if row[0] != digest: raise AppError("This request_id belongs to a different action.")
                return json.loads(row[1]) if row[1] else {"status":"uncertain","request_id":request_id,"message":"Already started. Inspect the app; do not submit a new action."}
        attempted = False
        try:
            with self.app_locks[app]:
                if name == "mac_calendar_create":
                    # A model cannot invent a destination after discovery/permission failure.
                    calendars = self.runner("Calendar", "calendar_lists", {})
                    matches = [item for item in calendars if isinstance(item, dict) and
                               item.get("id") == args["calendar_id"] and item.get("writable") is True] if isinstance(calendars, list) else []
                    if len(matches) != 1:
                        raise AppError("Select one actual writable calendar returned by discovery.")
                attempted = True
                result = execute()
            if not isinstance(result,dict): raise AppError("The app returned an invalid action receipt.")
            result = {**result,"request_id":request_id}
        except Exception:
            # A process can fail after writing. Persist uncertainty rather than re-execute.
            result = ({"status":"uncertain","request_id":request_id,"message":"The app action could not be confirmed. Inspect the app and permissions before any new attempt."}
                      if attempted else {"status":"refused","request_id":request_id,"message":"No event creation was attempted. Calendar discovery failed or the selected calendar is not writable. Resolve access and discover a real calendar; never guess an ID."})
        with database(self.db) as db:
            db.execute("UPDATE receipts SET result=? WHERE id=?",(json.dumps(result),request_id))
        return result


def handler(bridge):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self,*_): pass
        def reply(self,status,body=None):
            payload = b"" if body is None else json.dumps(body,ensure_ascii=False).encode()
            self.send_response(status)
            self.send_header("Content-Type","application/json")
            self.send_header("Cache-Control","no-store")
            self.send_header("Content-Length",str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
        def authorized(self):
            # No browser origins: callers must use ESPA's server-side connector.
            return not self.headers.get("Origin") and hmac.compare_digest(self.headers.get("Authorization",""), "Bearer "+bridge.token)
        def do_GET(self):
            if not self.authorized(): return self.reply(401,{"error":"Unauthorized"})
            if self.path == "/health": return self.reply(200,{"status":"ok","writes_enabled":bridge.allow_writes})
            return self.reply(405)
        def do_DELETE(self):
            return self.reply(405 if self.authorized() else 401)
        def do_POST(self):
            if self.path != "/mcp": return self.reply(404)
            if not self.authorized(): return self.reply(401,{"error":"Unauthorized"})
            if self.headers.get("Content-Type", "").split(";")[0] != "application/json": return self.reply(415)
            try: length = int(self.headers.get("Content-Length","0"))
            except ValueError: return self.reply(400)
            if not 0 < length <= MAX_BODY: return self.reply(413)
            self.connection.settimeout(10)
            try: request = json.loads(self.rfile.read(length))
            except (ValueError,TimeoutError): return self.reply(400)
            if not isinstance(request,dict) or request.get("jsonrpc") != "2.0": return self.reply(400)
            method, params = request.get("method"), request.get("params",{})
            if "id" not in request:
                return self.reply(202) if method == "notifications/initialized" else self.reply(400)
            envelope = {"jsonrpc":"2.0","id":request["id"]}
            if not isinstance(params,dict): return self.reply(200,{**envelope,"error":{"code":-32602,"message":"Invalid params"}})
            if method == "initialize": result = {"protocolVersion":VERSION,"capabilities":{"tools":{}},"serverInfo":{"name":"dapa-mac-apps","version":"1.0.0"}}
            elif method == "ping": result = {}
            elif method == "tools/list": result = {"tools":bridge.tools()}
            elif method == "tools/call":
                try:
                    data = bridge.call(params.get("name"),params.get("arguments",{}))
                    screenshot = data.pop("image",None) if isinstance(data,dict) else None
                    content = [{"type":"text","text":json.dumps(data,ensure_ascii=False)}]
                    if screenshot: content.append({"type":"image","mimeType":screenshot["mimeType"],"data":screenshot["data"]})
                    result = {"content":content,"isError":isinstance(data,dict) and data.get("status") in ("uncertain","refused","unavailable","authorization_required","created_unverified")}
                except AppError as error: result = {"isError":True,"content":[{"type":"text","text":str(error)}]}
                except Exception: result = {"isError":True,"content":[{"type":"text","text":"App bridge error. Inspect the app before retrying."}]}
            else: return self.reply(200,{**envelope,"error":{"code":-32601,"message":"Method not found"}})
            return self.reply(200,{**envelope,"result":result})
    return Handler


def load_token(state):
    state.mkdir(parents=True,exist_ok=True,mode=0o700)
    os.chmod(state,0o700)
    path = state / "token"
    try:
        with path.open("x") as file:
            os.chmod(path,0o600)
            file.write(secrets.token_urlsafe(32))
    except FileExistsError: pass
    os.chmod(path,0o600)
    token = path.read_text().strip()
    if not re.fullmatch(r"[A-Za-z0-9_-]{32,256}", token):
        raise AppError("Invalid bridge token file. Stop the bridge and provision a new private token.")
    return token


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--state",type=Path,default=STATE)
    parser.add_argument("--port",type=int,default=8766)
    parser.add_argument("--allow-writes",action="store_true")
    options = parser.parse_args()
    app_bridge = Bridge(options.state,load_token(options.state),options.allow_writes,meeting=installed_provider())
    print("ESPA Mac apps listening on 127.0.0.1:%d; writes %s" % (options.port,options.allow_writes),flush=True)
    ThreadingHTTPServer(("127.0.0.1",options.port),handler(app_bridge)).serve_forever()
