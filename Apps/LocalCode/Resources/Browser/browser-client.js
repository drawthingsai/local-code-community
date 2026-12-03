// Browser-side adapter. Selector construction, accessible names, and snapshots
// come from the pinned Playwright InjectedScript, and key names from its US keyboard layout;
// input below uses public DOM APIs.
globalThis.createBrowserClient = function(injected, keyboardLayout) {
  injected.consoleApi.install();
  const selectors = injected.window.playwright;
  const bridge = globalThis.webkit?.messageHandlers?.browser;
  const documentId = Array.from(crypto.getRandomValues(new Uint8Array(16)), b => b.toString(16).padStart(2, '0')).join('');
  // Observations go into a model's context, so they stop at this many characters unless asked otherwise.
  const defaultMaxChars = 20000;
  let activeRun;
  // Opens the panel of the file input that a setInputFiles is choosing files for, while it waits
  // for the host, and returns whether it opened one.
  let fileChooser;
  // setInputFiles calls take turns, since the host answers one file panel at a time.
  let fileChoice = Promise.resolve();

  const clip = (text, limit) => text.length > limit ? text.slice(0, limit) + '…' : text;
  const collapse = text => text.replace(/\s+/g, ' ').trim();
  const parentOf = element => element.parentElement ?? element.getRootNode().host ?? null;
  const ancestry = element => { const chain = []; for (let e = element; e; e = parentOf(e)) chain.push(e); return chain; };
  const deepActiveElement = () => {
    let element = document.activeElement;
    while (element?.shadowRoot?.activeElement) element = element.shadowRoot.activeElement;
    return element;
  };
  const elementAt = ({ x, y }) => {
    let element = document.elementFromPoint(x, y);
    while (element?.shadowRoot) {
      const inner = element.shadowRoot.elementFromPoint(x, y);
      if (!inner || inner === element) break;
      element = inner;
    }
    return element;
  };
  const textTypes = new Set(['', 'text', 'search', 'email', 'number', 'password', 'tel', 'url']);
  const isEditable = element => !element.disabled && !element.readOnly && (element.isContentEditable ||
    element instanceof HTMLTextAreaElement || element instanceof HTMLInputElement && textTypes.has(element.type));

  // A mouse and keyboard arranged like Playwright's: they remember where the pointer is and what is
  // held for the life of the document, and locator actions act through them. Untrusted events have
  // no browser default actions, so they send the events a person's input would and then perform
  // the common defaults themselves.
  const modifierNames = ['Alt', 'Control', 'Meta', 'Shift'];
  // Pages run on Apple platforms, so ControlOrMeta is Meta (Command).
  const resolveModifier = name => name === 'ControlOrMeta' ? 'Meta' : name;
  const held = { keys: new Set(), modifiers: new Set() };
  // pressedOn is where each held button went down; dragSource is the draggable element the left
  // button pressed, until a move starts its drag.
  const pointer = { x: 0, y: 0, buttons: new Set(), pressedOn: new Map(), hovered: undefined, mouseSuppressed: false, dragSource: undefined, drag: undefined };
  const modifierFlags = () => ({ altKey: held.modifiers.has('Alt'), ctrlKey: held.modifiers.has('Control'), metaKey: held.modifiers.has('Meta'), shiftKey: held.modifiers.has('Shift') });
  const buttonNumbers = { left: 0, middle: 1, right: 2 };
  const buttonBits = { left: 1, right: 2, middle: 4 };
  const mouseInit = extra => ({
    bubbles: true, cancelable: true, composed: true, view: window,
    clientX: pointer.x, clientY: pointer.y, screenX: pointer.x, screenY: pointer.y,
    buttons: [...pointer.buttons].reduce((mask, button) => mask | buttonBits[button], 0),
    ...modifierFlags(), ...extra,
  });
  // Pointer events report button -1 unless a button changed.
  const pointerInit = extra => mouseInit({ button: -1, pointerId: 1, pointerType: 'mouse', isPrimary: true, width: 1, height: 1, pressure: pointer.buttons.size ? 0.5 : 0, ...extra });
  const boundary = { bubbles: false, cancelable: false };
  // Playwright's hit-target interceptor, which runs in this world, checks untrusted events with this mark.
  const send = (target, event) => { event.__pwTrustedSynthetic = true; return target.dispatchEvent(event); };
  // Each event goes to the element under the pointer at that moment, as a browser's hit test does.
  const hitTarget = () => elementAt(pointer) ?? document.documentElement;

  // A mouse press focuses the nearest focusable ancestor, or blurs the focused element.
  const focusFrom = hit => {
    for (let element = hit; element; element = parentOf(element)) {
      if (element instanceof HTMLLabelElement) return;
      if (element.isContentEditable && parentOf(element)?.isContentEditable) continue;
      if (!element.disabled && (element.isContentEditable || element.hasAttribute('tabindex') || element.tabIndex >= 0)) {
        if (deepActiveElement() !== element) element.focus({ preventScroll: true });
        return;
      }
    }
    const active = deepActiveElement();
    if (active && active !== document.body) active.blur();
  };
  // An HTML drag replaces pointer and mouse events until the left button comes up. A drop target
  // accepts the drop by cancelling dragover.
  const dragEvent = (type, drag, extra) => new DragEvent(type, mouseInit({ dataTransfer: drag.dataTransfer, ...extra }));
  const dragOver = (drag, target) => {
    send(drag.source, dragEvent('drag', drag));
    if (drag.over !== target) {
      send(target, dragEvent('dragenter', drag));
      if (drag.over?.isConnected) send(drag.over, dragEvent('dragleave', drag, { cancelable: false }));
      drag.over = target;
    }
    drag.accepted = !send(target, dragEvent('dragover', drag));
  };
  const endDrag = drag => {
    if (drag.over?.isConnected) send(drag.over, drag.accepted ? dragEvent('drop', drag) : dragEvent('dragleave', drag, { cancelable: false }));
    send(drag.source, dragEvent('dragend', drag, { cancelable: false }));
  };
  const movePointer = (x, y) => {
    // A press on a draggable element that then moves starts a drag, unless dragstart is
    // cancelled. As in WebKit, dragstart carries the position of the press.
    const source = pointer.dragSource;
    pointer.dragSource = undefined;
    if (source?.isConnected) {
      const dataTransfer = new DataTransfer();
      if (send(source, new DragEvent('dragstart', mouseInit({ dataTransfer })))) {
        send(pointer.pressedOn.get('left') ?? source, new PointerEvent('pointercancel', pointerInit({ cancelable: false, pressure: 0 })));
        pointer.drag = { source, dataTransfer };
      }
    }
    pointer.x = x;
    pointer.y = y;
    const target = hitTarget();
    if (pointer.drag) return dragOver(pointer.drag, target);
    if (pointer.hovered !== target) {
      const previous = pointer.hovered?.isConnected ? ancestry(pointer.hovered) : [];
      const next = ancestry(target);
      if (previous.length) {
        send(previous[0], new PointerEvent('pointerout', pointerInit()));
        send(previous[0], new MouseEvent('mouseout', mouseInit()));
      }
      for (const element of previous.filter(e => !next.includes(e))) {
        send(element, new PointerEvent('pointerleave', pointerInit(boundary)));
        send(element, new MouseEvent('mouseleave', mouseInit(boundary)));
      }
      send(target, new PointerEvent('pointerover', pointerInit()));
      send(target, new MouseEvent('mouseover', mouseInit()));
      for (const element of next.filter(e => !previous.includes(e)).reverse()) {
        send(element, new PointerEvent('pointerenter', pointerInit(boundary)));
        send(element, new MouseEvent('mouseenter', mouseInit(boundary)));
      }
      pointer.hovered = target;
    }
    send(target, new PointerEvent('pointermove', pointerInit()));
    if (!pointer.mouseSuppressed) send(target, new MouseEvent('mousemove', mouseInit()));
  };
  const pressButton = (button, clickCount) => {
    const target = hitTarget();
    const first = !pointer.buttons.size;
    pointer.buttons.add(button);
    pointer.pressedOn.set(button, target);
    const init = { button: buttonNumbers[button], detail: clickCount };
    // Cancelling pointerdown suppresses the mouse compatibility events but not the click.
    if (first) pointer.mouseSuppressed = !send(target, new PointerEvent('pointerdown', pointerInit({ button: init.button })));
    else send(target, new PointerEvent('pointermove', pointerInit({ button: init.button })));
    if (!pointer.mouseSuppressed && send(target, new MouseEvent('mousedown', mouseInit(init)))) {
      focusFrom(target);
      if (button === 'left') pointer.dragSource = ancestry(target).find(element => element.draggable);
    }
    // Apple platforms open the context menu as the right button goes down.
    if (button === 'right') send(target, new MouseEvent('contextmenu', mouseInit(init)));
  };
  // Lets go of a button without sending events, for an action that cancellation or a failed
  // hit-target check interrupted.
  const forgetButton = button => {
    pointer.buttons.delete(button);
    pointer.pressedOn.delete(button);
    if (button === 'left') { pointer.dragSource = undefined; pointer.drag = undefined; }
    if (!pointer.buttons.size) pointer.mouseSuppressed = false;
  };
  const releaseButton = (button, clickCount) => {
    const drag = button === 'left' && pointer.drag;
    if (drag) {
      forgetButton(button);
      return endDrag(drag);
    }
    const target = hitTarget();
    const pressedOn = pointer.pressedOn.get(button);
    const suppressed = pointer.mouseSuppressed;
    forgetButton(button);
    const init = { button: buttonNumbers[button], detail: clickCount };
    send(target, new PointerEvent(pointer.buttons.size ? 'pointermove' : 'pointerup', pointerInit({ button: init.button })));
    if (!suppressed) send(target, new MouseEvent('mouseup', mouseInit(init)));
    // The click goes to the nearest element that both the press and the release were over. As in
    // WebKit, nothing is clicked when the pressed element left the document before the release,
    // as a dismiss button that removes itself on mousedown does.
    if (!pressedOn?.isConnected) return;
    const pressedChain = ancestry(pressedOn);
    const clicked = ancestry(target).find(element => pressedChain.includes(element));
    if (!clicked) return;
    if (button !== 'left') {
      send(clicked, new MouseEvent('auxclick', mouseInit(init)));
      return;
    }
    // A dispatched click still runs activation: links navigate, labels and checkboxes toggle.
    send(clicked, new MouseEvent('click', mouseInit(init)));
    if (clickCount === 2) send(clicked, new MouseEvent('dblclick', mouseInit(init)));
  };
  // The nearest ancestor that scrolls along the axis, or the page.
  const scrollerFor = (target, vertical) => {
    const isPage = element => !element || element === document.body || element === document.documentElement;
    let scroller = target;
    for (; !isPage(scroller); scroller = parentOf(scroller)) {
      const style = getComputedStyle(scroller);
      if (/auto|scroll|overlay/.test(vertical ? style.overflowY : style.overflowX) &&
          (vertical ? scroller.scrollHeight > scroller.clientHeight : scroller.scrollWidth > scroller.clientWidth)) return scroller;
    }
    return document.scrollingElement ?? document.documentElement;
  };
  const turnWheel = (deltaX, deltaY) => {
    const target = hitTarget();
    if (!send(target, new WheelEvent('wheel', mouseInit({ deltaX, deltaY, deltaMode: 0 })))) return;
    if (deltaX) scrollerFor(target, false).scrollBy({ left: deltaX, behavior: 'instant' });
    if (deltaY) scrollerFor(target, true).scrollBy({ top: deltaY, behavior: 'instant' });
  };

  // Key names resolve as in Playwright's Keyboard, through its US layout: codes such as KeyA and
  // Digit1, the characters the layout types such as a, A, and !, and named keys such as Enter,
  // F5, and Shift. Key events carry the layout's keyCode and which for listeners written before
  // key and code.
  const keys = new Map();
  const keyAliases = { ShiftLeft: ['Shift'], ControlLeft: ['Control'], AltLeft: ['Alt'], MetaLeft: ['Meta'], Enter: ['\n', '\r'] };
  for (const [code, definition] of Object.entries(keyboardLayout)) {
    const description = {
      key: definition.key, code, keyCode: definition.keyCodeWithoutLocation ?? definition.keyCode,
      location: definition.location ?? 0, text: definition.key.length === 1 ? definition.key : definition.text ?? '',
    };
    const shifted = definition.shiftKey && { ...description, key: definition.shiftKey, text: definition.shiftKey, keyCode: definition.shiftKeyCode ?? description.keyCode };
    keys.set(code, { ...description, shifted });
    for (const alias of keyAliases[code] ?? []) keys.set(alias, description);
    if (description.location) continue;
    if (description.key.length === 1) keys.set(description.key, description);
    if (shifted) keys.set(shifted.key, shifted);
  }
  const describeKey = name => {
    let description = keys.get(resolveModifier(name));
    if (!description) throw new Error(`Unknown key: "${name}"; keyboard.type and insertText enter other characters`);
    if (held.modifiers.has('Shift') && description.shifted) description = description.shifted;
    // A modifier other than Shift makes a shortcut, which types no text.
    return held.modifiers.size > (held.modifiers.has('Shift') ? 1 : 0) ? { ...description, text: '' } : description;
  };
  const keyInit = (description, extra) => ({
    key: description.key, code: description.code, keyCode: description.keyCode, which: description.keyCode,
    location: description.location, bubbles: true, cancelable: true, composed: true, view: window, ...modifierFlags(), ...extra,
  });
  const insertText = (target, text) => {
    if (document.execCommand('insertText', false, text)) return;
    if (!(target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement)) throw new Error('Text insertion failed');
    try {
      target.setRangeText(text, target.selectionStart, target.selectionEnd, 'end');
    } catch {
      target.value += text;
    }
    target.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: text }));
  };
  const moveFocus = (from, step) => {
    const candidates = Array.from(document.querySelectorAll('a[href], area[href], button, input, select, textarea, summary, iframe, [tabindex], [contenteditable]'))
      .filter(e => e.tabIndex >= 0 && !e.disabled && !(e instanceof HTMLInputElement && e.type === 'hidden') && injected.elementState(e, 'visible', true).matches);
    const ordered = [...candidates.filter(e => e.tabIndex > 0).sort((a, b) => a.tabIndex - b.tabIndex), ...candidates.filter(e => e.tabIndex === 0)];
    const index = ordered.indexOf(from);
    const next = ordered[index < 0 ? (step > 0 ? 0 : ordered.length - 1) : index + step];
    if (next) next.focus();
    else from?.blur?.();
  };
  const pressEnter = (target, shiftKey) => {
    if (target instanceof HTMLTextAreaElement) return insertText(target, '\n');
    if (target.isContentEditable) return document.execCommand(shiftKey ? 'insertLineBreak' : 'insertParagraph');
    if (target instanceof HTMLAnchorElement && target.href || target instanceof HTMLButtonElement ||
        target instanceof HTMLInputElement && ['button', 'submit', 'reset', 'image'].includes(target.type)) return target.click();
    const form = target.form;
    if (!(target instanceof HTMLInputElement) || !form) return;
    // Implicit submission clicks the form's default button, or submits a form without one.
    const submitter = Array.from(form.elements).find(e => e.type === 'submit' || e instanceof HTMLInputElement && e.type === 'image');
    if (submitter) {
      if (!submitter.disabled) submitter.click();
    } else {
      form.requestSubmit();
    }
  };
  const scrollKeys = new Set(['ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight', 'Home', 'End', 'PageUp', 'PageDown']);
  // Caret keys in editable fields: the direction, then the granularity alone, with Alt or Control,
  // and with Meta. Shift extends the selection; Home and End stay within the line.
  const caretMoves = {
    ArrowLeft: ['backward', 'character', 'word', 'lineboundary'],
    ArrowRight: ['forward', 'character', 'word', 'lineboundary'],
    ArrowUp: ['backward', 'line', 'paragraphboundary', 'documentboundary'],
    ArrowDown: ['forward', 'line', 'paragraphboundary', 'documentboundary'],
    Home: ['backward', 'lineboundary', 'documentboundary', 'documentboundary'],
    End: ['forward', 'lineboundary', 'documentboundary', 'documentboundary'],
  };
  // Scrolls the nearest ancestor that scrolls along the key's axis, or the page, by WebKit's
  // steps: 40 CSS pixels for an arrow, 87.5% of the visible size for a page.
  const scrollByKey = (target, key, flags) => {
    const vertical = key !== 'ArrowLeft' && key !== 'ArrowRight';
    const scroller = scrollerFor(target, vertical);
    const visible = vertical ? Math.min(scroller.clientHeight, innerHeight) : Math.min(scroller.clientWidth, innerWidth);
    const toEdge = key === 'Home' || key === 'End' || flags.metaKey && key.startsWith('Arrow');
    const distance = toEdge ? (vertical ? scroller.scrollHeight : scroller.scrollWidth) :
      key.startsWith('Arrow') && !flags.altKey ? 40 : Math.max(visible * 0.875, 40);
    const backward = ['ArrowUp', 'ArrowLeft', 'Home', 'PageUp'].includes(key) || key === ' ' && flags.shiftKey;
    scroller.scrollBy({ [vertical ? 'top' : 'left']: backward ? -distance : distance, behavior: 'instant' });
  };
  // Space activates a button as it comes up.
  let spaceActivation;
  // Sends a key's keydown, then performs the default the page did not prevent. Returns why a
  // default this client cannot perform did not happen, so a press can fail after the page saw it.
  const performKeyDown = (target, description, repeat) => {
    const { key, code, text } = description;
    const flags = modifierFlags();
    const primary = flags.ctrlKey || flags.metaKey;
    // Control and Meta both take the editing shortcuts, so scripts written for any platform work.
    const shortcut = primary && !flags.altKey && /^Key[A-Z]$/.test(code) ? code[3].toLowerCase() : undefined;
    const editable = isEditable(target);
    if (!target.dispatchEvent(new KeyboardEvent('keydown', keyInit(description, { repeat })))) return;
    if (shortcut === 'a') {
      document.execCommand('selectAll');
    } else if (shortcut === 'z' || shortcut === 'y') {
      // WebKit keeps edits in the host's undo manager, which can be empty or absent.
      const command = shortcut === 'y' || flags.shiftKey ? 'redo' : 'undo';
      if (!document.execCommand(command)) return `WebKit had no edit to ${command}`;
    } else if (shortcut && 'cxv'.includes(shortcut)) {
      return 'this client has no clipboard; read text with innerText or inputValue and enter it with fill or insertText';
    } else if (shortcut && 'biu'.includes(shortcut) && target.isContentEditable) {
      document.execCommand({ b: 'bold', i: 'italic', u: 'underline' }[shortcut]);
    } else if (target instanceof HTMLSelectElement && (scrollKeys.has(key) || key === ' ') ||
        target instanceof HTMLInputElement && target.type === 'radio' && key.startsWith('Arrow')) {
      return 'keys do not change select elements or radio groups here; use selectOption or check';
    } else if (flags.altKey && !primary && editable && key.length === 1) {
      return 'Alt does not compose characters here; type the character itself';
    } else if (text) {
      // keypress carries the character's code instead.
      const charCode = key === 'Enter' ? 13 : text.codePointAt(0);
      if (target.dispatchEvent(new KeyboardEvent('keypress', keyInit(description, { repeat, keyCode: charCode, which: charCode, charCode })))) {
        if (key === 'Enter') pressEnter(target, flags.shiftKey);
        else if (editable) insertText(target, text);
        else if (text === ' ' && (target instanceof HTMLButtonElement || target instanceof HTMLInputElement && ['button', 'submit', 'reset', 'checkbox', 'radio'].includes(target.type))) spaceActivation = { code, target };
        else if (text === ' ') scrollByKey(target, ' ', flags);
      }
    } else if (target instanceof HTMLInputElement && (target.type === 'number' ? key === 'ArrowUp' || key === 'ArrowDown' : target.type === 'range' && key.startsWith('Arrow'))) {
      const before = target.value;
      if (key === 'ArrowUp' || key === 'ArrowRight') target.stepUp();
      else target.stepDown();
      if (target.value !== before) {
        target.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
        target.dispatchEvent(new Event('change', { bubbles: true }));
      }
    } else if (editable && caretMoves[key]) {
      const [direction, ...granularities] = caretMoves[key];
      getSelection().modify(flags.shiftKey ? 'extend' : 'move', direction, granularities[flags.metaKey ? 2 : flags.altKey || flags.ctrlKey ? 1 : 0]);
    } else if (scrollKeys.has(key)) {
      scrollByKey(target, key, flags);
    } else if ((key === 'Backspace' || key === 'Delete') && editable) {
      const backward = key === 'Backspace';
      // With nothing selected, Alt or Control deletes a word and Meta the rest of the line.
      const collapsed = 'selectionStart' in target ? target.selectionStart === target.selectionEnd : getSelection().isCollapsed;
      if ((flags.altKey || primary) && collapsed) getSelection().modify('extend', backward ? 'backward' : 'forward', flags.metaKey ? 'lineboundary' : 'word');
      document.execCommand(backward ? 'delete' : 'forwardDelete');
    } else if (key === 'Tab' && !primary && !flags.altKey) {
      moveFocus(target, flags.shiftKey ? -1 : 1);
    }
  };
  // Keys go to the focused element, or to `fallback` (the locator's element) when nothing is.
  const keyTarget = fallback => {
    const active = deepActiveElement();
    return active && active !== document.body ? active : fallback ?? document.body;
  };
  // With dispatch false, only what is held changes: an interrupted press lets go of its keys
  // without sending the page more events.
  const keyDown = (name, fallback, dispatch = true) => {
    const description = describeKey(name);
    const repeat = held.keys.has(description.code);
    held.keys.add(description.code);
    if (modifierNames.includes(description.key)) held.modifiers.add(description.key);
    if (dispatch) return performKeyDown(keyTarget(fallback), description, repeat);
  };
  const keyUp = (name, fallback, dispatch = true) => {
    const description = describeKey(name);
    if (modifierNames.includes(description.key)) held.modifiers.delete(description.key);
    held.keys.delete(description.code);
    const activation = spaceActivation?.code === description.code ? spaceActivation.target : undefined;
    if (activation) spaceActivation = undefined;
    if (!dispatch) return;
    keyTarget(fallback).dispatchEvent(new KeyboardEvent('keyup', keyInit(description)));
    if (activation?.isConnected) activation.click();
  };
  const checkModifiers = names => {
    const wanted = names.map(resolveModifier);
    const unknown = wanted.find(name => !modifierNames.includes(name));
    if (unknown) throw new Error(`Unsupported modifier ${unknown}; use Alt, Control, ControlOrMeta, Meta, or Shift`);
    return wanted;
  };
  // Holds exactly these modifiers, as Playwright's ensureModifiers does, and returns what was held.
  const setModifiers = (names, dispatch = true) => {
    const wanted = checkModifiers(names);
    const previous = [...held.modifiers];
    for (const name of modifierNames) {
      if (wanted.includes(name) && !held.modifiers.has(name)) keyDown(name, undefined, dispatch);
      else if (!wanted.includes(name) && held.modifiers.has(name)) keyUp(name, undefined, dispatch);
    }
    return previous;
  };

  const makeTab = (request, tabId) => {
    const checkRun = () => {
      if (request.cancelled) throw new Error('Browser request cancelled');
      if (request.finished) throw new Error('Browser request is no longer active');
      if (Date.now() >= request.deadline) throw new Error('Browser request timed out');
    };
    const isActive = () => !request.cancelled && !request.finished;
    const wait = async ms => { await new Promise(resolve => setTimeout(resolve, ms)); checkRun(); };
    // Input an action holds only while it runs: a combination's keys, a click's button, a locator
    // action's modifiers and hit-target interceptor. The action lets go when it ends. If the
    // request ends first, the request lets go then, without sending events, so a timer it left
    // running cannot later change what another request holds.
    const hold = letGo => {
      const release = dispatch => {
        if (request.holds.delete(release)) letGo(dispatch);
      };
      request.holds.add(release);
      return release;
    };
    const pause = () => new Promise(resolve => setTimeout(resolve, 40));
    const snapshotOptions = options => ({ mode: 'ai', depth: options?.depth, boxes: options?.boxes ?? false });
    const state = (element, name) => injected.elementState(element, name, true).matches;
    const info = element => {
      const rect = element.getBoundingClientRect();
      return {
        tag: element.localName, role: injected.utils.getAriaRole(element),
        name: injected.utils.getElementAccessibleNameText(element, false),
        text: clip(element.innerText ?? element.textContent ?? '', 2000),
        value: 'value' in element ? element.value : null,
        visible: state(element, 'visible'), enabled: state(element, 'enabled'),
        attributes: Object.fromEntries(Array.from(element.attributes, a => [a.name, clip(a.value, 500)])),
        box: { x: rect.x, y: rect.y, width: rect.width, height: rect.height },
      };
    };
    // The compact form of info for dom, which lists every visible node.
    const domAttributes = ['id', 'name', 'type', 'href', 'placeholder', 'title', 'alt', 'for', 'data-testid', 'aria-label', 'aria-expanded', 'aria-checked', 'aria-selected', 'aria-pressed', 'aria-disabled', 'aria-haspopup'];
    const summary = element => {
      const rect = element.getBoundingClientRect();
      const node = { tag: element.localName, role: injected.utils.getAriaRole(element), name: clip(injected.utils.getElementAccessibleNameText(element, false), 200) };
      const text = collapse(element.innerText ?? element.textContent ?? '');
      if (text && text !== node.name) node.text = clip(text, 120);
      if (typeof element.value === 'string' && element.value && 'labels' in element) node.value = clip(element.value, 200);
      if (!state(element, 'enabled')) node.enabled = false;
      const attributes = Object.fromEntries(domAttributes.filter(name => element.hasAttribute(name)).map(name => [name, clip(element.getAttribute(name), 200)]));
      if (Object.keys(attributes).length) node.attributes = attributes;
      node.box = { x: Math.round(rect.x), y: Math.round(rect.y), width: Math.round(rect.width), height: Math.round(rect.height) };
      return node;
    };
    const budgetHint = 'raise maxChars (--max-chars), lower depth (--depth), or snapshot a region with locator(...).ariaSnapshot()';
    const boundText = (text, maxChars) => {
      if (text.length <= maxChars) return text;
      let end = text.lastIndexOf('\n', maxChars);
      if (end <= 0) end = maxChars;
      request.notes.push(`Snapshot truncated to ${end} of ${text.length} characters; ${budgetHint}.`);
      return text.slice(0, end);
    };
    const boundTree = (nodes, maxChars) => {
      let size = 0, omitted = 0;
      const count = node => typeof node === 'string' ? 1 : 1 + (node.children ?? []).reduce((sum, child) => sum + count(child), 0);
      const visit = list => {
        const kept = [];
        for (const node of list) {
          const { children, ...fields } = typeof node === 'string' ? {} : node;
          const own = typeof node === 'string' ? node : fields;
          const length = JSON.stringify(own).length + 1;
          if (size + length > maxChars) {
            omitted += count(node);
            continue;
          }
          size += length;
          kept.push(children ? { ...own, children: visit(children) } : own);
        }
        return kept;
      };
      const kept = visit(nodes);
      if (omitted) request.notes.push(`Snapshot omitted ${omitted} nodes beyond ${maxChars} characters; ${budgetHint}.`);
      return kept;
    };
    const resolveOptions = options => {
      if (!options) return options;
      return { ...options, has: options.has?.builder(), hasNot: options.hasNot?.builder() };
    };

    // Presses the keys of a combination such as Control+Shift+T in order and releases them in
    // reverse, as Playwright's keyboard.press does.
    const press = async (combination, delay, fallback) => {
      const tokens = [];
      let building = '';
      for (const character of combination) {
        // A + right after another + is the plus key itself, as in Control++.
        if (character === '+' && building) { tokens.push(building); building = ''; } else building += character;
      }
      tokens.push(building);
      const pressed = [];
      const release = hold(dispatch => { while (pressed.length) keyUp(pressed.pop(), fallback, dispatch); });
      let unsupported;
      try {
        for (const token of tokens) {
          unsupported = keyDown(token, fallback) ?? unsupported;
          pressed.push(token);
        }
        if (delay) await wait(delay);
      } finally {
        release(isActive());
      }
      if (unsupported) throw new Error(`${combination} reached the page as key events, but ${unsupported}`);
    };
    // Presses the keys the layout has and inserts other characters, as Playwright's type does.
    const type = async (text, delay, fallback) => {
      for (const character of text) {
        checkRun();
        if (keys.has(character)) {
          await press(character, delay, fallback);
        } else {
          if (delay) await wait(delay);
          insertText(keyTarget(fallback), character);
        }
      }
    };
    const buttonName = button => {
      if (!(button in buttonNumbers)) throw new Error(`Unsupported button ${button}; use left, middle, or right`);
      return button;
    };
    // Coordinates are CSS pixels in the viewport, which are also screenshot pixels.
    const mouse = {
      move: async (x, y, { steps = 1 } = {}) => {
        checkRun();
        const from = { x: pointer.x, y: pointer.y };
        for (let step = 1; step <= steps; step++) movePointer(from.x + (x - from.x) * step / steps, from.y + (y - from.y) * step / steps);
      },
      down: async ({ button = 'left', clickCount = 1 } = {}) => { checkRun(); pressButton(buttonName(button), clickCount); },
      up: async ({ button = 'left', clickCount = 1 } = {}) => { checkRun(); releaseButton(buttonName(button), clickCount); },
      click: async (x, y, { button = 'left', clickCount = 1, delay, steps } = {}) => {
        buttonName(button);
        await mouse.move(x, y, { steps });
        for (let count = 1; count <= clickCount; count++) {
          pressButton(button, count);
          // A click that does not finish lets go of the button without events.
          const release = hold(finished => finished ? releaseButton(button, count) : forgetButton(button));
          if (delay) await wait(delay).catch(error => { release(false); throw error; });
          release(true);
          if (delay && count < clickCount) await wait(delay);
        }
      },
      dblclick: (x, y, options = {}) => mouse.click(x, y, { ...options, clickCount: 2 }),
      wheel: async (deltaX, deltaY) => { checkRun(); turnWheel(deltaX, deltaY); },
    };
    const keyboard = {
      down: async key => {
        checkRun();
        const unsupported = keyDown(key);
        if (unsupported) throw new Error(`${key} reached the page as a keydown, but ${unsupported}`);
      },
      up: async key => { checkRun(); keyUp(key); },
      press: async (key, options = {}) => { checkRun(); await press(key, options.delay); },
      type: (text, options = {}) => type(text, options.delay),
      insertText: async text => { checkRun(); insertText(keyTarget(), text); },
    };
    // Playwright's stable state: the same box in two animation frames. WebKit runs no animation
    // frames while it pauses a page, which then reports itself hidden, so those pages skip it.
    // Resolves 'timeout' when the deadline comes first.
    const stability = async (element, deadline) => {
      if (document.visibilityState !== 'visible') return undefined;
      let timer;
      const result = await Promise.race([
        injected.checkElementStates(element, ['stable'], true),
        new Promise(resolve => { timer = setTimeout(resolve, deadline - Date.now(), 'timeout'); }),
      ]);
      clearTimeout(timer);
      checkRun();
      return result;
    };
    // The middle of the first part of the element in the viewport, or a position in its padding
    // box, rounded as Playwright rounds them.
    const clickPoint = (element, position) => {
      const round = point => ({ x: (point.x * 100 | 0) / 100, y: (point.y * 100 | 0) / 100 });
      if (position) {
        const rect = element.getBoundingClientRect();
        const border = injected.getElementBorderWidth(element);
        return round({ x: rect.x + border.left + position.x, y: rect.y + border.top + position.y });
      }
      for (const rect of element.getClientRects()) {
        const left = Math.max(rect.left, 0), top = Math.max(rect.top, 0);
        const right = Math.min(rect.right, innerWidth), bottom = Math.min(rect.bottom, innerHeight);
        if (right > left && bottom > top && (right - left) * (bottom - top) > 0.99) return round({ x: (left + right) / 2, y: (top + bottom) / 2 });
      }
    };

    // setInputFiles. The host takes the paths that run --file takes. Where WebKit lets it, the
    // client opens the input's file panel with showPicker and the host answers it, so WebKit reads
    // the files as the page needs them. Otherwise, and for an input that opens no panel (such as a
    // disabled one), the host sends their contents, which Playwright sets on the input as it does
    // for a remote browser.
    const chooseFiles = async (locator, files, options) => {
      checkRun();
      const paths = Array.isArray(files) ? files : [files];
      if (!paths.every(path => typeof path === 'string')) throw new Error('setInputFiles takes file paths; write other content to a file first');
      if (!bridge) throw new Error('File upload is unavailable in this host');
      const deadline = Math.min(request.deadline, Date.now() + (options.timeout ?? 5000));
      const checkInput = element => {
        const input = injected.retarget(element, 'follow-label');
        if (!(input instanceof HTMLInputElement) || input.type !== 'file') throw new Error('setInputFiles needs an input[type=file] or its label');
        if (paths.length > 1 && !input.multiple) throw new Error('Non-multiple file input can only accept single file');
        return input;
      };
      const fileInput = async () => checkInput(await locator.element({ ...options, timeout: deadline - Date.now() }));
      await fileInput();
      let payloads = [];
      if (paths.length) {
        let chosen;
        fileChooser = () => {
          const elements = locator.matches();
          let input;
          try {
            input = elements.length === 1 && checkInput(elements[0]);
          } catch {
            return false;
          }
          // showPicker opens the panel without a click, which the page could act on; upstream
          // setInputFiles sends no click either. It throws for an input that opens no panel, such
          // as a disabled one.
          if (!input || typeof input.showPicker !== 'function') return false;
          const before = input.files;
          try {
            input.showPicker();
          } catch {
            return false;
          }
          chosen = { input, before };
          return true;
        };
        try {
          payloads = await bridge.postMessage({ files: paths });
        } finally {
          fileChooser = undefined;
        }
        if (payloads.chosen) {
          // WebKit gives the input a new file list in a task of its own, even for the files it
          // already had, and sends input and change if they differ. Waiting for that list works
          // even when a page stops those events or clears the input inside them.
          while (chosen.input.files === chosen.before) {
            if (Date.now() >= deadline) throw new Error('Locator timed out: WebKit did not set the files on the input');
            await wait(0);
          }
          checkRun();
          return;
        }
      }
      const error = injected.setInputFiles(await fileInput(), payloads);
      if (error) throw new Error(error);
    };

    class Locator {
      constructor(builder) { this.builder = builder; }
      matches() { checkRun(); return this.builder().elements ?? []; }
      async element(options = {}, states = []) {
        const deadline = Math.min(request.deadline, Date.now() + (options.timeout ?? 5000));
        while (true) {
          const elements = this.matches();
          if (elements.length > 1) throw new Error(`Strict locator matched ${elements.length} elements; refine it or use nth()`);
          const element = elements[0];
          if (element?.isConnected && states.every(name => state(element, name))) return element;
          if (Date.now() >= deadline) throw new Error(`Locator timed out waiting for one attached element${states.length ? ' that is ' + states.join(', ') : ''}`);
          await pause();
        }
      }
      // Playwright's pointer action: wait for the element, scroll it into view, check that the
      // pointer reaches it, and act through the mouse while Playwright's hit-target interceptor
      // confirms that each event lands on it. An element that is covered, moving, or out of view
      // gets another attempt until the timeout, scrolled to a different edge each time.
      async pointerAction(options, states, kind, perform) {
        const deadline = Math.min(request.deadline, Date.now() + (options.timeout ?? 5000));
        const modifiers = options.modifiers && checkModifiers(options.modifiers);
        const waits = [0, 20, 100, 100, 500];
        const alignments = [undefined, 'end', 'center', 'start'];
        // Why the last attempt failed, which the timeout reports.
        let problem;
        for (let attempt = 0; ; attempt++) {
          if (attempt) {
            const delay = Math.min(waits[Math.min(attempt - 1, waits.length - 1)], deadline - Date.now());
            if (delay > 0) await wait(delay);
            if (Date.now() >= deadline) throw new Error(`Locator timed out: ${problem}`);
          }
          const element = await this.element({ timeout: deadline - Date.now() }, options.force ? [] : states);
          const unstable = options.force ? undefined : await stability(element, deadline);
          if (unstable === 'timeout') throw new Error(`Locator timed out: ${problem ?? 'the element is still moving'}`);
          if (unstable) {
            problem = unstable === 'error:notconnected' ? 'the element was detached' : 'the element is still moving';
            continue;
          }
          const alignment = alignments[attempt % alignments.length];
          if (alignment) element.scrollIntoView({ block: alignment, inline: alignment, behavior: 'instant' });
          else element.scrollIntoViewIfNeeded(true);
          const point = clickPoint(element, options.position);
          if (!point) {
            problem = 'the element is outside the viewport';
            continue;
          }
          const interceptor = options.force ? undefined : injected.setupHitTargetInterceptor(element, kind, point, false);
          if (typeof interceptor === 'string') {
            problem = interceptor === 'error:notconnected' ? 'the element was detached' : `the element is obscured by ${interceptor}; dismiss what covers it or inspect the page`;
            continue;
          }
          let previous, result = 'done';
          const release = hold(dispatch => {
            if (previous) setModifiers(previous, dispatch);
            if (interceptor) result = interceptor.stop();
          });
          try {
            checkRun();
            if (modifiers) previous = setModifiers(modifiers);
            await perform(point);
          } finally {
            release(isActive());
          }
          if (result === 'done') return;
          problem = `the element is obscured by ${result.hitTargetDescription}; dismiss what covers it or inspect the page`;
        }
      }
      locator(selector, options) { return new Locator(() => this.builder().locator(selector, resolveOptions(options))); }
      filter(options) { return new Locator(() => this.builder().filter(resolveOptions(options))); }
      first() { return this.nth(0); }
      last() { return this.nth(-1); }
      nth(index) { return new Locator(() => this.builder().nth(index)); }
      and(other) { return new Locator(() => this.builder().and(other.builder())); }
      or(other) { return new Locator(() => this.builder().or(other.builder())); }
      async count() { return this.matches().length; }
      async all() { return this.matches().map((_, index) => this.nth(index)); }
      async allTextContents() { return this.matches().map(e => e.textContent ?? ''); }
      async innerText(options) { return (await this.element(options)).innerText; }
      async textContent(options) { return (await this.element(options)).textContent; }
      async getAttribute(name, options) { return (await this.element(options)).getAttribute(name); }
      async inputValue(options) { return (await this.element(options)).value; }
      async isVisible() { const elements = this.matches(); if (elements.length > 1) throw new Error('Strict locator matched multiple elements'); return !!elements[0] && state(elements[0], 'visible'); }
      async isEnabled(options) { return state(await this.element(options), 'enabled'); }
      async elementInfo(options) { return info(await this.element(options)); }
      async boundingBox(options) { const element = await this.element(options); return state(element, 'visible') ? info(element).box : null; }
      async ariaSnapshot(options = {}) { return boundText(injected.ariaSnapshot(await this.element(options), snapshotOptions(options)), options.maxChars ?? defaultMaxChars); }
      async evaluate(fn, arg, options) { return await fn(await this.element(options), arg); }
      async evaluateAll(fn, arg) { return await fn(this.matches(), arg); }
      async waitFor(options = {}) {
        const wanted = options.state ?? 'visible';
        if (!['visible', 'hidden', 'attached', 'detached'].includes(wanted)) throw new Error('Unsupported wait state');
        const deadline = Math.min(request.deadline, Date.now() + (options.timeout ?? 5000));
        while (true) {
          const elements = this.matches();
          if (elements.length > 1) throw new Error('Strict locator matched multiple elements');
          const element = elements[0];
          if (wanted === 'attached' && element?.isConnected || wanted === 'detached' && !element?.isConnected ||
              wanted === 'visible' && element?.isConnected && state(element, 'visible') ||
              wanted === 'hidden' && (!element?.isConnected || !state(element, 'visible'))) return;
          if (Date.now() >= deadline) throw new Error(`Locator timed out waiting for ${wanted}`);
          await pause();
        }
      }
      async scrollIntoViewIfNeeded(options) { (await this.element(options, ['visible'])).scrollIntoView({ block: 'center', inline: 'center' }); }
      async hover(options = {}) {
        await this.pointerAction(options, ['visible'], 'hover', point => movePointer(point.x, point.y));
      }
      async click(options = {}) {
        await this.pointerAction(options, ['visible', 'enabled'], 'mouse', point => mouse.click(point.x, point.y, options));
      }
      dblclick(options = {}) { return this.click({ ...options, clickCount: 2 }); }
      // Like Playwright's dragTo: press on this element, then move to the target and release.
      async dragTo(target, options = {}) {
        // A drag that does not finish lets go of the button without events.
        const release = hold(() => forgetButton('left'));
        try {
          await this.pointerAction({ ...options, position: options.sourcePosition }, ['visible'], 'mouse', point => {
            // A press from an attempt that the hit-target check stopped.
            forgetButton('left');
            movePointer(point.x, point.y);
            pressButton('left', 1);
          });
          await target.pointerAction({ ...options, position: options.targetPosition }, ['visible'], 'drag', async point => {
            await mouse.move(point.x, point.y, { steps: options.steps });
            releaseButton('left', 1);
          });
        } finally {
          release();
        }
      }
      async focus(options) {
        const element = await this.element(options);
        checkRun();
        element.focus();
      }
      async blur(options) {
        const element = await this.element(options);
        checkRun();
        element.blur();
      }
      async press(key, options = {}) {
        const element = await this.element(options);
        checkRun();
        if (deepActiveElement() !== element) element.focus();
        await press(key, options.delay, element);
      }
      async pressSequentially(text, options = {}) {
        const element = await this.element(options, ['visible', 'enabled']);
        checkRun();
        if (deepActiveElement() !== element) element.focus();
        await type(text, options.delay, element);
      }
      async fill(value, options = {}) {
        if (typeof value !== 'string') throw new Error('fill expects a string');
        const element = await this.element(options, ['visible', 'enabled', 'editable']);
        checkRun();
        const result = injected.fill(element, value);
        if (result === 'done') return;
        if (result !== 'needsinput') throw new Error(`Playwright fill failed: ${result}`);
        // Playwright selected the current text. Replacing it through the editor sends
        // beforeinput and input the way typing does, so framework listeners see the change.
        const target = injected.retarget(element, 'follow-label');
        const typed = value ? document.execCommand('insertText', false, value) : document.execCommand('delete');
        if (target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement) {
          if (!typed) {
            target.value = value;
            target.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertReplacementText', data: value }));
          }
          target.dispatchEvent(new Event('change', { bubbles: true }));
        } else if (!typed) {
          throw new Error('Contenteditable insertion failed');
        }
      }
      clear(options) { return this.fill('', options); }
      async selectText(options = {}) {
        const element = await this.element(options, ['visible']);
        checkRun();
        injected.selectText(element);
      }
      async setChecked(checked, options = {}) {
        const element = await this.element(options, ['visible', 'enabled']);
        if (state(element, checked ? 'checked' : 'unchecked')) return;
        await this.click(options);
        if (!state(element, checked ? 'checked' : 'unchecked')) throw new Error('Click did not change the checked state');
      }
      check(options) { return this.setChecked(true, options); }
      uncheck(options) { return this.setChecked(false, options); }
      async selectOption(value, options = {}) {
        const element = await this.element(options, ['visible', 'enabled']);
        checkRun();
        const values = (Array.isArray(value) ? value : [value]).map(v => typeof v === 'string' ? { value: v } : v);
        const result = injected.selectOptions(element, values);
        if (!Array.isArray(result)) throw new Error(`Playwright selectOption failed: ${result}`);
        return result;
      }
      setInputFiles(files, options = {}) {
        const turn = fileChoice.then(() => chooseFiles(this, files, options));
        fileChoice = turn.catch(() => {});
        return turn;
      }
      async dispatchEvent(type, eventInit = {}, options) {
        const element = await this.element(options);
        checkRun();
        injected.dispatchEvent(element, type, eventInit);
      }
    }
    for (const method of ['getByRole', 'getByLabel', 'getByText', 'getByPlaceholder', 'getByTestId', 'getByAltText', 'getByTitle']) {
      Locator.prototype[method] = function(...args) { return new Locator(() => this.builder()[method](...args)); };
    }
    const root = () => document.body || document.documentElement;
    const playwright = {
      locator: (selector, options) => new Locator(() => selectors.locator(selector, resolveOptions(options))),
      domSnapshot: async (options = {}) => { checkRun(); return boundText(injected.ariaSnapshot(root(), snapshotOptions(options)), options.maxChars ?? defaultMaxChars); },
      snapshotJSON: async (options = {}) => { checkRun(); return boundTree(injected.ariaSnapshotJSON(root(), snapshotOptions(options)).json, options.maxChars ?? defaultMaxChars); },
      elementInfo: async selector => await playwright.locator(selector).elementInfo(),
      // Runs here, in the client's isolated world: the DOM is shared, page globals are not.
      evaluate: async (fn, arg) => { checkRun(); return await fn(arg); },
      mouse,
      keyboard,
    };
    for (const method of ['getByRole', 'getByLabel', 'getByText', 'getByPlaceholder', 'getByTestId', 'getByAltText', 'getByTitle'])
      playwright[method] = (...args) => new Locator(() => selectors[method](...args));
    const nodeLocator = nodeId => {
      if (typeof nodeId !== 'string' || !nodeId.startsWith(documentId + ':')) throw new Error('Stale DOM node: capture the current document again');
      return playwright.locator('aria-ref=' + nodeId.slice(documentId.length + 1));
    };
    // Like Playwright's page.evaluate: the function is serialized and runs in the page's own
    // world, so it sees page globals; arguments and results must be JSON-like values.
    const page = {
      evaluate: async (fn, arg) => {
        checkRun();
        if (!bridge) throw new Error('Page evaluation is unavailable in this host');
        const value = await bridge.postMessage({ source: String(fn), isFunction: typeof fn === 'function', args: arg === undefined ? [] : [arg] });
        checkRun();
        return value;
      },
    };
    const tab = {
      id: tabId,
      playwright,
      page,
      url: async () => location.href,
      title: async () => document.title,
      dom_cua: {
        get_visible_dom: async (options = {}) => {
          checkRun();
          const maxChars = options.maxChars ?? defaultMaxChars;
          const tree = injected.ariaSnapshotJSON(root(), { mode: 'ai', boxes: true }).json;
          const nodes = [];
          let size = 0, omitted = 0;
          const visit = list => { for (const node of list) {
            // Unnamed generic containers repeat their children's text; list them only when clickable.
            const listed = node.ref && (!['generic', 'none', 'presentation'].includes(node.role) || node.name || node.cursor === 'pointer');
            const element = listed && injected.querySelector(injected.parseSelector('aria-ref=' + node.ref), document, true);
            if (element) {
              const entry = { node_id: documentId + ':' + node.ref, ...summary(element) };
              const box = entry.box;
              if (box.width > 0 && box.height > 0 && box.x < innerWidth && box.y < innerHeight && box.x + box.width > 0 && box.y + box.height > 0) {
                const length = JSON.stringify(entry).length + 1;
                if (size + length > maxChars) omitted++;
                else { size += length; nodes.push(entry); }
              }
            }
            if (node.children) visit(node.children.filter(child => typeof child === 'object'));
          } };
          visit(tree);
          if (omitted) request.notes.push(`dom listed ${nodes.length} of ${nodes.length + omitted} visible nodes within ${maxChars} characters; raise maxChars (--max-chars) or use a locator for a region.`);
          return { documentId, viewport: { width: innerWidth, height: innerHeight }, nodes };
        },
        click: async ({ node_id }) => await nodeLocator(node_id).click(),
        scroll: async ({ node_id, x = 0, y = 0 }) => {
          checkRun();
          if (node_id) (await nodeLocator(node_id).element()).scrollBy(x, y);
          else window.scrollBy(x, y);
        },
      },
    };
    return tab;
  };
  return {
    openFilePanel: () => fileChooser?.(),
    cancel: id => {
      if (activeRun?.id !== id) return;
      activeRun.cancelled = true;
      activeRun.abort(new Error('Browser request cancelled'));
      activeRun = undefined;
    },
    run: async (id, timeout, script, tabId) => {
      if (activeRun) throw new Error('Another browser request is active');
      const request = { id, deadline: Date.now() + timeout, cancelled: false, finished: false, notes: [], holds: new Set() };
      // Settles the run on cancellation or timeout even while the script awaits something else.
      const aborted = new Promise((_, reject) => { request.abort = reject; });
      aborted.catch(() => {});
      const timer = setTimeout(() => request.abort(new Error('Browser request timed out')), timeout);
      activeRun = request;
      try {
        const fn = new Function('return (' + script + ')')();
        if (typeof fn !== 'function') throw new Error('run expects a function, for example async (tab) => await tab.playwright.domSnapshot()');
        const result = await Promise.race([fn(makeTab(request, tabId)), aborted]);
        if (request.cancelled) throw new Error('Browser request cancelled');
        if (Date.now() >= request.deadline) throw new Error('Browser request timed out');
        // Form submissions and location changes start their navigation in a later task. Waiting
        // one task lets the host see that navigation before this reply, so it reports the new page.
        await new Promise(resolve => setTimeout(resolve, 0));
        const output = { result: result ?? null, tab: tabId, documentId, url: location.href, title: document.title };
        if (request.notes.length) output.notes = request.notes;
        return JSON.stringify(output);
      } finally {
        clearTimeout(timer);
        request.finished = true;
        for (const release of [...request.holds].reverse()) release(false);
        if (activeRun === request) activeRun = undefined;
      }
    },
  };
};
