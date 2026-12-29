#!/usr/bin/env python3
"""Audit Bighelp's Hermes boundary without importing a plugin or starting a host."""

import argparse
import ast
import collections
import re
import subprocess
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP_REF = '748fa58f6a27aeb8f2a242d3cc6101c3c3956386'
OUTPUT = ROOT / 'docs/openclaw'
PLUGIN = '/api/plugins/loopdy'
NATIVE = PLUGIN + '/native/'
DIRECT = 'Bighelp/DirectHermes/DirectHermes'
FEATURE = r'"((?:native-[a-z0-9-]+|serving-profile)-v\d+)"'
CASE = re.compile(r'^        case (\.[\w.,\s]+):(.+?)(?=^        (?:case |default:))', re.M | re.S)


def cite(file, text, offset):
    return f"{file}:{text.count(chr(10), 0, offset) + 1}"


def find(file, text, needle):
    return cite(file, text, text.index(needle))


def read_app(ref):
    # Audit a fixed baseline even when the adapter changes Swift files in this PR.
    # Keep line numbers. A URL or a method named only in a comment isn't a call.
    files = {}
    with subprocess.Popen(['git', 'archive', ref, '--', 'Bighelp/**/*.swift'],
                          cwd=ROOT, stdout=subprocess.PIPE) as process:
        with tarfile.open(fileobj=process.stdout, mode='r|') as archive:
            for file in archive:
                if file.isfile() and 'Fixtures' not in Path(file.name).parts:
                    text = archive.extractfile(file).read().decode('utf-8')
                    files[file.name] = re.sub(r'(?m)^[ \t]*//.*$', '', text)
        process.stdout.read()
        if process.wait():
            raise SystemExit(f'Cannot read Bighelp at {ref}. Fetch this commit first.')
    return files


class Table:
    def __init__(self):
        self.rows = collections.defaultdict(lambda: [set(), set(), set(), set()])

    def add(self, kind, name, op='', feature='', app='', plugin=''):
        fields = self.rows[kind, name]
        for index, value in enumerate((op, feature, app, plugin)):
            if value:
                fields[index].add(value)

    def text(self):
        lines = ['kind\tname\toperation\tfeature\tapp\tplugin']
        for (kind, name), row in sorted(self.rows.items(), key=lambda item: item[0][::-1]):
            lines.append('\t'.join([kind, name, *[','.join(sorted(values)) or '-' for values in row]]))
        return '\n'.join(lines) + '\n'


def operation_map(src, routes, caps):
    file = 'Bighelp/Workspace/WorkspaceOperation.swift'
    ops = {}
    for m in re.finditer(r'^    case (\w+) = "([^"]+)"', src[file], re.M):
        ops[m[1]] = m[2]
        caps.add('WORKSPACE_OPERATION', m[2], m[1], app=cite(file, src[file], m.start()))

    file = DIRECT + 'WorkspaceClient.swift'
    for m in CASE.finditer(src[file].split('private static func rpc(')[0]):
        body = m[2]
        for key in re.findall(r'\.(\w+)', m[1]):
            op = ops[key]
            source = cite(file, src[file], m.start())
            if 'rpc(operation' in body:
                routes.add('RPC', op, op, app=source)
            elif '.rpc("' in body:
                routes.add('RPC', re.search(r'\.rpc\("([^"]+)"', body)[1], op, app=source)
            elif key in ('managedFilesList', 'managedFilesRead'):
                routes.add('POST', PLUGIN + '/workspace-files/' + op.split('.')[-1], op, app=source)
            elif key in ('scheduledTaskPause', 'scheduledTaskResume', 'scheduledTaskRun', 'scheduledTaskDelete'):
                action = {'scheduledTaskRun': 'trigger', 'scheduledTaskDelete': ''}.get(key, op.split('.')[-1])
                routes.add('POST' if action else 'DELETE', '/api/cron/jobs/{id}' + ('/' + action if action else ''),
                           op, app=source)
            else:
                for verb, path, _ in http_calls(body):
                    if key == 'profilesSoulGet' and verb != 'GET' or key == 'profilesSoulSet' and verb != 'PUT':
                        continue
                    routes.add(verb, path, op, app=source)

    # Resolve Swift constants in their enclosing type. This also handles multiple
    # constants called "feature" in unrelated owners, even in the same file.
    constants = {}
    for text in src.values():
        for m in re.finditer(r'static let (\w+) = ' + FEATURE, text):
            owners = re.findall(r'(?m)^(?:\S+ )*(?:class|enum|struct|extension|actor) (\w+)', text[:m.start()])
            constants[owners[-1] + '.' + m[1]] = m[2]
    file = DIRECT + 'NativeContext.swift'
    text = src[file]
    for m in CASE.finditer(text):
        path, gate = re.search(r'Route\(path: (.*?),\s+feature: (.*?),', m[2], re.S).groups()
        if gate.startswith('"'):
            gate = gate.strip('"')
        else:
            gate = constants[gate if '.' in gate else 'DirectHermesNativePluginClient.' + gate]
        for key in re.findall(r'\.(\w+)', m[1]):
            op = ops[key]
            if path.startswith('"voice/" +'):
                suffix = 'voice/' + op.rsplit('.', 1)[-1]
            elif path.startswith('operation.rawValue') or path == 'path':
                suffix = op.replace('.', '/')
            else:
                assert re.fullmatch(r'"[\w/-]+"', path), path
                suffix = path.strip('"')
            routes.add('PUT' if 'method: .put' in m[2] else 'POST', NATIVE + suffix, op, gate,
                       cite(file, text, m.start()))


def http_calls(text):
    for m in re.finditer(r'(get\(|path: |route: )"(/(?:api/[^"]+|auth/[^"]+)?)"'
                         r'(?:,\s+method: (?:\.(\w+)|"(\w+)"))?', text):
        if m[2].endswith('/') and m[2] != '/' or m[2].startswith(('/api/plugins/kanban/', '/api/plugins/hermes-achievements/')):
            continue
        if m[1] == 'path: ' and not m[3] and not m[4]:
            raise ValueError(f'unresolved HTTP verb for {m[2]}')
        name = re.sub(r'\\\((?:[^()]|\([^()]*\))*\)', '{id}', m[2])
        if name == PLUGIN + '/workspace-files/{id}':
            continue  # expanded per operation
        verb = (m[3] or m[4] or 'GET').upper()
        if name == '/api/gateway/{id}':
            for action in ('start', 'stop', 'restart'):
                yield verb, '/api/gateway/' + action, m.start()
        else:
            yield verb, name, m.start()


def app_http(src, routes, caps):
    for file, text in src.items():
        if file != DIRECT + 'WorkspaceClient.swift':
            for verb, name, offset in http_calls(text):
                routes.add(verb, name, app=cite(file, text, offset))
        else:
            for verb, name, offset in http_calls(text[:text.index('static func route(')]):
                routes.add(verb, name, app=cite(file, text, offset))
        for m in re.finditer(r'"(\w+) (/api/plugins/(?:kanban|hermes-achievements)/[^"]+)"', text):
            routes.add(m[1], m[2], app=cite(file, text, m.start()))
        for m in re.finditer(r'case (\w+) = "(/api/git/[^"]+)"', text):
            verb = re.search(r'await (get|post)\(\s*\.' + m[1] + r',', text)[1]
            routes.add(verb.upper(), m[2], app=cite(file, text, m.start()))
        for m in re.finditer(r'(?:url\(for: |streamPath = )"(/api/(?:ws|audio/speak-stream|display/ws|plugins/loopdy/native/computer-screen/ws))"', text):
            routes.add('WS', m[1], feature='native-computer-screen-v1' if 'computer-screen' in m[1] else '',
                       app=cite(file, text, m.start()))
        if file.endswith('/HermesHostOperationModels.swift'):
            for m in re.finditer(r'literal\("([^"]+)"\)', text):
                caps.add('ACTION', m[1], app=cite(file, text, m.start()))
        if file.endswith('Diagnostics.swift') and 'enum HermesDiagnosticAction:' in text:
            for m in re.finditer(r'case (\w+)(?: = "([^"]+)")?', text.split('var id:')[0]):
                routes.add('POST', '/api/ops/' + (m[2] or m[1]), app=cite(file, text, m.start()))

    def add(suffix, verb, path, needle, op='', feature=''):
        file, = (f for f in src if f.endswith('/' + suffix + '.swift'))
        routes.add(verb, path, op, feature, find(file, src[file], needle))

    add('DirectHermesHostImportTransport', 'POST', '/api/ops/import-upload', '/api/ops/import-upload')
    add('DirectHermesNativeContext', 'GET', NATIVE + 'context', NATIVE + 'context', 'native.context', 'native-context-v1')
    add('DirectHermesNativeContext', 'POST', NATIVE + 'host/restart', NATIVE + 'host/restart', feature='native-host-restart-v1')
    add('BighelpQuietHours', 'POST', NATIVE + 'notifications/quiet-hours', '/notifications/quiet-hours',
        feature='native-notification-quiet-hours-v1')
    add('DirectHermesBigFileChunks', 'POST', NATIVE + 'uploads/chunk', 'uploads/chunk', feature='native-uploads-v1')
    for action in ('connect', 'poll', 'result', 'close'):
        add('NativeDeviceToolSession', 'POST', NATIVE + 'device-tools/' + action, f'"{action}"', feature='native-device-tools-v1')
    for action in ('list', 'read', 'recent', 'scope'):
        add('DirectHermesArtifactClient', 'POST', NATIVE + 'workspace-files/' + action, f'"{action}"',
            '' if action == 'scope' else 'files.' + action,
            'native-workspace-recent-v1' if action == 'recent' else 'native-workspace-files-v1')
    # The host notifications client appends a validated suffix to the plugin root.
    for file, text in src.items():
        if not file.startswith('Bighelp/Notifications/'):
            continue
        for m in re.finditer(r'client.request\("(/(?:capabilities|enroll|enrollments/[^"]*))"(?: \+ grant.grantId)?,\s+method: "(\w+)"', text):
            path = re.sub(r'\\\([^)]+\)', '{id}', m[1])
            if path.endswith('/'):
                path += '{id}'
            routes.add(m[2], PLUGIN + '/notifications' + path, app=cite(file, text, m.start()))
    add('BighelpManagedLiveActivityRegistrar', 'PUT', PLUGIN + '/notifications/enrollments/{id}/live-activities/{id}/card-key',
        '/card-key')


def app_rpc(src, routes, caps):
    # Split incoming methods, event types and controls from the outbound RPC
    # methods. The Swift decoder also accepts unknown subagent.* extensions.
    events = set('''gateway.ready request.cancel session.info session.usage session.title session.control.update
        session.reclaimed message.start message.delta message.complete message.interim message.reaction
        reasoning.available reasoning.delta thinking.delta tool.start tool.progress tool.complete tool.generating
        tool.output_risk review.summary status.update background.complete btw.complete todo.updated
        subagent.start subagent.spawn_requested subagent.text subagent.thinking subagent.tool subagent.complete
        approval.request clarify.request clarify.expire secret.request secret.expire sudo.request sudo.expire
        mcp.setup.request mcp.setup.expire connection.request connection.update'''.split())
    prompt_file = DIRECT + 'WorkspaceStore.swift'
    prompts = 'approval clarify secret sudo mcp.setup vault.code vault.save_login vault.unlock_prompt'.split()
    for name in prompts:
        routes.add('PROMPT', name, app=find(prompt_file, src[prompt_file], f'"{name}"'))
    for name in ('notice', 'reaction', 'error'):
        file = DIRECT + ('ConversationClient+Events.swift' if name == 'error' else 'Projection.swift')
        routes.add('EVENT', name, app=find(file, src[file], f'"{name}"'))

    for file, text in src.items():
        if '/BotMode/' in file and 'Demo' not in file:
            for m in re.finditer(r'"((?:room|authority|member|turn|message|tool)\.[a-z_]+)"', text):
                routes.add('ROOM', m[1], app=cite(file, text, m.start()))
        if '/DirectHermes/' not in file and not file.endswith(('/ConnectorCardStore.swift', '/SubagentCanvasModel.swift')):
            continue
        for m in re.finditer(r'"([a-z][a-z0-9_-]*(?:\.[a-zA-Z0-9_-]+)+)"', text):
            name = m[1]
            here = cite(file, text, m.start())
            if name in events:
                routes.add('EVENT', name, app=here)
            elif name.startswith(('goal.', 'subgoal.', 'loop.', 'heartbeat.')):
                caps.add('SESSION_CONTROL', name, 'session.control', app=here)
            elif name in prompts or name in ('config.yaml', 'hermes.session', 'terminal.cwd', 'stt.provider',
                                              'skill.zip', 'display.message_reactions', 'session.title', 'session.usage'):
                continue
            elif not name.startswith(('app.', 'arrow.', 'beta.', 'checkmark.', 'cloudflareaccess.', 'direct-hermes.',
                                      'github.', 'home.', 'lock.', 'questionmark.', 't.', 'telegram.', 'ts.', 'connector.')):
                routes.add('RPC', name, app=here)
    file = DIRECT + 'SessionActions.swift'
    routes.add('RPC', 'session.usage', app=find(file, src[file], '"session.usage"'))


def assignment(text, key):
    for node in ast.walk(ast.parse(text)):
        if isinstance(node, (ast.Assign, ast.AnnAssign)):
            targets = node.targets if isinstance(node, ast.Assign) else [node.target]
            if any(isinstance(t, ast.Name) and t.id == key for t in targets):
                return node.value
    raise ValueError(f'no assignment to {key}')


def plugin_http(src, routes):
    # Some FastAPI decorators route a whole family through one operation
    # parameter. Read their validated request-model keys, never an arbitrary path.
    families = {
        'voice': ('native_voice', 'models'),
        'device-tools': ('native_device_tools', 'models'),
        'provider-sign-in': ('native_api', '_SIGN_IN_BODIES'),
        'image-actions': ('native_api', '_IMAGE_ACTIONS'),
        'image-drafts': ('native_api', '_IMAGE_DRAFTS'),
        'html-apps': ('native_api', '_HTML_APPS'),
        'spaces': ('native_api', '_SPACES'),
        'browser-previews': ('native_api', '_BROWSER_PREVIEWS'),
    }
    explicit = {
        'attachments': ('native_attachments', 'resolve fetch recent board'),
        'uploads': ('native_uploads', 'chunk start status finish discard'),
        'workspace-files': ('workspace_artifacts', 'scope list read recent'),
        'my-templates': ('native_api', 'list save delete'),
        'app-state': ('native_api', 'read write'),
    }
    for file, text in src.items():
        if 'router = APIRouter(' not in text:
            continue
        prefix = PLUGIN
        if file.endswith('/room_activity_api.py'):
            prefix += '/native'
        p = re.search(r'router = APIRouter\(prefix="([^"]+)"', text)
        if p:
            prefix += p[1]
        if file.endswith('/workflow_api.py'):
            for key in assignment(text, '_ROUTES').keys:
                routes.add('POST', prefix + '/' + key.value, plugin=f'{file}:{key.lineno}')
        for m in re.finditer(r'@router\.(\w+)\("([^"]+)"', text):
            verb = 'WS' if m[1] == 'websocket' else m[1].upper()
            if '{operation}' not in m[2]:
                path = prefix + re.sub(r'\{\w+\}', '{id}', m[2])
                routes.add(verb, path, plugin=cite(file, text, m.start()))
                continue
            family = m[2].split('/')[1]
            if family in explicit:
                module, actions = explicit[family]
                operations = actions.split()
                for action in operations:
                    if f'"{action}"' not in src[f'loopdy_plugin/{module}.py']:
                        raise ValueError(f'check {family}/{action}')
            else:
                module, field = families[family]
                operations = [key.value for key in assignment(src[f'loopdy_plugin/{module}.py'], field).keys]
            for action in operations:
                routes.add(verb, prefix + '/' + family + '/' + action, plugin=cite(file, text, m.start()))


def capabilities(app, plugin, root, caps):
    file = 'Bighelp/Workspace/WorkspaceCapabilities.swift'
    for m in re.finditer(r'^    case ([\w, ]+)', app[file].split('\n}')[0], re.M):
        for name in m[1].split(', '):
            caps.add('CAPABILITY', name, app=cite(file, app[file], m.start()))
    for side, sources in (('app', app), ('plugin', plugin)):
        for file, text in sources.items():
            for m in re.finditer(FEATURE, text):
                if m[1] not in {'native-session-v1', 'native-sessions-v2', 'native-wiki-principal-v1'}:
                    caps.add('FEATURE', m[1], **{side: cite(file, text, m.start())})

    manifest = (root / 'plugin.yaml').read_text()
    for m in re.finditer(r'^  - ((?:bighelp|iphone)_\w+)$', manifest, re.M):
        caps.add('TOOL', m[1], plugin=cite('plugin.yaml', manifest, m.start()))
    for skill in (root / 'skills').glob('*/SKILL.md'):
        caps.add('SKILL', 'loopdy:' + skill.parent.name, plugin=str(skill.relative_to(root)))

    file = 'loopdy_plugin/registration.py'
    for key in ('HOOKS', 'NOTIFICATION_HOOKS'):
        for item in assignment(plugin[file], key).elts:
            if isinstance(item, ast.Constant):
                caps.add('HOOK', item.value, plugin=f'{file}:{item.lineno}')
    for module, names in [('registration', 'post_api_request'), ('host_telemetry', 'pre_api_request on_stream_start'),
                          ('room_activity', 'on_room_member_activity on_stream_delta')]:
        file = f'loopdy_plugin/{module}.py'
        for name in names.split():
            caps.add('HOOK', name, plugin=find(file, plugin[file], f'"{name}"'))
    for module, kind, name, needle in [
        ('native_device_tools', 'MIDDLEWARE', 'TOOL_EXECUTION_MIDDLEWARE', 'register(TOOL_EXECUTION_MIDDLEWARE'),
        ('registration', 'MIDDLEWARE', 'tool_request', 'register_middleware("tool_request"'),
        ('registration', 'LIFECYCLE', 'platform.loopdy', 'ctx.register_platform('),
        ('registration', 'LIFECYCLE', 'approval_transport.loopdy', 'ctx.register_approval_transport('),
        ('registration', 'LIFECYCLE', 'on_unload', 'ctx.on_unload('),
        ('agent_guide', 'LIFECYCLE', 'system_prompt_section.bighelp', 'register_section(SECTION_ID'),
        ('naming', 'LIFECYCLE', 'toolset.loopdy', 'register(LEGACY_TOOLSET'),
    ]:
        file = f'loopdy_plugin/{module}.py'
        caps.add(kind, name, plugin=find(file, plugin[file], needle))

    for module in ('registration', 'catalog_submissions'):
        file = f'loopdy_plugin/{module}.py'
        for m in re.finditer(r'(\w+)\.add_parser\(\s*"([\w-]+)"', plugin[file]):
            group = {'actions': '', 'catalog_actions': 'catalog ', 'space_actions': 'space ', 'file_actions': 'files '}[m[1]]
            caps.add('CLI', 'hermes bighelp ' + group + m[2], plugin=cite(file, plugin[file], m.start()))

    for module, field, kind in [
        ('device_tool_arguments', 'OPERATIONS', 'DEVICE'), ('device_tool_contract', 'DEVICE_TOOL_OPERATIONS', 'DEVICE'),
        ('managed_notifications', '_EVENT_TYPES', 'NOTIFICATION'), ('events', 'EVENT_TYPES', 'LEGACY_EVENT'),
    ]:
        file = f'loopdy_plugin/{module}.py'
        value = assignment(plugin[file], field)
        if isinstance(value, ast.Call):
            value = value.args[0]
        for item in value.keys if isinstance(value, ast.Dict) else value.elts:
            if isinstance(item, ast.Constant):
                op = 'iphone_' + item.value.split('.')[0] if kind == 'DEVICE' else ''
                caps.add(kind, item.value, op, plugin=f'{file}:{item.lineno}')

    for file, text in app.items():
        if '/Permissions/' in file or '/Notifications/' in file:
            for m in re.finditer(r'"([a-z]+\.\w+)"', text):
                for kind in ('DEVICE', 'NOTIFICATION'):
                    if (kind, m[1]) in caps.rows:
                        caps.add(kind, m[1], app=cite(file, text, m.start()))
    file = 'dashboard/plugin_api.py'
    for m in re.finditer(r'^            "(\w+)": True,', plugin[file], re.M):
        if m[1] != 'host_only':
            caps.add('LEGACY_CAPABILITY', m[1], plugin=cite(file, plugin[file], m.start()))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app-ref', default=APP_REF, help='Bighelp revision (default is the audited baseline)')
    parser.add_argument('--plugin', type=Path, default=ROOT.parent / 'bighelp-plugin')
    parser.add_argument('--check', action='store_true', help='Compare to committed TSVs instead of writing')
    args = parser.parse_args()
    plugin = {str(file.relative_to(args.plugin)): file.read_text() for file in
              [args.plugin / 'dashboard/plugin_api.py', *sorted((args.plugin / 'loopdy_plugin').glob('*.py'))]}
    app = read_app(args.app_ref)
    routes, caps = Table(), Table()
    operation_map(app, routes, caps)
    app_http(app, routes, caps)
    app_rpc(app, routes, caps)
    plugin_http(plugin, routes)
    capabilities(app, plugin, args.plugin, caps)
    for (kind, path), (_, gates, client, server) in routes.rows.items():
        if path.startswith(NATIVE) and client and not path.startswith(NATIVE + 'wiki/'):
            if not server or not gates:
                raise ValueError(f'review missing companion route or feature for {kind} {path}')
            for gate in gates:
                if not caps.rows['FEATURE', gate][3]:
                    raise ValueError(f'companion missing {gate}')
    for filename, table in [('endpoints.tsv', routes), ('capabilities.tsv', caps)]:
        path = OUTPUT / filename
        if args.check:
            if table.text() != path.read_text():
                raise SystemExit(f'{path} changed. Regenerate and review the diff.')
        else:
            path.write_text(table.text())
        print(filename, dict(sorted(collections.Counter(k for k, _ in table.rows).items())))


if __name__ == '__main__':
    main()
