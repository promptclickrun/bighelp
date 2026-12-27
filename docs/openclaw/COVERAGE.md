# OpenClaw review checklist

**Full Hermes parity remains open.** This checklist covers the 88 names in [WorkspaceCapability](../../Bighelp/Workspace/WorkspaceCapabilities.swift). Each item describes what to verify on a paired device. Checkboxes are deliberately open. A source mapping alone cannot establish that a host grants the operation or that the Apple UI completes the workflow.

The [Gateway adapter](../../Bighelp/DirectHermes/OpenClawGateway.swift) evaluates advertised methods and operator scopes. The [app runtime](../../Bighelp/App/NativeWorkspaceRuntime.swift) adds features reported by the [optional worker](../../openclaw/companion/host.py). Some screens check a route or native feature directly. The [Hermes inventory](README.md) also covers endpoints, hooks and tools outside these 88 names.

| Source review | Capabilities |
|---|---:|
| [Native Gateway](#native-gateway) | 16 |
| [Optional Bighelp plugin](#optional-bighelp-plugin) | 10 |
| [Partial support](#partial-support) | 35 |
| [Gaps](#gaps) | 27 |

These counts describe implementation scope. They do not measure test coverage or weight individual workflows by importance.

## Native Gateway

The main workflow has a direct implementation. Start with the optional plugin disabled. Repeat with a read-only identity to verify denied actions.

- [ ] `profilesRead` — [Agent roster](../../Bighelp/DirectHermes/OpenClawWorkspace.swift). Check that the Gateway default maps to Bighelp’s default and switching accounts cannot reuse cached agent metadata.
- [ ] `sessionsCreate` — [Session creation](../../Bighelp/DirectHermes/OpenClawSessions.swift). Create a chat with an explicit model and folder. Retry the same creation intent and verify one durable session.
- [ ] `chatSend`, `chatQueue` — [Turns](../../Bighelp/DirectHermes/OpenClawChat.swift). Check streamed text, tool activity, final result, follow-up ordering and durable history after reconnect. Test a lost receipt without resending.
- [ ] `chatStop`, `chatSteer` — [Run controls](../../Bighelp/DirectHermes/OpenClawChat.swift). Stop only the intended run. Change the target during a steer and check for rejection.
- [ ] `modelsRead`, `sessionModelEdit`, `reasoningEdit` — [Model choices](../../Bighelp/DirectHermes/OpenClawModels.swift) and [session patch](../../Bighelp/DirectHermes/OpenClawControls.swift). Verify provider-qualified IDs, per-chat changes and readback against policies for the chosen model.
- [ ] `attachmentsUpload` — [Staging](../../Bighelp/DirectHermes/OpenClawAttachments.swift). Check an image, a file and selected PDF pages. Verify submission isolation and refusal beyond the 16 MiB staging budget. The provider can impose lower limits.
- [ ] `skillsRead`, `pluginsRead`, `toolsetsRead`, `messagingPlatformsRead` — [Catalogs](../../Bighelp/DirectHermes/OpenClawCatalog.swift). Compare installed skills and content, installed plugin state, tool groups and channel status with the Gateway. A listed tool can still be denied in a chat.
- [ ] `systemStatus`, `filesRead` — [Health and workspace](../../Bighelp/DirectHermes/OpenClawWorkspace.swift). Check health and system information plus file listing and reads within the selected agent’s workspace. Verify traversal is refused.

## Optional Bighelp plugin

Follow the [installation and trust model](../../openclaw/README.md). This port targets a personal token-authenticated Gateway, the pinned companion library and eligible Bighelp chats. Verify each feature disappears or returns an explicit unavailable state without its required service. The [runtime](../../openclaw/runtime.mjs) registers the tools and hooks. The [worker](../../openclaw/companion/host.py) limits which routes are mounted.

- [ ] `cards`, `forms`, `cardTemplates` — Create a card from a template and submit its form. Repeat the submission, then try another session. Verify only the owner can consume the answer.
- [ ] `agentBoard`, `agentBoardFeedback`, `agentBoardGoalCategories`, `agentBoardFiles`, `agentBoardAnswers` — Save an idea, respond by ID, set its category, add a file and record feedback. Check isolation across agents. The worker’s activity history reflects events it receives.
- [ ] `phoneTools` — Verify the device handshake, permission request, operation, result and revocation on an iPhone. The [manifest](../../openclaw/openclaw.plugin.json) names the tools. Exercise an expired connection after a worker restart.
- [ ] `cloudNotifications` — Check enrollment, chat subscription, quiet hours and live activity delivery on a real device. A successful capabilities response alone does not confirm delivery.

## Partial support

A narrower behavior, incomplete UI path or separate feature gate remains. Include these limits in any release assessment.

- [ ] `profilesCreate`, `profilesEdit`, `agentDefaultsEdit` — [Agent configuration](../../Bighelp/DirectHermes/OpenClawWorkspace.swift) supports restricted creation and agent file changes. Description, avatar and placement can be local to Bighelp. Check another device before assuming synchronization. [Default model writes](../../Bighelp/DirectHermes/OpenClawModels.swift) require administrative access and policy confirmation.
- [ ] `canonicalAgentChat`, `sessionsRead`, `sessionsEdit` — [Catalog](../../Bighelp/DirectHermes/OpenClawSessions.swift) selects direct chats and uses a dedicated Bot Chat key. Check first launch, archived rows, pin, unread, rename and delete with the proper scope. Search covers titles and previews. Arbitrary hide and Bot Chat reassignment are restricted.
- [ ] `sessionsFork` — [Branching](../../Bighelp/DirectHermes/OpenClawControls.swift) verifies a full transcript or forks immediately before a later user entry. Check response boundaries and decline unsupported checkpoints. Earlier forks use OpenClaw dashboard keys without companion tools. A turn can still be settling after the last visible text. If the Gateway refuses to fork an active chat, wait for it to finish before retrying.
- [ ] `slashCommands` — [Command list](../../Bighelp/DirectHermes/OpenClawGateway.swift) and [chat dispatch](../../Bighelp/DirectHermes/OpenClawChat.swift) map name and description. Verify command arguments and aliases individually. Hermes-specific commands and skill metadata can differ.
- [ ] `schedulesRead`, `schedulesEdit`, `schedulesRun` — [Cron](../../Bighelp/DirectHermes/OpenClawSchedules.swift) binds jobs and recent runs to an agent. Check time zones and conflicting revisions. Writes and manual triggers target manageable isolated agent turns with local results. External delivery, scripts and shared-session jobs stay in OpenClaw.
- [ ] `projectsRead` — [Project lookup](../../Bighelp/DirectHermes/OpenClawCatalog.swift) maps supported project and folder metadata. Verify a configured repository and a folder with no association.
- [ ] `attachmentsDownload`, `generatedMedia` — The [optional media worker](../../openclaw/companion/media.py) checks recent reply references or phone save grants. Test a full-line MEDIA path and an unrelated path. Recent history and attachment IDs are bounded. Neither name has an independent Gateway grant.
- [ ] `approvalsRead`, `approvalsRespond` — [Prompts](../../Bighelp/DirectHermes/OpenClawPrompts.swift) cover ordinary pending exec requests for attached chats. Check one-time approval, denial, expiry and resolution on another client. Permanent grants, specialized scopes, plugin decisions and Hermes approval history are outside this path.
- [ ] `clarificationRespond`, `batchClarification` — [Questions](../../Bighelp/DirectHermes/OpenClawPrompts.swift) support ordinary single and batch questions, choice values, multi-select and cancel. Batch uses the clarification path without its own capability grant. Secrets, desktop handoffs and resource inputs need another client.
- [ ] `subagentsRead`, `subagentTail`, `subagentStop`, `subagentSteer` — [Helpers](../../Bighelp/DirectHermes/OpenClawSubagents.swift) require a working child with verified parent lineage. Controls require an unambiguous active run. Test a real spawned helper, a changed run and an unrelated child. Continuous lifecycle mirroring needs separate verification.
- [ ] `liveVoice` — [Optional voice routes](../../openclaw/companion/host.py) require opt-in and provider credentials. Verify OpenAI or Gemini signaling on device. Codex subscription routing and transcript writes are omitted.
- [ ] `usageRead`, `logsRead`, `memoryRead`, `mcpServersRead`, `configRead` — [Usage and model defaults](../../Bighelp/DirectHermes/OpenClawModels.swift) and [diagnostics](../../Bighelp/DirectHermes/OpenClawCatalog.swift) expose selected fields. Verify per-agent usage, the redacted host log tail, memory status, MCP names and transport. Do not assume a complete provider quota report or raw host configuration.
- [ ] `memoryEdit` — [Core file editor](../../Bighelp/DirectHermes/OpenClawCoreFiles.swift) can conditionally write MEMORY.md with administrative permission. Check stale hashes. General memory provider administration and a standalone edit grant remain absent.
- [ ] `projectsEdit` — [Project registration](../../Bighelp/DirectHermes/OpenClawProjects.swift) supports existing POSIX folders and rename with administrator permission. Registration is Gateway-wide. Selection is local to the agent and connection. Archive, restore and description changes remain unavailable.
- [ ] `voiceOutput` — [Read aloud](../../Bighelp/DirectHermes/OpenClawSpeech.swift) uses the Gateway-wide voice and buffered clips from `tts.speak`. Check the socket size limit and playback with a configured voice. Per-agent voice configuration remains unavailable.
- [ ] `agentToday`, `agentTodayDetail` — [Today](../../Bighelp/DirectHermes/OpenClawToday.swift) reads scoped helpers and recent scheduled runs. Verify parent identity and redaction. Command history, deleted jobs and older runs of a reused helper are excluded.
- [ ] `webhooksRead`, `keysRead` — [Gateway and provider status](../../Bighelp/DirectHermes/OpenClawModels.swift) shows [incoming hook configuration](https://docs.openclaw.ai/gateway/config-hooks) and [provider sign-in status](https://docs.openclaw.ai/gateway/protocol/operator-methods) per agent. The Gateway shares one hook configuration. The view omits tokens, templates, destinations and account details. Compare two different bots and a missing or expired provider. This view cannot confirm delivery or model availability.

## Gaps

No matching end-to-end capability was identified in the [Gateway manifest](../../Bighelp/DirectHermes/OpenClawGateway.swift) and [plugin routes](../../openclaw/companion/host.py). Verify unavailable states and check that unsupported mutations never report success.

- [ ] `profilesClone` — Profile cloning and credential mirroring.
- [ ] `sessionWorkspaceEdit`, `projectChangesRead`, `projectChangesEdit` — Workspace reassignment and the Git review and edit flow.
- [ ] `watchCompanion` — Dedicated Watch capability.
- [ ] `groupsRead`, `groupsCreate`, `groupsSend`, `groupsRename`, `groupsStop`, `groupsRetry`, `groupsApprove`, `groupsDisband`, `groupActivity`, `groupPersonContext` — Shared room execution, membership context, activity, recovery and approvals. The speaker hook alone cannot provide these.
- [ ] `dashboardRead`, `dashboardEdit`, `wikiRead`, `wikiEdit`, `wikiDisconnect` — Full dashboard and wiki lifecycle. Individual data sources can still populate parts of the UI.
- [ ] `skillsEdit`, `skillsImport`, `personalitiesRead`, `personalitiesEdit` — Skill administration, archive import and the personality catalog. OpenClaw’s `skills.update` switch applies to the whole Gateway. Using it for a single agent would change other agents too.
- [ ] `webhooksEdit`, `configEdit`, `keysEdit` — Webhook management, general configuration and credential administration.

## Evidence and maintenance

Review the [connection and chat tests](../../BighelpTests/OpenClawGatewayTests.swift), [workspace tests](../../BighelpTests/OpenClawWorkspaceTests.swift), [prompt tests](../../BighelpTests/OpenClawPromptTests.swift), [helper tests](../../BighelpTests/OpenClawSubagentTests.swift) and [plugin tests](../../openclaw/test/plugin.test.mjs). Fixtures exercise adapter behavior. Device pairing, live model responses, actual child runs, voice, delivery and Apple platform builds still require integration review.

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
