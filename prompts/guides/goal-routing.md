{%# ymux_guide topic goal_routing (goal manager, goal lead): the rules, then the routing instructions the user has now. %}
{% include shared/routing-rules %}

{% if routing_instructions %}
{% include shared/lead-routing %}
{% else %}
The user has no routing instructions.
{% endif %}
