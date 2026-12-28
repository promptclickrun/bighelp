# Agents' HTML apps

An agent can make an interactive app for the person: a small tool, a dashboard, a planner. The
agent writes the app as one HTML page. The chat shows a native card for the app, and **Open App**
shows the page full screen. The chat never draws the HTML, so a big app cannot slow the chat down.

The plugin feature is `native-html-apps-v1`. The plugin's side is in bighelp-plugin's
docs/HTML_APPS.md.

## How an app gets to the chat

1. The agent calls the plugin's `bighelp_show_app` tool with a title, a description and the HTML
   (or an HTML file it wrote). It can also give data for the app, and it can let the app send
   answers.
2. The plugin keeps the app on the computer and gives the agent a small `loopdy.card` to put in its
   answer, the same as other cards. The HTML is not in the answer.
3. The plugin accepts an app card only in a chat whose app says that it can show one: the speaker
   note's `renders` has `html_app` when the plugin lists the feature. Older bighelp apps never get
   the card. The agent is told to ask the person to update bighelp.

## The card

The card has one element, `html_app`, with these props:

| Prop | Value |
|---|---|
| `app_id` | `a_` and 32 lowercase hex digits |
| `description` | 1 to 240 characters |
| `sends_answers` | The app can send the person's answer to the agent |
| `live` | The app has data that can change while it is open |

The card's `title` is the app's title. An app is its card's only element. `HTMLAppCard` reads the
props, and the card validator uses the same reader, so a card that validates always opens.

`HTMLAppCardView` shows an icon, the title, the description, a "Sends answers" or "Live data" tag,
and **Open App**. After the person sent an answer from the app, the card says "You sent an answer".

### Shopping rows

Older clients require exactly four props. When the plugin offers both `native-html-apps-v1`
and `native-html-products-v1`, the chat lists `html_app_products` alongside `html_app` in
its speaker note. This session hint can become stale. Keep the four app props unchanged
and put optional `products` on the element alongside `props`. Older readers ignore this field
and can still open the app, even when replaying a message after a downgrade.

```json
"products": [
  {"title": "Canvas bag", "url": "https://shop.example/canvas", "price": "£39", "previous_price": "£45"},
  {"title": "Folding bag", "url": "https://store.example/folding"}
]
```

Each row needs a title (up to 160 Unicode scalars) and a public HTTPS product URL (up to 2,048,
subject to the card URL policy). The app shows the destination host and opens the URL only on tap.
Supply optional prices as localized display strings (up to 40 scalars each). A previous price
appears crossed out only alongside a current price. An optional `thumbnail_jpeg` is a base64 JPEG
(up to 8,192 encoded bytes) embedded in the message. Keep the whole card within 65,536 bytes.
No image request or separate cache is involved. Only include thumbnails suitable for chat history.

A standalone comparison uses one ordinary `text` element named `comparison`. The literal
in `props.value.literal` lists each title and price separated by “ — ”, one per line.
Older clients show this summary. New clients render matching `products` alongside `props`
as links with localized current and previous price labels. With previews off, only the
original reply remains for valid comparisons. Empty, malformed or mismatched metadata
leaves ordinary text. No page is created. Add `-test-products-only` to the demo below.

For cards with pages, disabling previews, an invalid title or URL, or too many rows leaves the original app card.
Missing images and prices leave the product link usable. The surrounding Markdown stays visible.
Try `-use-demo-fixtures -disable-demo-delays -test-html-apps -test-shopping-cards -start-chat` in Debug.


## The page

`HTMLAppScreen` shows the app full screen, with **Done**, the title, and "Live, updated 2:14 PM"
for an app with data. The ••• menu has **Reload**.

`HTMLAppWebView` loads the page from its own origin, `bighelp-app://<app id>/`, through a URL scheme
handler. bighelp renders what the agent made:

- The page can load any script, style, font, picture or API. bighelp does not limit sites or
  libraries.
- Each app has its own origin, so its storage is its own. All apps share one website data store,
  apart from the rest of bighelp's web views.
- A web link opens outside bighelp, and only when the person taps it. A link that a script clicks goes nowhere
  (`HTMLAppLinkTaps`). The page cannot replace itself with another site.
  Frames in the page load as the page asks.
- The camera and the microphone are refused. `alert` and `confirm` show as iOS alerts.
- The page follows the app's light or dark look through `prefers-color-scheme`. A page without a
  viewport tag gets `width=device-width`.

The phone keeps the last HTML of each app in Caches (`HTMLAppCache`, 40 apps). When the person opens
an app, bighelp sends the hash of its copy, and the plugin sends the HTML again only when it changed.
Away from the computer, the copy on the phone still opens.

## The page API

bighelp adds `window.bighelp` to the page before the page's own scripts run (`HTMLAppBridge`):

| Call | What it does |
|---|---|
| `await bighelp.getData()` | The app's latest data, or `null` |
| `bighelp.onData(fn)` | Calls `fn(data)` once when there is data, and again each time it changes while the app is open. Returns a function that stops it. |
| `await bighelp.sendAnswer(answer)` | Only for an app with `sends_answers`. `answer` is text, or an object of names with text, numbers, yes or no, or lists of text. bighelp shows the exact message and waits for **Send**. Returns `true` when sent, `false` when the person cancels. |
| `bighelp.close()` | Closes the app |

While a live app is open and bighelp is in front, bighelp reads the app's data every 5 seconds and
gives the page the data when it changes.

## Answers

An answer goes to the agent as the person's next message, through the chat's normal send path
(`ChatCardInteractionHandler.reply`), the same as a form answer. It steers a running turn, or waits
as a staged message while the chat has no connection.

An object answer reads like a form answer:

```
My answers to “Trip budget”:
- Travel: $1,100
- Food: $800
- Fun: $500
```

A text answer:

```
My answer from “Trip budget”:
Let's do the mountains.
```

The page cannot send a message by itself: the panel shows the message, and nothing goes until the
person taps **Send**.

## Routes

Both routes are reads, `POST /api/plugins/loopdy/native/html-apps/{operation}`:

- `html-apps/get` with `{"agentId", "appId", "knownSha256"?}` answers
  `{"app": {"appId", "title", "description", "sendsAnswers", "live", "revision", "updatedAt",
  "htmlSha256", "htmlBytes"}, "offset", "html", "nextOffset"}`. The page (up to 16 MB) comes in base64
  pieces of up to 2 MiB, so every answer fits the app's usual 4 MiB cap on one answer, whatever the page's
  size: a route that asked for more would be refused by the app before it was sent
  (`everyAppRoutesAnswerFitsTheHTTPSizeFence`). The app asks for each later piece with its `offset` and the
  page's `htmlSha256`, asks again for a piece that didn't come, and starts again on `409 app_changed` (the
  page changed while it loaded). It checks the size and the hash of the whole page. The page is left out
  when `knownSha256` is the same as `htmlSha256`.
- `html-apps/data` with `{"agentId", "appId"}` answers
  `{"appId", "data", "updatedAt", "dataSha256", "problem"}`. `problem` is `missing`, `invalid` or
  `too_large` when the data file cannot be read. Data is up to 1 MB.

`app_not_found` means the app is not this agent's, or is gone. A host without the feature makes the
app say to update the plugin.

## Demo and tests

Demo mode's computer (`DemoHTMLAppsClient`) answers in pieces of 1 KB, so demo mode loads every page
in several pieces, as a big page does. It has two sample apps: Trip budget, which sends answers,
and Garden watch, whose data changes every few seconds. `-test-html-apps` opens a chat with a card
for each. `HTMLAppTests` covers the card, the answer text, the routes, the pieces and the speaker note.
`HTMLAppsHostUITests` runs on a real, isolated Hermes with the plugin
(`Scripts/HostSignInMatrixProbe.py --modes apps --plugin <plugin checkout>`): the agent shows a page of
about 5 MB, the app loads it in pieces over HTTP, and the page's answer reaches the agent.
