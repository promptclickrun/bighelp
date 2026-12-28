# Browser previews

While an agent browses, its chat can show the page, read-only. When it finishes, pages it kept stay under its answer.
The plugin feature is `native-browser-previews-v1`; the plugin's side, with who can see which tab, is in
bighelp-plugin's docs/BROWSER_PREVIEWS.md.

## Live

`BrowserLiveModel` follows the running turn's first browser tool call (`ChatModel.browserLiveTarget`) while the chat is on
screen, and asks for its page every 2 seconds. It names the chat and the tool call, never only the agent.

- The card (`BrowserLiveCard`) sits under the turn's work, with a **Live** tag. A tap makes the picture bigger. Nothing in
  it can control the browser.
- A page that the computer keeps as text says "No picture of this page" with the site's name.
- Pictures are only in memory. The turn's end, another chat, another computer, or a failed read clears them.
- A group chat has no live preview. Its members' turns run in chats of their own.

## Saved

A `browser_result` card in the message holds the title, site, link, summary and up to five results. `BrowserResultCard`
says **Saved** and when, so it never passes for a live page. A tap opens the page itself. The answer's Markdown always
stays. A card whose text says something else than its result shows as an ordinary text card.

The picture comes from the computer by the result's ID, and stays in Caches (`BrowserPictures`, 60 pictures) so the card
keeps it away from the computer and after the tab closes.

## Link previews off

**Settings › Appearance › Chat layout › Link previews** also covers these. Off, there is no live preview, no picture is
read or fetched, and the ones on the device are erased. The saved card's facts and links stay.

## Routes

`browser-previews/live` and `browser-previews/picture` (`WorkspaceOperation.browserPreviewsLive`, `.browserPreviewsPicture`).
The speaker note lists `browser_result` in `renders` only when the plugin has the feature: earlier plugins take at most
eight names.

## Demo and tests

`-use-demo-fixtures -start-chat` with `-test-browser-results` (saved), `-test-browser-live` (a running turn's page) or
`-test-browser-live -test-browser-private` (one that stays text). `BrowserPreviewsTests` reads an answer that Hermes 1.0.3
delivered; `BrowserPreviewsUITests` covers the cards, light and dark, and previews off.
