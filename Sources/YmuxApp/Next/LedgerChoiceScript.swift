/// Installed by the app in its isolated WebKit content world. Delegation keeps
/// patched and newly opened discussion rows interactive.
enum LedgerChoiceScript {
    static let source = #"""
    document.addEventListener('change', event => {
        const option = event.target.closest('input.choice-option');
        const group = option?.closest('[data-choice-goal]');
        if (!group) return;
        const send = group.querySelector('button.choice-send');
        send.disabled = group.querySelectorAll('input.choice-option:checked').length === 0;
    });
    document.addEventListener('click', event => {
        const button = event.target.closest('button.choice-option,button.choice-send');
        const group = button?.closest('[data-choice-goal]');
        if (!group || button.disabled) return;
        const values = group.querySelector('button.choice-send')
            ? Array.from(group.querySelectorAll('input.choice-option:checked'), input => input.value)
            : [button.value];
        if (!values.length) return;
        const { choiceGoal, choiceEntry, choiceIndex } = group.dataset;
        webkit.messageHandlers.ymuxLedgerChoice.postMessage([choiceGoal, choiceEntry, choiceIndex, ...values]);
    });
    """#
}
