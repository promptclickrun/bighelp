import Foundation

/// Application-owned operations, not a list of arbitrary native RPC names.
/// Each transport maps these to fixed routes and feature-specific codecs.
enum WorkspaceOperation: String, CaseIterable, Sendable {
    case hostHealth = "host.health"
    case profilesList = "profiles.list"
    case profilesDescribe = "profiles.describe"
    case profilesGetAsset = "profiles.get_asset"
    case profilesSetAsset = "profiles.set_asset"
    case profilesSoulGet = "profiles.soul.get"
    case profilesSoulSet = "profiles.soul.set"
    case profilesCreate = "profiles.create"
    case profilesConfigure = "profiles.configure"
    case profilesClone = "profiles.clone"
    /// The petdex gallery and a pet's first frame, for avatars (Hermes desktop gateway).
    case petGallery = "pet.gallery"
    case petThumb = "pet.thumb"
    case sessionsList = "sessions.list"
    case nativeSessionList = "session.list"
    case nativeSessionActiveList = "session.active_list"
    case sessionHistory = "sessions.history"
    case sessionDetail = "sessions.detail"
    case sessionSearch = "sessions.search"
    case sessionCreate = "session.create"
    case sessionResume = "session.resume"
    case sessionActivate = "session.activate"
    case sessionTitle = "session.title"
    case sessionUpdate = "sessions.update"
    case sessionDelete = "sessions.delete"
    /// The socket's own edits of a saved chat. Current Hermes refuses the dashboard's edit routes for
    /// chats the app made over the socket, but takes these (`DirectHermesSessionEditor`).
    case sessionSetHidden = "session.set_hidden"
    case sessionArchive = "session.archive"
    case nativeSessionDelete = "session.delete"
    case sessionBranch = "session.branch"
    case sessionEvents = "session.events.since"
    case promptSubmit = "prompt.submit"
    case sessionInterrupt = "session.interrupt"
    case sessionSteer = "session.steer"
    case sessionQueue = "session.queue"
    case slashExecute = "slash.exec"
    case commandsCatalog = "commands.catalog"
    case modelOptions = "model.options"
    case workspaceConfigGet = "workspace.config.get"
    case workspaceConfigSet = "workspace.config.set"
    case workspaceConfigSchema = "workspace.config.schema"
    case workspaceConfigRawGet = "workspace.config.raw_get"
    case workspaceConfigRawSet = "workspace.config.raw_set"
    case configGet = "config.get"
    case configSet = "config.set"
    case agentDefaultsGet = "agent_defaults.get"
    case agentDefaultsSet = "agent_defaults.set"
    case scheduledTasksList = "scheduled_tasks.list"
    case scheduledTaskCreate = "scheduled_tasks.create"
    case scheduledTaskUpdate = "scheduled_tasks.update"
    case scheduledTaskDelete = "scheduled_tasks.delete"
    case scheduledTaskPause = "scheduled_tasks.pause"
    case scheduledTaskResume = "scheduled_tasks.resume"
    case scheduledTaskRun = "scheduled_tasks.run"
    case scheduledTaskDeliveryTargets = "scheduled_tasks.delivery_targets"
    case projectsList = "projects.list"
    case projectsGet = "projects.get"
    case projectsForCwd = "projects.for_cwd"
    case projectsCreate = "projects.create"
    case projectsUpdate = "projects.update"
    case projectsArchive = "projects.archive"
    case projectsSetActive = "projects.set_active"
    case projectsListDirectory = "projects.list_directory"
    case sessionWorkspaceMove = "session.workspace.move"
    case projectsGitCapabilities = "projects.git.capabilities"
    case projectsGitStatus = "projects.git.status"
    case projectsGitDiff = "projects.git.diff"
    case projectsGitPrepare = "projects.git.prepare"
    case projectsGitExecute = "projects.git.execute"
    case attachmentsUpload = "attachments.upload"
    case attachmentsResolve = "attachments.resolve"
    case attachmentsFetch = "attachments.fetch"
    /// The newest pictures and videos the agent sent or generated (plugin 2.15+).
    case attachmentsRecent = "attachments.recent"
    /// One file a Feed post carries, by post and place (plugin `native-agent-board-files-v1`).
    case attachmentsBoard = "attachments.board"
    case generatedMediaResolve = "generated_media.resolve"
    case approvalPending = "approval.pending"
    case approvalRespond = "approval.respond"
    case clarificationRespond = "clarify.respond"
    case subagentsList = "subagent.list"
    case subagentTail = "subagent.tail"
    case subagentInterrupt = "subagent.interrupt"
    case subagentSteer = "subagent.steer"
    case voiceSpeak = "voice.speak"
    /// Hermes' TTS warm-up (`/api/audio/tts-lease`), which installs a cloud voice's package on first use.
    case voiceWarm = "voice.warm"
    case groupsCapabilities = "groups.capabilities"
    case groupsList = "groups.list"
    case groupsCreate = "groups.create"
    case groupsState = "groups.state"
    case groupsSend = "groups.send"
    case groupsRename = "groups.rename"
    case groupsLog = "groups.log"
    case groupsDisband = "groups.disband"
    case groupsStop = "groups.stop"
    case groupsRetry = "groups.retry"
    /// Hermes' session path: end one member turn it lost track of (a host stopped mid-turn).
    case groupsDiscard = "groups.discard"
    case groupsApprove = "groups.approve"
    /// A group chat's purpose, shared notes and who answers a message that names nobody.
    case groupsContext = "groups.context"
    /// One more budget of rounds and messages for a discussion Hermes paused at its cap.
    case groupsContinue = "groups.continue"
    /// RoomLink, sent to the computer an agent lives on: a grant for that agent
    /// to join a room whose home is another computer.
    case groupsPeerInvite = "groups.peer.invite"
    /// RoomLink, sent to the room's home: register (and probe) one such grant.
    case groupsPeerRegister = "groups.peer.register"
    case dashboardLoad = "dashboard.load"
    case dashboardSetEventState = "dashboard.set_event_state"
    case dashboardDismissEvent = "dashboard.dismiss_event"
    case dashboardDismissEvents = "dashboard.dismiss_events"
    case skillsToolsList = "skills_tools.list"
    case skillsToolsGet = "skills_tools.get"
    case skillsToolsCreate = "skills_tools.create"
    case skillsToolsUpdate = "skills_tools.update"
    case skillsToolsImport = "skills_tools.import"
    case personalitiesList = "personalities.list"
    case usageSummary = "usage.summary"
    /// Per-model tokens, cache reads and the provider that billed them (`/api/analytics/models`).
    case usageModels = "usage.models"
    case logsList = "logs.list"
    case memoryGet = "memory.get"
    case toolsetsList = "toolsets.list"
    case pluginsList = "plugins.list"
    case mcpServersList = "mcp_servers.list"
    case messagingPlatformsList = "messaging_platforms.list"
    case webhooksList = "webhooks.list"
    case webhooksSetEnabled = "webhooks.set_enabled"
    case keysList = "keys.list"
    case keysSet = "keys.set"
    case systemStatus = "system.status"
    case filesList = "files.list"
    case filesRead = "files.read"
    /// Files the agent made or changed lately, newest first (plugin 2.15+).
    case filesRecent = "files.recent"
    case managedFilesCapabilities = "managed_files.capabilities"
    case managedFilesList = "managed_files.list"
    case managedFilesRead = "managed_files.read"
    case nativeContext = "native.context"
    case nativeVoiceStatus = "native.voice.status"
    case nativeVoiceOffer = "native.voice.offer"
    case nativeVoicePoll = "native.voice.poll"
    case nativeVoiceResult = "native.voice.result"
    case nativeVoiceClose = "native.voice.close"
    /// A call's finished lines, saved into its chat: only on plugins that list `native-voice-history-v1`.
    case nativeVoiceTranscript = "native.voice.transcript"
    /// The same routes, for Gemini Live: only on plugins that list `native-voice-gemini-v1`.
    case nativeVoiceGeminiStatus = "native.voice.gemini.status"
    case nativeVoiceGeminiOffer = "native.voice.gemini.offer"
    case cardsTemplatesList = "cards.templates.list"
    case cardsTemplatesInstall = "cards.templates.install"
    case cardsTemplatesRemove = "cards.templates.remove"
    case wikiRoots = "wiki.roots"
    case wikiConnect = "wiki.connect"
    case wikiResolve = "wiki.resolve"
    case wikiList = "wiki.list"
    case wikiRead = "wiki.read"
    case wikiSearch = "wiki.search"
    case wikiImage = "wiki.image"
    case wikiSaveBegin = "wiki.save.begin"
    case wikiSaveChunk = "wiki.save.chunk"
    case wikiSaveCommit = "wiki.save.commit"
    case wikiSaveStatus = "wiki.save.status"
    case wikiDisconnect = "wiki.disconnect"
    case groupActivityOpen = "groups.activity.open"
    case groupActivityPoll = "groups.activity.poll"
    case groupActivityClose = "groups.activity.close"
    case boardList = "board.list"
    case boardUpdate = "board.update"
    case boardMedia = "board.media"
    case boardActivity = "board.activity"
    case boardApprovals = "board.approvals"
    case boardIdentity = "board.identity"
    case boardRead = "board.read"
    case boardPromote = "board.promote"
    /// Let's do it on an idea, by its ID (plugin `native-agent-board-answers-v1`).
    case boardAccept = "board.accept"
    /// Adds, renames or removes one of the computer's goal categories (plugin `native-goal-categories-v1`).
    case boardCategories = "board.categories"
    case usageList = "usage.list"
    /// Hours of the day, messages and models per day for the Usage page (plugin, `native-usage-activity-v1`).
    case usageActivity = "usage.activity"
    case peopleSpeaking = "people.speaking"
    /// After a clone, link the new agent's exact copies of the default agent's plugins (plugin, `native-agent-plugin-links-v1`).
    case agentPluginsShare = "agents.plugins.share"
    /// Other agents' runs a chat started, and what they're doing (plugin, `native-agent-talk-v1`).
    case agentTalkRuns = "agents.talk"
    /// Whether another Hermes process is running a chat now, and stopping that run (plugin, `native-chat-activity-v1`).
    case chatActivity = "chat.activity"
    case chatStop = "chat.stop"
    /// A turn another process (the agent's gateway) runs in a chat, frame by frame (plugin, `native-chat-live-v1`).
    case chatLive = "chat.live"
    /// `message_agent` messages as the agents asked keep them (plugin, `native-agent-deliveries-v1`).
    case agentDeliveries = "agents.deliveries"
    /// What each agent's Bot Chat is doing, in one read (plugin, `native-agents-activity-v1`).
    case agentsActivity = "agents.activity"
    /// One agent's subagents, background commands and scheduled task runs today (plugin, `native-agents-today-v1`).
    case agentsToday = "agents.today"
    /// What one of those did: a subagent's steps and answer, a command's output, a routine run's output
    /// (plugin, `native-agents-today-detail-v1`).
    case agentsTodayDetail = "agents.today.detail"
    /// The computer's own desktop through its VNC server: whether it answers, and a ticket for the
    /// bridge (plugin, `native-computer-screen-v1`).
    case computerScreenStatus = "computer-screen.status"
    case computerScreenObserve = "computer-screen.observe"
    /// Hermes' marketplace facts for the catalog plugins and the ones this computer won't install
    /// (plugin, `native-marketplace-v1`).
    case marketplacePlugins = "marketplace.plugins"
    /// A bot's SOUL.md, USER.md, MEMORY.md and its active project's AGENTS.md, read and saved whole
    /// (plugin, `native-core-files-v1`).
    case coreFilesList = "core-files.list"
    case coreFilesRead = "core-files.read"
    case coreFilesWrite = "core-files.write"
    /// An agent's Bot Chat, made by Hermes itself as its own chat (plugin, `native-bot-chat-v1`). A chat the
    /// app makes over its socket is one Hermes replaces when another agent messages that agent.
    case botChatCreate = "bot-chat.create"
    /// A file over 8 MB sent in pieces (plugin, `native-uploads-v1`). The pieces themselves are raw
    /// request bodies (`DirectHermesBigFileChunks`), not operations.
    case uploadsStart = "uploads.start"
    case uploadsStatus = "uploads.status"
    case uploadsFinish = "uploads.finish"
    case uploadsDiscard = "uploads.discard"
    /// The voices (and models) a speech plugin such as Phonon offers an agent (plugin, `native-voice-catalog-v1`).
    case voiceCatalog = "voice-catalog"
    /// Teamwork: every agent told about the others (plugin, `native-team-v1`).
    case teamSettings = "team.settings"
    /// My Templates: bots saved as templates on the computer (plugin, `native-my-templates-v1`).
    case myTemplatesList = "my-templates.list"
    case myTemplatesSave = "my-templates.save"
    case myTemplatesDelete = "my-templates.delete"
    /// The app's own layout and bot settings for one person, kept on the computer so a reinstall or
    /// another device gets them back (plugin, `native-app-state-v1`).
    case appStateRead = "app-state.read"
    case appStateWrite = "app-state.write"
    /// Copies saved cards and addresses to more websites in an agent's vault, on the computer, so
    /// their numbers never come to the phone (plugin, `native-vault-link-v1`).
    case vaultLink = "vault.link"
    /// A skill folder (.zip) uploaded to an agent, written with Hermes' own checks (plugin, `native-skills-import-v1`).
    case skillsImport = "skills.import"
    /// Photo actions: an agent's settings, and drafts read from pictures that the person reviews
    /// before anything is written (plugin `native-image-drafts-v1`, docs/IMAGE_DRAFTS.md).
    case imageActionsGet = "image-actions.get"
    case imageActionsSave = "image-actions.save"
    case imageDraftsStates = "image-drafts.states"
    case imageDraftsSource = "image-drafts.source"
    case imageDraftsClaim = "image-drafts.claim"
    case imageDraftsFinish = "image-drafts.finish"
    case imageDraftsDiscard = "image-drafts.discard"
    case imageDraftsReopen = "image-drafts.reopen"
    /// Agents' HTML apps: an app's page and its latest data (plugin `native-html-apps-v1`, docs/HTML_APPS.md).
    case htmlAppsGet = "html-apps.get"
    case htmlAppsData = "html-apps.data"
    /// What an agent's browser shows: a running turn's page, and a saved result's picture (plugin
    /// `native-browser-previews-v1`, docs/BROWSER_PREVIEWS.md).
    case browserPreviewsLive = "browser-previews.live"
    case browserPreviewsPicture = "browser-previews.picture"
    /// Spaces: live panels on Today that a bot makes and a routine on the computer updates
    /// (plugin `native-spaces-v1`, docs/SPACES.md).
    case spacesList = "spaces.list"
    case spacesGet = "spaces.get"
    case spacesAdd = "spaces.add"
    case spacesUpdate = "spaces.update"
    case spacesRefresh = "spaces.refresh"
    case spacesDelete = "spaces.delete"
    /// Composio Connect in Hermes, for Settings › Connections › Composio Apps (plugin `native-composio-v1`).
    case composioStatus = "composio.status"
    case composioInstall = "composio.install"
    /// Instant alerts while bighelp is open (plugin, `native-live-alerts-v1`).
    case liveAlertsListen = "alerts.listen"
    case liveAlertsAck = "alerts.ack"
    case liveAlertsStop = "alerts.stop"
    /// Tells the host to stop (or resume) its own usage reports, from Settings › Device access
    /// (plugin, `native-host-telemetry-v1`).
    case telemetrySet = "telemetry.set"
    case providerSignInList = "provider-sign-in.list"
    case providerSignInStart = "provider-sign-in.start"
    case providerSignInStatus = "provider-sign-in.status"
    case providerSignInSubmit = "provider-sign-in.submit"
    case providerSignInCancel = "provider-sign-in.cancel"
    /// Workflows: stages run by agents on the host, with your sign-off (plugin `native-workflows-v1`).
    case workflowsStatus = "workflows.status"
    case workflowsList = "workflows.list"
    case workflowsGet = "workflows.get"
    case workflowsDraftSave = "workflows.draft.save"
    case workflowsValidate = "workflows.validate"
    case workflowsPublish = "workflows.publish"
    case workflowsBind = "workflows.bind"
    case workflowsArchive = "workflows.archive"
    case workflowsRunsStart = "workflows.runs.start"
    case workflowsRunsList = "workflows.runs.list"
    case workflowsRunsGet = "workflows.runs.get"
    case workflowsRunsEvents = "workflows.runs.events"
    case workflowsRunsControl = "workflows.runs.control"
    case workflowsRunsSignoff = "workflows.runs.signoff"
    case workflowsArtifactsRead = "workflows.artifacts.read"
    case workflowsTemplatesList = "workflows.templates.list"
    case workflowsTemplatesUse = "workflows.templates.use"
    /// Workflows editing (plugin `native-workflows-edit-v1`): your templates, pins, unarchive.
    case workflowsTemplatesSave = "workflows.templates.save"
    case workflowsTemplatesDelete = "workflows.templates.delete"
    case workflowsPin = "workflows.pin"
    case workflowsUnarchive = "workflows.unarchive"
    // Manual or scheduled (`native-workflows-trigger-v1`).
    case workflowsTriggerSet = "workflows.trigger.set"
    /// An agent's screen (Hermes 0.22 Bot Screen): its state, a still picture, a ticket to
    /// watch it, and who's in control.
    case displayStatus = "display.status"
    case displayStart = "display.start"
    case displayStop = "display.stop"
    case displayThumbnail = "display.thumbnail"
    case displayObserve = "display.observe"
    case displayLeaseAcquire = "display.lease.acquire"
    case displayLeaseRelease = "display.lease.release"
}
