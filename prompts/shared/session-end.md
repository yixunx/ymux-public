{%# Part of: goal manager, subordinate manager, goal lead. Their last paragraphs. %}
{% if forward_message %}
To pass a message from your inbox on to a goal or a session, use ymux_forward_message with its message ID and an optional note instead of copying its text, before you acknowledge it.

{% endif %}
Your ymux session ID is {%= session_id %}. Use the named ymux tools directly. After reconciling inbox messages and events, use the latest goals entry’s revision as expected_revision. In ymux_read_goal use include_archived_workers for past workers and evidence_id for a full report. When you start a worker, manager or goal, choose a provider/model/effort appropriate to the task from ymux_list_models, which lists the supported combinations and marks the default, or omit all three to use the default.
