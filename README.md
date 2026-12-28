# ymux

ymux is a macOS app that orchestrates coding agents. This README doesn't describe how to set it up, because the app is built around my personal habits and isn't that useful to other people as is. Instead, it describes the features I found useful, to hopefully offer some inspiration.

## Goals
The unit of work in ymux is called a "goal". A goal can be in 3 possible states:
1. It's being worked on by agents.
2. It's waiting for some actions from the user.
3. It's waiting for something that ymux can help check (e.g. a timer, or updates to a GitHub PR).

Each goal has a "lead agent": a Codex, Claude Code, pi, or Antigravity CLI session, using any model and effort level that CLI offers.

## Goal Discussion
Each goal has a discussion thread, and this is where I talk to the agents. The agents are given tools to read and reply to the discussion thread. With this, the goal basically works like a GitHub issue: I create a goal and specify what I want, agents work on it and post important updates to the thread, and I post my reply, which ymux sends to the lead agent.

<p align="center">
  <img src="screenshots/goal-discussion.png" alt="Goal discussion"><br>
  <sub>Middle: discussion thread; Right: agent session in Ghostty terminal</sub>
</p>

This is helpful because I don't really like reading the output of agent CLIs: it's littered with tool calls and intermediate progress messages, and it doesn't render math properly.

This also decouples the goal's important context from the agent sessions. Now it's easy to replace an agent with one on a different harness or clear the agent session as needed. I don't need to think about explicitly handing over context or doing hacky things such as "parse the session history of one harness and inject it into a session from a different harness," because the new agent can just read the goal to get the important context.

## Goal Manager
I think it's helpful to have a "meta" agent that can do everything that you can do in the app. In ymux, this is called the "goal manager" agent. I can talk to it to start new goals, chat about the status of all goals, let it reorder the goals in the sidebar based on what it thinks is important, etc.

The goal manager can pick the harness and model upon creating new goals, and this is a good way to A/B test new models when they come out.

<p align="center">
  <img src="screenshots/goal-manager.png" alt="Goal manager">
</p>

<p align="center">
  <img src="screenshots/routing-instructions.png" alt="Routing instructions"><br>
  <sub>Specify routing instructions to help the goal manager choose models</sub>
</p>

## Background Goals
A goal can be marked as "background", which makes it hidden when it doesn't explicitly need me. This is just a simple UI tweak, but I think the concept is quite important: once we get past a certain point in improving the agent setup, **the only real way to get more value out of agents is to have more background agents that don't need human input**. We can keep making our interactions with agents more pleasant and versatile, but it's going to provide diminishing returns because we are still bounded by how much we can prompt the agents. At that point it's more useful to invest the time into setting up these background agents and making it easier to do so.

For example, for some personal apps that I maintain, I have background goals that suggest work to me by periodically researching new discoveries in the field and the progress of similar apps.

ymux itself is maintained by a background goal too: I file GitHub issues, and a background goal picks them up, fixes them, and ships a new release.

ymux has these features that make it easier to have background goals that run forever:
1. As mentioned above, the goal discussion thread retains the important context so I can easily upgrade the agent as new harnesses and models come out.
2. ymux runs "triggers", which are scripts that detect whether a goal's agent should be prompted to do some work again. For example, there are built-in triggers that watch GitHub issue or PR updates. Agents can also register their own trigger scripts, but they need to be approved by a human.
3. Agent sessions are stopped when the agents are waiting for triggers, which helps save computer memory.
4. A goal can be configured to have its agent session replaced with a fresh one when it finishes a run and starts waiting for triggers again, so each run can start afresh without having irrelevant history in the context window.

## Guided Review
To help with reviewing code, ymux gives agents tools to create "review guides" for display under the goal. A review guide breaks a diff into steps with explanations. I can comment on any step or line of code, and the agent will respond in the review UI. 

ymux doesn't control how the diff should be broken down into steps, and it's up to the agents to decide. I like to have my agents break down the diff into logical steps "as if someone is making the change from scratch".

<table>
  <tr>
    <td width="33%" align="center" valign="top"><img src="screenshots/guided-review-step.png" alt="Guided review step"><br><sub>Each step has explanations</sub></td>
    <td width="33%" align="center" valign="top"><img src="screenshots/guided-review-video.png" alt="Guided review video"><br><sub>The explanations can include images and videos too (I usually ask for a video in 3Blue1Brown style)</sub></td>
    <td width="33%" align="center" valign="top"><img src="screenshots/guided-review-comments.png" alt="Guided review comments"><br><sub>Comments are handled by the lead agent</sub></td>
  </tr>
</table>

Side note: we all run into the issue of having too much code to review as we get better at generating PRs using AI. There are two solutions:
1. We can get better at reviewing.
2. Or we can claim that reviews are no longer useful and get rid of code reviews (in their current form).

I personally think 2 is the way to go (which is more or less the consensus now?), and if the agent's output is not good enough then we should try creating more background agents to catch and fix issues instead of going straight to requiring humans to spend time doing low-value reviews (I'd say this'll be another form of [The Bitter Lesson](http://www.incompleteideas.net/IncIdeas/BitterLesson.html): approaches that leverage compute will work better than approaches that leverage human knowledge). That said, I also think 1 is under-invested in general and we can absolutely leverage AI to improve our review workflows as much as we leverage AI to improve our coding workflows. Even if we move to 2, we probably still want to review _something_, and the lessons learned in building 1 can still be useful.

## Inbox
It can be a bit overwhelming to look at 50 goals in the sidebar that all require human actions. I sometimes switch to the "inbox view" that shows one goal at a time.

<p align="center">
  <img src="screenshots/inbox.png" alt="Inbox"><br>
  <sub>Inbox view hides other goals from the sidebar</sub>
</p>

I think an inbox view is helpful only when:
1. It gives me everything I need to work on the current goal.
2. It hides everything from other goals.
3. I am confident that I can get through all important things by going through the inbox in its order.

1 and 2 are provided by the UI but 3 is a bit more tricky. I sometimes need to pre-sort important tasks into a group and use the inbox view just for that group to make sure I work on the right tasks.

## Swarm

<p align="center">
  <img src="screenshots/canvas-workers.png" alt="Canvas workers">
</p>

Each goal's lead agent can start "worker" agents. The lead agent chooses harness, model, and effort level when starting the worker. Each agent has an inbox that lets agents communicate with each other. I haven't spent that much time on polishing this, and it's only one level (workers can't start other workers), so it's not a full-featured "agent swarm", but I like to keep it simple this way, and having more swarm features isn't necessarily useful ([relevant read](https://claude.com/resources/articles/building-agents-when-to-fold-subagents-into-your-main-agent-loop)).

I use this to let different models review each other's work, or let different models own different sub-tasks for a goal based on what I think they are good at.

## Remote Goals
A goal can be handled by agents running on a remote host. This is achieved by installing a `ymuxd` program on the remote host. A goal can be transferred between local and remote. ymux syncs the goal itself and the git checkouts linked to the goal, and the user needs to sync any other files that the agents might need to work on the goal.

Right now this is at the goal level: a goal is either fully local or fully remote. It might be cool to have local and remote agents collaborate on the same goal, but I haven't found a real use case for that, and the security story is a bit murky if we allow remote agents to drive local agents, so I think keeping it at the goal level is good for now.

## Pull vs Push
When picking what to build into the app, I split features into two camps:
1. We can provide things that agents can "pull" from, like tools and files.
2. Or we can "push" things to the agent, like providing a carefully crafted AGENTS.md, dynamically injecting prompts to give agents the relevant context, or modifying the agent's context to improve token usage and prompt caching, etc. 

Both can be useful, but I focus on the "pull"-shaped things because these are less likely to backfire and will scale better as models get better. I also don't want to spend the effort to keep the "push"-shaped features up to date (e.g. [the Claude Code team deletes a bunch of their system prompt every time a new model comes out](https://www.youtube.com/watch?v=qyPCVqFUyDo&t=240s)).

Relevant: https://github.com/microsoft/FreeHand

And for the "pull"-shaped things, we can provide tools for accessing them, but I think it's useful to also have the data be available in some well-known format, like a plaintext file or a SQLite DB, so that agents can come up with their own access patterns when the tools we provide aren't good enough. For example, the ymux goal discussion thread is just a plaintext file on disk, and agents are encouraged to read the file directly if the thread gets long and the tools we provide are no longer versatile enough to extract the important information.

## Is It Worth The Time?
I think everyone who uses agents on a daily basis should consider building their own UI or using one that they can easily contribute changes to. If you just use a UI produced by someone else, then there's likely something that doesn't quite work for you and slows you down, and it's good to be in a position where you can use AI to quickly make the tool work well for you.

<p align="center">
  <img src="https://imgs.xkcd.com/comics/is_it_worth_the_time.png" alt="xkcd 1205: Is It Worth the Time?"><br>
  <sub><a href="https://xkcd.com/1205/">https://xkcd.com/1205/</a></sub>
</p>
