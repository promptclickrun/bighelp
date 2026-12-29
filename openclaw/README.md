# Bighelp extras for OpenClaw

Connect Bighelp directly to OpenClaw for ordinary Gateway features. Install this optional plugin on a **personal, token-authenticated Gateway** for [shared group chats](ROOMS.md), Wikis, opt-in Git edits, boards, cards, iPhone tools and managed notifications. It adds no port, proxy, sign-in flow or separate chat server.

## Install

The tested environment is OpenClaw 2026.12.21, Node 24 or newer and Python 3.12 on Linux. The worker requires POSIX file permissions. Keep all three directories below outside any agent workspace. As the user who runs the Gateway, start in this repository's `openclaw` directory and use a new private directory for the worker.

```sh
umask 077
extras="$HOME/.local/share/bighelp-openclaw"
mkdir -p "$extras"
git clone https://github.com/promptclickrun/bighelp-plugin.git "$extras/companion"
git -C "$extras/companion" checkout --detach 048ec5661cf6b0271176063d5303cad61b909b24
python3.12 -m venv "$extras/venv"
"$extras/venv/bin/python" -m pip install -r companion/requirements.txt
"$extras/venv/bin/python" -I companion/bridge.py "$extras/companion" --describe
```

The last command prints tool schemas without opening a database. This uses the [Bighelp plugin source at 3.58.1](https://github.com/promptclickrun/bighelp-plugin/tree/048ec5661cf6b0271176063d5303cad61b909b24) as a library. No Hermes installation is needed. Keep this exact revision until the adapter and its tests are updated together.

Merge these settings into `openclaw.json`. Use absolute paths, keep your existing plugin and tool entries, and preserve your Gateway token and device pairing settings. The example assumes `gateway.auth.mode` is already `"token"`.

```json
{
  "plugins": {
    "allow": ["bighelp"],
    "load": { "paths": ["/absolute/path/to/bighelp/openclaw"] },
    "entries": {
      "bighelp": {
        "enabled": true,
        "hooks": { "allowConversationAccess": true },
        "config": {
          "python": "/absolute/path/to/bighelp-openclaw/venv/bin/python",
          "companionPath": "/absolute/path/to/bighelp-openclaw/companion",
          "gitRoots": [],
          "allowWorkspaceWrites": false,
          "liveVoice": false
        }
      }
    }
  },
  "tools": { "alsoAllow": ["bighelp"] }
}
```

Restart the Gateway and reconnect Bighelp. The Gateway supplies the plugin SDK. The allowlist entry for tools enables the optional tools for eligible Bighelp chats. OpenClaw tool policy still applies. With Tool Search on, the model can find `bighelp_board` with `tool_search` and call its returned ID with `dispatch_action`.

## Check the connection

1. Confirm `GET /api/plugins/loopdy/native/context` returns 401 with no credentials and 200 with the Gateway bearer token. Use the same protected Gateway address as the app. The response contains an ETag, a runtime ID and the available features.
2. In a new Bighelp chat, ask the agent to save an idea with `bighelp_board`. Open Ideas and check the item and the activity for that turn. Ask for a card and confirm the agent returns the tool's `display_markdown` once.
3. Enable only the desired phone permissions in Bighelp. With that chat open, try a read operation. The app must accept the request for that phone and chat.
4. A 503 on the plugin route can indicate a missing worker or a mismatched dependency. Check the paths, the schema command above, permissions on the state directory and the Gateway service status. Restart the Gateway after installing or changing the companion.

## What runs where

OpenClaw owns the session, model, stream, tools policy and authorization. Its default agent maps to `default`. Other agents keep their IDs. Non-primary IDs `default` and `all` cannot be represented by the companion's native profile format. Bighelp tools are offered in active, unsandboxed chats keyed `agent:<agentId>:bighelp:<uuid>` or `agent:<agentId>:bighelp:bot-chat`, including the numbered replacement keys after a Bot Chat is retired. A native dashboard fork also qualifies when the plugin can verify its chain of private Bighelp parents. Before executing a tool, handling a session request or recording activity, the plugin checks that the current session still belongs to the Gateway owner. Group chats, other participants, archived chats, incognito sessions and background turns are excluded. The Gateway supplies the session ID and profile. A model argument cannot change them.

The [room coordinator](ROOMS.md) registers the authenticated `bighelp.groups` method on the Gateway. OpenClaw still runs each agent. The coordinator supplies shared history, member routing, review and retry semantics. For [rooms spanning computers](ROOMS.md#groups-across-computers), Bighelp coordinates native sessions on the originating device.

### Extensions to native operations

- `bighelp.preferences` stores per-agent display text, placement, avatars, inactive personality definitions, project groupings and speech defaults under the Gateway state directory. Revision checks protect simultaneous edits. Stock connections keep these settings locally. Existing local values can be saved to the Gateway with the next edit.
- `bighelp.clone` asks OpenClaw to create a new agent, then performs only the additional copies selected in the review. The host uses the OpenClaw provider store under lock. Provider secrets never travel to Bighelp. Workspace skills cannot contain symlinks. History copies the visible user and assistant messages from eligible private direct chats. No pending actions or tool executions are replayed.
- `bighelp.checkpoint` creates a private conversation through a selected message when native turn boundaries are insufficient. This and history copying require `hooks.allowConversationAccess`. Checkpoint copying requires read and write access. Cloning an agent requires an administrator. If a clone is interrupted, inspect the agent roster before trying again.
- `bighelp.logs` pages retained log files. `bighelp.subscriptions` manages signed delivery of selected events. Use the native Gateway configuration and log tail for ordinary administration. These extensions are for a personal Gateway owner.

To use a Wiki, create a folder named `wiki` inside the selected agent’s workspace. Connect its absolute path or an existing subfolder from Bighelp. Reading, searching and disconnecting work with writes off. Set `allowWorkspaceWrites` to true for Markdown creation and editing. This switch also enables workspace uploads. A replaced folder needs a new grant. Disconnecting removes the grant and pending saves without deleting the folder.

### Signed subscriptions

Use Gateway settings to create a subscription and choose the event names, agent and destination. Send a JSON object of at most 64 KiB to the displayed `POST /bighelp/events/<id>` URL. Include `Content-Type: application/json` and `X-Hub-Signature-256: sha256=<hex>` using HMAC-SHA256 of the original request bytes with the subscription key. Keep the key on the sending service. Pausing the subscription blocks new events. The receiver deduplicates identical signed bodies for 24 hours.

Delivery can use the log, an existing supported conversation, a configured Telegram, Discord or Slack channel, or a GitHub comment. For GitHub, configure `BIGHELP_GITHUB_TOKEN` on the Gateway and put approved `owner/repository` names in the comma-separated `BIGHELP_GITHUB_REPOSITORIES` list. An event cannot choose a different destination.

### Projects and Git

The Gateway provides session diffs, eligible project destinations, managed worktrees and GitHub publication. When moving an idle chat, choose the project default or a checkout offered by OpenClaw to bring its commit and unsaved files into the new worktree. Worktree creation can run the repository’s setup script. The app only removes manual, unprotected worktrees when OpenClaw confirms lossless cleanup. A separate review lets you request a draft pull request using the Gateway’s verified shared GitHub account. That publication can push changes under the Gateway’s own GitHub policy.

For staging, unstaging, discarding reviewed changes, committing and switching local branches, an administrator must set `gitRoots` in the plugin configuration. Supply the canonical absolute path for each trusted checkout, including any approved worktrees. An empty list disables the route.

Standalone pushes are off by default. To enable them, install GitHub CLI and authenticate it for the account running the Gateway. Configure exact destinations in `gitPushTargets` alongside `gitRoots`. For example, the following configuration permits one branch on one repository.

```json
{
  "gitRoots": ["/srv/projects/demo"],
  "gitPushTargets": [
    {
      "root": "/srv/projects/demo",
      "repository": "example/demo",
      "branches": ["feature/report"]
    }
  ]
}
```

The checkout must be clean. Its single origin push URL must match the approved GitHub repository. Fetch the branch or a base branch named `main` or `master` on the computer first. Review the destination, branch and commit in Bighelp. The worker verifies the remote revision, uses HTTPS with GitHub CLI’s credential helper and checks the resulting remote commit. Force pushes are unavailable.

### Scheduled tasks

Bighelp uses the Gateway’s [native automation methods](https://docs.openclaw.ai/automation/cron-jobs). New bot tasks start with no tool access unless you enable the bot’s configured tools. Edits preserve existing tool restrictions. The editor also supports shared conversation events, JavaScript and host commands. Enter a command as a JSON array such as `["date", "-u"]`. Commands run on the host outside agent approval prompts and require Gateway administrator privileges. The editor keeps existing code on the computer unless you explicitly replace it.

Choose local delivery, an enabled messaging channel and recipient, or an HTTPS webhook without credentials or a query string. Webhook paths stay hidden in task details. New tasks with code, shared events or external delivery start paused. Review their effects before resuming or running them. The Gateway enforces its own configuration, identity, sandbox and delivery policies.

### Companion routes

The plugin registers one Gateway-authenticated prefix at `/api/plugins/loopdy`. It checks operator access and a single bearer header and rejects delegated profile or plugin-grant requests. The companion treats this connection as a single owner with a null principal. Anyone with that Gateway token has access to its enabled features across the configured agents. Use a protected transport and never share the token. This installation does not support a shared multi-user Gateway.

| Relative path or hook | Behavior |
| --- | --- |
| `native/context` | Reports features, including `bighelp-openclaw-cards-v1` and `bighelp-openclaw-notifications-v1`. Native POSTs retain the ETag and request ID checks. |
| `native/board/*`, `native/people/speaking` | Feed, Ideas, Goals, categories, feedback, attachments, agent identity, activity and speaker context. Board images accept HTTPS URLs. |
| `native/cards/templates/*`, `native/my-templates/*`, `native/app-state/*`, `native/html-apps/*` | Card templates, personal templates, app state and HTML app retrieval. The model can create cards and apps. |
| `generative-ui/v2/forms/{request_id}/submit` and `status` | Session-owned forms, idempotent submissions and one-time consumption. Bighelp can also send the user's answer as the next chat message. |
| `native/device-tools/*`, `native/image-actions/*`, `native/image-drafts/*` | Device connection, polling, permission requests, results, close and reviewable drafts for phone photos. The manifest lists all 13 iPhone tools. |
| `native/workspace-files/*`, `native/attachments/*` | Configured workspace browsing, file reads, recent files and chunked attachment delivery. Chat files must match a full-line `MEDIA:/absolute/path` in the agent's recent replies or an explicit phone save grant. |
| `native/wiki/*` | Connect, list, resolve, browse, search, preview, save and disconnect an agent Wiki. |
| `native/openclaw/git` | Admin-only checkout status, branch, diff, revision-checked edits and separately authorized GitHub pushes. |
| `native/uploads/*` | Set `allowWorkspaceWrites` to true to enable chunked workspace uploads. A finished file is in the agent’s workspace under `uploads/<date>/`; the app puts its path in the message as an `@file:` line, and the plugin’s brief tells the agent that such a line names a file to read there. Agent instruction files use the OpenClaw Gateway. |
| `notifications/*`, `native/alerts/*`, `native/notifications/quiet-hours` | Managed notification capabilities, enrollment, preferences, per-chat subscriptions, live activities, instant alerts and quiet hours. Delivery needs a valid Bighelp enrollment. |
| `native/voice/*` | Bighelp uses native Gateway-controlled Talk when supported. For Gemini and older Gateways, set `liveVoice` to true and supply `OPENAI_API_KEY`, `GEMINI_API_KEY` or `GOOGLE_API_KEY` in the Gateway environment for the corresponding live provider. Calls can send recent conversation context to that provider. |
| `before_prompt_build`, `before_tool_call`, `after_tool_call`, `agent_end` | Bighelp instructions, speaker and draft context, tool activity and turn completion observers. |

The [manifest](openclaw.plugin.json) lists the 40 optional tools. The Node service exchanges bounded JSON lines over private pipes with one Python process. The process exposes a small host interface for the pinned library and dispatches HTTP in memory. It never receives the Gateway bearer header. It stores data under the Gateway state directory at `bighelp/<primary-agent-id>`. Changing the default agent selects a separate data directory. Restart after changing the roster or workspace roots. Keep workspaces dedicated to agent files, separate from private data and credentials.

Conversation access allows the Gateway hooks and recent-history lookup. The worker tracks up to 256 chats with up to 50 recent messages each. Attachment IDs and phone connections expire on restart. The recent media view covers chats loaded by the current worker. OpenClaw chat image inputs are outside the phone photo draft store.

## Scope and checks

The Python worker omits general host administration, Hermes sign-in and subscription credentials, voice transcript writes, secure-input and reaction callbacks, Hermes approval history, Spaces routines and the workflow coordinator. Native Talk owns its own transcript. Native management uses the authenticated Gateway directly. It does not publish or update plugins, restart the host, run arbitrary scripts from a dashboard route or proxy a computer screen. A feature outside this table needs a native OpenClaw equivalent or remains unavailable.

Run the integration suite from this directory after the installation commands.

```sh
BIGHELP_PLUGIN_PATH="$extras/companion" PYTHON="$extras/venv/bin/python" npm test
PYTHONPATH="$extras/companion:$PWD/companion" "$extras/venv/bin/python" -B -m unittest discover -s test -p '*_test.py'
```

The suite starts real workers with temporary state and a simulated SDK. It checks route authentication, stale ETags, replaced chats, wrong owners, profile and Gateway state separation, board operations, attachment provenance, upload hashes, speaker context, notification capabilities, form ownership, provider status and phone callback replay. Without the checkout variable, only the registration and authorization test runs. No live provider, notification enrollment or actual phone is required.

The adapter follows OpenClaw's official [plugin registration](https://docs.openclaw.ai/plugins/building-plugins), [Gateway route authority](https://docs.openclaw.ai/plugins/architecture-internals/gateway-routes), [hook reference](https://docs.openclaw.ai/plugins/hooks/reference), [agent runtime](https://docs.openclaw.ai/plugins/sdk-runtime/agent) and [tool search](https://docs.openclaw.ai/tools/tool-search) documentation.
