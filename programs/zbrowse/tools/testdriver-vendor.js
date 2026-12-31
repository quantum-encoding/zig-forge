// zbrowse's part of testdriver: what a user does is written to the console as a list, and
// src/wpt_page.zig does it before the page's next task.
(() => {
    const it = window.test_driver_internal, say = console.debug.bind(console), later = setTimeout.bind(window);
    // WebDriver's code points for keys that type nothing.
    const keys = { E001: 'Cancel', E003: 'Backspace', E004: 'Tab', E005: 'Clear', E006: 'Enter', E007: 'Enter', E008: 'Shift', E009: 'Control', E00A: 'Alt', E00B: 'Pause', E00C: 'Escape',
        E00D: ' ', E00E: 'PageUp', E00F: 'PageDown', E010: 'End', E011: 'Home', E012: 'ArrowLeft', E013: 'ArrowUp', E014: 'ArrowRight', E015: 'ArrowDown', E016: 'Insert', E017: 'Delete',
        E031: 'F1', E032: 'F2', E033: 'F3', E034: 'F4', E035: 'F5', E036: 'F6', E037: 'F7', E038: 'F8', E039: 'F9', E03A: 'F10', E03B: 'F11', E03C: 'F12', E03D: 'Meta',
        E050: 'Shift', E051: 'Control', E052: 'Alt', E053: 'Meta' };
    const named = (c) => keys[c.codePointAt(0).toString(16).toUpperCase()] ?? c;
    const held = { Shift: false, Control: false, Alt: false, Meta: false };
    const mods = () => ({ shift: held.Shift, ctrl: held.Control, alt: held.Alt, meta: held.Meta });
    const at = { x: 0, y: 0 };
    // In between, all that was already waiting has its turn.
    const done = async (list) => {
        say('WPT-DRIVE ' + JSON.stringify(list));
        for (let i = 0; i < 3; i++) await new Promise((r) => later(r, 0));
    };
    const key = (c, down) => {
        const k = named(c);
        if (k in held) held[k] = down;
        return { do: down ? 'key_down' : 'key_up', key: k, text: down && k.length <= 2 && !held.Control && !held.Alt && !held.Meta ? k : '', ...mods() };
    };
    const middle = (e) => {
        const r = e.getClientRects()[0] ?? e.getBoundingClientRect();
        const [l, t, w, h] = [Math.max(0, r.left), Math.max(0, r.top), Math.min(innerWidth, r.right), Math.min(innerHeight, r.bottom)];
        return { x: Math.floor((l + w) / 2), y: Math.floor((t + h) / 2) };
    };
    let last = { when: 0, count: 0, x: 0, y: 0 };
    const pressed = (button) => {
        const now = performance.now();
        const again = now - last.when < 500 && last.x === at.x && last.y === at.y && last.button === button;
        last = { when: now, count: again ? last.count + 1 : 1, x: at.x, y: at.y, button };
        return last.count;
    };
    it.in_automation = true;
    it.click = (element, coords) => done([{ do: 'move', ...Object.assign(at, coords), ...mods() }, { do: 'press', ...at, button: 0, clicks: pressed(0), ...mods() }, { do: 'release', ...at, button: 0, clicks: last.count, ...mods() }]);
    it.send_keys = async (element, text) => {
        if (element.getRootNode().activeElement !== element) element.focus();
        await done([...text].flatMap((c) => [key(c, true), key(c, false)]));
    };
    it.action_sequence = async (sources) => {
        const ticks = Math.max(0, ...sources.map((s) => s.actions.length));
        for (let i = 0; i < ticks; i++) {
            const list = [];
            let pause = 0;
            for (const s of sources) {
                const a = s.actions[i];
                if (!a) continue;
                if (s.type === 'pointer' && (s.parameters?.pointerType ?? 'mouse') !== 'mouse') throw new Error('Only the mouse is there');
                switch (a.type) {
                    case 'pause': pause = Math.max(pause, a.duration ?? 0); break;
                    case 'keyDown': list.push(key(a.value, true)); break;
                    case 'keyUp': list.push(key(a.value, false)); break;
                    case 'pointerMove': {
                        const from = a.origin === 'pointer' ? at : a.origin instanceof Element ? middle(a.origin) : { x: 0, y: 0 };
                        Object.assign(at, { x: from.x + a.x, y: from.y + a.y });
                        list.push({ do: 'move', ...at, ...mods() });
                        break;
                    }
                    case 'pointerDown': list.push({ do: 'press', ...at, button: a.button ?? 0, clicks: pressed(a.button ?? 0), ...mods() }); break;
                    case 'pointerUp': list.push({ do: 'release', ...at, button: a.button ?? 0, clicks: last.count || 1, ...mods() }); break;
                    case 'scroll': {
                        const from = a.origin instanceof Element ? middle(a.origin) : { x: 0, y: 0 };
                        Object.assign(at, { x: from.x + a.x, y: from.y + a.y });
                        list.push({ do: 'wheel', ...at, dx: a.deltaX, dy: a.deltaY, ...mods() });
                        break;
                    }
                    default: throw new Error(`${a.type} is not there`);
                }
            }
            if (list.length > 0) await done(list);
            if (pause > 0) await new Promise((r) => later(r, pause));
        }
    };
})();
