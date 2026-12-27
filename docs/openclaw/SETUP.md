# Use OpenClaw and Hermes in Bighelp

This branch supports token-authenticated OpenClaw Gateway protocol 4. The integration was tested against OpenClaw 2026.12.21 on Linux. Apple builds and real-device review are pending. See the [capability checklist](COVERAGE.md) before relying on a particular workflow.

## Connect without a plugin

1. Start a personal OpenClaw Gateway with token authentication and a model configured for the default agent. Check the [remote access guide](https://docs.openclaw.ai/gateway/remote). Prefer a private network with TLS. Keep device pairing enabled.
2. On the first connection or in **Settings → Your computers → Add a computer**, pick **OpenClaw**. Pick **Hermes** for a Hermes dashboard. You can return to this choice before connecting.
3. Enter the Gateway address that the device can reach, including any required port or proxy prefix. For example, use `wss://gateway.example.com`. A bare address uses TLS. Use `ws://192.168.1.20:18789` only for an unencrypted Gateway on a trusted private network. The token and chat contents are readable to anyone who can observe unencrypted traffic. A loopback address on a phone points to the phone.
4. Paste the Gateway token in the sign-in field. Keep **Manage this Gateway** off for everyday use. When the Gateway asks to pair, review the new device on the owning computer with `openclaw devices list` and approve only the matching request with `openclaw devices approve <requestId>`. Retry in the same setup screen. See [device pairing](https://docs.openclaw.ai/cli/devices).
5. Open a bot, send a message and reopen its chat. No Hermes server, Python worker, Bighelp plugin, or OpenAI-compatible HTTP endpoint is required for this path.

The default pairing requests operator read, write, question and approval scopes. Management also requests `operator.admin`, which grants broad control of the Gateway. Enable it only for a trusted operator who needs administrative operations such as agent changes, editing bootstrap files or managing schedules. The Gateway may ask you to approve the expanded grant. The app stores the token, Ed25519 device key and management choice in that computer's device-local Keychain item. The app does not support OpenClaw password, delegated profile or pairing-code sign-in.

## Keep both computers connected

Add another computer and choose the other software. Use the computer menu or **Use this computer** in Settings to switch. In a mixed list the menu shows the software next to each name. The existing all-computers view can hold several connections while the app is open. The normal single-computer view can release an unused connection and reconnect with its own saved pairing.

Legacy computer records still open as Hermes. Each computer keeps its own credential, draft directory, chat identity, pending requests and capabilities. Changing the displayed name does not change the sign-in. Reauthentication reuses the saved software and device key. Removing an entry removes its local sign-in and drafts. Remove the pairing on the Gateway separately if the device should lose access.

## Which code runs

* [Connection](../../Bighelp/DirectHermes/OpenClawHandshake.swift) signs the server challenge before sending the token. The [per-socket adapter](../../Bighelp/DirectHermes/OpenClawGateway.swift) translates only recognized operations. It checks the negotiated protocol, granted role and method list. The original Hermes codec and sign-in paths remain available.
* [Chat](../../Bighelp/DirectHermes/OpenClawChat.swift) uses the built-in Gateway methods and completion events. The physical session ID and agent routing key are checked separately. A reset or a new socket requires fresh state. A socket-local ring cannot recover every transient event during a disconnect. The app does not automatically resend an uncertain turn.
* [Session discovery](../../Bighelp/DirectHermes/OpenClawSessions.swift) admits direct, operator-created chats, the main session and Bighelp chats. Channel conversations, background work and helper sessions stay outside the ordinary picker. Bot Chat uses a dedicated key for each agent. New ordinary chats use their creation intent as part of the key.
* [Management pages](../../Bighelp/WorkspaceManagement/NativeAdministrationPresentation.swift) use the selected agent for files, provider sign-in status, models and memory. Messaging, system and incoming hook settings are shared by the Gateway. Hook settings describe configuration only. They cannot confirm delivery. The skill browser is read-only because enabling a skill with `skills.update` affects other agents.
* The optional [Bighelp extras](../../openclaw/README.md) are for a personal token-authenticated Gateway. The plugin supports additional boards, cards, device and notification workflows. It checks authenticated requests under `/api/plugins/loopdy` on that Gateway. An absent route leaves the standard Gateway available. New Bighelp chats get the companion tools. An existing dashboard chat or a dashboard fork does not automatically inherit access.

## Review on a Mac

Use disposable hosts and fixture models. Keep tokens outside the repository, test logs and shared schemes. Follow the [chat checks](../DEVELOPMENT.md#chat-regression-checks).

* Run the OpenClaw unit suites and `IndependentHostScopeTests`. The mixed-host test uses identical display names to exercise selection, relaunch, removal, Keychain separation and the legacy default.
* For `DirectHermesLiveTests.testStockOpenClawCreateSendAndRecoverAfterReconnecting`, set `BIGHELP_ISOLATED_OPENCLAW` to the disposable HTTP loopback endpoint, `BIGHELP_ISOLATED_OPENCLAW_TOKEN` to its temporary token, and configure its local fixture model to return `BIGHELP_OPENCLAW_OK`. Run with no plugins installed. Run the existing isolated Hermes tests separately.
* Exercise both choices on first run and Add Computer. Switch while a reply streams, switch back, and verify the saved draft, history and pending approvals. Check an interrupted network, a revoked token, an unapproved device, denied administration and a cold relaunch.
* Install the optional plugin on the disposable Gateway. Confirm that a board entry created by a tool appears only for the correct agent, a device permission can be revoked, and a form cannot be answered by a different session. Disable the plugin and repeat ordinary chat. Test physical-device notifications, microphone and live voice separately.
