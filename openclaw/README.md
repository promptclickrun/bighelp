# Bighelp extras for OpenClaw

Connect Bighelp directly to OpenClaw for ordinary Gateway features. Install this optional plugin on a **personal, token-authenticated Gateway** for [shared group chats](ROOMS.md), Wikis, opt-in Git edits, boards, cards, iPhone tools and managed notifications. It adds no port, proxy, sign-in flow or separate chat server.

## Install

On a fresh install, **Review plugin access** lists the package source, conversation access, authenticated Gateway requests, skill directory and individual tools. **Cancel** leaves the Gateway unchanged. **Allow & install** sends the stock Gateway a capability acknowledgement bound to those declarations, stages the plugin disabled, checks its installed declaration and then enables it. A different declaration requires a new review. Bighelp never accepts a Gateway policy override. Check the installed inventory before retrying an interrupted setup.

In Bighelp, open Settings → Your computers → the connected OpenClaw computer and choose **Install & enable Bighelp plugin**. An administrator pairing is required. Bighelp uses the Gateway's plugin installer to install the package from this repository, then adds just Bighelp to existing tool and plugin permissions. Explicit deny rules and other plugin settings stay in place. The Gateway installs the companion into its own private Python environment and keeps it between restarts; no separate Hermes setup is needed. Python 3.11–3.14 with venv support, Git, POSIX file permissions, and access to GitHub and PyPI are required on the Gateway computer. A policy-managed computer can refuse installation. Bighelp reports readiness only when the authenticated context offers the tools; use Check Bighelp plugin if the installation is still being provisioned.

### Upgrading the Gateway plugin for Main Chat

For a tracked Git install from this repository’s main branch, run `openclaw plugins update bighelp` on the Gateway computer. Restart the Gateway when idle and check that `openclaw plugins inspect bighelp` shows version 0.1.1 or newer and that the plugin is enabled. For a local path install, update the checkout at the configured path instead. **Check Bighelp plugin** checks readiness and does not upgrade installed code. Updating the Python companion alone does not update the Gateway plugin.

Main Chat tools also require an owner run. On stock OpenClaw 2026.12.24 the tested owner pairing included `operator.admin`. A write-only chat request was treated as a non-owner even when the speaker note succeeded. Keep limited pairings limited and use **New chat** for separate Bighelp chats.

On OpenClaw 2026.12.24 a fresh install can require capability review before staging the disabled plugin. If the app cannot stage it, check the installed inventory first. If absent, run `openclaw plugins install git:https://github.com/promptclickrun/bighelp.git@main --no-enable` interactively on the Gateway computer and review the source and requested permissions. Once installed, return to Bighelp to enable it. Respect administrator restrictions.

### Manual setup

OpenClaw 2026.12.21 or later, Node 24 or newer and Python 3.12 or 3.13 are required. The adapter uses the Gateway SDK rather than requiring a particular OpenClaw release. The worker requires POSIX file permissions. Keep all three directories below outside any agent workspace. As the user who runs the Gateway, start in this repository's `openclaw` directory and use a new private directory for the worker.

```sh
umask 077
extras="$HOME/.local/share/bighelp-openclaw"
mkdir -p "$extras"
git clone https://github.com/promptclickrun/bighelp-plugin.git "$extras/companion"
python3.12 -m venv "$extras/venv"
"$extras/venv/bin/python" -m pip install -r companion/requirements.txt
"$extras/venv/bin/python" -I companion/bridge.py "$extras/companion" --describe
```

The last command prints the supported tool schemas without opening a database. The worker uses [bighelp-plugin](https://github.com/promptclickrun/bighelp-plugin) as a library; no Hermes installation is needed. The companion and Gateway can be updated independently. Version numbers are informational: the worker uses the library's actual interfaces, reports only supported features and exposes only reviewed routes and operations, and tools listed in its manifest. An additive library update does not disable the worker or automatically expose new tools. If an incompatible change removes an interface the worker needs, its error is reported without affecting ordinary Gateway chats.

To update an existing companion (including installations previously detached at a release), switch to its main branch, fast-forward, refresh its dependencies and check the schemas before restarting the Gateway:

```sh
git -C "$extras/companion" switch main
git -C "$extras/companion" pull --ff-only
"$extras/venv/bin/python" -m pip install -r companion/requirements.txt
"$extras/venv/bin/python" -I companion/bridge.py "$extras/companion" --describe
```

Update OpenClaw through its normal updater. There is no need to switch the companion to a matching version for each Gateway update.

Merge these settings into `openclaw.json`. Use absolute paths, keep your existing plugin and tool entries, and preserve your Gateway token and device pairing settings. The example assumes `gateway.auth.mode` is already `"token"`.

```json
{
  "plugins": {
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

Restart the Gateway and reconnect Bighelp. The Gateway supplies the plugin SDK.

### The two allow lists

- **`tools.alsoAllow: ["bighelp"]` gives the bots the tools.** The 43 tools are optional, and OpenClaw offers an optional tool only to an agent whose tool lists name it: the plugin ID, `group:plugins`, a tool's name, or the `full` profile. A `tools.deny` entry or an agent's own `tools.allow` still wins. Without it every route below answers and Bighelp shows the boards, but no bot can draw a card or use the phone. The plugin says so in two places: the Gateway log names each agent left out (`Bighelp tools are off for agent main: …`), and `native/context` lists `bighelp-openclaw-tools-v1` only when the default agent can have the tools (otherwise `"unavailable": {"bighelp-openclaw-tools-v1": "tools_not_allowed"}`).
- **`plugins.allow` is not needed, and it turns other plugins off.** It is the list of every plugin the Gateway may load. Once it is set, a bundled plugin that is not on it stops loading: with `"allow": ["bighelp"]` alone, OpenClaw 2026.12.22 loaded 3 plugins where it had loaded 16, and `tts.providers` and `talk.catalog` listed no speech provider, so read aloud and live voice stopped. If your config has no `plugins.allow`, leave it out. If it already has one, add `"bighelp"` to it and keep every plugin you use, for example `["bighelp", "openai", "talk-voice"]` for OpenAI speech and Talk. Without a list, OpenClaw's log says it can't verify where this plugin came from; that is its notice for any plugin loaded from a folder.

With Tool Search on, a bot sees the seven most used tools with their parameters (the four simple cards, `bighelp_board`, `bighelp_people` and `bighelp_send_notification`) and the others by name. The plugin's prompt guidance tells it when to use them and how to call a listed one: `tool_describe` for its parameters, then `dispatch_action`. The tools are two registrations, each with its own guidance, and OpenClaw adds a registration's guidance only to a run that can call its tools: a chat gets both, a scheduled task only the first (see [Scheduled tasks](#scheduled-tasks)). The `bighelp` skill in [`skills/`](skills/bighelp/SKILL.md) holds payload rules and examples.

## Check the connection

1. Confirm `GET /api/plugins/loopdy/native/context` returns 401 with no credentials and 200 with the Gateway bearer token. Use the same protected Gateway address as the app. The response contains an ETag, a runtime ID and the available features.
2. In a new Bighelp chat, ask the agent to save an idea with `bighelp_board`. Open Ideas and check the item and the activity for that turn. Ask for a card and confirm the agent returns the tool's `display_markdown` once.
3. Enable only the desired phone permissions in Bighelp. With that chat open, try a read operation. The app must accept the request for that phone and chat.
4. A 503 on the plugin route means the worker is not running: a wrong path, missing dependency or an incompatible library interface. The Gateway log gives the worker's error class, not private paths or request data. Check the paths, the schema command above and permissions on the state directory. The plugin starts the worker again by itself: at the next request after it exits, and after 1, 5 and then 30 seconds when it can't start, so fixing the installation needs no Gateway restart. Until it runs, chats and other plugins' tools go on without it: only what Bighelp adds to a turn is missing. Restart the Gateway after changing `openclaw.json` or the plugin's own files.
5. If a bot says a tool was not found, read `native/context`: `tools_not_allowed` means the tool list above is missing for that agent.

### Checking an upgrade

Allow an in-progress Gateway update to finish before restarting. On a disposable OpenClaw 2026.12.24 Gateway, an interrupted update check left the Git checkout in the installer backup directory. If startup reports `missing-package-dir`, check `openclaw plugins inspect bighelp` and follow the Gateway’s `openclaw update repair` guidance after reviewing the affected installations. Avoid moving backup directories or changing plugin policy to force activation. Recheck the installed version, enabled status and authenticated context afterward.

On a disposable Gateway, check the authenticated context and board list before and after an upgrade, and open a normal chat. For adapter development run the Node and Python suites with the companion checkout you want to validate:

```sh
export BIGHELP_PLUGIN_PATH=/absolute/path/to/bighelp-plugin
export PYTHON=/absolute/path/to/venv/bin/python
node --test
PYTHONPATH="$BIGHELP_PLUGIN_PATH:$PWD/companion" "$PYTHON" -m unittest discover -s test -p '*_test.py'
```

The Node suite starts real companion workers, including a fixture with a changed release number, a new unrelated tool and newly added routes. It verifies that the worker remains available and doesn't expose new library permissions. Test the current released companion, the previous release and current development checkout independently; the Gateway can be updated without changing the companion. Do not test with a live user's state or keys.

### What a bot is told when a card fails

A card tool answers a mistake with `{"error": "Tool execution failed: …"}` and the renderer's own words (an undefined root, a missing version, a component this chat's app can't draw), as the Hermes plugin does, so the bot can correct its call. OpenClaw gives a model at most 16,000, 32,000 or 64,000 characters of one tool result, by the model's context window, and cuts the middle out of a longer one. A card's result therefore holds the card once, and a card that would still be cut is refused with the limit in the error. `Bighelp companion unavailable` now means only that the worker is down.

## What runs where

OpenClaw owns the session, model, stream, tools policy and authorization. Its default agent maps to `default`. Other agents keep their IDs. Non-primary IDs `default` and `all` cannot be represented by the companion's native profile format. Opening a bot's ongoing chat uses its native Main Chat. A previous Bighelp Bot Chat keeps its own history. Private Bighelp tools are offered in active, unsandboxed chats keyed `agent:<agentId>:bighelp:<uuid>` and legacy `agent:<agentId>:bighelp:bot-chat` keys, including numbered variants. A fork of one (`sessions.fork`, keyed `agent:<agentId>:dashboard:<uuid>`) also qualifies once the plugin has verified its chain of private Bighelp parents. OpenClaw builds a run's tool list without waiting, so the tools are listed for a fork only after that check: Bighelp's note before each message (`native/people/speaking`) makes it, and a fork that got no note has its tools from its second turn. A chat made in the Control UI has the same kind of key and is never listed. Starting with @bighelp/openclaw 0.1.1, the same check before a message also enables tools in an owner-only Main Chat. The companion advertises `bighelp-openclaw-main-v1`. It uses the Gateway’s effective per-agent key (normally `agent:main:main` for the main agent) and verifies the current physical session. OpenClaw 2026.12.24 ignores a custom `session.mainKey` and reports `main` in `agents.list`. The app’s speaker note checks `session.members.listEvidence` for the owner, other members, permissions and public links before each run. Missing evidence, global scope, external delivery and channels that route DMs to Main Chat exclude it. This check requires a personal Gateway. OpenClaw does not treat ownership as isolation between operators, and changes to public links during a run may only be visible at the next authenticated request. Use New chat for private tools in those cases. Restart the Gateway after changing routing or updating the plugin. A scheduled task's own run gets the few tools that need nobody at the phone (see [Scheduled tasks](#scheduled-tasks)). A tool that is listed runs; a chat that would be refused is not shown the tools or their guidance. Before executing a tool, handling a session request or recording activity, the plugin checks that the current session still belongs to the Gateway owner. Group chats, other participants, archived chats, incognito sessions and background turns are excluded. The Gateway supplies the session ID and profile. A model argument cannot change them.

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

With this plugin, a task that is a bot's own turn in the task's own session ("isolated") can use Bighelp too:

- **Tools.** The run has `bighelp_board`, `bighelp_send_notification` and the cards that only show something (summary, metrics, list, timeline, weather, sports, stock, chart, dashboard), so "every evening post the news to my Feed" works, also for a task whose result goes to a messaging channel. It has no forms, apps, people or phone tools: nobody is there to answer. The task's own tool setting still decides (a task with no tool access has none of these), and so does `tools.alsoAllow`. A card shows only in Bighelp, so a bot whose result also goes to a messaging app is told to write it as text.
- **Whose task.** The plugin takes a run for a scheduled one only when the Gateway itself says its scheduler started it in that task's session. A session key alone proves nothing. A person who writes to the bot in a messaging channel has none of these tools, the owner included, and a task the Gateway runs for someone who is not its owner (`senderIsOwner: false`) has none either.
- **Alerts.** When the run ends, the phones enrolled for that bot (the default bot for a task made without one) get one alert with the run's reply, or why it failed. Settings › Notifications › Scheduled tasks on the phone turns them off. This needs `hooks.allowConversationAccess`, since the alert carries the reply. A task that runs a command, or one that only posts a reminder into the bot's main chat, alerts nothing here.

### Companion routes

The plugin registers one Gateway-authenticated prefix at `/api/plugins/loopdy`. It checks operator access and a single bearer header and rejects delegated profile or plugin-grant requests. The companion treats this connection as a single owner with a null principal. Anyone with that Gateway token has access to its enabled features across the configured agents. Use a protected transport and never share the token. This installation does not support a shared multi-user Gateway.

| Relative path or hook | Behavior |
| --- | --- |
| `native/context` | Reports features, including `bighelp-openclaw-cards-v1`, `bighelp-openclaw-notifications-v1` and, when the Gateway's tool lists allow the tools, `bighelp-openclaw-tools-v1`. Native POSTs retain the ETag and request ID checks. |
| `native/board/*`, `native/people/speaking` | Feed, Ideas, Goals, categories, feedback, attachments, agent identity, activity and speaker context. Board images accept HTTPS URLs. |
| `native/cards/templates/*`, `native/my-templates/*`, `native/app-state/*`, `native/html-apps/*` | Card templates, personal templates, app state and HTML app retrieval. The model can create cards and apps. With `native-html-products-v1`, `bighelp_show_app` takes up to five products to compare and puts them on the app's card for an app that says it draws them. |
| `generative-ui/v2/forms/{request_id}/submit` and `status` | Session-owned forms, idempotent submissions and one-time consumption. Bighelp can also send the user's answer as the next chat message. |
| `native/device-tools/*`, `native/image-actions/*`, `native/image-drafts/*` | Device connection, polling, permission requests, results, close and reviewable drafts for phone photos. The manifest lists all 13 iPhone tools. |
| `native/workspace-files/*`, `native/attachments/*` | Configured workspace browsing, file reads, recent files and chunked attachment delivery. Chat files must match a full-line `MEDIA:/absolute/path` in the agent's recent replies or an explicit phone save grant. |
| `native/wiki/*` | Connect, list, resolve, browse, search, preview, save and disconnect an agent Wiki. |
| `native/openclaw/git` | Admin-only checkout status, branch, diff, revision-checked edits and separately authorized GitHub pushes. |
| `native/uploads/*` | Set `allowWorkspaceWrites` to true to enable chunked workspace uploads. A finished file is in the agent’s workspace under `uploads/<date>/`; the app puts its path in the message as an `@file:` line, and the plugin’s brief tells the agent that such a line names a file to read there. Agent instruction files use the OpenClaw Gateway. |
| `notifications/*`, `native/alerts/*`, `native/notifications/quiet-hours` | Managed notification capabilities, enrollment, preferences, per-chat subscriptions, live activities, instant alerts and quiet hours. Delivery needs a valid Bighelp enrollment. |
| `native/voice/*` | Bighelp uses native Gateway-controlled Talk when supported. For Gemini and older Gateways, set `liveVoice` to true and supply `OPENAI_API_KEY`, `GEMINI_API_KEY` or `GOOGLE_API_KEY` in the Gateway environment for the corresponding live provider. A call is told who is talking and where (`native-voice-context-v1`) and, with conversation access, the chat's recent messages and the request a turn still works on. `voice/transcript` (`native-voice-history-v1`) writes each finished line of such a call into its chat: see [Live voice lines](#live-voice-lines). |
| `before_prompt_build`, `before_tool_call`, `after_tool_call`, `agent_end`, `run_stopped` | Speaker and draft context, tool activity and how each turn ended: completed, failed with the Gateway's reason, or stopped. A turn's request is its own message. Only the prompt waits for the worker, 3 seconds at most. |
| `model_call_ended`, `subagent_spawned`, `subagent_progress`, `subagent_ended`, `cron_changed`, and the run's lifecycle and approval decisions | What the alerts and the Live Activity need beyond a reply: see [What the phone is told](#what-the-phone-is-told). |

The [manifest](openclaw.plugin.json) lists the 43 optional tools. The Node service exchanges bounded JSON lines over private pipes with one Python process. The service keeps that process running: one that exited or stopped answering is replaced at the next request. The process exposes a small host interface for the reusable library and dispatches HTTP in memory. It never receives the Gateway bearer header. It stores data under the Gateway state directory at `bighelp/<primary-agent-id>`. Changing the default agent selects a separate data directory. Restart after changing the roster or workspace roots. Keep workspaces dedicated to agent files, separate from private data and credentials.

Conversation access allows the Gateway hooks and recent-history lookup. The worker tracks up to 256 chats with up to 50 recent messages each. Attachment IDs and phone connections expire when the worker or the Gateway restarts, and the context's ETag changes with the worker. The recent media view covers chats loaded by the current worker. OpenClaw chat image inputs are outside the phone photo draft store.

### What the phone is told

With `hooks.allowConversationAccess` on, the plugin tells the companion's notifier what the Hermes plugin's hooks tell it, so alerts, the Live Activity and the Dynamic Island work as they do for a Hermes computer. Delivery still needs a phone enrolled for that bot.

| The bot | Where the plugin learns it | What the phone gets |
| --- | --- | --- |
| Finishes, fails or is stopped | The run's lifecycle once it says `executionSettled`, with the reply from `agent_end`; `run_stopped` | One alert per turn: the reply, or "could not finish" with OpenClaw's own notice. A request that is tried again, or that another model answers, alerts only for how it ends. A turn that is stopped, or cut by a newer message, alerts nothing |
| Waits for a yes to run a command | The run's lifecycle: `waiting-approval`, then `approval-resolved` | An approval alert; the Live Activity says it waits, with Approve and Deny for a short command shown whole. The bot page's Approvals list keeps the answer |
| Asks a question (`ask_user`) | `before_tool_call`, with the question's words only | A question alert; the Live Activity shows the question |
| Starts a helper, and the helper ends | `subagent_spawned`, then `subagent_progress` or `subagent_ended` | The Live Activity says it delegates, with the helper's label or task; a quiet alert when the helper ends |
| Uses a model | `model_call_ended`, and the last reply's usage at `agent_end` | The model and context use on the card (Advanced options) |
| Finishes a scheduled task | `cron_changed` | One alert with the run's reply, or why it failed |

OpenClaw 2026.12.22 gives a plugin no event when another plugin's tool asks for approval (`plugin.approval.requested` goes to Gateway clients only), so only approvals for commands are told. The app still shows both kinds in the chat. The context a turn used is known when the turn ends, not after each model request. With conversation access off the Gateway calls none of these: the Gateway log says so at start, and `notifications/capabilities` reports no session alerts. `bighelp_send_notification` still works.

### Live voice lines

On Hermes, what the person and the voice model say in a call goes back into the chat the call opened in. Here the worker decides which lines are new and the Gateway side writes them, as ordinary messages with the time they were said:

- Each line is written once, however often the app sends it. A reply the person cut off ends with "…".
- Nothing is written while a turn runs in the chat: the route answers `voice_chat_busy` and the app sends again.
- Only a call this plugin offered is taken. For any other call the route answers `voice_call_unknown`: the Gateway's own Talk saves its words itself, and they must not be doubled.

`native-voice-history-v1` is listed only with `liveVoice`, a provider key and `hooks.allowConversationAccess`.

## Scope and checks

The Python worker omits general host administration, Hermes sign-in and subscription credentials, secure-input and reaction callbacks, Spaces routines and the workflow coordinator. Native management uses the authenticated Gateway directly. It does not publish or update plugins, restart the host, run arbitrary scripts from a dashboard route or proxy a computer screen. A feature outside this table needs a native OpenClaw equivalent or remains unavailable.

Of the Hermes plugin's 53 tools, 43 are here. The ten left out, and why:

| Tool | Why it isn't offered on OpenClaw |
| --- | --- |
| `bighelp_show_browser_result`, and the feature `native-browser-previews-v1` | The Hermes plugin takes a page's picture over Hermes' own connection to the browser tab a chat's tool drove. This worker is a separate process with no view of OpenClaw's browser, and OpenClaw's plugin SDK names no tab as a chat's. The app asks for no preview while the feature is unlisted. |
| `bighelp_templates_create_agent` | It creates a Hermes profile behind Hermes' approval prompt. The person makes the agent in the app (New Bot, Templates). |
| `bighelp_draft_space`, `bighelp_update_space`, `bighelp_space_settings` | A space is kept current by a routine in Hermes' scheduler. Nothing here writes OpenClaw automations for it yet. |
| `bighelp_workflows` | Workflows run in the Hermes plugin's own coordinator. |
| `bighelp_react_to_message` | The Gateway saves a reaction for the identified person who sets it (`session.reactions.set`). A bot has no such identity there, so its reaction would show as the person's own. |
| `bighelp_request_secure_input` | OpenClaw's own `secrets` tool asks for a value with a masked prompt. |
| `bighelp_catalog_login`, `bighelp_submit_catalog_template` | Publishing to the Template Catalog signs in to GitHub on the host and relies on Hermes' approval prompt. |

`bighelp_templates_search`, `bighelp_templates_get` and `bighelp_templates_fill` read Bighelp's public Template Catalog (`catalog.bighelp.app`), with a saved copy per agent. The 3.59.0 release also adds product rows to a reply that lists priced product links by itself. That rewrite of a finished reply is not wired here: only the rows a bot passes to `bighelp_show_app` are shown.

Run the integration suite from this directory after the installation commands.

```sh
BIGHELP_PLUGIN_PATH="$extras/companion" PYTHON="$extras/venv/bin/python" npm test
PYTHONPATH="$extras/companion:$PWD/companion" "$extras/venv/bin/python" -B -m unittest discover -s test -p '*_test.py'
```

The suite starts real workers with temporary state and a simulated SDK. It checks route authentication, stale ETags, replaced chats, wrong owners, profile and Gateway state separation, board operations, attachment provenance, upload hashes, speaker context, notification capabilities, form ownership, provider status and phone callback replay. It also checks what a bot reads when a card is refused or too large, where the tools are listed, the tool-list feature, the prompt guidance and the skill's examples, a worker that dies, stops answering, hangs as it starts or is stopped while it starts, and how a stopped, failed, retried or interrupted turn is reported. It checks what the worker is told for an approval wait, a question, a helper, a model request and a scheduled task, with events shaped as OpenClaw 2026.12.22 sent them, and that an enrolled phone is queued the matching alerts (the notification service is a stand-in). It checks a scheduled task's tools and who may have them, product rows on an app's card, and a call's spoken lines: written once, never during a turn, never for a call the plugin did not offer. Without the checkout variable, only the tests that need no worker run. No live provider, notification enrollment or actual phone is required.

The adapter follows OpenClaw's official [plugin registration](https://docs.openclaw.ai/plugins/building-plugins), [Gateway route authority](https://docs.openclaw.ai/plugins/architecture-internals/gateway-routes), [hook reference](https://docs.openclaw.ai/plugins/hooks/reference), [agent runtime](https://docs.openclaw.ai/plugins/sdk-runtime/agent) and [tool search](https://docs.openclaw.ai/tools/tool-search) documentation.
