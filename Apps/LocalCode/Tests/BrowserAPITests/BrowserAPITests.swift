import AppKit
import ArgumentParser
import Darwin
import Foundation
import WebKit
import WebSearch

@main
struct BrowserAPITests {
  static func main() throws {
    precondition(
      CommandLine.arguments.count == 4, "Pass runtime directory, fixture, and output directory")
    _ = NSApplication.shared
    let scripts = try BrowserScripts(directory: URL(fileURLWithPath: CommandLine.arguments[1]))
    let fixture = URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath()
    let output = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    // Two files with one name and different contents.
    let sameName = ["one", "two"].map { output.appendingPathComponent($0 + "/same.txt") }
    for (url, text) in zip(sameName, ["1", "twenty-one bytes long"]) {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: url)
    }
    try checkRequests(fixture: fixture)
    print("Verified request parsing and destination resolution.")
    let session = BrowserSession(scripts: scripts, dataStore: .nonPersistent())
    let silentPort = try silentServerPort()
    let cacheServer = try CacheServer()
    let resolvePath = { (path: String) -> (URL, URL)? in
      guard !path.hasPrefix("/forbidden/") else { return nil }
      let url = URL(fileURLWithPath: path).standardizedFileURL
      return (url, url.deletingLastPathComponent())
    }
    var queuedResult: Result<String, Error>?
    var done = false
    var failureMessage: String?
    var nodeId = ""
    var openerId = ""
    var popupId = ""
    var windowId = ""
    var cancelled = false
    var started = Date()
    let elapsed = { Date().timeIntervalSince(started) }
    let run: (String) -> [String] = { ["run", "--code", $0] }
    let cases: [(String, () -> [String], (Result<String, Error>) throws -> Void)] = [
      (
        "navigation and client bootstrap", { ["open", fixture.path] },
        { value in
          let result = try object(value)
          try expect((result["url"] as? String)?.hasSuffix("fixture.html") == true)
          openerId = result["id"] as! String
        }
      ),
      (
        "presents as Safari, with no host objects in the page's world",
        {
          run(
            "async tab => ({userAgent: navigator.userAgent, page: JSON.parse(document.documentElement.dataset.pageIdentity)})"
          )
        },
        { value in
          let result = try scriptResult(value) as! [String: Any]
          try expect(
            (result["userAgent"] as? String)?.hasSuffix(
              "(KHTML, like Gecko) \(SafariUserAgent.desktopApplicationName)") == true)
          let page = result["page"] as! [String: Any]
          try expect(page["webkit"] as? String == "undefined")
          try expect(
            page["consoleNative"] as? Bool == true && page["consoleName"] as? String == "log")
        }
      ),
      (
        "upstream role names and hidden exclusion",
        {
          run(
            "async tab => ({count: await tab.playwright.getByRole('button', {name:'Save profile',exact:true}).count(), label:await tab.playwright.getByLabel('Full name').getAttribute('id')})"
          )
        },
        { value in
          let result = try scriptResult(value) as! [String: Any]
          try expect(result["count"] as? Int == 1 && result["label"] as? String == "name")
          try expect(try object(value)["tab"] as? String == openerId)
        }
      ),
      (
        "controlled input, checkbox, select, and application submission",
        {
          run(
            "async tab => { await tab.playwright.getByLabel('Full name').fill('Liu Liu'); await tab.playwright.getByRole('checkbox', {name:'Enabled'}).check(); await tab.playwright.getByLabel('Country', {exact:true}).selectOption('ca'); await tab.playwright.getByRole('button', {name:'Save profile',exact:true}).click(); return JSON.parse(await tab.playwright.getByRole('status', {name:'Result'}).innerText()); }"
          )
        },
        { value in
          let result = try scriptResult(value) as! [String: Any]
          try expect(result["name"] as? String == "Liu Liu" && result["enabled"] as? Bool == true)
          try expect(result["country"] as? String == "ca" && result["inputEvents"] as? Int == 1)
        }
      ),
      (
        "strict locator rejects ambiguous actions",
        {
          run(
            "async tab => await tab.playwright.getByRole('button',{name:'Duplicate',exact:true}).click()"
          )
        },
        { value in
          try expect(try failure(value).localizedDescription.contains("Strict locator"))
        }
      ),
      (
        "disabled actions honor the Playwright timeout option",
        {
          run(
            "async tab => await tab.playwright.getByRole('button',{name:'Disabled',exact:true}).click({timeout:100})"
          )
        },
        { value in
          try expect(try failure(value).localizedDescription.contains("timed out"))
          // The five-second default would take far longer.
          try expect(elapsed() < 2)
        }
      ),
      (
        "shadow DOM and locator composition",
        {
          run(
            "async tab => {const input=tab.playwright.locator('#shadow').getByTestId('shadow-input'); await input.click(); await input.fill('Shadow'); return {value:await input.inputValue(),clicked:await input.getAttribute('data-clicked')};}"
          )
        },
        { value in
          let result = try scriptResult(value) as! [String: Any]
          try expect(
            result["value"] as? String == "Shadow" && result["clicked"] as? String == "yes")
        }
      ),
      (
        "ARIA snapshot with element refs",
        {
          ["snapshot", "--boxes", "--depth", "5"]
        },
        { value in
          let snapshot = try scriptResult(value) as! String
          try expect(snapshot.contains("Browser API fixture") && snapshot.contains("[ref="))
          try expect(snapshot.contains("[box=") && (try object(value)["notes"]) == nil)
        }
      ),
      (
        "viewport DOM and qualified node IDs", { ["dom"] },
        { value in
          let dom = try scriptResult(value) as! [String: Any]
          let nodes = dom["nodes"] as! [[String: Any]]
          nodeId =
            nodes.first(where: { $0["name"] as? String == "Replace control" })!["node_id"]
            as! String
          try expect(nodeId.contains(":"))
          // Compact entries: no unnamed containers repeating the page text, short text fields.
          try expect(nodes.allSatisfy { ($0["text"] as? String)?.count ?? 0 <= 121 })
          try expect(
            !nodes.contains { $0["role"] as? String == nil && $0["name"] as? String == "" })
        }
      ),
      (
        "DOM node click and re-render",
        {
          run(
            "async tab => { await tab.dom_cua.click({node_id:\(literal(nodeId))}); return await tab.playwright.getByRole('button',{name:'Replacement control'}).count(); }"
          )
        },
        { value in
          let result = try scriptResult(value)
          try expect(result as? Int == 1)
        }
      ),
      (
        "detached ref rejects action",
        { run("async tab => await tab.dom_cua.click({node_id:\(literal(nodeId))})") },
        { value in _ = try failure(value) }
      ),
      (
        "query and inspection", { ["inspect", "#name"] },
        { value in
          let result = try scriptResult(value) as! [String: Any]
          try expect(
            result["value"] as? String == "Liu Liu" && result["role"] as? String == "textbox")
        }
      ),
      (
        "viewport PNG at one pixel per CSS pixel",
        { ["screenshot", "--file", output.appendingPathComponent("viewport.png").path] },
        { value in
          let result = try object(value)
          let data = try Data(contentsOf: URL(fileURLWithPath: result["file"] as! String))
          let bitmap = NSBitmapImageRep(data: data)!
          try expect(bitmap.pixelsWide == 1100 && bitmap.pixelsHigh == 850)
        }
      ),
      (
        "full-page PNG",
        {
          ["screenshot", "--file", output.appendingPathComponent("full.png").path, "--full-page"]
        },
        { value in
          let result = try object(value)
          let bitmap = NSBitmapImageRep(
            data: try Data(contentsOf: URL(fileURLWithPath: result["file"] as! String)))!
          try expect(bitmap.pixelsHigh > 1500)
          let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh - 60)!
            .usingColorSpace(.deviceRGB)!
          try expect(color.blueComponent > color.redComponent + 0.3)
        }
      ),
      (
        "screenshot file outside the permitted directories",
        { ["screenshot", "--file", "/forbidden/shot.png"] },
        { value in
          try expect(
            try failure(value).localizedDescription.contains("outside the permitted directories"))
        }
      ),
      (
        "text snapshot stops at the character budget", { ["snapshot", "--max-chars", "300"] },
        { value in
          try expect((try scriptResult(value) as! String).count <= 300)
          try expect(
            (try object(value)["notes"] as? [String])?.first?.contains("--max-chars") == true)
        }
      ),
      (
        "structured snapshot stops at the character budget",
        { ["snapshot", "--json", "--max-chars", "300"] },
        { value in
          let nodes = try scriptResult(value)
          try expect(
            String(decoding: try JSONSerialization.data(withJSONObject: nodes), as: UTF8.self)
              .count < 400)
          try expect((try object(value)["notes"] as? [String])?.isEmpty == false)
        }
      ),
      (
        "DOM listing stops at the character budget", { ["dom", "--max-chars", "400"] },
        { value in
          let dom = try scriptResult(value) as! [String: Any]
          try expect((dom["nodes"] as! [Any]).count < 5)
          try expect((try object(value)["notes"] as? [String])?.isEmpty == false)
        }
      ),
      (
        "click focuses and Tab moves focus",
        {
          run(
            "async tab => { const name = tab.playwright.getByLabel('Full name'); await name.click(); const clicked = document.activeElement.id; await name.press('Tab'); return [clicked, document.activeElement.id]; }"
          )
        },
        { value in
          try expect(try scriptResult(value) as? [String] == ["name", "enabled"])
        }
      ),
      (
        "pointerdown menus open and Escape closes them",
        {
          run(
            "async tab => { await tab.playwright.getByRole('button', {name: 'Actions'}).click(); const opened = await tab.playwright.getByRole('menu').isVisible(); await tab.playwright.keyboard.press('Escape'); return [opened, await tab.playwright.getByRole('menu').isVisible()]; }"
          )
        },
        { value in
          try expect(try scriptResult(value) as? [Bool] == [true, false])
        }
      ),
      (
        "hover enters ancestors and leaves them",
        {
          run(
            "async tab => { await tab.playwright.getByText('Hover target').hover(); const shown = await tab.playwright.getByRole('tooltip').isVisible(); await tab.playwright.getByRole('button', {name: 'Actions'}).hover(); return [shown, await tab.playwright.getByRole('tooltip').isVisible()]; }"
          )
        },
        { value in
          try expect(try scriptResult(value) as? [Bool] == [true, false])
        }
      ),
      (
        "typing and Enter submit a form without a submit button",
        {
          run(
            "async tab => { const query = tab.playwright.getByLabel('Query'); await query.pressSequentially('abc'); await query.press('Enter'); return await tab.playwright.getByRole('status', {name: 'Search outcome'}).innerText(); }"
          )
        },
        { value in
          try expect(try scriptResult(value) as? String == "Searched abc")
        }
      ),
      (
        "key events carry legacy key codes",
        {
          run(
            "async tab => { await tab.page.evaluate(() => { window.legacyCodes = []; for (const type of ['keydown', 'keypress']) document.addEventListener(type, e => legacyCodes.push([e.type, e.key, e.keyCode, e.which, e.charCode].join(' '))); }); const query = tab.playwright.getByLabel('Query'); for (const key of ['a', 'Escape', '/']) await query.press(key); return await tab.page.evaluate(() => legacyCodes); }"
          )
        },
        { value in
          try expect(
            try scriptResult(value) as? [String] == [
              "keydown a 65 65 0", "keypress a 97 97 97", "keydown Escape 27 27 0",
              "keydown / 191 191 0", "keypress / 47 47 47",
            ])
        }
      ),
      (
        "caret, selection, and deletion keys edit a field",
        {
          run(
            "async tab => { const query = tab.playwright.getByLabel('Query'); const values = []; await query.fill('abc'); await query.press('ArrowLeft'); await query.pressSequentially('X'); values.push(await query.inputValue()); await query.press('Meta+A'); await query.pressSequentially('Z'); values.push(await query.inputValue()); await query.fill('one two three'); await query.press('Alt+Backspace'); values.push(await query.inputValue()); await query.press('Home'); await query.pressSequentially('>'); await query.press('Shift+End'); await query.press('Backspace'); values.push(await query.inputValue()); await query.press('Control+A'); await query.press('Delete'); values.push(await query.inputValue()); try { await query.press('ControlOrMeta+Z'); values.push(await query.inputValue()); } catch (error) { values.push(error.message); } return values; }"
          )
        },
        { value in
          let values = try scriptResult(value) as! [String]
          try expect(values.prefix(5) == ["abXc", "Z", "one two ", ">", ""])
          // This web view has no window, so WebKit has no undo manager; undo must say so.
          try expect(values[5].hasSuffix("WebKit had no edit to undo"))
        }
      ),
      (
        "arrows step numbers and navigation keys scroll the page",
        {
          run(
            "async tab => { const quantity = tab.playwright.getByLabel('Quantity'); await quantity.press('ArrowUp'); const stepped = await quantity.inputValue(); await quantity.blur(); const keyboard = tab.playwright.keyboard; await keyboard.press('Home'); await keyboard.press('PageDown'); const paged = scrollY; await keyboard.press('End'); const end = scrollY; await keyboard.press('Home'); return {stepped, paged, end, top: scrollY}; }"
          )
        },
        { value in
          let result = try scriptResult(value) as! [String: Any]
          let paged = result["paged"] as! Double
          try expect(result["stepped"] as? String == "2" && result["top"] as? Double == 0)
          try expect(paged > 700 && paged < 800 && result["end"] as! Double > paged)
        }
      ),
      (
        "keys without a default here are errors",
        {
          run(
            "async tab => { const errors = []; for (const [label, key] of [['Query', 'Meta+C'], ['Country', 'ArrowDown']]) { try { await tab.playwright.getByLabel(label, {exact: true}).press(key); errors.push(null); } catch (error) { errors.push(error.message); } } return errors; }"
          )
        },
        { value in
          let errors = try scriptResult(value) as! [Any]
          try expect((errors[0] as? String)?.contains("no clipboard") == true)
          try expect((errors[1] as? String)?.contains("selectOption") == true)
        }
      ),
      (
        "the mouse clicks viewport coordinates with held keys, any button, and click counts",
        {
          run(
            "async tab => { await tab.page.evaluate(() => { const pad = document.createElement('div'); pad.id = 'pad'; pad.style.cssText = 'position: fixed; left: 600px; top: 100px; width: 200px; height: 100px'; document.body.append(pad); window.padLog = []; for (const type of ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click', 'dblclick', 'contextmenu', 'auxclick']) pad.addEventListener(type, e => padLog.push([e.type, e.button, e.buttons, e.detail, e.shiftKey].join(' '))); document.addEventListener('keydown', e => { if (e.key === 'Shift') padLog.push(['keydown', e.key, e.code, e.keyCode, e.location].join(' ')); }); }); const { mouse, keyboard } = tab.playwright; await keyboard.down('Shift'); await mouse.click(700, 150); await keyboard.up('Shift'); await mouse.dblclick(700, 150); await mouse.click(700, 150, {button: 'right'}); await tab.playwright.locator('#pad').dispatchEvent('click', {detail: 7}); return await tab.page.evaluate(() => { document.querySelector('#pad').remove(); return padLog; }); }"
          )
        },
        { value in
          try expect(
            try scriptResult(value) as? [String] == [
              "keydown Shift ShiftLeft 16 1",
              "pointerdown 0 1 0 true", "mousedown 0 1 1 true", "pointerup 0 0 0 true",
              "mouseup 0 0 1 true", "click 0 0 1 true",
              "pointerdown 0 1 0 false", "mousedown 0 1 1 false", "pointerup 0 0 0 false",
              "mouseup 0 0 1 false", "click 0 0 1 false",
              "pointerdown 0 1 0 false", "mousedown 0 1 2 false", "pointerup 0 0 0 false",
              "mouseup 0 0 2 false", "click 0 0 2 false", "dblclick 0 0 2 false",
              "pointerdown 2 2 0 false", "mousedown 2 2 1 false", "contextmenu 2 2 1 false",
              "pointerup 2 0 0 false", "mouseup 2 0 1 false", "auxclick 2 0 1 false",
              "click 0 0 7 false",
            ])
        }
      ),
      (
        "the mouse wheel scrolls the page under the pointer",
        {
          run(
            "async tab => { await tab.playwright.mouse.move(300, 300); const before = scrollY; await tab.playwright.mouse.wheel(0, 200); const moved = scrollY - before; scrollTo(0, 0); return moved; }"
          )
        },
        { value in
          try expect(try scriptResult(value) as? Double == 200)
        }
      ),
      (
        "clicks wait out a covering element and refuse one the pointer brings up",
        {
          run(
            "async tab => { await tab.page.evaluate(() => { const button = document.createElement('button'); button.id = 'covered'; button.textContent = 'Covered'; button.addEventListener('click', () => { button.dataset.clicks = String(Number(button.dataset.clicks ?? 0) + 1); }); const cover = document.createElement('div'); cover.style.cssText = 'position: fixed; inset: 0'; document.body.prepend(button); document.body.append(cover); setTimeout(() => cover.remove(), 300); }); const button = tab.playwright.getByRole('button', {name: 'Covered'}); await button.click(); const first = await button.getAttribute('data-clicks'); await tab.playwright.mouse.move(0, 0); await tab.page.evaluate(() => document.querySelector('#covered').addEventListener('pointerover', () => { const shield = document.createElement('div'); shield.id = 'shield'; shield.style.cssText = 'position: fixed; inset: 0'; document.body.append(shield); }, {once: true})); let error; try { await button.click({timeout: 500}); } catch (e) { error = e.message; } const clicks = await button.getAttribute('data-clicks'); await tab.page.evaluate(() => { document.querySelector('#covered').remove(); document.querySelector('#shield').remove(); }); return {first, error, clicks}; }"
          )
        },
        { value in
          let result = try scriptResult(value) as! [String: Any]
          try expect(result["first"] as? String == "1" && result["clicks"] as? String == "1")
          try expect(
            (result["error"] as? String)?.contains("obscured by <div id=\"shield\"") == true)
        }
      ),
      (
        "key names resolve through Playwright's layout",
        {
          run(
            "async tab => { await tab.page.evaluate(() => { window.keyLog = []; document.addEventListener('keydown', e => keyLog.push([e.key, e.code, e.keyCode, e.location, e.shiftKey].join(' '))); }); const query = tab.playwright.getByLabel('Query'); await query.fill(''); for (const key of ['Shift+KeyA', 'Shift+a', 'Digit1', 'F5']) await query.press(key); let unknown; try { await query.press('Foo'); } catch (e) { unknown = e.message; } await query.pressSequentially('é!'); const value = await query.inputValue(); await query.selectText(); const selected = await query.evaluate(e => [e.selectionStart, e.selectionEnd]); await query.clear(); return {value, selected, cleared: await query.inputValue(), unknown, keys: await tab.page.evaluate(() => keyLog)}; }"
          )
        },
        { value in
          let result = try scriptResult(value) as! [String: Any]
          try expect(result["value"] as? String == "Aa1é!" && result["cleared"] as? String == "")
          try expect(result["selected"] as? [Int] == [0, 5])
          try expect((result["unknown"] as? String)?.hasPrefix("Unknown key: \"Foo\"") == true)
          try expect(
            result["keys"] as? [String] == [
              "Shift ShiftLeft 16 1 true", "A KeyA 65 0 true", "Shift ShiftLeft 16 1 true",
              "a KeyA 65 0 true", "1 Digit1 49 0 false", "F5 F5 116 0 false",
              "! Digit1 49 0 false",
            ])
        }
      ),
      (
        "dragTo drops HTML drags, drags pointers, and setInputFiles uploads project files",
        {
          run(
            "async tab => { await tab.page.evaluate(() => { const area = document.createElement('div'); area.id = 'drag-area'; area.innerHTML = '<div id=\"card\" draggable=\"true\">Card</div><div id=\"lane\" style=\"height: 60px\">Lane</div><div id=\"handle\">Handle</div><input type=\"file\" aria-label=\"Upload\"><input type=\"file\" aria-label=\"Locked\" disabled>'; window.uploadEvents = []; for (const input of area.querySelectorAll('input')) input.addEventListener('change', e => uploadEvents.push(e.target.ariaLabel + ' ' + e.isTrusted)); document.body.prepend(area); const lane = area.querySelector('#lane'); area.querySelector('#card').addEventListener('dragstart', e => { e.dataTransfer.setData('text/plain', 'card-1'); const box = e.target.getBoundingClientRect(); window.dragStartOnCard = e.clientY >= box.top && e.clientY <= box.bottom; }); lane.addEventListener('dragover', e => e.preventDefault()); lane.addEventListener('drop', e => { lane.dataset.dropped = e.dataTransfer.getData('text/plain'); }); window.pressedMoves = 0; document.addEventListener('pointermove', e => { if (e.buttons === 1) pressedMoves++; }); }); const pw = tab.playwright; await pw.locator('#card').dragTo(pw.locator('#lane')); await pw.locator('#handle').dragTo(pw.locator('#lane'), {steps: 4}); const upload = pw.getByLabel('Upload'); await upload.setInputFiles(\(literal(fixture.path))); await upload.setInputFiles(\(literal(fixture.path))); await pw.getByLabel('Locked').setInputFiles(\(literal(fixture.path))); let forbidden; try { await upload.setInputFiles('/forbidden/a.txt'); } catch (e) { forbidden = e.message; } return await tab.page.evaluate(() => { const file = document.querySelector('#drag-area input').files[0]; const result = {dropped: document.querySelector('#lane').dataset.dropped, dragStartOnCard, pressedMoves, file: [file.name, file.type, file.size > 1000], locked: document.querySelector('#drag-area input[disabled]').files.length, uploadEvents}; document.querySelector('#drag-area').remove(); return result; }).then(result => ({...result, forbidden})); }"
          )
        },
        { value in
          let result = try scriptResult(value) as! [String: Any]
          try expect(
            result["dropped"] as? String == "card-1" && result["pressedMoves"] as? Int == 4
              && result["dragStartOnCard"] as? Bool == true)
          try expect(result["file"] as? [AnyHashable] == ["fixture.html", "text/html", true])
          // The input's own panel sends trusted events, and none when it chooses the files the
          // input has; a disabled input opens no panel, so Playwright sets the files' contents.
          try expect(
            result["locked"] as? Int == 1
              && result["uploadEvents"] as? [String] == ["Upload true", "Locked false"])
          try expect(
            (result["forbidden"] as? String)?.contains("outside the permitted directories") == true)
        }
      ),
      (
        "a click follows its press, and an action that fails holds nothing",
        {
          run(
            "async tab => { const pw = tab.playwright; await tab.page.evaluate(() => { const area = document.createElement('div'); area.id = 'press-area'; area.style.cssText = 'position: fixed; left: 600px; top: 400px; width: 300px; height: 300px'; area.innerHTML = '<button id=\"under\" style=\"position: absolute; left: 0; top: 0; width: 200px; height: 60px\">Under</button><button id=\"dismiss\" style=\"position: absolute; left: 0; top: 0; width: 200px; height: 60px\">Dismiss</button><div id=\"source\" style=\"position: absolute; left: 0; top: 100px; width: 80px; height: 30px\">Source</div><div id=\"sink\" style=\"position: absolute; left: 120px; top: 100px; width: 80px; height: 30px\">Sink</div><button id=\"other\" style=\"position: absolute; left: 0; top: 160px\">Other</button><input type=\"file\" id=\"attach\" aria-label=\"Attach\" style=\"position: absolute; left: 0; top: 220px\">'; document.body.append(area); window.pressLog = []; area.querySelector('#dismiss').addEventListener('mousedown', e => e.target.remove()); area.querySelector('#under').addEventListener('click', () => pressLog.push('under')); area.querySelector('#other').addEventListener('click', e => pressLog.push('other ' + e.shiftKey)); area.querySelector('#source').addEventListener('pointerover', () => { const shield = document.createElement('div'); shield.id = 'press-shield'; shield.style.cssText = 'position: fixed; inset: 0'; document.body.append(shield); }, {once: true}); document.addEventListener('pointermove', e => { window.lastButtons = e.buttons; }); }); await pw.locator('#dismiss').click(); let dragError; try { await pw.locator('#source').dragTo(pw.locator('#sink'), {timeout: 300}); } catch (e) { dragError = e.message; } await tab.page.evaluate(() => document.querySelector('#press-shield').remove()); await pw.mouse.move(0, 0); let modifierError; try { await pw.locator('#under').click({modifiers: ['Ctrl']}); } catch (e) { modifierError = e.message; } const box = await pw.locator('#other').boundingBox(); await pw.mouse.click(box.x + box.width / 2, box.y + box.height / 2); const attach = pw.getByLabel('Attach'); let nonPath; try { await attach.setInputFiles({name: 'a.txt', buffer: 'x'}); } catch (e) { nonPath = e.message; } const pending = attach.setInputFiles(\(literal(fixture.path))); const old = document.querySelector('#attach'); old.replaceWith(old.cloneNode()); await pending; return {dragError, modifierError, nonPath, attached: document.querySelector('#attach').files.length, ...await tab.page.evaluate(() => ({log: pressLog, buttons: lastButtons}))}; }"
          )
        },
        { value in
          let result = try scriptResult(value) as! [String: Any]
          try expect(
            result["log"] as? [String] == ["other false"] && result["buttons"] as? Int == 0)
          try expect((result["dragError"] as? String)?.contains("obscured by") == true)
          try expect(
            (result["modifierError"] as? String)?.contains("Unsupported modifier Ctrl") == true)
          try expect((result["nonPath"] as? String)?.contains("takes file paths") == true)
          try expect(result["attached"] as? Int == 1)
        }
      ),
      (
        "a cancelled press lets go of its keys when the command ends",
        {
          _ = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: false) { _ in cancelled = true }
          return run(
            "async tab => { await tab.playwright.keyboard.press('Shift', {delay: 1000}); }")
        },
        { value in
          try expect(try failure(value).localizedDescription.contains("cancelled"))
          cancelled = false
        }
      ),
      (
        "the cancelled press cannot let go of a key the next command holds",
        {
          run(
            "async tab => { const pw = tab.playwright; await pw.keyboard.down('Shift'); await new Promise(resolve => setTimeout(resolve, 1200)); const box = await pw.locator('#other').boundingBox(); await pw.mouse.click(box.x + box.width / 2, box.y + box.height / 2); await pw.keyboard.up('Shift'); return await tab.page.evaluate(() => { document.querySelector('#press-area').remove(); return pressLog; }); }"
          )
        },
        { value in
          try expect(try scriptResult(value) as? [String] == ["other false", "other true"])
        }
      ),
      (
        "page globals through page.evaluate, DOM through the isolated world",
        {
          run(
            "async tab => ({page: await tab.page.evaluate(() => window.appState.count), isolated: await tab.playwright.evaluate(() => typeof window.appState), expression: await tab.page.evaluate('document.title'), doubled: await tab.page.evaluate(n => n * 2, 21), missing: await tab.page.evaluate(() => undefined)})"
          )
        },
        { value in
          let result = try scriptResult(value) as! [String: Any]
          try expect(result["page"] as? Int == 3 && result["isolated"] as? String == "undefined")
          try expect(result["expression"] as? String == "Browser API fixture")
          try expect(result["doubled"] as? Int == 42 && result["missing"] is NSNull)
        }
      ),
      (
        "dialogs are dismissed",
        {
          run(
            "async tab => { const button = tab.playwright.getByRole('button', {name: 'Confirm delete'}); await button.click(); return await button.getAttribute('data-confirmed'); }"
          )
        },
        { value in
          try expect(try scriptResult(value) as? String == "false")
        }
      ),
      (
        "setInputFiles finishes on the page's live input, whatever the page does with its events",
        {
          run(
            "async tab => { const pw = tab.playwright; const area = document.createElement('div'); area.id = 'choice-area'; area.innerHTML = ['clearing', 'replacing', 'stopping', 'after', 'redirect', 'decoy', 'first', 'second'].map(id => '<input type=file id=' + id + '>').join(''); document.body.prepend(area); const log = []; area.addEventListener('change', e => { const input = e.target; log.push(input.id + ' ' + input.files.length + ' ' + input.files[0]?.size); if (input.id === 'clearing') input.value = ''; if (input.id === 'after') input.replaceWith(input.cloneNode()); }); const stop = e => { if (e.target.id !== 'stopping') return; log.push('stopped ' + e.type + ' ' + e.target.files.length); if (e.type === 'change') e.target.value = ''; e.stopImmediatePropagation(); }; window.addEventListener('input', stop, true); window.addEventListener('change', stop, true); let clicks = 0; area.querySelector('#redirect').addEventListener('click', () => { clicks++; area.querySelector('#decoy').click(); }); const one = \(literal(sameName[0].path)), two = \(literal(sameName[1].path)); await pw.locator('#clearing').setInputFiles(one); const cleared = area.querySelector('#clearing').files.length; await pw.locator('#clearing').setInputFiles(two); await pw.locator('#replacing').setInputFiles(one); await pw.locator('#replacing').setInputFiles(two); const replaced = area.querySelector('#replacing').files[0].size; const started = Date.now(); await pw.locator('#stopping').setInputFiles(one, {timeout: 1000}); const stoppedIn = Date.now() - started; const stoppedCleared = area.querySelector('#stopping').files.length; await pw.locator('#after').setInputFiles(one); await pw.locator('#redirect').setInputFiles(two); await Promise.all([pw.locator('#first').setInputFiles(one), pw.locator('#second').setInputFiles(two)]); window.removeEventListener('input', stop, true); window.removeEventListener('change', stop, true); const result = {log, cleared, replaced, fast: stoppedIn < 900, stoppedCleared, clicks, decoy: area.querySelector('#decoy').files.length, first: area.querySelector('#first').files.length, second: area.querySelector('#second').files[0]?.size}; area.remove(); return result; }"
          )
        },
        { value in
          let result = try scriptResult(value) as! [String: Any]
          try expect(
            result["log"] as? [String] == [
              "clearing 1 1", "clearing 1 21", "replacing 1 1", "replacing 1 21", "stopped input 1",
              "stopped change 1", "after 1 1", "redirect 1 21", "first 1 1", "second 1 21",
            ])
          try expect(result["cleared"] as? Int == 0 && result["replaced"] as? Int == 21)
          try expect(result["fast"] as? Bool == true && result["stoppedCleared"] as? Int == 0)
          try expect(result["clicks"] as? Int == 0 && result["decoy"] as? Int == 0)
          try expect(result["first"] as? Int == 1 && result["second"] as? Int == 21)
        }
      ),
      (
        "a hidden tab dismisses a file panel the page opens",
        {
          run(
            "async tab => { const input = Object.assign(document.createElement('input'), {type: 'file', id: 'picker'}); document.body.prepend(input); const cancelled = new Promise(resolve => input.addEventListener('cancel', resolve, {once: true})); await tab.playwright.locator('#picker').click(); await cancelled; input.remove(); return input.files.length; }"
          )
        },
        { value in
          try expect(try scriptResult(value) as? Int == 0)
        }
      ),
      (
        "console output, errors, and dialogs", { ["console", "--clear"] },
        { value in
          let messages = try object(value)["messages"] as! [[String: Any]]
          try expect(
            messages.contains {
              $0["level"] as? String == "error" && $0["text"] as? String == "fixture error"
            })
          try expect(
            messages.contains {
              $0["level"] as? String == "dialog"
                && $0["text"] as? String == "confirm (dismissed): Delete everything?"
            })
          try expect(
            messages.contains {
              $0["level"] as? String == "dialog"
                && ($0["text"] as? String)?.hasPrefix("file chooser (dismissed):") == true
                && ($0["text"] as? String)?.contains("setInputFiles") == true
            })
        }
      ),
      (
        "console clears", { ["console"] },
        { value in
          try expect((try object(value)["messages"] as! [Any]).isEmpty)
        }
      ),
      (
        "a link opens a selected tab",
        {
          run("async tab => await tab.playwright.getByRole('link', {name: 'Open popup'}).click()")
        },
        { value in
          guard let opened = try object(value)["openedTabs"] as? [[String: Any]] else {
            throw BrowserError.script("No openedTabs with \(session.tabs.count) tabs")
          }
          try expect(opened.count == 1)
          popupId = opened[0]["id"] as! String
          try expect((opened[0]["url"] as? String)?.hasSuffix("popup.html") == true)
        }
      ),
      (
        "tabs report the selection", { ["tabs"] },
        { value in
          let tabs =
            try JSONSerialization.jsonObject(with: Data(value.get().utf8)) as! [[String: Any]]
          try expect(tabs.count == 2)
          try expect(
            tabs.first(where: { $0["selected"] as? Bool == true })?["id"] as? String == popupId)
        }
      ),
      (
        "tabs --tab switches tabs", { ["tabs", "--tab", openerId] },
        { value in
          let tabs =
            try JSONSerialization.jsonObject(with: Data(value.get().utf8)) as! [[String: Any]]
          try expect(
            tabs.first(where: { $0["selected"] as? Bool == true })?["id"] as? String == openerId)
        }
      ),
      (
        "tabs --tab rejects an unknown tab", { ["tabs", "--tab", "missing"] },
        { value in
          try expect(try failure(value).localizedDescription.contains("No matching tab"))
        }
      ),
      (
        "addressing a tab selects it",
        {
          [
            "run", "--tab", openerId, "--code",
            "async tab => { await new Promise(r => setTimeout(r, 500)); return tab.id; }",
          ]
        },
        { value in
          try expect(try scriptResult(value) as? String == openerId)
        }
      ),
      (
        "the opened tab loaded its page",
        { ["run", "--tab", popupId, "--code", "async tab => await tab.title()"] },
        { value in
          try expect(try scriptResult(value) as? String == "Popup page")
        }
      ),
      (
        "window.open opens a tab",
        {
          [
            "run", "--tab", openerId, "--code",
            "async tab => { await tab.playwright.getByRole('button', {name: 'Open window'}).click(); await new Promise(r => setTimeout(r, 500)); }",
          ]
        },
        { value in
          let opened = try object(value)["openedTabs"] as! [[String: Any]]
          try expect(opened.count == 1)
          windowId = opened[0]["id"] as! String
        }
      ),
      (
        "window.close closes the tab and selects its opener",
        {
          run(
            "async tab => { await tab.playwright.getByRole('button', {name: 'Close window'}).click(); await new Promise(r => setTimeout(r, 2000)); }"
          )
        },
        { value in
          try expect(try failure(value).localizedDescription.contains("closed its tab"))
          try expect(session.tabs.count == 2 && !session.tabs.contains { $0.id == windowId })
        }
      ),
      (
        "close selects the opener", { ["close", "--tab", popupId] },
        { value in
          try expect(try object(value)["selected"] as? String == openerId)
        }
      ),
      (
        "a click that loads a page reports the new page",
        {
          run(
            "async tab => await tab.playwright.getByRole('link', {name: 'Same tab link'}).click()")
        },
        { value in
          let output = try object(value)
          try expect((output["url"] as? String)?.hasSuffix("popup.html") == true)
          try expect(output["title"] as? String == "Popup page")
          try expect((output["notes"] as? [String])?.first?.contains("navigated") == true)
        }
      ),
      ("return to the fixture", { ["goto", fixture.path] }, { value in _ = try value.get() }),
      (
        "a form submission that loads a page reports the new page",
        {
          run(
            "async tab => await tab.playwright.getByRole('button', {name: 'Submit to popup'}).click()"
          )
        },
        { value in
          let output = try object(value)
          try expect((output["url"] as? String)?.contains("popup.html") == true)
          try expect(output["title"] as? String == "Popup page")
          try expect((output["notes"] as? [String])?.first?.contains("navigated") == true)
        }
      ),
      ("return to the fixture", { ["goto", fixture.path] }, { value in _ = try value.get() }),
      (
        "a download link reports its file",
        {
          run(
            "async tab => await tab.playwright.getByRole('link', {name: 'Download archive'}).click()"
          )
        },
        { value in
          let output = try object(value)
          try expect((output["url"] as? String)?.hasSuffix("fixture.html") == true)
          try expect(
            (output["notes"] as? [String])?.first?.contains("archive.zip is a file download")
              == true)
        }
      ),
      (
        "goto a download names the file",
        {
          ["goto", fixture.deletingLastPathComponent().appendingPathComponent("archive.zip").path]
        },
        { value in
          try expect(
            try failure(value).localizedDescription.contains("archive.zip is a file download"))
        }
      ),
      (
        "a navigation during a script is reported",
        {
          run(
            "async tab => { await tab.playwright.getByRole('link', {name: 'Same tab link'}).click(); await new Promise(r => setTimeout(r, 5000)); }"
          )
        },
        { value in
          try expect(try failure(value).localizedDescription.contains("navigated"))
          try expect(elapsed() < 4)
        }
      ),
      (
        "navigation invalidates DOM node IDs", { ["goto", fixture.path] },
        { value in _ = try value.get() }
      ),
      (
        "stale document ref rejects action",
        { run("async tab => await tab.dom_cua.click({node_id:\(literal(nodeId))})") },
        { value in
          try expect(try failure(value).localizedDescription.contains("Stale DOM node"))
        }
      ),
      (
        "cancel ends pending locator work",
        {
          _ = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: false) { _ in cancelled = true }
          return run(
            "async tab => {await tab.playwright.getByRole('button',{name:'Cancellation target'}).waitFor(); await tab.playwright.getByLabel('Full name').fill('Should not happen');}"
          )
        },
        { value in
          let error = try failure(value)
          try expect(error is BrowserError && error.localizedDescription.contains("cancelled"))
          cancelled = false
        }
      ),
      (
        "next command cannot revive cancelled actions",
        {
          run(
            "async tab => {await tab.playwright.evaluate(() => {const button=document.createElement('button'); button.textContent='Cancellation target'; document.body.append(button);}); await new Promise(resolve=>setTimeout(resolve,200)); return await tab.playwright.getByLabel('Full name').inputValue();}"
          )
        },
        { value in
          let result = try scriptResult(value)
          try expect(result as? String == "Initial")
        }
      ),
      (
        "a crashed page fails the running command at once",
        {
          _ = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { _ in
            // Kill the WebContent process the way jetsam does; WebKit reports only
            // terminations that its client did not request.
            let pid = session.tabs.first!.webView.value(forKey: "_webProcessIdentifier") as! Int32
            precondition(pid > 0 && kill(pid, SIGKILL) == 0, "Unable to kill the web process")
          }
          return run("async tab => await new Promise(r => setTimeout(r, 10000))")
        },
        { value in
          try expect(try failure(value).localizedDescription.contains("web process ended"))
          try expect(elapsed() < 5)
        }
      ),
      (
        "a crashed tab says so", { ["tabs"] },
        { value in
          let tabs =
            try JSONSerialization.jsonObject(with: Data(value.get().utf8)) as! [[String: Any]]
          try expect(tabs.first?["crashed"] as? Bool == true)
        }
      ),
      (
        "goto reloads a crashed tab", { ["goto", fixture.path] },
        { value in
          try expect(try object(value)["crashed"] == nil)
        }
      ),
      (
        "a command cancelled during client bootstrap does not run",
        {
          // The goto above replaced the document, so this script must install the client first.
          let tab = session.tabs.first!
          tab.run(
            "async tab => await tab.playwright.getByLabel('Full name').fill('Cancelled')",
            timeoutMs: 5000
          ) { _ in }
          tab.cancel()
          return run(
            "async tab => { await new Promise(r => setTimeout(r, 500)); return await tab.playwright.getByLabel('Full name').inputValue(); }"
          )
        },
        { value in
          try expect(try scriptResult(value) as? String == "Initial")
        }
      ),
      (
        "a screenshot cancelled while the page is busy",
        {
          // The web process answers the capture only after this loop, well after cancellation.
          session.tabs.first!.webView.evaluateJavaScript(
            "{ const end = Date.now() + 700; while (Date.now() < end); }")
          _ = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: false) { _ in cancelled = true }
          return ["screenshot", "--file", output.appendingPathComponent("cancelled.png").path]
        },
        { value in
          try expect(try failure(value).localizedDescription.contains("cancelled"))
          cancelled = false
        }
      ),
      (
        "a cancelled screenshot writes no file",
        { run("async tab => await new Promise(r => setTimeout(r, 1000))") },
        { value in
          _ = try value.get()
          try expect(
            !FileManager.default.fileExists(
              atPath: output.appendingPathComponent("cancelled.png").path))
        }
      ),
      (
        "a cancelled navigation leaves the next command intact",
        {
          DispatchQueue.main.async {
            session.execute(
              arguments: run("async tab => location.pathname"), resolvePath: resolvePath,
              isCancelled: { false }
            ) { queuedResult = $0 }
          }
          _ = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { _ in cancelled = true }
          return ["goto", "http://127.0.0.1:\(silentPort)/"]
        },
        { value in
          try expect(try failure(value).localizedDescription.contains("cancelled"))
          cancelled = false
        }
      ),
      (
        "the command queued behind the navigation ran", { ["tabs"] },
        { value in
          _ = try value.get()
          let path = try queuedResult.map { try scriptResult($0) } as? String
          try expect(path?.hasSuffix("fixture.html") == true)
        }
      ),
      (
        "reload replaces the document",
        {
          session.tabs.first!.webView.evaluateJavaScript("document.body.dataset.marked = 'yes'")
          return ["reload"]
        },
        { value in
          try expect((try object(value)["url"] as? String)?.hasSuffix("fixture.html") == true)
        }
      ),
      (
        "the reloaded document starts over",
        { run("async tab => document.body.dataset.marked ?? 'none'") },
        { value in
          try expect(try scriptResult(value) as? String == "none")
        }
      ),
      (
        "a page fetches its cacheable script", { ["goto", cacheServer.url("/?first")] },
        { value in
          _ = try value.get()
          try expect(cacheServer.scriptResponses == 1)
        }
      ),
      (
        "another page takes the script from the cache", { ["goto", cacheServer.url("/?second")] },
        { value in
          _ = try value.get()
          try expect(cacheServer.scriptResponses == 1)
        }
      ),
      (
        "reload --from-origin fetches the script again", { ["reload", "--from-origin"] },
        { value in
          _ = try value.get()
          try expect(cacheServer.scriptResponses == 2)
        }
      ),
      (
        "clear-cache empties the cache", { ["clear-cache"] },
        { value in
          try expect(
            (try object(value)["cleared"] as? [String])?.contains(WKWebsiteDataTypeDiskCache)
              == true)
        }
      ),
      (
        "a page after clear-cache fetches the script again",
        { ["goto", cacheServer.url("/?third")] },
        { value in
          _ = try value.get()
          try expect(cacheServer.scriptResponses == 3)
        }
      ),
      (
        "tabs persist between commands", { ["tabs"] },
        { value in
          let tabs =
            try JSONSerialization.jsonObject(with: Data(value.get().utf8)) as! [[String: Any]]
          try expect(tabs.count == 1)
        }
      ),
      (
        "close releases tab", { ["close"] },
        { value in
          _ = try value.get()
          try expect(session.tabs.isEmpty)
        }
      ),
    ]
    var index = 0
    var next: (() -> Void)!
    next = {
      guard index < cases.count else {
        done = true
        return
      }
      let (name, arguments, validate) = cases[index]
      index += 1
      started = Date()
      session.execute(
        arguments: arguments(),
        resolvePath: resolvePath, isCancelled: { cancelled }
      ) { result in
        do {
          try validate(result)
          print("PASS: \(name)")
          next()
        } catch {
          failureMessage = "\(name): \(error.localizedDescription) (\(result))"
          done = true
        }
      }
    }
    next()
    while !done { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    if let failureMessage {
      fputs(failureMessage + "\n", stderr)
      _Exit(1)
    }
    print("Verified \(cases.count) browser API cases on real WKWebView.")
    do {
      try BrowserBashTests.run(session: session, fixture: fixture, output: output)
    } catch {
      fputs("\(error.localizedDescription)\n", stderr)
      fflush(nil)
      _Exit(1)
    }
    fflush(nil)
    // ios_system overrides exit() for its shell threads.
    _Exit(0)
  }

  private static func checkRequests(fixture: URL) throws {
    let parse = { (arguments: [String]) in try BrowserRequest(arguments: arguments) }
    try expect(try parse(["run", "--code", "--tab"]).command == .run(.code("--tab")))
    try expect(try parse(["snapshot", "--tab", "a", "--json"]).tabId == "a")
    try expect(try parse(["tabs", "--tab", "a"]).tabId == "a")
    try expect(
      try parse(["screenshot", "--file", "a.png", "--inline"]).command
        == .screenshot(file: "a.png", inline: true, fullPage: false))
    try expect(try parse(["reload", "--from-origin"]).command == .reload(fromOrigin: true))
    try expect(try parse(["clear-cache"]).command == .clearCache)
    // Rejections and help leave ArgumentParser's message and exit status to web_browse_main.
    let rejection = { (arguments: [String]) throws -> (status: Int32, message: String) in
      do {
        _ = try parse(arguments)
      } catch {
        return (
          BrowserCommand.exitCode(for: error).rawValue, BrowserCommand.fullMessage(for: error)
        )
      }
      throw BrowserError.script("Accepted \(arguments)")
    }
    for invalid in [
      ["snapshot", "--depth", "0"], ["open", "a", "--tab", "b"], ["run"], ["dom", "extra"],
      ["tabs", "--json"], ["navigate"], ["run", "--code", "1", "--file", "a.js"],
      ["clear-cache", "--tab", "a"],
    ] {
      try expect(try rejection(invalid).status == 64)
    }
    try expect(try rejection(["snapshot", "--depth", "0"]).message.contains("at least 1"))
    for help in [[], ["--help"], ["help"]] {
      let (status, message) = try rejection(help)
      try expect(status == 0 && message.contains("SUBCOMMANDS:") && message.contains("screenshot"))
    }
    let (status, message) = try rejection(["help", "snapshot"])
    try expect(status == 0 && message.contains("--max-chars"))
    let resolve = { (path: String) -> (URL, URL)? in
      guard !path.hasPrefix("/forbidden/") else { return nil }
      let url = URL(fileURLWithPath: path, relativeTo: fixture.deletingLastPathComponent())
        .standardizedFileURL
      return (url, url.deletingLastPathComponent())
    }
    let destination = { (argument: String) in
      try BrowserSession.destination(argument, resolvePath: resolve).url.absoluteString
    }
    try expect(try destination("example.com/docs") == "https://example.com/docs")
    try expect(try destination("localhost:5173") == "http://localhost:5173")
    try expect(try destination("127.0.0.1:8000/app") == "http://127.0.0.1:8000/app")
    try expect(try destination("https://example.com") == "https://example.com")
    try expect(try destination("fixture.html") == fixture.absoluteString)
    for (argument, message) in [
      ("missing.html", "No such file"), ("javascript:alert(1)", "Unsupported URL scheme"),
      ("/forbidden/page.html", "outside the permitted directories"),
    ] {
      do {
        _ = try destination(argument)
        throw BrowserError.script("Resolved \(argument)")
      } catch let error as BrowserError {
        try expect(error.localizedDescription.contains(message))
      }
    }
  }

  /// Serves pages that load a script WebKit may cache for an hour, and counts the script's
  /// responses, which tells whether a load took it from the cache.
  private final class CacheServer {
    private let port: UInt16
    private let lock = NSLock()
    private var responses = 0

    var scriptResponses: Int {
      lock.lock()
      defer { lock.unlock() }
      return responses
    }

    init() throws {
      let (listener, port) = try BrowserAPITests.listener()
      self.port = port
      Thread { [self] in
        while true {
          let connection = accept(listener, nil, nil)
          guard connection >= 0 else { continue }
          var request = [UInt8](repeating: 0, count: 4096)
          let count = read(connection, &request, request.count)
          let isScript = String(decoding: request.prefix(max(count, 0)), as: UTF8.self)
            .hasPrefix("GET /count.js ")
          let (type, cacheControl, body) =
            isScript
            ? ("text/javascript", "max-age=3600", "document.documentElement.dataset.script = 1;")
            : (
              "text/html", "no-store",
              "<!doctype html><title>Cache</title><script src=\"/count.js\"></script>"
            )
          if isScript {
            lock.lock()
            responses += 1
            lock.unlock()
          }
          let response =
            "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nCache-Control: \(cacheControl)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
          _ = response.withCString { write(connection, $0, strlen($0)) }
          close(connection)
        }
      }.start()
    }

    func url(_ path: String) -> String { "http://127.0.0.1:\(port)\(path)" }
  }

  /// Accepts connections and never answers, so a navigation to it stays in flight.
  private static func silentServerPort() throws -> UInt16 {
    try listener().port
  }

  private static func listener() throws -> (descriptor: Int32, port: UInt16) {
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let isListening = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(listener, $0, length) == 0 && listen(listener, 8) == 0
          && getsockname(listener, $0, &length) == 0
      }
    }
    guard listener >= 0, isListening else {
      throw BrowserError.script("Unable to listen on 127.0.0.1")
    }
    return (listener, UInt16(bigEndian: address.sin_port))
  }

  private static func expect(
    _ condition: @autoclosure () throws -> Bool, file: String = #fileID, line: Int = #line
  ) throws {
    if !(try condition()) { throw BrowserError.script("Assertion failed at \(file):\(line)") }
  }

  private static func failure(_ result: Result<String, Error>) throws -> Error {
    guard case .failure(let error) = result else {
      throw BrowserError.script("Expected a failure")
    }
    return error
  }

  private static func object(_ result: Result<String, Error>) throws -> [String: Any] {
    try JSONSerialization.jsonObject(with: Data(result.get().utf8)) as! [String: Any]
  }
  private static func scriptResult(_ result: Result<String, Error>) throws -> Any {
    try object(result)["result"]!
  }
  private static func literal(_ text: String) -> String {
    String(
      decoding: try! JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed),
      as: UTF8.self)
  }
}
