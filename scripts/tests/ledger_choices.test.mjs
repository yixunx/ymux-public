import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { runInNewContext } from 'node:vm';

function discussion() {
    const swift = readFileSync(new URL('../../Sources/YmuxApp/Next/LedgerChoiceScript.swift', import.meta.url), 'utf8');
    const script = swift.match(/#"""\n([\s\S]+?)\n\s*"""#/)?.[1];
    assert.ok(script, 'read the shipped discussion script');
    const listeners = {};
    const messages = [];
    const document = {
        addEventListener: (name, handler) => { listeners[name] = handler; },
    };
    const webkit = { messageHandlers: { ymuxLedgerChoice: { postMessage: value => messages.push(Array.from(value)) } } };
    runInNewContext(script, { document, webkit });

    function request(entry, values, multiple = false) {
        const send = { disabled: true };
        const options = values.map(value => ({ value, checked: false }));
        const group = {
            dataset: { choiceGoal: 'goal', choiceEntry: entry, choiceIndex: '0' },
            querySelector: selector => selector === 'button.choice-send' && multiple ? send : null,
            querySelectorAll: selector => selector === 'input.choice-option:checked' ? options.filter(option => option.checked) : [],
        };
        function dispatch(name, selector, target) {
            listeners[name]({ target: { closest: query => query === selector ? target : null } });
        }
        for (const target of [...options, send]) target.closest = selector => selector === '[data-choice-goal]' ? group : null;
        return {
            send,
            click(index) { dispatch('click', 'button.choice-option,button.choice-send', options[index]); },
            check(index, checked) {
                options[index].checked = checked;
                dispatch('change', 'input.choice-option', options[index]);
            },
            submit() { dispatch('click', 'button.choice-option,button.choice-send', send); },
        };
    }
    return { request, messages, listeners };
}

test('a single choice sends its exact text on click, including in a patched row', () => {
    const { request, messages, listeners } = discussion();
    listeners.click({ target: { closest: () => null } });
    assert.deepEqual(messages, [], 'read-only markup cannot send');
    request('inserted', ['**Sage green** & "white"', 'Barn red']).click(0);
    assert.deepEqual(messages, [['goal', 'inserted', '0', '**Sage green** & "white"']]);
});

test('checkboxes wait for Send and stay scoped to their request', () => {
    const { request, messages } = discussion();
    const first = request('one', ['Roller', 'Brush', 'Drop cloth'], true);
    const other = request('two', ['Mask', 'Gloves'], true);
    first.submit();
    first.check(2, true);
    other.check(0, true);
    first.check(0, true);
    first.check(1, true);
    first.check(1, false);
    assert.deepEqual(messages, []);
    assert.equal(first.send.disabled, false);
    first.submit();
    assert.deepEqual(messages, [['goal', 'one', '0', 'Roller', 'Drop cloth']]);
});
