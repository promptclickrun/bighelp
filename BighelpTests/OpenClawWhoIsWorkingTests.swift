import Foundation
import Testing
@testable import Bighelp

/// Who is working, and what changed, as a device that only watches an OpenClaw 2026.12.22 Gateway
/// learns it. Another device sent every message here. The lists, rows and frames were recorded from
/// a real Gateway; the socket sequence is removed and the folders are made-up paths.
@MainActor
struct OpenClawWhoIsWorkingTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    /// Reuse the recorded runs with the keys and classification of the native Main Chats.
    private static func asMain(_ recorded: String) -> String {
        recorded.replacingOccurrences(of: ":bighelp:bot-chat", with: ":main")
            .replacingOccurrences(of: #""isMain":false"#, with: #""isMain":true"#)
            .replacingOccurrences(of: #""classification":"direct""#, with: #""classification":"main""#)
    }

    /// `sessions.list {activeOnly: true}` with nothing running.
    static let idle = #"""
    {"ts":1798513107048,"path":"(multiple)","count":0,"totalCount":0,"limitApplied":200,"nextOffset":null,"hasMore":false,"owners":[],"defaults":{"modelProvider":"fake","model":"fake-model","contextTokens":120000,"agentRuntime":{"id":"auto","cloudPlacementSupported":false,"devicePlacementSupported":false,"source":"implicit"},"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","communication":{"send":"always","receive":"always"},"modelSelectionTarget":"session"},"sessions":[]}
    """#
    /// Both bots work in their Bot Chats: `main` in a command, `helper` writing.
    static let working = #"""
    {"ts":1798513109824,"path":"(multiple)","count":2,"totalCount":2,"limitApplied":200,"nextOffset":null,"hasMore":false,"owners":[{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"}],"defaults":{"modelProvider":"fake","model":"fake-model","contextTokens":120000,"agentRuntime":{"id":"auto","cloudPlacementSupported":false,"devicePlacementSupported":false,"source":"implicit"},"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","communication":{"send":"always","receive":"always"},"modelSelectionTarget":"session"},"sessions":[{"key":"agent:helper:bighelp:bot-chat","sessionModelRevision":"4L1UlKBm7TG1clFTG8QKRUMpr8KgTp2CXIiWuosGiO4","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"}},"createdAt":1798512181651,"kind":"direct","classification":"direct","agentId":"helper","isMain":false,"isDock":false,"isBackground":false,"displayName":"Bot Chat","hasMessages":true,"chatType":"direct","updatedAt":1798513108163,"archived":false,"pinned":false,"sidebarRoot":false,"unread":true,"lastInteractionAt":1798513107922,"lastActivityAt":1798513107922,"sessionId":"07d41ea7-a92f-49cc-b9dc-287e7858f982","lifecycleRevision":"e729f324-3a9b-4659-807e-5aa2279c4099","systemSent":true,"abortedLastRun":false,"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"inputTokens":20,"outputTokens":2,"usageReport":{"state":"available"},"effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"contextBudgetStatus":{"schemaVersion":1,"source":"pre-prompt-estimate","updatedAt":1798512202133,"provider":"fake","model":"fake-model","route":"fits","shouldCompact":false,"estimatedPromptTokens":17362,"contextTokenBudget":120000,"promptBudgetBeforeReserve":100000,"reserveTokens":20000,"effectiveReserveTokens":20000,"remainingPromptBudgetTokens":82638,"overflowTokens":0,"toolResultReducibleChars":0,"messageCount":1,"unwindowedMessageCount":1,"sessionId":"07d41ea7-a92f-49cc-b9dc-287e7858f982"},"snapshotAt":1798513109824,"status":"running","suppressErrorNotice":false,"startedAt":1798513107908,"totalTokens":776,"totalTokensFresh":true,"estimatedCostUsd":0,"activeModelProvider":"fake","activeModel":"fake-model","placement":{"state":"local","generation":0,"createdAtMs":1798512183081,"updatedAtMs":1798513108252,"stateChangedAtMs":1798512183081},"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":true,"activeRunIds":["ff5b2642-aa96-49ca-8f52-851d4bf5b169"],"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null},{"key":"agent:main:bighelp:bot-chat","sessionModelRevision":"0gysjTHWzD4alKoy4AbPXqaLirB1Qibl6n4g47cEt4o","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"}},"createdAt":1798512181584,"kind":"direct","classification":"direct","agentId":"main","isMain":false,"isDock":false,"isBackground":false,"displayName":"Bot Chat","hasMessages":true,"chatType":"direct","updatedAt":1798513107228,"archived":false,"pinned":false,"sidebarRoot":false,"unread":true,"lastInteractionAt":1798513107201,"lastActivityAt":1798513107201,"sessionId":"6308b05a-f3fb-4920-bc44-e79242b8de43","lifecycleRevision":"0ffb1e5a-29b3-4d17-9954-0a98fb0d026b","systemSent":true,"abortedLastRun":false,"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"inputTokens":10,"outputTokens":1,"usageReport":{"state":"available"},"effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"contextBudgetStatus":{"schemaVersion":1,"source":"pre-prompt-estimate","updatedAt":1798512226983,"provider":"fake","model":"fake-model","route":"fits","shouldCompact":false,"estimatedPromptTokens":5367,"contextTokenBudget":120000,"promptBudgetBeforeReserve":100000,"reserveTokens":20000,"effectiveReserveTokens":20000,"remainingPromptBudgetTokens":94633,"overflowTokens":0,"toolResultReducibleChars":0,"messageCount":18,"unwindowedMessageCount":18,"sessionId":"6308b05a-f3fb-4920-bc44-e79242b8de43"},"snapshotAt":1798513109824,"status":"running","suppressErrorNotice":false,"startedAt":1798513107201,"totalTokens":2537,"totalTokensFresh":true,"estimatedCostUsd":0,"childSessions":["agent:main:subagent:474cca2e-6dd0-4ba7-8b41-5ce554bceb9c"],"activeModelProvider":"fake","activeModel":"fake-model","placement":{"state":"local","generation":0,"createdAtMs":1798512182652,"updatedAtMs":1798513107827,"stateChangedAtMs":1798512182652},"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":true,"activeRunIds":["37069521-47e9-4119-a06e-f2e42e1c03df"],"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null}]}
    """#
    /// `main` answered and left a helper running.
    static let background = #"""
    {"ts":1798513136872,"path":"(multiple)","count":1,"totalCount":1,"limitApplied":200,"nextOffset":null,"hasMore":false,"owners":[{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"}],"defaults":{"modelProvider":"fake","model":"fake-model","contextTokens":120000,"agentRuntime":{"id":"auto","cloudPlacementSupported":false,"devicePlacementSupported":false,"source":"implicit"},"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","communication":{"send":"always","receive":"always"},"modelSelectionTarget":"session"},"sessions":[{"key":"agent:main:subagent:ea6fcbde-b219-4daa-b048-c758ae6f6465","sessionModelRevision":"SGWOQgzrSrofNIwMhok0hajMDUxuGv5trrI6aiHpaVs","visibility":"shared","spawnedWorkspaceDir":"/home/sample/workspace","workspaceDir":"/home/sample/workspace","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":1,"subagentRole":"orchestrator","subagentControlScope":"children","createdVia":"spawn","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"}},"createdAt":1798513135062,"kind":"direct","label":"count the stock","classification":"subagent","agentId":"main","isMain":false,"isDock":false,"isBackground":true,"displayName":"count the stock","hasMessages":true,"updatedAt":1798513136038,"archived":false,"pinned":false,"sidebarRoot":false,"unread":false,"lastInteractionAt":1798513135061,"sessionId":"7db4a2a1-8daa-42f7-bfbc-4732e372b51e","lifecycleRevision":"6e78e1b6-91a6-4137-804a-6016fe6d659c","abortedLastRun":false,"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","fastMode":false,"effectiveFastMode":false,"effectiveFastModeSource":"session","fastAutoOnSeconds":60,"parentSessionKey":"agent:main:bighelp:bot-chat","effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":"auto","runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"snapshotAt":1798513136872,"status":"running","suppressErrorNotice":false,"subagentRunState":"active","hasActiveSubagentRun":true,"startedAt":1798513135180,"runtimeMs":864,"totalTokens":8258,"totalTokensFresh":true,"spawnedBy":"agent:main:bighelp:bot-chat","controlOwnerSessionKey":"agent:main:bighelp:bot-chat","activeModelProvider":"fake","activeModel":"fake-model","placement":{"state":"local","generation":0,"createdAtMs":1798513135795,"updatedAtMs":1798513135795,"stateChangedAtMs":1798513135795},"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":["agent:main:bighelp:bot-chat"],"hasActiveRun":true,"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null}]}
    """#
    /// A scheduled task of `main` runs.
    static let routine = #"""
    {"ts":1798513155608,"path":"(multiple)","count":1,"totalCount":1,"limitApplied":200,"nextOffset":null,"hasMore":false,"owners":[{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"}],"defaults":{"modelProvider":"fake","model":"fake-model","contextTokens":120000,"agentRuntime":{"id":"auto","cloudPlacementSupported":false,"devicePlacementSupported":false,"source":"implicit"},"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","communication":{"send":"always","receive":"always"},"modelSelectionTarget":"session"},"sessions":[{"key":"agent:main:cron:f4eb0b65-50fc-4445-b96d-d9605356b44c","sessionModelRevision":"ZvNo220TfCk_n-NJwas0sZNAD8gIIbiYNNyZeetduVg","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"createdVia":"cron","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"}},"createdAt":1798513151668,"kind":"direct","label":"Automation: Morning stock check","classification":"cron","agentId":"main","isMain":false,"isDock":false,"isBackground":true,"displayName":"Automation: Morning stock check","hasMessages":false,"updatedAt":1798513151599,"archived":false,"pinned":false,"sidebarRoot":false,"unread":false,"lastInteractionAt":1798513151599,"sessionId":"ef095aeb-81a3-43a1-835a-aa323a012b06","lifecycleRevision":"e2260fe6-5a12-47a7-b90b-3d32b24e9f80","systemSent":true,"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"hasAutomation":true,"effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"snapshotAt":1798513155608,"status":"running","totalTokensFresh":false,"activeModelProvider":"fake","activeModel":"fake-model","placement":{"state":"local","generation":0,"createdAtMs":1798513151760,"updatedAtMs":1798513151760,"stateChangedAtMs":1798513151760},"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":true,"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null}]}
    """#
    /// `helper` asked a question and waits.
    static let waiting = #"""
    {"ts":1798513169562,"path":"(multiple)","count":1,"totalCount":1,"limitApplied":200,"nextOffset":null,"hasMore":false,"owners":[{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"}],"defaults":{"modelProvider":"fake","model":"fake-model","contextTokens":120000,"agentRuntime":{"id":"auto","cloudPlacementSupported":false,"devicePlacementSupported":false,"source":"implicit"},"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","communication":{"send":"always","receive":"always"},"modelSelectionTarget":"session"},"sessions":[{"key":"agent:helper:bighelp:bot-chat","sessionModelRevision":"4L1UlKBm7TG1clFTG8QKRUMpr8KgTp2CXIiWuosGiO4","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"}},"createdAt":1798512181651,"kind":"direct","classification":"direct","agentId":"helper","isMain":false,"isDock":false,"isBackground":false,"displayName":"Bot Chat","hasMessages":true,"chatType":"direct","updatedAt":1798513169339,"archived":false,"pinned":false,"sidebarRoot":false,"unread":true,"lastInteractionAt":1798513169288,"lastActivityAt":1798513169288,"sessionId":"07d41ea7-a92f-49cc-b9dc-287e7858f982","lifecycleRevision":"e729f324-3a9b-4659-807e-5aa2279c4099","systemSent":true,"abortedLastRun":false,"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"usageReport":{"state":"unavailable"},"effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"contextBudgetStatus":{"schemaVersion":1,"source":"pre-prompt-estimate","updatedAt":1798512202133,"provider":"fake","model":"fake-model","route":"fits","shouldCompact":false,"estimatedPromptTokens":17362,"contextTokenBudget":120000,"promptBudgetBeforeReserve":100000,"reserveTokens":20000,"effectiveReserveTokens":20000,"remainingPromptBudgetTokens":82638,"overflowTokens":0,"toolResultReducibleChars":0,"messageCount":1,"unwindowedMessageCount":1,"sessionId":"07d41ea7-a92f-49cc-b9dc-287e7858f982"},"snapshotAt":1798513169562,"status":"running","suppressErrorNotice":false,"startedAt":1798513169278,"totalTokens":16630,"totalTokensFresh":true,"activeModelProvider":"fake","activeModel":"fake-model","placement":{"state":"local","generation":0,"createdAtMs":1798512183081,"updatedAtMs":1798513169374,"stateChangedAtMs":1798512183081},"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":true,"activeRunIds":["253a3c87-45c1-471e-8afb-aa3cc0236a6b"],"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null}]}
    """#
    /// `question.list` at that moment, on a device that did not send the message.
    static let question = #"""
    {"questions":[{"id":"ask_3bc38f23f26506af54e5eca41781a2f3","questions":[{"questionId":"color","header":"Color","question":"Which color?","options":[{"label":"Red","description":"warm"},{"label":"Blue"}],"isOther":true}],"agentId":"helper","sessionKey":"agent:helper:bighelp:bot-chat","runId":"253a3c87-45c1-471e-8afb-aa3cc0236a6b","createdAtMs":1798513169551,"expiresAtMs":1798514069551,"status":"pending"}]}
    """#
    /// The Bot Chat's row in the chat list while its command and its helper ran in the background.
    static let botChat = #"""
    {"key":"agent:main:bighelp:bot-chat","sessionModelRevision":"0gysjTHWzD4alKoy4AbPXqaLirB1Qibl6n4g47cEt4o","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"}},"createdAt":1798512181584,"kind":"direct","classification":"direct","agentId":"main","isMain":false,"isDock":false,"isBackground":false,"displayName":"Bot Chat","lastMessagePreview":"TOOL_DONE {\"status\":\"accepted\",\"childSessionKey\":\"agent:main:subagent:ea6fcbde-b219-4daa-b048-c758ae6f6465\",\"label\":\"count the stock\",\"runId\":\"4be747b0-8a12-4314-8ceb-fa82dbcbc4c9\",\"mode\":\"run\",\"expectsCompletionMessage\":true,\"context\":\"...","hasMessages":true,"lastAssistantMessage":{"text":"TOOL_DONE {\"status\":\"accepted\",\"childSessionKey\":\"agent:main:subagent:ea6fcbde-b219-4daa-b048-c758ae6f6465\",\"label\":\"count the stock\",\"runId\":\"4be747b0-8a12-4314-8ceb-fa82dbcbc4c9\",\"mode\":\"run\",\"expectsCompletionMessage\":true,\"context\":\"...","timestamp":1798513135272},"chatType":"direct","updatedAt":1798513135388,"archived":false,"pinned":false,"sidebarRoot":false,"unread":true,"lastInteractionAt":1798513134736,"lastActivityAt":1798513135272,"sessionId":"6308b05a-f3fb-4920-bc44-e79242b8de43","lifecycleRevision":"0ffb1e5a-29b3-4d17-9954-0a98fb0d026b","systemSent":true,"abortedLastRun":false,"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"inputTokens":20,"outputTokens":2,"usageReport":{"state":"available"},"lastRunId":"4af19a13-30ce-4a3b-af0d-890b59c46c81","effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"contextBudgetStatus":{"schemaVersion":1,"source":"pre-prompt-estimate","updatedAt":1798513134960,"provider":"fake","model":"fake-model","route":"fits","shouldCompact":false,"estimatedPromptTokens":6141,"contextTokenBudget":120000,"promptBudgetBeforeReserve":100000,"reserveTokens":20000,"effectiveReserveTokens":20000,"remainingPromptBudgetTokens":93859,"overflowTokens":0,"toolResultReducibleChars":0,"messageCount":32,"unwindowedMessageCount":32,"sessionId":"6308b05a-f3fb-4920-bc44-e79242b8de43"},"snapshotAt":1798513136876,"backgroundProcessCount":1,"status":"done","suppressErrorNotice":false,"hasActiveSubagentRun":true,"startedAt":1798513134964,"endedAt":1798513135365,"runtimeMs":401,"totalTokens":11,"totalTokensFresh":true,"estimatedCostUsd":0,"childSessions":["agent:main:subagent:474cca2e-6dd0-4ba7-8b41-5ce554bceb9c","agent:main:subagent:ea6fcbde-b219-4daa-b048-c758ae6f6465"],"placement":{"state":"local","generation":0,"createdAtMs":1798512182652,"updatedAtMs":1798513135352,"stateChangedAtMs":1798512182652},"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":false,"activeRunIds":[],"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null}
    """#
    static let runBegan = #"""
    {"type":"event","event":"agent","payload":{"runId":"37069521-47e9-4119-a06e-f2e42e1c03df","sessionKey":"agent:main:bighelp:bot-chat","sessionId":"6308b05a-f3fb-4920-bc44-e79242b8de43","agentId":"main","stream":"lifecycle","data":{"phase":"start","startedAt":1798513109652},"seq":3,"ts":1798513109652},"recipientProfileId":"gateway-owner"}
    """#
    static let toolBegan = #"""
    {"type":"event","event":"agent","payload":{"runId":"37069521-47e9-4119-a06e-f2e42e1c03df","stream":"item","data":{"itemId":"tool:call_fake_77","toolCallId":"call_fake_77","name":"exec","kind":"tool","phase":"start","title":"Exec","status":"running","meta":"fixture slow tool","commandBearing":true,"startedAt":1798513109805},"sessionKey":"agent:main:bighelp:bot-chat","agentId":"main","seq":8,"ts":1798513109805},"recipientProfileId":"gateway-owner"}
    """#
    static let runStopped = #"""
    {"type":"event","event":"chat","payload":{"runId":"37069521-47e9-4119-a06e-f2e42e1c03df","sessionKey":"agent:main:bighelp:bot-chat","agentId":"main","seq":10,"state":"aborted","stopReason":"rpc"},"recipientProfileId":"gateway-owner"}
    """#
    /// A stopped run's step ends after the run does.
    static let toolEnded = #"""
    {"type":"event","event":"agent","payload":{"runId":"37069521-47e9-4119-a06e-f2e42e1c03df","stream":"item","data":{"itemId":"tool:call_fake_77","toolCallId":"call_fake_77","name":"exec","kind":"tool","phase":"end","title":"Exec","status":"failed","meta":"fixture slow tool","commandBearing":true,"startedAt":1798513109805,"endedAt":1798513109872,"error":"Aborted: the run was stopped"},"sessionKey":"agent:main:bighelp:bot-chat","agentId":"main","seq":12,"ts":1798513109874},"recipientProfileId":"gateway-owner"}
    """#

    private func watcher(_ active: String, scopes: [String] = ["operator.read", "operator.write", "operator.approvals", "operator.questions"])
        throws -> OpenClawScriptedGateway {
        let scripted = try OpenClawScriptedGateway(
            methods: ["exec.approval.list", "plugin.approval.list", "question.list"], scopes: scopes)
        scripted.answer = { method, params in
            switch method {
            case "sessions.list":
                #expect(params["activeOnly"] == .boolean(true))
                return try OpenClawScriptedGateway.json(active)
            case "question.list": return try OpenClawScriptedGateway.json(active == Self.asMain(Self.waiting) ? Self.asMain(Self.question) : #"{"questions":[]}"#)
            case "exec.approval.list", "plugin.approval.list": return .array([])
            default: throw DirectHermesError.invalidResponse
            }
        }
        return scripted
    }

    private func states(_ scripted: OpenClawScriptedGateway, _ agents: [String] = ["default", "helper"]) async throws -> [Object] {
        let answer = try await scripted.gateway.botActivity(["agentIds": .array(agents.map(JSON.string))])
        return try #require(answer["agents"]?.array).compactMap(\.object)
    }

    @Test func aQuietComputerSaysEveryBotIsIdleInOneRead() async throws {
        let scripted = try watcher(Self.idle)
        #expect(try await states(scripted) == [["agentId": .string("default"), "state": .string("idle")],
                                               ["agentId": .string("helper"), "state": .string("idle")]])
        #expect(scripted.methods == ["sessions.list"])
    }

    @Test func aLegacyBotChatDoesNotReportMainChatActivity() async throws {
        let scripted = try watcher(Self.working)
        #expect(try await states(scripted).compactMap { $0["state"]?.string } == ["idle", "idle"])
        #expect(scripted.methods == ["sessions.list"])
    }

    @Test func aWorkingBotSaysWhichToolItIsIn() async throws {
        let scripted = try watcher(Self.asMain(Self.working))
        _ = try scripted.events(Self.asMain(Self.runBegan))
        _ = try scripted.events(Self.asMain(Self.toolBegan))
        #expect(try await states(scripted) == [
            ["agentId": .string("default"), "state": .string("working"), "tool": .string("terminal")],
            ["agentId": .string("helper"), "state": .string("working")]])
        // No chat was opened, resumed or read to learn it.
        #expect(Set(scripted.methods).isSubset(of: ["sessions.list", "exec.approval.list", "plugin.approval.list", "question.list"]))
        #expect(scripted.gateway.sessions.isEmpty)
        // The step ended with its run: the next turn must not start in the old tool.
        _ = try scripted.events(Self.asMain(Self.runStopped))
        _ = try scripted.events(Self.asMain(Self.toolEnded))
        #expect(try await states(scripted, ["default"]).first?["tool"] == nil)
    }

    @Test func aBotThatAsksAQuestionNeedsYou() async throws {
        let scripted = try watcher(Self.asMain(Self.waiting))
        #expect(try await states(scripted) == [["agentId": .string("default"), "state": .string("idle")],
                                               ["agentId": .string("helper"), "state": .string("waiting")]])
        // A pairing that may not answer questions is not told one waits: the bot reads as working.
        let reader = try watcher(Self.asMain(Self.waiting), scopes: ["operator.read"])
        #expect(try await states(reader, ["helper"]) == [["agentId": .string("helper"), "state": .string("working")]])
        #expect(reader.methods == ["sessions.list"])
    }

    @Test func delegatedOpenClawApprovalMarksOnlyTheCurrentOriginatingBotAsWaiting() async throws {
        let scripted = try OpenClawScriptedGateway(methods: ["openclaw.approval.list", "approval.resolve"],
                                                   scopes: ["operator.read", "operator.approvals"])
        scripted.answer = { method, _ in
            if method == "sessions.list" { return try OpenClawScriptedGateway.json(Self.asMain(Self.working)) }
            guard method == "openclaw.approval.list" else { throw DirectHermesError.invalidResponse }
            let expiry: JSON = .integer(Int(Date.now.timeIntervalSince1970 * 1_000) + 60_000)
            return .array([
                .object(["expiresAtMs": expiry, "request": .object(["sessionKey": .string("agent:main:main"),
                       "runId": .string("37069521-47e9-4119-a06e-f2e42e1c03df")])]),
                .object(["expiresAtMs": expiry, "request": .object(["sessionKey": .string("agent:helper:main"),
                       "runId": .string("not-the-active-run")])])])
        }
        #expect(try await states(scripted) == [["agentId": .string("default"), "state": .string("waiting")],
                                               ["agentId": .string("helper"), "state": .string("working")]])
        #expect(scripted.gateway.sessions.isEmpty)
    }

    @Test func workLeftRunningIsCountedWhileTheBotIsIdle() async throws {
        let scripted = try watcher(Self.background)
        // The chat list is what the app has already read: the Bot Chat's row counts its commands.
        _ = try scripted.gateway.remember(try #require(try OpenClawScriptedGateway.json(Self.botChat).object), profile: "default")
        let rows = try await states(scripted)
        #expect(rows.first == ["agentId": .string("default"), "state": .string("idle"),
                               "background": .object(["count": .integer(2), "title": .string("count the stock")])])
        #expect(rows.last == ["agentId": .string("helper"), "state": .string("idle")])
        let routine = try watcher(Self.routine)
        #expect(try await states(routine, ["default"]) == [["agentId": .string("default"), "state": .string("idle"),
            "background": .object(["count": .integer(1), "title": .string("Automation: Morning stock check")])]])
    }

    @Test func aBotThatIsNotOnThisComputerIsLeftOut() async throws {
        let scripted = try watcher(Self.idle)
        #expect(try await states(scripted, ["ghost", "default"]) == [["agentId": .string("default"), "state": .string("idle")]])
        await #expect(throws: WorkspaceClientError.self) { _ = try await scripted.gateway.botActivity([:]) }
    }
}

/// OpenClaw says a list changed only to a subscription that also carries every chat's rows and
/// messages, about ten times the traffic of the chats themselves. These frames come without one.
extension OpenClawWhoIsWorkingTests {
    /// A chat made on another device, on its first message.
    static let elsewhereBegan = #"""
    {"type":"event","event":"agent","payload":{"runId":"c2d2eadb-ea70-49ee-b097-71684a1cb20b","sessionKey":"agent:main:bighelp:6737114a-f1ba-4f74-b535-411b655da703","sessionId":"13d498d6-45c2-4c9e-aa01-01f13843f1cc","agentId":"main","stream":"lifecycle","data":{"phase":"start","startedAt":1798513170192},"seq":3,"ts":1798513170192},"recipientProfileId":"gateway-owner"}
    """#
    static let elsewhereModel = #"""
    {"type":"event","event":"agent","payload":{"runId":"c2d2eadb-ea70-49ee-b097-71684a1cb20b","sessionKey":"agent:main:bighelp:6737114a-f1ba-4f74-b535-411b655da703","sessionId":"13d498d6-45c2-4c9e-aa01-01f13843f1cc","agentId":"main","stream":"lifecycle","data":{"phase":"model","provider":"fake","model":"fake-model"},"seq":5,"ts":1798513170260},"recipientProfileId":"gateway-owner"}
    """#
    static let elsewhereEnded = #"""
    {"type":"event","event":"agent","payload":{"runId":"c2d2eadb-ea70-49ee-b097-71684a1cb20b","sessionKey":"agent:main:bighelp:6737114a-f1ba-4f74-b535-411b655da703","stream":"lifecycle","data":{"stopReason":"stop","aborted":false,"livenessState":"working","phase":"end","endedAt":1798513170304,"startedAt":1798513170192,"replayInvalid":false,"terminalReply":{"disposition":"visible","text":"ELSEWHERE"},"terminalReceipt":{"runId":"c2d2eadb-ea70-49ee-b097-71684a1cb20b","sessionId":"13d498d6-45c2-4c9e-aa01-01f13843f1cc","turnId":"c2d2eadb-ea70-49ee-b097-71684a1cb20b","requested":{"provider":"fake","model":"fake-model"},"effective":{"provider":"fake","model":"fake-model","responseModel":"fake-model"},"successfulToolNames":[],"sourceReplyDelivered":true,"rerouted":false,"terminalDisposition":"visible"},"executionSettled":true},"sessionId":"13d498d6-45c2-4c9e-aa01-01f13843f1cc","agentId":"main","seq":11,"ts":1798513170304},"recipientProfileId":"gateway-owner"}
    """#
    static let elsewhereFinal = #"""
    {"type":"event","event":"chat","payload":{"runId":"c2d2eadb-ea70-49ee-b097-71684a1cb20b","sessionKey":"agent:main:bighelp:6737114a-f1ba-4f74-b535-411b655da703","agentId":"main","seq":11,"state":"final","stopReason":"stop","message":{"role":"assistant","content":[{"type":"text","text":"ELSEWHERE"}],"timestamp":1798513170305,"openclawDisplayContent":[]}},"recipientProfileId":"gateway-owner"}
    """#
    static let cronInventory = #"""
    {"type":"event","event":"cron.inventory.changed","recipientProfileId":"gateway-owner"}
    """#
    static let cronStarted = #"""
    {"type":"event","event":"cron","payload":{"jobId":"f4eb0b65-50fc-4445-b96d-d9605356b44c","action":"started","runAtMs":1798513151583,"job":{"id":"f4eb0b65-50fc-4445-b96d-d9605356b44c","name":"Morning stock check","agentId":"main","enabled":true,"updatedAtMs":1798513150892,"state":{"nextRunAtMs":1798516750892,"runningAtMs":1798513151583}}},"recipientProfileId":"gateway-owner"}
    """#
    static let cronFinished = #"""
    {"type":"event","event":"cron","payload":{"jobId":"f4eb0b65-50fc-4445-b96d-d9605356b44c","action":"finished","status":"ok","completionStatus":"failed","delivered":false,"deliveryStatus":"not-delivered","deliveryError":"Channel is required (no configured channels detected). Run openclaw channels add to configure one, or pass --channel <channel> after enabling a channel. Use openclaw channels list --all to see available channel ids. Set delivery.channel explicitly or use a main session with a previous channel.","sessionId":"ef095aeb-81a3-43a1-835a-aa323a012b06","sessionKey":"agent:main:cron:f4eb0b65-50fc-4445-b96d-d9605356b44c:run:ef095aeb-81a3-43a1-835a-aa323a012b06","runId":"cron-request.fb0ec394-025e-490d-8938-e376d4c8dd58","runAtMs":1798513151583,"durationMs":12751,"nextRunAtMs":1798516750892,"model":"fake-model","provider":"fake","usage":{"input_tokens":10,"output_tokens":120,"total_tokens":130},"job":{"id":"f4eb0b65-50fc-4445-b96d-d9605356b44c","name":"Morning stock check","agentId":"main","enabled":true,"updatedAtMs":1798513164334,"state":{"nextRunAtMs":1798516750892,"lastRunAtMs":1798513151583,"lastDurationMs":12751,"lastRunStatus":"ok","lastStatus":"ok"}}},"recipientProfileId":"gateway-owner"}
    """#
    /// A background command was stopped.
    static let commandsChanged = #"""
    {"type":"event","event":"sessions.processes.changed","payload":{"sessionKey":"agent:main:bighelp:40326c27-42b0-4728-8c31-06075b4bf5b2","agentId":"main"},"recipientProfileId":"gateway-owner"}
    """#

    private func changes(_ scripted: OpenClawScriptedGateway, _ recorded: String) throws -> [String] {
        try scripted.events(recorded).filter { event in
            guard ["sessions.changed", "cron.changed"].contains(event.type) else { return false }
            // Hermes' own shape: for no chat, with nothing in it.
            #expect(event.sessionID == "" && event.payload.isEmpty && event.sequence == nil && event.parameters.isEmpty)
            return true
        }.map(\.type)
    }

    @Test func aChatStartedElsewhereRefreshesTheLists() async throws {
        let scripted = try OpenClawScriptedGateway(methods: [])
        // The app has never listed this chat: its first run says it exists.
        #expect(try changes(scripted, Self.elsewhereBegan) == ["sessions.changed"])
        #expect(try changes(scripted, Self.elsewhereModel).isEmpty)
        #expect(try changes(scripted, Self.elsewhereEnded).isEmpty)
        // As Hermes does after every run: the row's preview, time and unread mark moved.
        #expect(try changes(scripted, Self.elsewhereFinal) == ["sessions.changed"])
    }

    @Test func aRunInAChatTheAppListsRefreshesOnlyWhenItEnds() async throws {
        let scripted = try OpenClawScriptedGateway(methods: [])
        _ = try scripted.gateway.remember(try #require(try OpenClawScriptedGateway.json(Self.botChat).object), profile: "default")
        #expect(try changes(scripted, Self.runBegan).isEmpty)
        #expect(try changes(scripted, Self.toolBegan).isEmpty)
        #expect(try changes(scripted, Self.runStopped) == ["sessions.changed"])
        #expect(try changes(scripted, Self.toolEnded).isEmpty)
    }

    @Test func aHelpersRunsDoNotRefreshTheChatList() async throws {
        let scripted = try OpenClawScriptedGateway(methods: [])
        #expect(try changes(scripted, OpenClawSubagentTests.started).isEmpty)
        #expect(try changes(scripted, OpenClawSubagentTests.finished).isEmpty)
    }

    @Test func scheduledTasksAndStoppedCommandsSayTheyChanged() async throws {
        let scripted = try OpenClawScriptedGateway(methods: [])
        for frame in [Self.cronInventory, Self.cronStarted, Self.cronFinished] {
            #expect(try changes(scripted, frame) == ["cron.changed"])
        }
        #expect(try changes(scripted, Self.commandsChanged) == ["sessions.changed"])
    }
}

/// A notice makes the app read the chat list again. While a chat the app has open still works, the
/// end of that work will say it, so nothing in between does: a list read in the middle of a run is
/// one more chance for a row that says "running" to land after the run ended.
extension OpenClawWhoIsWorkingTests {
    static let steeredKey = "agent:main:bighelp:6f2d874e-1842-4d3c-a6b9-72598e6ab7eb"
    static let steeredFirstWords = #"""
    {"type":"event","event":"chat","payload":{"runId":"33a66778-a4be-40e1-a357-47737b25f102","sessionKey":"agent:main:bighelp:6f2d874e-1842-4d3c-a6b9-72598e6ab7eb","agentId":"main","seq":6,"state":"delta","deltaText":"slow0","message":{"role":"assistant","content":[{"type":"text","text":"slow0"}],"timestamp":1798513897984}},"recipientProfileId":"gateway-owner"}
    """#
    /// A steer has a run of its own, which ends at once and with no message while the reply goes on.
    static let steerRunEnded = #"""
    {"type":"event","event":"chat","payload":{"runId":"24519826-b028-4e20-b7b5-4d4e8ea3827e","sessionKey":"agent:main:bighelp:6f2d874e-1842-4d3c-a6b9-72598e6ab7eb","seq":1,"state":"final"},"recipientProfileId":"gateway-owner"}
    """#
    static let steeredFinal = #"""
    {"type":"event","event":"chat","payload":{"runId":"33a66778-a4be-40e1-a357-47737b25f102","sessionKey":"agent:main:bighelp:6f2d874e-1842-4d3c-a6b9-72598e6ab7eb","agentId":"main","seq":133,"state":"final","stopReason":"stop","message":{"role":"assistant","content":[{"type":"text","text":"slow0 slow1 slow2 slow3 slow4 slow5 slow6 slow7 slow8 slow9 slow10 slow11 slow12 slow13 slow14 slow15 slow16 slow17 slow18 slow19 slow20 slow21 slow22 slow23 slow24 slow25 slow26 slow27 slow28 slow29 slow30 slow31 slow32 slow33 slow34 slow35 slow36 slow37 slow38 slow39 slow40 slow41 slow42 slow43 slow44 slow45 slow46 slow47 slow48 slow49 slow50 slow51 slow52 slow53 slow54 slow55 slow56 slow57 slow58 slow59 slow60 slow61 slow62 slow63 slow64 slow65 slow66 slow67 slow68 slow69 slow70 slow71 slow72 slow73 slow74 slow75 slow76 slow77 slow78 slow79 slow80 slow81 slow82 slow83 slow84 slow85 slow86 slow87 slow88 slow89 slow90 slow91 slow92 slow93 slow94 slow95 slow96 slow97 slow98 slow99 slow100 slow101 slow102 slow103 slow104 slow105 slow106 slow107 slow108 slow109 slow110 slow111 slow112 slow113 slow114 slow115 slow116 slow117 slow118 slow119\n\nSTEERED_OK"}],"timestamp":1798513910141,"openclawDisplayContent":[]}},"recipientProfileId":"gateway-owner"}
    """#

    @Test func theListsWaitForTheEndOfAnOpenChatsWork() async throws {
        let scripted = try OpenClawScriptedGateway(methods: [])
        let chat = try scripted.gateway.remember(["key": .string(Self.steeredKey), "agentId": .string("main"),
            "sessionId": .string("cea27b17-3029-4d41-946b-442043b6a3f7")], profile: "default")
        chat.attached = true
        // Both send receipts belong to this conversation.
        for frame in [Self.steeredFirstWords, Self.steerRunEnded] {
            chat.own(try #require(try OpenClawScriptedGateway.json(frame).object?["payload"]?.object?["runId"]?.string))
        }
        #expect(try changes(scripted, Self.steeredFirstWords).isEmpty)
        #expect(try changes(scripted, Self.steerRunEnded).isEmpty)
        // A command of this chat changed while it still worked.
        var command = try #require(try OpenClawScriptedGateway.json(Self.commandsChanged).object)
        command["payload"] = .object(["sessionKey": .string(Self.steeredKey), "agentId": .string("main")])
        #expect(try scripted.events(.object(command)).isEmpty)
        #expect(try changes(scripted, Self.steeredFinal) == ["sessions.changed"])
        #expect(try scripted.events(.object(command)).map(\.type) == ["sessions.changed"])
    }
}
