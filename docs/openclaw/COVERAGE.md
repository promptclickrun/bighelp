# OpenClaw review checklist

**All 88 named capabilities now have an implementation path. Full Hermes parity still needs work.** In particular, check the narrower behaviors below before release. These are source classifications, not test pass counts. Each name from [WorkspaceCapability](../../Bighelp/Workspace/WorkspaceCapabilities.swift) appears once. The checkboxes are for device review and remain open until that review happens. The 27 partial items below differ from the 27 previously missing capabilities. For example, profile cloning now copies agent files, while credential mirroring remains unavailable.

The [Gateway adapter](../../Bighelp/DirectHermes/OpenClawGateway.swift) checks operator grants and advertised methods on each connection. The [app runtime](../../Bighelp/App/NativeWorkspaceRuntime.swift) also checks the installed [optional plugin](../../openclaw/README.md). An installation does not grant access by itself. The [Hermes inventory](README.md) covers additional endpoints, tools, hooks and integrations outside this list.

| Source review | Capabilities |
|---|---:|
| [Native Gateway](#native-gateway) | 38 |
| [Optional Bighelp plugin](#optional-bighelp-plugin) | 23 |
| [Partial support](#partial-support) | 27 |
| No implementation path identified | 0 |

## Native Gateway

Begin with a stock Gateway. Verify an ordinary pairing first, then check administrative operations with **Manage this Gateway**. A read-only user should be unable to send messages or change host settings.

- [ ] `profilesRead` — [Agent roster](../../Bighelp/DirectHermes/OpenClawWorkspace.swift). Check that the Gateway default maps to Bighelp’s default and switching accounts cannot reuse cached agent metadata.
- [ ] `sessionsCreate` — [Session creation](../../Bighelp/DirectHermes/OpenClawSessions.swift). Create a chat with an explicit model and folder. Retry the same creation intent and verify one durable session.
- [ ] `chatSend`, `chatQueue` — [Turns](../../Bighelp/DirectHermes/OpenClawChat.swift). Check streamed text, tool activity, final result, follow-up ordering and durable history after reconnect. Test a lost receipt without resending.
- [ ] `chatStop`, `chatSteer` — [Run controls](../../Bighelp/DirectHermes/OpenClawChat.swift). Stop only the intended run. Change the target during a steer and check for rejection.
- [ ] `modelsRead`, `sessionModelEdit`, `reasoningEdit` — [Model choices](../../Bighelp/DirectHermes/OpenClawModels.swift) and [session patch](../../Bighelp/DirectHermes/OpenClawControls.swift). Verify provider-qualified IDs, per-chat changes and readback against policies for the chosen model.
- [ ] `attachmentsUpload` — [Staging](../../Bighelp/DirectHermes/OpenClawAttachments.swift). Check an image, a file and selected PDF pages. Verify submission isolation and refusal beyond the 16 MiB staging budget. The provider can impose lower limits.
- [ ] `skillsRead`, `pluginsRead`, `toolsetsRead`, `messagingPlatformsRead` — [Catalogs](../../Bighelp/DirectHermes/OpenClawCatalog.swift). Compare installed skills and content, installed plugin state, tool groups and channel status with the Gateway. A listed tool can still be denied in a chat.
- [ ] `systemStatus`, `filesRead` — [Health and workspace](../../Bighelp/DirectHermes/OpenClawWorkspace.swift). Check health and system information plus file listing and reads within the selected agent’s workspace. Verify traversal is refused.
- [ ] `profilesCreate`, `agentDefaultsEdit` — [Create a bot](../../Bighelp/DirectHermes/OpenClawWorkspace.swift). [Set chat and helper defaults](../../Bighelp/DirectHermes/OpenClawAdministrationModels.swift), reasoning and speed. Verify other agents and model fallbacks survive a concurrent settings change.
- [ ] `canonicalAgentChat`, `sessionsRead`, `sessionsEdit` — [Chat catalog](../../Bighelp/DirectHermes/OpenClawSessions.swift). Search messages, hide, pin, mark unread, rename, archive, restore and delete a direct chat. Retire a Bot Chat and check the new chat has a different key. Search excludes hidden, unrelated, background and room chats. Gateway searches return up to 25 message hits per batch. Existing categories owned by other clients prevent hiding that chat.
- [ ] `slashCommands` — [Command list](../../Bighelp/DirectHermes/OpenClawGateway.swift) and [dispatch](../../Bighelp/DirectHermes/OpenClawChat.swift). Try an advertised text alias and a command with arguments. The host controls its available command set.
- [ ] `projectsRead` — [Project registration and lookup](../../Bighelp/DirectHermes/OpenClawProjects.swift). Compare a registered repository, an unassigned folder and another bot’s selected project.
- [ ] `attachmentsDownload`, `generatedMedia` — [Native artifacts](../../Bighelp/DirectHermes/OpenClawProjectArtifacts.swift). Try an inline image and a ticketed download. Verify the original chat, artifact, host, size and ticket. The optional worker also serves eligible legacy MEDIA references.
- [ ] `subagentsRead`, `subagentTail`, `subagentStop`, `subagentSteer` — [Helpers](../../Bighelp/DirectHermes/OpenClawSubagents.swift). Verify child lineage, streamed text and tool names, tail, cancellation and steering of an unambiguous active run. Only events received for a known child are mirrored. A changed run or unrelated child must fail.
- [ ] `dashboardRead`, `dashboardEdit` — [Dashboard](../../Bighelp/DirectHermes/DirectHermesDashboardDataSource.swift). Compare the chat list to recent work, review a prompt and dismiss a row. Dismissals are device-local. Plugin content requires the corresponding feature.
- [ ] `watchCompanion` — Pair a Watch and refresh Home on each computer. Send chat and approval responses through the paired phone. Change hosts on the phone and check a stale Watch tap cannot send to the new computer.
- [ ] `skillsEdit`, `skillsImport` — [Bot skill policy and ZIP installation](../../Bighelp/DirectHermes/OpenClawAdministrationSkills.swift). Set the bot’s allowed skills, restore inheritance, import a skill archive and compare another bot. Shared workspaces share installed files.
- [ ] `memoryRead`, `memoryEdit` — [Search and preview memory](../../Bighelp/DirectHermes/OpenClawAdministrationMemory.swift). Check returned references on two agents. [Edit MEMORY.md](../../Bighelp/DirectHermes/OpenClawCoreFiles.swift) using its file hash and workspace. Changing provider internals is outside this editor.
- [ ] `keysRead`, `keysEdit` — [Provider authentication](../../Bighelp/DirectHermes/OpenClawAdministration.swift). Inspect status, add a disposable key over a secure connection, verify the profile and remove only the selected credential. No secret values should appear in status or logs.

## Optional Bighelp plugin

Use the [installation guide](../../openclaw/README.md) on a personal token-authenticated Gateway. Verify each feature disappears or reports that it is unavailable without the matching service. OpenClaw continues to own sessions, models, agent turns and policy.

- [ ] `cards`, `forms`, `cardTemplates` — Create a card from a template and submit its form. Repeat the submission, then try another session. Verify only the owner can consume the answer.
- [ ] `agentBoard`, `agentBoardFeedback`, `agentBoardGoalCategories`, `agentBoardFiles`, `agentBoardAnswers` — Save an idea, respond by ID, set its category, add a file and record feedback. Check isolation across agents. The worker’s activity history reflects events it receives.
- [ ] `phoneTools` — Verify the device handshake, permission request, operation, result and revocation on an iPhone. The [manifest](../../openclaw/openclaw.plugin.json) names the tools. Exercise an expired connection after a worker restart.
- [ ] `cloudNotifications` — Check enrollment, chat subscription, quiet hours and live activity delivery on a real device. A successful capabilities response alone does not confirm delivery.
- [ ] `groupsRead`, `groupsCreate`, `groupsSend`, `groupsRename`, `groupsStop`, `groupsRetry`, `groupsApprove`, `groupsDisband`, `groupActivity`, `groupPersonContext` — [Room coordinator](../../openclaw/ROOMS.md). Test two agents, mentions, lead routing, shared notes, owner identity, approval, stop, retry and log recovery. Each group runs on one Gateway. Cross-Gateway RoomLink is outside this implementation.
- [ ] `wikiRead`, `wikiEdit`, `wikiDisconnect` — [Wiki](../../openclaw/companion/wiki.py). Connect an existing wiki folder within the agent’s workspace, search and preview it, then test a resumable save and conflict. Writes are opt-in. Disconnect revokes the grant and leaves the files intact.

## Partial support

These paths work within the limits below. Include the limits when comparing the result with Hermes.

- [ ] `profilesEdit`, `profilesClone`, `personalitiesRead`, `personalitiesEdit` — [Agent files and personalities](../../Bighelp/DirectHermes/OpenClawAgentFeatures.swift). A clone copies available SOUL.md, AGENTS.md, USER.md and MEMORY.md, excluding credentials, skills, chat history and policy. The active personality is in SOUL.md. Inactive definitions, profile labels, pictures and list placement can be local to this pairing. Check two devices.
- [ ] `sessionsFork` — [Branching](../../Bighelp/DirectHermes/OpenClawControls.swift). Test the last completed turn and a prefix immediately before a user entry. Other checkpoints are rejected. Older forks use dashboard keys without Bighelp tools.
- [ ] `schedulesRead`, `schedulesEdit`, `schedulesRun` — [Cron](../../Bighelp/DirectHermes/OpenClawSchedules.swift). Verify time zone, model, tool opt-in, conflicting revision, pause, run and history. Writes target isolated agent jobs with local results. Shared sessions, external delivery and script jobs remain read-only.
- [ ] `projectsEdit`, `sessionWorkspaceEdit` — [Folder groups](../../Bighelp/DirectHermes/OpenClawProjectFolders.swift) and [moves](../../Bighelp/DirectHermes/OpenClawProjects.swift). Check registration, rename, grouping, primary folder, archive and restore. Registration is Gateway-wide. Grouping, descriptions and archive state are local. Moving a chat requires a Gateway-approved destination and isolated checkout.
- [ ] `projectChangesRead`, `projectChangesEdit` — [Native session diffs](../../Bighelp/DirectHermes/OpenClawProjectGit.swift) need a baseline. [Local Git edits](../../openclaw/companion/project_git.py) require an admin, the optional plugin and an explicitly approved checkout. Test stage, unstage, discard, commit, branch switch and a stale review. Remote pushes, PR creation and worktree deletion are excluded.
- [ ] `approvalsRead`, `approvalsRespond` — [Exec and plugin approvals](../../Bighelp/DirectHermes/OpenClawPrompts.swift). Verify one-time allow and deny, expiration, another client’s decision, a replaced session and a background task. Permanent grants, specialized scopes, evidence requiring a full review and a complete historical ledger remain outside this sheet.
- [ ] `liveVoice` — [Gateway-controlled Talk](../../Bighelp/DirectHermes/OpenClawTalk.swift). Test an audio-only WebRTC offer, captions, interruption, closing a call and switching computers. The subscription model requires OAuth. The optional worker handles Gemini and older hosts. Provider audio and physical device behavior still need verification.
- [ ] `usageRead`, `logsRead`, `mcpServersRead` — [Usage](../../Bighelp/DirectHermes/OpenClawUsage.swift) and [diagnostics](../../Bighelp/DirectHermes/OpenClawCatalog.swift). Compare per-agent daily and model totals, Gateway provider limits, a redacted log tail and MCP names and transports. Hourly breakdowns, full log archives and raw MCP configuration are omitted.
- [ ] `agentToday`, `agentTodayDetail` — [Today](../../Bighelp/DirectHermes/OpenClawToday.swift). Check scoped helpers, recent routine runs and process exit status and redacted output. The app checks the 12 most recent eligible chats for processes and reports truncation. Deleted jobs and older helper generations can be missing.
- [ ] `webhooksRead`, `webhooksEdit`, `configRead`, `configEdit` — [Managed settings](../../Bighelp/DirectHermes/OpenClawAdministrationSettings.swift). Review the shared incoming hook settings, update a Bighelp-managed route, rotate a disposable token, change time zone, timeout and concurrency, then try a stale version. The editor keeps foreign routes intact. It does not expose arbitrary configuration, outbound Hermes webhook delivery or raw secrets.
- [ ] `clarificationRespond`, `batchClarification` — [Questions](../../Bighelp/DirectHermes/OpenClawPrompts.swift). Test text answers, choice values, multi-select, cancellation, stale prompts and a batch of up to three questions. Secure input, resource and desktop requests need another client.
- [ ] `voiceOutput` — [Read aloud](../../Bighelp/DirectHermes/OpenClawSpeech.swift). Play an audio clip using the Gateway’s configured speech provider. Check clip size, cancellation and unsupported formats. Per-agent synthesis defaults are unavailable on this path.

## Evidence and maintenance

See the [setup and acceptance guide](SETUP.md), [Gateway tests](../../BighelpTests/OpenClawGatewayTests.swift), [prompt tests](../../BighelpTests/OpenClawPromptTests.swift), [room tests](../../openclaw/test/rooms.test.mjs), [Git tests](../../openclaw/test/project_git_test.py) and [companion tests](../../openclaw/test/plugin.test.mjs). A Linux service fixture cannot validate Apple platform builds, paired Watch behavior, APNs delivery, microphone audio or interactive switching on an Apple device.

Run the [inventory check](README.md) and compare the checklist against the pinned capability names from the repository root.

```sh
python3 Scripts/OpenClawInventory.py --check
python3 - <<'PY'
import csv, pathlib, re
base = pathlib.Path('docs/openclaw')
with (base / 'capabilities.tsv').open() as source:
    expected = [r['name'] for r in csv.DictReader(source, delimiter='\t') if r['kind'] == 'CAPABILITY']
listed = [name for line in (base / 'COVERAGE.md').read_text().splitlines() if line.startswith('- [ ] ')
          for name in re.findall(r'`(\w+)`', line.split(' — ')[0])]
assert sorted(listed) == sorted(expected), (set(expected) - set(listed), set(listed) - set(expected))
print(len(listed), 'capabilities accounted for')
PY
```
