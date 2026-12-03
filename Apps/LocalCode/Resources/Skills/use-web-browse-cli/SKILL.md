---
name: use-web-browse-cli
description: Drive a WebKit browser with web-browse-cli. Open websites or local HTML, click, type, and fill forms, read the accessibility tree, DOM, and console, and capture screenshots. Use to test or visually check web pages being built, or for sites that need JavaScript, interaction, or a sign-in. To find or read a page's text, WebSearch and WebFetch are faster.
---

# Use the browser through web-browse-cli

Run `web-browse-cli` with the bash tool. Its tabs stay open between commands in this chat.
`web-browse-cli --help` lists the commands and `web-browse-cli help <command>` shows a
command's options. If it reports that browser commands require an app chat, the current
environment has no browser; tell the user instead of retrying.

## Work in a loop

```sh
web-browse-cli open localhost:5173
web-browse-cli snapshot
web-browse-cli run --code 'async tab => { await tab.playwright.getByLabel("Search").fill("lamps"); await tab.playwright.getByRole("button", {name: "Search"}).click(); }'
web-browse-cli snapshot
```

1. `open` a URL, a bare host such as `localhost:5173` or `example.com`, or a local HTML file.
2. Observe with `snapshot`. Add `--image` when how the page looks matters.
3. Act with `run`, building locators from the roles, names, and text the snapshot shows.
4. Observe again before the next step: actions change the page. When a click loads a new
   page, the command waits for it and its output gives the new `url` and `title`.

## Tabs and the user

`open` creates and selects a tab, `goto <url>` navigates the selected tab, `tabs` lists
them, and `close` closes the selected one. `--tab <id>` addresses another tab and selects
it; `tabs --tab <id>` switches tabs without acting on a page. A window the page opens becomes the selected tab and is listed under `openedTabs`; when
the page closes it, its opener is selected again.

The user can open a tab for you too, usually to sign in to a site with their own credentials
first. It becomes the selected tab, so commands reach it without `--tab`; run `tabs` to find
it when they mention one.

`reload` loads the selected tab again. When a page shows stale content, `reload --from-origin`
fetches the page and its scripts, styles, and images from their servers instead of the cache.
`clear-cache` empties the cache for every tab and keeps cookies and sign-ins; tabs that are
already open show fresh content once they reload.

`show` opens the live tab in a window in front of the user, which takes their attention, so
use it sparingly: when they need to sign in, solve a CAPTCHA, or choose a file, when a page
must be on screen to run, or to show them what you found. Tabs work without it. A tab whose
window is open has `shown: true` in the output and stays shown through `goto` and `reload`;
call `show` again only to bring that window back when a capture notes the page is paused. The tab keeps the user's changes after they close it. Tabs
belong to this chat and last while the app runs; cookies and the cache are shared by this
project's chats and kept between launches.

## Observe

`snapshot` prints the accessibility tree with `[ref=e5]` references; `--json` gives
structured nodes, `--boxes` adds bounds, and `--depth <n>` limits depth.
`locator("aria-ref=e5")` targets a ref from the latest snapshot when no role or name fits.
`dom` lists visible elements with bounds and `node_id`s. Both stop at 20000 characters and
say so under `notes`: raise `--max-chars`, lower `--depth`, or read one region with
`locator(...).ariaSnapshot()`. `console` returns console output, uncaught errors, failed
loads, and dialogs; `--clear` empties it after reading.

## Act with scripts

`run --code` takes an `async tab => …` function; its return value appears under `result`
in the JSON output. Save longer scripts in the selected project and pass `run --file <script.js>`.

```js
async tab => {
  const pw = tab.playwright;
  await pw.getByLabel("Email").fill("ada@example.com");
  await pw.getByRole("checkbox", { name: "Remember me" }).check();
  await pw.getByRole("button", { name: "Continue", exact: true }).click();
  await pw.getByRole("heading", { name: "Welcome" }).waitFor();
  return await pw.getByRole("status").innerText();
}
```

Locators follow Playwright: `getByRole`, `getByLabel`, `getByText`, `getByPlaceholder`,
`getByTestId`, and `locator`, narrowed with `filter`, `nth`, `first`, or `last`. They act
with `click`, `dblclick`, `hover`, `fill`, `clear`, `press`, `pressSequentially`, `check`,
`uncheck`, `selectOption`, `dragTo`, `setInputFiles`, and `waitFor`, and read with
`innerText`, `inputValue`, `getAttribute`, `isVisible`, `count`, and `ariaSnapshot`. Clicks
take Playwright's `button`, `clickCount`, `modifiers`, and `position` options. An action
waits up to 5 seconds for its element to be visible, enabled, not moving, and not covered
(`{timeout: ms}` changes that), and a command ends after 30 seconds, so split long flows
across commands.

Prefer locators. When only a screenshot shows where something is, `tab.playwright.mouse`
acts at its coordinates, one image pixel per CSS pixel: `move(x, y)`, `click(x, y)`,
`dblclick`, `down`, `up`, and `wheel(deltaX, deltaY)`. `tab.playwright.keyboard` has `press`,
`type`, `insertText`, `down`, and `up`; a key held with `down` applies to later clicks until
`up`. The mouse and keys held stay as they were between commands until the page navigates.

Keys use Playwright's names: `Enter`, `Tab`, `ArrowLeft`, `F5`, `Shift`, codes such as
`KeyA` and `Digit1`, and the characters a US keyboard types. In fields, arrows, Home, and
End move the caret (Shift selects, Alt or Control by word, Meta to the edge), Backspace and
Delete edit, and Control or Meta with A selects all; elsewhere, navigation keys scroll. A
key the client cannot carry out, such as copy or paste, fails after the page receives it.

`tab.playwright.evaluate(fn)` sees the DOM but not the page's JavaScript globals.
`tab.page.evaluate(fn, arg)` runs in the page's own world, like Playwright's
`page.evaluate`, so it can read application state; its argument and result must be
JSON-like. `tab.dom_cua.click({node_id})` and `scroll({node_id?, x?, y?})` act on `dom`
results.

## See the page

`screenshot` returns the viewport as a PNG in the bash response, one pixel per CSS pixel,
so `--boxes` coordinates map onto it; `--full-page` captures the whole document. A running
job delivers the image through `bash_wait` or `bash_status`. `--file <path.png>` saves the
PNG instead, and `--inline` with it also shows it. Models without image input receive text
only.

While the app is minimized or hidden, or the display sleeps, WebKit pauses its pages. Screenshots still work and
say so under `notes`, but `requestAnimationFrame` callbacks, and anything they draw, wait
until the window is visible again or `show` puts the tab on screen.

## When something does not work

Common errors and what to do:

- `Strict locator matched N elements`: add `exact: true`, a name, `filter`, or `nth()`.
- `Locator timed out waiting for…`: the element is missing, hidden, or disabled; observe
  again.
- `Locator timed out: the element is obscured by…`: dismiss the dialog, banner, or overlay
  that covers it.
- `The page navigated before the script finished`: the steps after the navigation did not
  run. End a script with the action that navigates.
- `Browser request timed out`: check the page before repeating an action that may have run.
- The web process ended: run the `goto` command the error gives.

Input is synthetic, so some pages need another route:

| You see | Do this |
| --- | --- |
| An action guarded by `confirm()` does nothing; `console` shows `confirm (dismissed)` | Dialogs are dismissed automatically. If the user asked for that action, run `await tab.page.evaluate(() => { window.confirm = () => true; })` before the click; replace `prompt` the same way. |
| A menu that opens on hover stays closed | CSS `:hover` never matches scripted pointers. Click its trigger, or read the item's `href` and `goto` it. |
| The snapshot shows `iframe [ref=…]` with nothing inside | Locators do not enter frames. Read the frame's `src` and `open` it. |
| A file input | `setInputFiles('path/in/project.pdf')` on the input or its label; pass an array for several files. |
| A button that should open a file picker does nothing; `console` shows `file chooser (dismissed)` | Pickers in hidden tabs are dismissed. Call `setInputFiles` on the page's file input (`locator('input[type=file]')`). If the user should pick the file, `show` the tab, then click the control again. |
| A control that ignores scripted clicks, typing, or `dragTo` | `show` the tab and ask the user to do that step. |
