# Shared group chats on OpenClaw

Bighelp uses [OpenClaw's Gateway](https://docs.openclaw.ai/gateway/protocol) directly for individual chats. Native session folders organize conversations. The optional [Bighelp plugin](README.md) adds shared conversations with an ordered log, a roster, per-member turns and recoverable decisions. It registers one Gateway method, `bighelp.groups`. It opens no listener.

## Groups across computers

Connect the computers separately in Bighelp. On the computer where the group should appear, open New Group Chat, select a local bot, then expand another computer to select its bots. Use two to six bots in total. Return to that same home computer and device to reopen the group. A computer name or an agent name alone never identifies a participant.

For a group spanning Hermes and OpenClaw, Bighelp runs the conversation on this device and uses a fresh hidden chat on each addressed computer. An OpenClaw Gateway with permission to create, describe, hide, send to and abort sessions needs no plugin for this. Bighelp also uses this mode for single-computer groups on a stock OpenClaw Gateway with those permissions. Hermes-only groups keep their existing hosted and RoomLink behavior.

- Keep Bighelp open for replies. Select a bot with its unique `@handle` or address everyone. Each addressed bot receives recent messages from this group and the shared settings. Direct chat history and sign-in credentials stay separate.
- History and pending actions live in the home workspace on this device. Participating computers may retain their own hidden sessions, prompts and responses. Shared notes and the group purpose are editable. Automatic speaker selection and named leads require a hosted coordinator.
- Stop targets active sessions. On a switch or disconnect, cancellation is best effort. Reopening the room reconciles interrupted turns. Retry is offered for work that failed before dispatch or reported a failure. Uncertain work can be discarded without replaying it. Discarding cannot reverse actions on a computer.
- Simple permission requests can be denied or approved once. A response is bound to its participant and active attempt. Credentials and other private prompts cannot be answered in a shared group.

## Using a Gateway-hosted room

On a personal token-authenticated Gateway, pair Bighelp as the owner with read, write and approval scopes. Select two to six local agents in New Group Chat. Each hosted room belongs to one Gateway. Switching computers changes which rooms Bighelp can open.

- Use `@handle` for particular participants or `@everyone` for the whole group. The default gives everyone a turn.
- Set the purpose, shared notes and routing in Group Settings. A named lead or the automatic picker can nominate participants for unaddressed messages. The picker uses a separate [OpenClaw model completion](https://docs.openclaw.ai/plugins/sdk-runtime/models) with the purpose, roster and current message. Explicit mentions bypass it. Model calls can incur provider costs.
- The Gateway controls permission to choose an agent for the picker. On installations where the selected agent needs `plugins.entries.bighelp.llm.allowAgentIdOverride`, the operator can opt in to that permission. Bighelp leaves this setting alone. If permission is absent, the model is unavailable or its choice is invalid, a lead takes the turn directly and automatic routing falls back to everyone. The room log records the fallback.
- A separate native session handles each member turn. The prompt identifies the Gateway owner and participant, includes the roster and room settings, and supplies the latest user message with up to 31 earlier messages from this room. The owner identifies the authenticated personal Gateway account. It does not distinguish individual people sharing its credentials.
- Native exec decisions are limited to deny and allow once, subject to OpenClaw policy. Bighelp checks the live request, room, member, task, execution generation, session and active run before submitting a decision. More complex requests, such as those with review evidence or a proposed stream policy, stay in OpenClaw.
- Tool names and typing indicators are best-effort observations on the current connection. Tool arguments and results do not enter the activity feed.

## Gateway recovery and storage

The coordinator persists the room log, attempt state and idempotency receipts in a private `bighelp-rooms-<primary-agent>/rooms.sqlite3` under the Gateway state directory. Keep this directory outside agent workspaces. A disbanded room becomes a tombstone. Disbanding does not erase records or OpenClaw's native sessions and transcripts.

On a state or history read, Bighelp reconciles outstanding attempts against native run receipts or the matching session transcript. The Gateway can continue generation while Bighelp is disconnected. A confirmed failure can be retried with a new generation. An uncertain result can be discarded without resending it. Discarding an uncertain result does not undo actions already performed. Stop requests target the exact outstanding session and run.

Run `node --test test/rooms.test.mjs` from this directory for the isolated coordinator tests.
