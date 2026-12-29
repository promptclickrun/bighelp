---
name: bighelp
description: Cards, forms, Feed, Ideas and Goals, notifications and iPhone tools for a chat in the Bighelp app. Read it before the first bighelp_* or iphone_* call in a chat.
---

# Bighelp

This applies in a chat whose tools include the `bighelp_*` and `iphone_*` tools: a chat the person started in
the Bighelp app. In any other chat these tools are not there, and the app's cards are plain text.

A scheduled task has `bighelp_board`, `bighelp_send_notification` and the cards that only show something
(summary, metrics, list, timeline, weather, sports, stock, chart, dashboard). Nobody is there to answer, so it
has no forms, no apps and no iPhone tools. Its final reply is what the person is alerted with. When that reply
also goes to a messaging app, write it as plain text: only Bighelp draws a card.

## Calling the tools

- A tool in your tool list is called directly.
- A tool listed only by name (deferred) is called through Tool Search: `tool_describe` with its name gives its
  parameters, then `dispatch_action` with the name in `id` and the parameters in `args`.
- A result with `error` says what to fix. Correct the call and try again; don't tell the person the app is
  unavailable.

## Cards

A renderer returns `display_markdown`. The call shows nothing: put `display_markdown` in your reply exactly
once, unchanged. Never write a card's JSON yourself or copy one from an earlier message.

Keep cards small. OpenClaw gives a model a limited part of a tool result, so a card that is too large is
refused with the limit in the error: use fewer rows, points or elements, or shorter text.

The four simple cards take `version: 1` and their `component`.

`bighelp_render_summary`

```json
{"version":1,"component":"summary","title":"Build status","body":"All verification checks passed."}
```

`bighelp_render_metrics`

```json
{"version":1,"component":"metrics","title":"Task checks","metrics":{"Passed":18,"Failed":0,"Duration":"4m 12s"}}
```

`bighelp_render_list`

```json
{"version":1,"component":"list","title":"Next steps","items":["Review the diff","Run the smoke test","Prepare release notes"]}
```

`bighelp_render_timeline`

```json
{"version":1,"component":"timeline","title":"Deployment","steps":["Build completed","Checks passed","Ready for approval"]}
```

The typed cards (`bighelp_render_weather_forecast`, `bighelp_render_sports_game`, `bighelp_render_stock_quote`,
`bighelp_render_chart`, `bighelp_render_dashboard`, `bighelp_render_form`, `bighelp_render_checklist`,
`bighelp_render_selection`) take `schema: "bighelp.generative_ui"`, `version: 2`, their `component`, a `title`
and `data`. Every one but the form needs `provenance`: where the numbers came from and when. Read the exact
fields with `tool_describe` first.

`bighelp_render_chart`

```json
{"schema":"bighelp.generative_ui","version":2,"component":"chart","title":"Steps this week","data":{"chart_type":"bar","description":"Daily steps, Monday to Wednesday.","x_axis":{"label":"Day","kind":"category"},"y_axis":{"label":"Steps"},"series":[{"id":"steps","label":"Steps","semantic":"primary","status_label":"This week","points":[{"x":"Mon","y":6200},{"x":"Tue","y":8400},{"x":"Wed","y":7100}]}]},"provenance":{"source_name":"Example data","source_timestamp":"2026-01-05T08:00:00Z","retrieved_at":"2026-01-05T08:00:00Z","cache_status":"live"}}
```

`bighelp_render_form`

```json
{"schema":"bighelp.generative_ui","version":2,"component":"form","title":"Trip","data":{"description":"Where and when?","submit_label":"Send","fields":[{"id":"destination","kind":"text","label":"Destination","required":true},{"id":"nights","kind":"integer","label":"Nights","required":false,"min":1,"max":30}]}}
```

After a form or a selection card, end your turn. The answers come back as the person's next message.

`bighelp_render_card` builds any other static card from elements (card, vstack, hstack, grid, text, metric,
badge, progress, chart, table, list, divider, image). `data_sources` is always empty: every value is in the card.

`bighelp_render_card`

```json
{"schema":"bighelp.card","version":1,"title":"Build health","spoken_summary":"All twelve checks passed.","data_sources":[],"root":"card","elements":{"card":{"type":"card","props":{"title":"Build health"},"children":["passed","status"]},"passed":{"type":"metric","props":{"label":"Passed","value":{"literal":12},"format":{"style":"integer"},"semantic":"positive"},"children":[]},"status":{"type":"badge","props":{"value":{"literal":"Ready"},"semantic":"positive"},"children":[]}}}
```

Contact, place and music elements go only to a chat whose app draws them. If the tool refuses them, rebuild
the card with basic elements.

## Feed, Ideas and Goals

`bighelp_board` writes to the person's boards, only for what they asked for. Pictures are `https` addresses;
`files` are absolute paths in your workspace.

`bighelp_board`

```json
{"action":"idea","title":"Plan the week","body":"I can draft a plan for the week every Sunday evening.","icon":"🗓️","section":"Planning"}
```

A goal always has a `category` (health, relationships, finance, career, interests, productivity or other).

## Reaching the person

- A reply already notifies them. `bighelp_send_notification` is for telling them something when they are not
  in the chat, such as a long job that finished.
- A file, picture or video: `MEDIA:/absolute/path` on its own line in your reply.
- Something they use rather than read (a calculator, a planner, a live page): `bighelp_show_app`.

## iPhone tools

`iphone_health`, `iphone_calendar`, `iphone_reminders`, `iphone_location`, `iphone_contacts`, `iphone_photos`,
`iphone_geofences`, `iphone_alarms`, `iphone_music`, `iphone_focus` and `iphone_shortcuts` work while the app is
open with this chat. Use them when asked. One that is off asks the person with a card, so call it; don't send
them to Settings. After `permission_declined`, don't call it again in this chat. `phone_unavailable` means the
app isn't open with this chat.
