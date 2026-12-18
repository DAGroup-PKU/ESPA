#!/usr/bin/env python3
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
"""Explicit host-only Automation consent. Status never asks or reads app contents."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import time

APPS = ('calendar', 'reminders', 'mail')
HELPER = Path(__file__).with_name('DAPA App Bridge.app')/'Contents/MacOS/DAPAAppBridge'
STATE = Path.home()/'Library/Application Support/DAPA/AppBridge/permissions'
STATUSES = ('allowed', 'denied', 'not_determined', 'error')
REQUEST_TIMEOUT = 125
PENDING_SECONDS = 135


def failure(app, message):
    return {'id': app, 'status': 'error', 'message': message}


def helper_call(app, ask=False, runner=subprocess.run, helper=HELPER):
    if app not in APPS: raise ValueError('Unsupported permission target')
    try:
        result = runner([str(helper), '--request-permission' if ask else '--permission-status', app],
                        capture_output=True, timeout=REQUEST_TIMEOUT if ask else 5)
        if result.returncode or len(result.stdout) > 8192: raise ValueError()
        value = json.loads(result.stdout)
        if not isinstance(value, dict) or value.get('id') != app or value.get('status') not in STATUSES:
            raise ValueError()
        # Only the fixed native protocol is returned; never echo stdout/stderr on failure.
        output = {'id': app, 'status': value['status']}
        if type(value.get('osStatus')) is int: output['osStatus'] = value['osStatus']
        if isinstance(value.get('message'), str) and len(value['message']) <= 512: output['message'] = value['message']
        return output
    except subprocess.TimeoutExpired:
        return failure(app, '系统授权尚未完成，请在 Mac 上检查授权窗口后重试。' if ask else '权限检查超时；没有发起新的授权请求。')
    except (OSError, ValueError, TypeError):
        return failure(app, '权限助手尚未就绪，请更新 Mac 组件后重试。')


def private_directory(path):
    if path.is_symlink(): raise ValueError('Permission state must be a private directory')
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(path, 0o700)


def atomic_json(path, value):
    if path.is_symlink(): raise ValueError('Invalid permission state')
    temporary = path.with_name(path.name+'.'+secrets.token_hex(8)+'.tmp')
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, 'w') as file:
            json.dump(value, file, ensure_ascii=False); file.flush(); os.fsync(file.fileno())
        os.replace(temporary, path)
    finally: temporary.unlink(missing_ok=True)


class PermissionController:
    def __init__(self, state=STATE, call=helper_call, spawn=subprocess.Popen, clock=time.time):
        self.state, self.call, self.spawn, self.clock = Path(state), call, spawn, clock

    def job(self):
        path = self.state/'request.json'
        if not path.is_file() or path.is_symlink(): return None
        try:
            if path.stat().st_size > 8192: return None
            value = json.loads(path.read_bytes())
            if (not isinstance(value, dict) or value.get('app') not in APPS or
                    not re.fullmatch(r'[a-f0-9]{32}', value.get('id', '')) or
                    type(value.get('started')) not in (int, float) or
                    value.get('state') not in ('pending', 'finished')): return None
            if value['state'] == 'pending' and self.clock() - value['started'] > PENDING_SECONDS:
                return {**value, 'state':'finished', 'result':failure(value['app'], '授权请求已超时，请在 Mac 上检查后重新点击授权。')}
            return value
        except (OSError, ValueError, TypeError): return None

    def status(self):
        pending = self.job()
        active = pending and pending['state'] == 'pending'
        def check(app):
            if active and pending['app'] == app:
                return {'id':app, 'status':'pending', 'message':'请在 Mac 上完成系统授权。'}
            value = self.call(app, ask=False)
            if pending and pending['state'] == 'finished' and pending['app'] == app and value['status'] != 'allowed':
                previous = pending.get('result', {})
                if previous.get('status') == 'error' and value['status'] in ('error','not_determined'):
                    return failure(app, previous.get('message', '授权请求尚未完成。'))
            return value
        with ThreadPoolExecutor(max_workers=3) as pool: apps = list(pool.map(check, APPS))
        return {'ok':True, 'apps':apps, **({'requestId':pending['id']} if active else {})}

    def request(self, app):
        if app not in APPS: raise ValueError('Unsupported permission target')
        import fcntl
        private_directory(self.state)
        lock_path = self.state/'request.lock'
        if lock_path.is_symlink(): raise ValueError('Invalid permission lock')
        with lock_path.open('a+b') as lock:
            os.chmod(lock_path, 0o600)
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            existing = self.job()
            if existing and existing['state'] == 'pending':
                return {'ok':True, 'busy':True, 'apps':[{'id':existing['app'], 'status':'pending', 'message':'已有系统授权请求等待处理，请先在 Mac 上完成。'}], 'requestId':existing['id']}
            job = {'id':secrets.token_hex(16), 'app':app, 'started':self.clock(), 'state':'pending'}
            atomic_json(self.state/'request.json', job)
            try:
                self.spawn([sys.executable, '-B', str(Path(__file__).resolve()), '_work', '--id', job['id']],
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           close_fds=True, start_new_session=True,
                           env={'HOME':str(Path.home()), 'PATH':'/usr/bin:/bin:/usr/sbin:/sbin', 'PYTHONDONTWRITEBYTECODE':'1'})
            except OSError:
                atomic_json(self.state/'request.json', {**job,'state':'finished','result':failure(app,'授权助手未能启动，请重试。')})
                return {'ok':True,'apps':[failure(app,'授权助手未能启动，请重试。')]}
        return {'ok':True,'apps':[{'id':app,'status':'pending','message':'请在 Mac 上完成系统授权。'}],'requestId':job['id']}

    def work(self, request_id):
        if not re.fullmatch(r'[a-f0-9]{32}', request_id): raise ValueError('Invalid request ID')
        job = self.job()
        if not job or job['id'] != request_id or job['state'] != 'pending': return
        # A per-request worker lock prevents duplicate invocations from prompting twice.
        import fcntl
        path = self.state/'worker.lock'
        if path.is_symlink(): raise ValueError('Invalid worker lock')
        with path.open('a+b') as lock:
            os.chmod(path, 0o600)
            try: fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError: return
            current = self.job()
            if not current or current['id'] != request_id or current['state'] != 'pending': return
            result = self.call(job['app'], ask=True)
            current = self.job()
            if current and current['id'] == request_id:
                atomic_json(self.state/'request.json', {**job,'state':'finished','result':result})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('action', choices=['status','request','_work'])
    parser.add_argument('--app', choices=APPS)
    parser.add_argument('--id')
    args = parser.parse_args()
    if sys.platform != 'darwin': raise SystemExit('Mac permissions require macOS')
    controller = PermissionController()
    try:
        if args.action == 'status' and not args.app and not args.id: result = controller.status()
        elif args.action == 'request' and args.app and not args.id: result = controller.request(args.app)
        elif args.action == '_work' and args.id and not args.app: controller.work(args.id); return
        else: raise ValueError('Unsupported arguments')
    except Exception:
        result = {'ok':False, 'error':'permission_check_failed', 'message':'Mac 授权操作未完成，请检查系统设置后重试。'}
    print(json.dumps(result,ensure_ascii=False))


if __name__ == '__main__': main()
