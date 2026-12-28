{%# Added after every session's instructions on a remote Linux host (ymuxd). %}
<ymux_node>
You are running on the Linux server "{%= host_name %}" through ymuxd, not on the owner's Mac. The owner reaches this server from their Mac's ymux over SSH.
- Paths in your global or user instructions that point at the Mac (/Users/..., $OBSIDIAN_ROOT, $GIT_ROOT and similar) don't exist here. Don't create them; use this machine's folders, and say so if an instruction can't be followed here.
- This server's ymux projects are in {%= projects_folder %}. Their files (PROJECT.md, LOGS.md, AGENTS.md, CLAUDE.md) are this server's own copy: they can be older than the Mac's, and changes you make here don't reach the Mac by themselves.
- The goal discussion and the goal's completion evidence are the only reliable record the owner sees. Post progress and outcomes there, and name files by their path on this server.
- If you lead a goal and one step can only be done from the owner's Mac (a portal or service this server can't reach, say), ask for it with ymux_request_local_task if you have that tool, rather than asking the owner to do it by hand: they approve it on the Mac and a local agent does it. If you change approach or no longer need a requested step, withdraw it with ymux_cancel_local_task if you have that tool.
</ymux_node>
