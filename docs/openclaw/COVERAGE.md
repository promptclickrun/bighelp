# OpenClaw review checklist

The [Hermes inventory](README.md) defines 88 named capabilities. Each appears once below. This table counts implementation paths. The checkboxes describe independent review scenarios, including some that require a particular provider, device, or account.

The [Gateway adapter](../../Bighelp/DirectHermes/OpenClawGateway.swift) checks operator grants and advertised methods on each connection. The [app runtime](../../Bighelp/App/NativeWorkspaceRuntime.swift) also checks the installed [optional plugin](../../openclaw/README.md). An installation does not grant access by itself. The [Hermes inventory](README.md) covers additional endpoints, tools, hooks and integrations outside this list.

| Source review | Capabilities |
|---|---:|
| [Native Gateway](#native-gateway) | 52 |
| [Optional Bighelp plugin](#optional-bighelp-plugin) | 23 |
| [Native and optional extensions](#native-and-optional-extensions) | 13 |
| No implementation path identified | 0 |

## Native Gateway

Begin with a stock Gateway. Verify an ordinary pairing first, then check administrative operations with **Manage this Gateway**. A read-only user should be unable to send messages or change host settings.

- [ ] `profilesRead` — [Agent roster](../../Bighelp/DirectHermes/OpenClawWorkspace.swift). Check that the Gateway default maps to Bighelp’s default and switching accounts cannot reuse cached agent metadata.
- [ ] `sessionsCreate` — [Session creation](../../Bighelp/DirectHermes/OpenClawSessions.swift). Create a chat with an explicit model and folder. Retry the same creation intent and verify one durable session.
- [ ] `chatSend`, `chatQueue` — [Turns](../../Bighelp/DirectHermes/OpenClawChat.swift). Check streamed text, tool activity, final result, follow-up ordering and durable history after reconnect. Test a lost receipt without resending.
- [ ] `chatStop`, `chatSteer` — [Run controls](../../Bighelp/DirectHermes/OpenClawChat.swift). Stop only the intended run. Verify [steering](../../Bighelp/DirectHermes/OpenClawSteering.swift) with the active-only API enabled and disabled. Replace a target before dispatch and verify rejection. Lose a receipt and verify there is no second send.
- [ ] `modelsRead`, `sessionModelEdit`, `reasoningEdit` — [Model choices](../../Bighelp/DirectHermes/OpenClawModels.swift) and [session patch](../../Bighelp/DirectHermes/OpenClawControls.swift). Verify provider-qualified IDs, per-chat changes and readback against policies for the chosen model.
- [ ] `attachmentsUpload` — [Staging](../../Bighelp/DirectHermes/OpenClawAttachments.swift). Check an image, a file and selected PDF pages. Verify submission isolation and refusal beyond the 16 MiB staging budget. The provider can impose lower limits.
- [ ] `skillsRead`, `pluginsRead`, `toolsetsRead`, `messagingPlatformsRead` — [Catalogs](../../Bighelp/DirectHermes/OpenClawCatalog.swift). Compare installed skills and content, installed plugin state, tool groups and channel status with the Gateway. Open [Plugins](../../Bighelp/WorkspaceManagement/Capabilities/OpenClawPluginsView.swift) without administrator access. With a management pairing, toggle a bundled plugin and check readback. A listed tool can still be denied in a chat.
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
- [ ] `schedulesRead`, `schedulesEdit`, `schedulesRun` — [Cron](../../Bighelp/DirectHermes/OpenClawSchedules.swift). Exercise an isolated agent, shared event, script, command and advanced delivery. Review a paused job before running. Check conflicts, history and unchanged tool settings.
- [ ] `sessionWorkspaceEdit` — [Move a chat](../../Bighelp/Projects/MoveChatToProjectSheet.swift) to a Gateway-approved destination. Verify the checkout, retained work and old session identity. Try a busy chat.
- [ ] `approvalsRead`, `approvalsRespond` — [Prompt bridge](../../Bighelp/DirectHermes/OpenClawPrompts.swift) and [decision history](../../Bighelp/DirectHermes/OpenClawApprovalHistory.swift). Review scopes and full evidence, choose one of the advertised decisions, then verify a stale approval cannot be reused. Check both exec and plugin requests. Only explicit offers can grant permanent approval.
- [ ] `usageRead` — [Usage](../../Bighelp/DirectHermes/OpenClawUsage.swift). Compare daily, hourly, model and provider totals. Check timezone changes and a missing data interval.
- [ ] `mcpServersRead`, `configRead`, `configEdit` — [Gateway documents](../../Bighelp/DirectHermes/OpenClawAdministrationDocuments.swift). Browse [MCP servers](../../Bighelp/WorkspaceManagement/Capabilities/OpenClawMCPView.swift) with a standard pairing. Add, enable and remove a temporary server with management access. Review a full configuration change. Preserve server redaction markers and reject a stale revision.
- [ ] `agentToday`, `agentTodayDetail` — [Today](../../Bighelp/DirectHermes/OpenClawToday.swift). Check processes beyond the first twelve chats, older helper generations with verified parents, and paged routine runs including deleted jobs tied to the selected agent. Confirm command output is redacted.
- [ ] `clarificationRespond`, `batchClarification` — [Questions](../../Bighelp/DirectHermes/OpenClawPrompts.swift) and [inputs](../../Bighelp/Dashboard/OpenClawQuestionField.swift). Test independent text, choices, multi-select, line answers, a secure value, resources, a desktop request, cancellation and expiry. OpenClaw protocol 4 issues up to three questions per request. The app also handles larger batches up to its ten-question limit.

## Optional Bighelp plugin

Use the [installation guide](../../openclaw/README.md) on a personal token-authenticated Gateway. Verify each feature disappears or reports that it is unavailable without the matching service. OpenClaw continues to own sessions, models, agent turns and policy.

- [ ] `cards`, `forms`, `cardTemplates` — Create a card from a template and submit its form. Repeat the submission, then try another session. Verify only the owner can consume the answer.
- [ ] `agentBoard`, `agentBoardFeedback`, `agentBoardGoalCategories`, `agentBoardFiles`, `agentBoardAnswers` — Save an idea, respond by ID, set its category, add a file and record feedback. Check isolation across agents. The worker’s activity history reflects events it receives.
- [ ] `phoneTools` — Verify the device handshake, permission request, operation, result and revocation on an iPhone. The [manifest](../../openclaw/openclaw.plugin.json) names the tools. Exercise an expired connection after a worker restart.
- [ ] `cloudNotifications` — Check enrollment, chat subscription, quiet hours and live activity delivery on a real device. A successful capabilities response alone does not confirm delivery.
- [ ] `groupsRead`, `groupsCreate`, `groupsSend`, `groupsRename`, `groupsStop`, `groupsRetry`, `groupsApprove`, `groupsDisband`, `groupActivity`, `groupPersonContext` — [Room coordinator](../../openclaw/ROOMS.md). Test two agents, mentions, lead routing, shared notes, owner identity, approval, stop, retry and log recovery. For a room spanning computers, [Bighelp coordinates direct sessions](../../Bighelp/BotMode/CrossComputerRooms.swift). Test Hermes and OpenClaw together, including a switch and an interrupted delivery. This device-hosted path uses native chat on each computer.
- [ ] `wikiRead`, `wikiEdit`, `wikiDisconnect` — [Wiki](../../openclaw/companion/wiki.py). Connect an existing wiki folder within the agent’s workspace, search and preview it, then test a resumable save and conflict. Writes are opt-in. Disconnect revokes the grant and leaves the files intact.

## Native and optional extensions

Use the native feature first. Add the plugin for the specific extensions described here. A saved host determines its own features and credentials.

- [ ] `profilesEdit`, `profilesClone`, `personalitiesRead`, `personalitiesEdit` — [Agent files and policies](../../Bighelp/DirectHermes/OpenClawAgentFeatures.swift). Save a name and a role independently on a bot with no vibe or instructions. Check a configured agent’s name on the Gateway and an unnamed agent’s display alias after reconnecting. Clone instructions and memory through the Gateway, optionally copying model and tool policies. [Host-side copying](../../openclaw/agent-copy.mjs) adds individually reviewed local credentials, workspace skills and private direct-chat history. The active personality lives in SOUL.md. [Shared settings](../../openclaw/preferences.mjs) synchronize the library, profile text, list placement and avatar. Test a competing save.
- [ ] `sessionsFork` — [Branching](../../Bighelp/DirectHermes/OpenClawControls.swift). Use native completed turns and pre-user checkpoints. Test an intervening message through the authenticated transcript extension. Confirm the parent's history is unchanged. A native dashboard fork can use Bighelp tools when its private Bighelp ancestry is verified.
- [ ] `projectsEdit` — [Folder groups](../../Bighelp/DirectHermes/OpenClawProjectFolders.swift). Register, rename and remove a project using OpenClaw. Group folders, change primary, archive and restore. Verify independent registrations stay intact and optional shared metadata appears on another connection.
- [ ] `projectChangesRead`, `projectChangesEdit` — [Project Git](../../Bighelp/DirectHermes/OpenClawProjectGit.swift) and [checkout operations](../../openclaw/companion/project_git.py). Test native diffs, draft publication with a verified GitHub identity and lossless manual worktree removal. Check local stage, unstage, discard, commit and switch against a stale review. Use an explicitly approved repository and branch for push.
- [ ] `liveVoice`, `voiceOutput` — [Talk](../../Bighelp/DirectHermes/OpenClawTalk.swift) and [read aloud](../../Bighelp/DirectHermes/OpenClawSpeech.swift). Select a voice and speech model per agent. Check cancellation, captions and call cleanup when switching computers. Native Talk uses Gateway WebRTC. The worker handles the Gemini token exchange and older hosts. Shared speech settings use the same optional preferences service.
  - Read aloud (`/api/audio/speak`) sends a reply a few sentences at a time to `tts.speak`, or `talk.speak` for a bot with its own voice, and joins the WAV or MP3 clips into the one clip the app plays (at most 8 MiB, so a long reply in WAV stops there). Read a 3,000-character reply and check that the connection stays up. A bot's own voice needs a Talk speech provider (`talk.provider`); without one it speaks with the Gateway's voice.
  - Hermes' warm-up (`/api/audio/tts-lease`) answers from `tts.status`. On a Gateway with no configured speech provider a voice chat says so.
  - "Listens with: Computer" (`/api/audio/transcribe`) runs a [transcription Talk session](../../Bighelp/DirectHermes/OpenClawTranscription.swift): the recording goes as 8 kHz µ-law and the words come back on `talk.event`. It needs a streaming transcription provider key or an audio model in `tools.media.models` on the Gateway.
  - Live voice is offered only when `talk.catalog`, asked for the model the call will use, says the Gateway can start it. When it can't, the status says which of the two GPT-Live choices it could start (`reason`), and the call screen names the way out in OpenClaw's terms. A refused `talk.client.create` gets a fixed reason too. A Gateway that can't take calls from the app at all (no Talk, or a pairing that can't send) says so, without sending the person to the plugin or to Hermes.
  - On the call screen a cut-off reply's caption is cleared (`turn.cancelled`), and work the voice model asks the bot for shows as working until it ends: the Gateway runs it in the call's chat under a run ID it starts with `talk-`.
  - What is said in a Gateway-controlled call is saved in its chat by the Gateway, which sends a client that hasn't subscribed no event for it. The app's journal of spoken lines (`native.voice.transcript`, Hermes' `voice/transcript`) is answered by the adapter once `chat.history` holds the newest line, and the open chat then reads them. Say a sentence in a call and check it shows in the chat behind the call without reopening it. A Gemini call's lines belong to the optional plugin.
  - Settings › Voice and a bot's Default Voice use the same store and screens as on Hermes, over [`OpenClawVoiceSettingsClient`](../../Bighelp/DirectHermes/OpenClawVoiceSettings.swift). It reads `tts.providers`, `talk.config` and `talk.catalog` (`voiceSetup`) and the bot's own choices, and writes `tts.setProvider` and the bot's voice and model. The speech provider is one choice for the whole Gateway; a bot's voice and model apply through Talk speech, so they show for the Talk provider only, and a bot that has them is shown that provider. Pick a provider, then a voice, and read a reply aloud; pick Default and check the Gateway's voice is back. Pick the on-device voice and check nothing changed on the Gateway. `tts.enable`, `tts.disable` and personas belong to OpenClaw's own channels and stay unmapped, and so do provider keys and the transcription provider, which are Gateway configuration.
- [ ] `logsRead` — [Diagnostics](../../Bighelp/DirectHermes/OpenClawAdministrationLogs.swift). Read the Gateway tail, then page a retained archive through the plugin. Check redaction and reject a replaced or unapproved file.
- [ ] `webhooksRead`, `webhooksEdit` — [Gateway configuration](../../Bighelp/DirectHermes/OpenClawAdministrationSettings.swift) owns incoming hooks, mappings and channel delivery. [Subscriptions](../../openclaw/administration.mjs) add signed outbound events. Register, pause and remove a test subscription. Verify revisions and delivery controls.

## Evidence and maintenance

See the [setup and acceptance guide](SETUP.md), [Gateway tests](../../BighelpTests/OpenClawGatewayTests.swift), [prompt tests](../../BighelpTests/OpenClawPromptTests.swift), [speech tests](../../BighelpTests/OpenClawSpeechTests.swift), [voice settings tests](../../BighelpTests/OpenClawVoiceSettingsTests.swift), [call tests](../../BighelpTests/OpenClawTalkTests.swift), [room tests](../../openclaw/test/rooms.test.mjs), [Git tests](../../openclaw/test/project_git_test.py) and [companion tests](../../openclaw/test/plugin.test.mjs). A Linux service fixture cannot validate Apple platform builds, paired Watch behavior, APNs delivery, microphone audio or interactive switching on an Apple device.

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
