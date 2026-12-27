# Shared group chats on OpenClaw

Bighelp uses [OpenClaw's Gateway](https://docs.openclaw.ai/gateway/protocol) directly for individual chats. Native session folders organize conversations. The optional [Bighelp plugin](README.md) adds shared conversations with an ordered log, a roster, per-member turns and recoverable decisions. It registers one Gateway method, `bighelp.groups`. It opens no listener.

## Using a room

On a personal token-authenticated Gateway, pair Bighelp as the owner with read, write and approval scopes. Select two to six local agents in New Group Chat. Each room belongs to one Gateway. Switching computers changes which rooms Bighelp can open. This integration does not pair remote room participants or implement Hermes RoomLink.

- Use `@handle` for particular participants or `@everyone` for the whole group. The default gives everyone a turn.
- Set the purpose, shared notes and routing in Group Settings. A named lead or the automatic picker can nominate participants for unaddressed messages. The picker uses a separate [OpenClaw model completion](https://docs.openclaw.ai/plugins/sdk-runtime/models) with the purpose, roster and current message. Explicit mentions bypass it. Model calls can incur provider costs.
- The Gateway controls permission to choose an agent for the picker. On installations where the selected agent needs `plugins.entries.bighelp.llm.allowAgentIdOverride`, the operator can opt in to that permission. Bighelp leaves this setting alone. If permission is absent, the model is unavailable or its choice is invalid, a lead takes the turn directly and automatic routing falls back to everyone. The room log records the fallback.
- A separate native session handles each member turn. The prompt identifies the Gateway owner and participant, includes the roster and room settings, and supplies the latest user message with up to 31 earlier messages from this room. The owner identifies the authenticated personal Gateway account. It does not distinguish individual people sharing its credentials.
- Native exec decisions are limited to deny and allow once, subject to OpenClaw policy. Bighelp checks the live request, room, member, task, execution generation, session and active run before submitting a decision. More complex requests, such as those with review evidence or a proposed stream policy, stay in OpenClaw.
- Tool names and typing indicators are best-effort observations on the current connection. Tool arguments and results do not enter the activity feed.

## Recovery and storage

The coordinator persists the room log, attempt state and idempotency receipts in a private `bighelp-rooms-<primary-agent>/rooms.sqlite3` under the Gateway state directory. Keep this directory outside agent workspaces. A disbanded room becomes a tombstone. Disbanding does not erase records or OpenClaw's native sessions and transcripts.

On a state or history read, Bighelp reconciles outstanding attempts against native run receipts or the matching session transcript. The Gateway can continue generation while Bighelp is disconnected. A confirmed failure can be retried with a new generation. An uncertain result can be discarded without resending it. Discarding an uncertain result does not undo actions already performed. Stop requests target the exact outstanding session and run.

Run `node --test test/rooms.test.mjs` from this directory for the isolated coordinator tests.
