# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
"""Explicit mobile sharing lifecycle. No live changes occur on import or status."""
from __future__ import annotations
from contextlib import contextmanager
import datetime as dt
import hashlib
import http.client
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import socket
import sqlite3
import subprocess
import time
from urllib.parse import quote, urlsplit

TAILSCALE = Path('/Applications/Tailscale.app/Contents/MacOS/Tailscale')
CURL = '/usr/bin/curl'
STATE = Path.home()/'Library/Application Support/DAPA/MobileGateway'
LABEL = 'org.dapa.mobile-gateway'
TARGET = 'http://127.0.0.1:8768'
HTTPS_PENDING = '手机入口已配置，但 HTTPS 配对页暂不可用。请检查 Tailscale 连接后重新检查状态。'
FILES = ['node/bin/node', 'node/LICENSE', 'mobile-gateway/gateway.mjs', 'mobile-gateway/store.mjs', 'mobile-gateway/pairing-page.mjs']


class MobileError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def command(args, timeout=15, extra_environment=None):
    # Deliberately not Host.Commands: no raw CLI output, pairing code or token is logged.
    environment = {'HOME': str(Path.home()), 'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'LANG': 'en_US.UTF-8', 'NODE_OPTIONS': ''}
    if extra_environment: environment.update(extra_environment)
    # The official macOS executable otherwise selects GUI mode outside a shell.
    # https://tailscale.com/docs/reference/tailscale-cli?tab=macos
    if args and str(args[0]) == str(TAILSCALE): environment['TAILSCALE_BE_CLI'] = '1'
    try:
        return subprocess.run([str(value) for value in args], capture_output=True, timeout=timeout, env=environment)
    except subprocess.TimeoutExpired as error:
        return subprocess.CompletedProcess(args, 124, error.stdout or b'', error.stderr or b'')
    except OSError:
        raise MobileError('command_unavailable', '所需的本机服务暂不可用，请检查安装后重试。') from None


def decoded(result):
    if result.returncode or len(result.stdout) > 4*1024*1024:
        raise MobileError('service_unavailable', '本机服务未返回可验证的状态。')
    try:
        value = json.loads(result.stdout)
        if not isinstance(value, dict): raise ValueError()
        return value
    except (ValueError, TypeError):
        raise MobileError('service_unavailable', '本机服务未返回可验证的状态。') from None


def origin_from_status(value):
    own = value.get('Self') or {}
    name = own.get('DNSName', '').rstrip('.').lower()
    if (value.get('BackendState') != 'Running' or own.get('Online') is not True
            or not re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\.ts\.net', name)):
        raise MobileError('tailscale_offline', '请先在 Tailscale 中登录并连接这台 Mac。')
    return 'https://'+name+':8443'


def safe_setup_url(output):
    text = output.decode('utf-8', errors='replace') if isinstance(output, bytes) else str(output)
    for candidate in re.findall(r'https://[^\s<>"\']+', text):
        candidate = candidate.rstrip(').,;')
        try:
            parsed = urlsplit(candidate)
            if len(candidate) <= 2048 and parsed.scheme == 'https' and parsed.hostname == 'login.tailscale.com' and parsed.port in (None, 443) and not parsed.username and not parsed.password and not parsed.fragment:
                return candidate
        except ValueError:
            pass
    return None


def port_8443(key):
    return isinstance(key, str) and key.endswith(':8443')


def inspect_serve(config, origin):
    """Returns absent/owned. Every ambiguous node-port mapping fails closed."""
    if not isinstance(config, dict): raise MobileError('serve_config_invalid', '无法验证 Tailscale 共享配置。')
    host = urlsplit(origin).netloc
    def mapping(value, key):
        result = value.get(key) or {}
        if not isinstance(result, dict): raise MobileError('serve_config_invalid', '无法验证 Tailscale 共享配置。')
        return result
    def foreground_conflict(value, depth=0):
        if depth > 4 or not isinstance(value, dict): raise MobileError('serve_config_invalid', '无法验证 Tailscale 共享配置。')
        return ('8443' in mapping(value, 'TCP') or any(port_8443(key) for key in mapping(value, 'Web'))
                or any(port_8443(key) and enabled is not False for key, enabled in mapping(value, 'AllowFunnel').items())
                or any(foreground_conflict(child, depth+1) for child in mapping(value, 'Foreground').values()))
    if any(foreground_conflict(child) for child in mapping(config, 'Foreground').values()):
        raise MobileError('mobile_port_conflict', '8443 已由另一项前台共享占用；现有配置未修改。')
    if any(port_8443(key) and enabled is not False for key, enabled in mapping(config, 'AllowFunnel').items()):
        raise MobileError('funnel_conflict', '8443 已启用公网 Funnel；本次没有改变它或开启手机访问。')
    tcp = mapping(config, 'TCP').get('8443')
    entries = {key: value for key, value in mapping(config, 'Web').items() if port_8443(key)}
    if tcp is None and not entries: return 'absent'
    expected = {'Handlers': {'/': {'Proxy': TARGET}}}
    alternate = {'Handlers': {'/': {'Proxy': TARGET+'/'}}}
    if tcp != {'HTTPS': True} or set(entries) != {host} or entries[host] not in (expected, alternate):
        raise MobileError('mobile_port_conflict', '8443 已有其他共享内容；本次未覆盖该端口。')
    return 'owned'


def other_routes(config, origin):
    clone = json.loads(json.dumps(config))
    for category, key in [('TCP', '8443'), ('Web', urlsplit(origin).netloc), ('AllowFunnel', urlsplit(origin).netloc)]:
        if isinstance(clone.get(category), dict):
            clone[category].pop(key, None)
            if not clone[category]: clone.pop(category)
        elif clone.get(category) is None:
            clone.pop(category, None)
    return clone


def local_response(port, path, host):
    connection = http.client.HTTPConnection('127.0.0.1', port, timeout=2)
    try:
        connection.request('GET', path, headers={'Host': host, 'Connection': 'close'})
        response = connection.getresponse()
        body = response.read(65537)
        if len(body) > 65536: raise ValueError('oversized')
        return response.status, {key.lower(): value for key, value in response.getheaders()}, body
    finally:
        connection.close()


def probe_gateway(origin, port=8768, upstream_port=5173):
    # Optional ports are used only by isolated tests; production always uses the constants.
    try:
        host = urlsplit(origin).netloc
        status, headers, body = local_response(port, '/', host)
        if status != 200 or b'__dapa_pair' not in body or 'text/html' not in headers.get('content-type', ''): return False
        status, _, body = local_response(port, '/api/auth/get-session', host)
        if status != 401 or json.loads(body).get('error') != 'device_pairing_required': return False
        status, headers, body = local_response(port, '/__dapa/native/v1/catalog', host)
        if (status == 401 and headers.get('x-dapa-native-protocol') == '1'
                and json.loads(body).get('error') == 'device_pairing_required'):
            return True
        # Older installed gateways can still be managed with the legacy workbench running.
        status, _, body = local_response(upstream_port, '/.well-known/dapa.json', '127.0.0.1:'+str(upstream_port))
        marker = json.loads(body)
        return status == 200 and marker.get('product') == 'DAPA' and type(marker.get('schemaVersion')) is int and marker['schemaVersion'] == 1 and isinstance(marker.get('capabilities'), list) and 'workbench' in marker['capabilities']
    except (OSError, ValueError, TypeError, AttributeError, http.client.HTTPException):
        return False


def probe_pairing_https(origin, runner=command):
    # macOS curl uses the system trust store. Disable curlrc and proxies, and do not
    # follow redirects. The origin comes from the verified Tailscale Serve route.
    try:
        result = runner([CURL, '-q', '--silent', '--noproxy', '*', '--proto', '=https',
                         '--connect-timeout', '2', '--max-time', '4', '--max-filesize', '65536',
                         '--write-out', '\n%{http_code} %{content_type}', origin+'/'], timeout=5)
    except MobileError:
        return False
    if result.returncode:
        return False
    body, separator, meta = result.stdout.rpartition(b'\n')
    status, _, content_type = meta.partition(b' ')
    mime = content_type.partition(b';')[0].strip().lower()
    return (bool(separator) and len(body) <= 65536 and status == b'200' and mime == b'text/html'
            and b'<form>' in body and b"fetch('/__dapa_pair'" in body)


def private_directory(path):
    if path.is_symlink(): raise MobileError('unsafe_path', '本机手机连接目录不是普通目录，已停止操作。')
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(path, 0o700)


def atomic_file(path, data, mode=0o600, private_parent=True):
    if path.is_symlink(): raise MobileError('unsafe_path', '本机手机连接文件是符号链接，已停止操作。')
    if private_parent: private_directory(path.parent)
    else: path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_name(path.name+'.'+secrets.token_hex(6)+'.tmp')
    fd = os.open(temp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, mode)
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(data); stream.flush(); os.fsync(stream.fileno())
        os.replace(temp, path)
    finally:
        temp.unlink(missing_ok=True)


def iso(milliseconds):
    return dt.datetime.fromtimestamp(milliseconds/1000, dt.timezone.utc).isoformat(timespec='seconds').replace('+00:00', 'Z')


class Controller:
    label = LABEL
    port = 8768
    gateway_environment = {}

    def __init__(self, bundle, state=STATE, launch_dir=None, runner=command, health=probe_gateway):
        self.bundle, self.state = Path(bundle), Path(state)
        self.runtime = self.state/'runtime'
        self.node = self.runtime/'node/bin/node'
        self.script = self.runtime/'mobile-gateway/gateway.mjs'
        self.launch = (Path(launch_dir) if launch_dir else Path.home()/'Library/LaunchAgents')/(self.label+'.plist')
        self.runner, self.health = runner, health

    @contextmanager
    def enable_lock(self):
        import fcntl
        private_directory(self.state)
        path = self.state/'enable.lock'
        if path.is_symlink(): raise MobileError('unsafe_path', '手机启用锁文件无效，已停止操作。')
        with path.open('a+b') as lock:
            os.chmod(path, 0o600)
            try: fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise MobileError('mobile_busy', '另一项手机连接操作正在进行，请稍后重试。') from None
            yield

    def ts(self, *args, timeout=15):
        if not TAILSCALE.is_file(): raise MobileError('tailscale_missing', '请先安装官方 Tailscale Mac 应用并登录。')
        return self.runner([TAILSCALE, *args], timeout=timeout)

    def serve_config(self):
        result = self.ts('serve', 'status', '--json')
        if result.returncode: return decoded(result)
        try:
            value = json.loads(result.stdout)
            if value is None: return {}
        except (ValueError, TypeError): pass
        return decoded(result)

    def devices(self):
        database = self.state/'devices.sqlite3'
        if not database.is_file() or database.is_symlink(): return []
        try:
            connection = sqlite3.connect('file:'+quote(str(database.resolve()))+'?mode=ro', uri=True, timeout=2)
            try:
                editor_supported = connection.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='bot_editor_devices'").fetchone()
                editor_column = 'EXISTS(SELECT 1 FROM bot_editor_devices WHERE bot_editor_devices.id=devices.id)' if editor_supported else 'NULL'
                rows = connection.execute(f'SELECT id,name,created,seen,{editor_column} FROM devices WHERE revoked IS NULL AND expires>? ORDER BY created DESC', (int(time.time()*1000),)).fetchall()
            finally: connection.close()
            return [{'id': row[0], 'name': row[1], 'pairedAt': iso(row[2]), 'lastSeenAt': iso(row[3]),
                     'botEditor': None if row[4] is None else bool(row[4])} for row in rows]
        except (OSError, sqlite3.Error, ValueError, OverflowError):
            raise MobileError('device_state_unavailable', '设备列表暂不可读；现有配对数据未修改。') from None

    def local_config(self):
        path = self.state/'config.json'
        if not path.is_file() or path.is_symlink(): return None
        try:
            if path.stat().st_size > 4096: return None
            value = json.loads(path.read_text())
            return value.get('origin') if isinstance(value, dict) else None
        except (OSError, ValueError): return None

    def launch_value(self):
        return {'Label': self.label, 'ProgramArguments': [str(self.node), str(self.script), 'serve'],
                'WorkingDirectory': str(self.runtime), 'EnvironmentVariables': {'NODE_OPTIONS': '', 'HOME': str(Path.home()), 'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', **self.gateway_environment},
                'RunAtLoad': True, 'KeepAlive': True, 'ThrottleInterval': 10,
                'StandardOutPath': str(self.state/'service.log'), 'StandardErrorPath': str(self.state/'service-error.log')}

    def owned_agent(self):
        if not self.launch.is_file() or self.launch.is_symlink(): return False
        try:
            value = plistlib.loads(self.launch.read_bytes())
            return value.get('Label') == self.label and value.get('ProgramArguments') == self.launch_value()['ProgramArguments']
        except (OSError, ValueError, plistlib.InvalidFileException): return False

    def owned_listener(self):
        if not self.owned_agent() or not (self.state/'installation.json').is_file(): return False
        printed = self.runner(['/bin/launchctl', 'print', 'gui/'+str(os.getuid())+'/'+self.label], timeout=5)
        match = re.search(rb'^\s*pid = ([0-9]+)\s*$', printed.stdout, re.M)
        program = re.search(rb'^\s*program = (.+?)\s*$', printed.stdout, re.M)
        if printed.returncode or not match or not program or program[1].decode('utf-8', errors='replace').strip('"') != str(self.node): return False
        listed = self.runner(['/usr/sbin/lsof', '-nP', '-a', '-iTCP:'+str(self.port), '-sTCP:LISTEN', '-Fpn'], timeout=5)
        if listed.returncode: return False
        lines = listed.stdout.decode('utf-8', errors='replace').splitlines()
        return {line[1:] for line in lines if line.startswith('p')} == {match[1].decode()} and {line[1:] for line in lines if line.startswith('n')} == {f'127.0.0.1:{self.port}'}

    def reject_foreign_agent(self):
        if self.launch.exists() and not self.owned_agent():
            raise MobileError('agent_conflict', '已有其他手机网关启动配置；本次未覆盖。')
        loaded = self.runner(['/bin/launchctl', 'print', 'gui/'+str(os.getuid())+'/'+self.label], timeout=5)
        if loaded.returncode == 0:
            program = re.search(rb'^\s*program = (.+?)\s*$', loaded.stdout, re.M)
            if not self.owned_agent() or not program or program[1].decode('utf-8', errors='replace').strip('"') != str(self.node):
                raise MobileError('agent_conflict', '同名后台任务由其他程序占用；本次没有停止它。')

    def status(self):
        result = {'ok': True, 'configured': False, 'enabled': False, 'devices': self.devices()}
        try:
            origin = origin_from_status(decoded(self.ts('status', '--json')))
            result['origin'] = origin
            route = inspect_serve(self.serve_config(), origin)
            result['configured'] = route == 'owned' and self.local_config() == origin and self.owned_listener() and self.health(origin)
            if result['configured']:
                result['enabled'] = probe_pairing_https(origin, self.runner)
                if not result['enabled']:
                    result['message'] = HTTPS_PENDING
            else:
                result['message'] = '手机访问尚未就绪，请在 Mac 上启用。'
        except MobileError as error:
            result.update({'reason': error.code, 'message': str(error)})
        return result

    def gateway(self, *args):
        if not self.node.is_file() or not self.script.is_file(): raise MobileError('gateway_missing', '请先启用手机访问，准备本机网关。')
        result = self.runner([self.node, self.script, *args], timeout=15)
        if result.returncode and len(result.stderr or b'') < 4096:
            try: reason = json.loads(result.stderr).get('error')
            except (ValueError, AttributeError, TypeError): reason = None
            if reason == 'active_devices_prevent_origin_change':
                raise MobileError('paired_origin_changed', 'Tailscale 地址已改变；请先撤销旧设备配对，再启用新的地址。')
        value = decoded(result)
        if value.get('error'):
            raise MobileError('gateway_'+str(value['error']) if value['error'] in ['pairing_rate_limited', 'device_limit_reached'] else 'gateway_failed', '配对操作暂未完成，请稍后重试；现有设备已保留。')
        return value

    def install_runtime(self):
        try:
            manifest = json.loads((self.bundle/'manifest.json').read_text())
            if manifest.get('schemaVersion') != 1: raise ValueError()
            for name in FILES:
                path = self.bundle/name
                if not path.resolve().is_relative_to(self.bundle.resolve()) or not path.is_file(): raise ValueError()
                expected = manifest['files'][name]
                if not re.fullmatch(r'[a-f0-9]{64}', expected) or hashlib.sha256(path.read_bytes()).hexdigest() != expected: raise ValueError()
        except (OSError, KeyError, TypeError, ValueError):
            raise MobileError('invalid_package', '手机网关或 Node 资源校验失败，请重新下载完整发行包。') from None
        private_directory(self.state)
        for parent in [self.runtime, self.runtime/'node', self.runtime/'node/bin', self.runtime/'mobile-gateway']:
            if parent.is_symlink(): raise MobileError('unsafe_path', '手机运行时目录存在链接，已停止安装。')
        for name in FILES:
            atomic_file(self.runtime/name, (self.bundle/name).read_bytes(), 0o700 if name == 'node/bin/node' else 0o600)
        atomic_file(self.state/'installation.json', json.dumps({'schemaVersion': 1, 'files': {name: manifest['files'][name] for name in FILES}}).encode())

    def start_agent(self):
        if self.launch.parent.is_symlink(): raise MobileError('unsafe_path', '启动项目录存在链接，已停止操作。')
        self.reject_foreign_agent()
        for name in ['service.log', 'service-error.log']:
            path = self.state/name
            if path.is_symlink(): raise MobileError('unsafe_path', '网关日志路径无效，已停止操作。')
            path.touch(exist_ok=True); os.chmod(path, 0o600)
        atomic_file(self.launch, plistlib.dumps(self.launch_value()), private_parent=False)
        domain = 'gui/'+str(os.getuid())
        self.runner(['/bin/launchctl', 'bootout', domain+'/'+self.label], timeout=10)
        if self.runner(['/bin/launchctl', 'bootstrap', domain, self.launch], timeout=15).returncode:
            raise MobileError('gateway_start_failed', '手机网关尚未启动，请确认已登录 Mac 桌面。')

    def enable(self):
        existing = self.status()
        if existing.get('configured') or existing['enabled']: return existing
        origin = origin_from_status(decoded(self.ts('status', '--json')))
        before = self.serve_config(); inspect_serve(before, origin)
        self.reject_foreign_agent()
        with socket.socket() as probe:
            probe.settimeout(1)
            in_use = probe.connect_ex(('127.0.0.1', 8768)) == 0
        if in_use and not self.owned_listener(): raise MobileError('port_in_use', '8768 端口由其他服务使用；本次未停止或覆盖它。')
        self.install_runtime()
        self.gateway('init', '--origin', origin)
        self.start_agent()
        for _ in range(30):
            if self.owned_listener() and self.health(origin): break
            time.sleep(0.5)
        else: raise MobileError('gateway_unverified', '本机网关尚未通过未配对访问与工作台健康检查，没有开启 Tailscale 共享。')
        current = self.serve_config()
        if current != before: raise MobileError('serve_changed', 'Tailscale 共享配置刚发生变化，请检查后重试；本次未覆盖。')
        private_directory(self.state/'serve-backups')
        atomic_file(self.state/'serve-backups'/(str(time.time_ns())+'-'+secrets.token_hex(4)+'.json'), json.dumps(before, ensure_ascii=False, indent=2).encode())
        outcome = self.ts('serve', '--bg', '--https=8443', '--set-path=/', '--yes', TARGET, timeout=20)
        setup = safe_setup_url((outcome.stdout or b'')+b'\n'+(outcome.stderr or b''))
        after = self.serve_config()
        if other_routes(after, origin) != other_routes(before, origin):
            raise MobileError('serve_verification_failed', '共享配置未通过保留原端口的检查；没有宣告手机访问已开启，请查看本机配置。')
        route = inspect_serve(after, origin)
        result = self.status()
        if route != 'owned' or not result['enabled']:
            if setup: return {**result, 'enabled': False, 'setupURL': setup, 'message': '请在 Tailscale 官方页面允许 HTTPS，然后返回重试。'}
            if route != 'owned' or not result.get('configured'):
                raise MobileError('serve_unverified', '手机入口尚未通过实际服务检查，请稍后重试。')
        return result


DEVICE_ACTIONS = {
    'mobile-revoke': 'revoke',
    'mobile-allow-bot-editor': 'allow-bot-editor',
    'mobile-deny-bot-editor': 'deny-bot-editor',
}


def _run(action, bundle, device_id=None):
    if action not in ['mobile-status', 'mobile-enable', 'mobile-pair', 'mobile-devices', *DEVICE_ACTIONS]:
        raise MobileError('invalid_action', '不支持这项手机连接操作。')
    controller = Controller(bundle)
    if action == 'mobile-enable':
        with controller.enable_lock(): return controller.enable()
    if action in DEVICE_ACTIONS:
        if not (action == 'mobile-revoke' and device_id == 'all') and not re.fullmatch(r'[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}', device_id or ''):
            raise MobileError('invalid_device_id', '请选择一个有效的已配对设备。')
        controller.gateway(DEVICE_ACTIONS[action], '--id', device_id)
        return controller.status()
    result = controller.status()
    if action == 'mobile-pair':
        if not result['enabled']:
            if result.get('configured'):
                raise MobileError('mobile_https_unverified', HTTPS_PENDING)
            raise MobileError('mobile_not_enabled', '请先启用并验证手机访问，再生成配对码。')
        paired = controller.gateway('pair')
        if not re.fullmatch(r'[0-9]{6}', paired.get('code', '')) or not isinstance(paired.get('expiresAt'), (int, float)):
            raise MobileError('pairing_unavailable', '配对码暂不可用，请重试。')
        return {**result, 'code': paired['code'], 'expiresAt': iso(paired['expiresAt'])}
    return result


def run(action, bundle, device_id=None):
    try:
        return _run(action, bundle, device_id)
    except MobileError:
        raise
    except Exception:
        raise MobileError('mobile_failed', '手机连接操作尚未完成，现有数据已保留。请检查本机服务后重试。') from None


def management_cli(argv=None):
    """Manage an installed gateway from the Mac pairing window."""
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument('action', choices=('mobile-status', 'mobile-devices', 'mobile-pair', *DEVICE_ACTIONS))
    parser.add_argument('--id', dest='device_id')
    args = parser.parse_args(argv)
    if (args.action in DEVICE_ACTIONS) != (args.device_id is not None):
        parser.error('--id is required only for device actions')
    os.umask(0o077)
    try:
        event = run(args.action, Path(__file__).resolve().parent, args.device_id)
    except MobileError as error:
        print(json.dumps({'ok': False, 'code': error.code, 'message': str(error)}, ensure_ascii=False), flush=True)
        return 1
    print(json.dumps(event, ensure_ascii=False), flush=True)
    return 0


if __name__ == '__main__':
    raise SystemExit(management_cli())
