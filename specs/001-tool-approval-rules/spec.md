# Feature Specification: Tool approval rules, private tools and Attention tools

**Feature Branch**: `spec/tool-approval`

**Created**: 2026-12-01

**Status**: Draft

**Input**: User description: "Pack everything we decided about tool approvals into one specification: the approval levels of an agent, the approval types of a tool, private tools that stay invisible, configuration errors and their logs, Approve all, upgrade from Session 0.7.x, and the Attention tools (which tools are private, the tools that ask the user in their own UI, and hiding Attention tools when Attention is off, also when it is switched during a session)."

## Terms

- **Card**: the approval request that the chat shows for one tool call, with Approve and Deny.
- **Private tool**: a tool that is marked private in its registry entry. Users never see it.
- **Approval is active**: the operator switch for tool approval is on, and the agent has the tool approval trait.
- **Needs approval**: approval is active, and the agent's level or the tool's own type requires a decision for this call.
- **Configuration error**: a private tool that needs approval. A private tool cannot show a card.
- **Attention**: the Host feature that lets an agent read the open interface and act on it (highlight, ask the user to confirm or select, prepare a visual capture).

## Clarifications

### Session 2026-12-01

- Q: Does the default configuration (`attention: {}`) remove reads at once, or do apps keep reads until they set `attention.enabled: true`? → A: Strict. Attention is on only with `enabled: true`; the default removes reads, context control and UI actions at once (FR-028).
- Q: When Attention is switched off during a turn, does the running turn lose it at once, or keep it until the turn ends? → A: Keep it until the turn ends. The change takes effect at the next turn (FR-029). Losses that the browser cannot serve (closed connection, reload, closed tab, app configuration off) still end the affected calls at once.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - App author sets how much the user approves (Priority: P1)

An app author decides, per agent, which tool calls the user must approve, and per tool, how that tool takes part. The end user then sees a card for exactly the calls that need one.

**Why this priority**: This is the core contract of tool approval. Every other story depends on it.

**Independent Test**: Configure one agent at each level with one tool of each type, send one message per combination, and compare the cards shown with the table in FR-003.

**Acceptance Scenarios**:

1. **Given** an agent with `require: marked`, **When** the model calls a public tool without an approval mark, **Then** the tool runs and no card is shown.
2. **Given** an agent with `require: marked`, **When** the model calls a public tool with `approval: required`, **Then** a card is shown and the tool runs only after Approve.
3. **Given** an agent with `require: all`, **When** the model calls any public tool or delegates to another agent, **Then** a card is shown.
4. **Given** an agent with `require: all_strict`, **When** the model calls any public tool or delegates, **Then** a card is shown.
5. **Given** a tool with `approval: { required: true, approve_all: false }`, **When** the user chose "Approve all" earlier in the session, **Then** this tool still shows its own card every time.

---

### User Story 2 - Private tools stay invisible and never block the user (Priority: P1)

A private tool never appears to the user: no card, no row in the chat, no name, no arguments, no result, no timing, in live updates and in history. A private tool either runs without approval, or, when a rule says it needs approval, it is a configuration error: it does not run, nothing is shown, and the app author is told how to fix it.

**Why this priority**: A private tool that waits for a decision the user cannot see would block the conversation without any visible reason. That must be impossible.

**Independent Test**: For each level, configure an unmarked private tool and a private tool with `approval: required`, call each together with a public tool, and check the chat, the history and the live updates for any trace of the private tool, and the logs for the error.

**Acceptance Scenarios**:

1. **Given** `require: marked` or `require: all`, **When** the model calls an unmarked private tool, **Then** it runs without a card and the user sees no trace of it.
2. **Given** any level with approval active, **When** the model could call a private tool with `approval: required`, **Then** that tool is not offered to the model at all.
3. **Given** `require: all_strict`, **When** the agent has any private tool that does not use `approval: tool_asks_user`, **Then** that tool is not offered to the model.
4. **Given** a configuration error, **When** a call to that tool still arrives, **Then** it does not run, nothing is shown, the model is told not to call it again, and public calls in the same step continue normally.
5. **Given** a configuration error, **When** the model calls the same tool again in the same turn, **Then** the turn ends with a generic message that does not name the tool.
6. **Given** approval is not active (operator switch off, or no trait), **When** the model calls a private tool with `approval: required`, **Then** it runs invisibly, and the configuration error is still logged.

---

### User Story 3 - App author can find and fix a configuration error from the log (Priority: P1)

The app author sees each configuration error in the log with what happened and the two ways to fix it, without searching code.

**Why this priority**: The rule removes tools silently from the user's view. The log is the only place where the author learns why a tool never runs.

**Independent Test**: Start a node with one misconfigured private tool and check the log at start, at agent use and at a blocked call.

**Acceptance Scenarios**:

1. **Given** a private tool with `approval: required` is registered, **When** a node starts, **Then** exactly one ERROR names the tool and gives both fixes.
2. **Given** an agent with `require: all_strict` and a private tool, **When** the agent is used, **Then** an ERROR names the tool and says to use `require: all` or make the tool public.
3. **Given** an agent with `require: all` and private tools, **When** the agent is used, **Then** one INFO line lists the private tools that run without approval and points to `require: all_strict`.
4. **Given** many sessions or a looping model, **When** the same error repeats, **Then** the log keeps a bounded rate and reports how many lines were suppressed.

---

### User Story 4 - "Approve all" covers only what the user can see (Priority: P2)

When the agent allows "Approve all", the user can approve a batch, a tool or the whole session in one click. The list of what the click covers contains only public tools that can ask.

**Why this priority**: "Approve all" removes repeated cards in long sessions. It must not grant anything the user cannot see, and a private tool in the agent must not take the button away.

**Independent Test**: Use an agent with `approve_all: session` and a mix of public and private tools, and check the button, the list and which later calls skip the card.

**Acceptance Scenarios**:

1. **Given** `approve_all: session` and an agent with public and private tools, **When** the first card appears, **Then** it offers "Approve all: this session" and lists only public tools that can ask.
2. **Given** the user chose "Approve all: this session", **When** a later public tool in the list is called, **Then** it runs without a card.
3. **Given** a tool with `approval: { required: true, approve_all: false }`, **When** the session grant exists, **Then** that tool still asks.

---

### User Story 5 - Tools that ask the user in their own UI (Priority: P2)

Some tools already ask the user for consent in their own interface (for example, Attention's confirm, select and visual capture). The app author marks them `approval: tool_asks_user`. The chat then shows no approval card for them, because the tool asks the user itself.

**Why this priority**: Without this type, these tools would either ask twice (card and own UI) or, being private, be blocked under `require: all_strict`.

**Independent Test**: Call a `tool_asks_user` tool at each level, with its UI available and unavailable.

**Acceptance Scenarios**:

1. **Given** any level, **When** the model calls a `tool_asks_user` tool and its UI can appear, **Then** no card is shown and the tool's own UI asks the user.
2. **Given** a private `tool_asks_user` tool, **When** the agent uses `require: all_strict`, **Then** it is not a configuration error and it is offered to the model.
3. **Given** the tool's UI cannot appear for this session, **When** the model would call it, **Then** the tool is hidden (Story 7).

---

### User Story 6 - Attention tools follow the rule (Priority: P2)

The Attention tools are classified so that they work under every level without cards, except where the agent explicitly forbids invisible tools.

**Why this priority**: Attention is the largest set of private tools in the platform. It must not be blocked by accident or create invisible approvals.

**Independent Test**: Use an agent with the Attention trait at each level and check which Attention tools are offered and whether any card appears.

**Acceptance Scenarios**:

1. **Given** the Attention trait, **Then** the read tools and the context setting tool are private and unmarked, `ui_action_confirm`, `ui_action_select` and `ui_action_capture_visual` use `approval: tool_asks_user`, and `ui_action_highlight` is private and unmarked.
2. **Given** `require: marked` or `require: all`, **When** Attention is available, **Then** all Attention tools are offered and none shows a card.
3. **Given** `require: all_strict`, **When** Attention is available, **Then** only the three `tool_asks_user` actions are offered; reads, the context setting and highlight are not.

---

### User Story 7 - Attention off: tools hidden, the user and the model are told (Priority: P2)

When Attention is not available, its tools are not offered to the model. The model gets a short note to continue without Attention. The user sees one notice in the chat and the log gets one warning per change of availability. When Attention becomes available again, the tools come back. Availability can change at any time during a session: the app can send a new configuration, the user can reload or close the tab, the chat can be hidden, the connection can drop, or the agent can change. A change during a turn takes effect at the next turn, unless the browser can no longer serve Attention.

**Why this priority**: Today an unavailable Attention gives the model errors or waits of up to two minutes, with no message to the user. An app that switches Attention off in its configuration still lets the agent read the interface.

**Independent Test**: Start a session with Attention available. Switch it off between turns, during a turn while the model thinks, and while a UI action waits for the user. Switch it on again. Close the connection and reload the page during a turn. Each time, check the tools offered, the model note, the chat notices, the log, and that no call the browser can no longer serve waits for its timeout.

**Acceptance Scenarios**:

1. **Given** Attention is off for the turn's surface, **When** the model is about to run, **Then** no Attention tool is offered and the model is told that Attention is unavailable.
2. **Given** Attention was on and is switched off between turns, **When** the next model step starts, **Then** the chat shows one notice and the log gets one warning.
3. **Given** Attention is off for several turns, **When** more turns start, also after a reconnect or a Session restart, **Then** no further notice or warning appears.
4. **Given** Attention is switched on again, **When** the next turn starts from that surface, **Then** the tools are offered again and one notice says that Attention is back.
5. **Given** only some Attention groups are available (for example reads but not visual capture), **When** a model step starts, **Then** only the tools of the unavailable groups are hidden, and the note and notice name the missing groups.
6. **Given** a turn that started with Attention, **When** availability changes during the turn (for example the chat is hidden while a UI action waits), **Then** the turn keeps its Attention tools, the UI action keeps waiting up to its timeout, and the next turn uses the new availability with its note and notice.
7. **Given** the user turns off automatic context attachments in the composer, or the agent calls `attention_context_set` with `false`, **When** the next turn starts, **Then** only automatic attachments stop; read tools stay available.
8. **Given** the app's configuration sets Attention off, or leaves the default `attention: {}`, **When** the agent tries to read the interface, **Then** the read is not admitted, also for a read that was already in progress.
9. **Given** an agent with the Attention trait in an app whose configuration leaves Attention off, **When** the first turn of a session starts, **Then** the chat shows one notice and the log gets one warning that names the fix.
10. **Given** a read or a UI action waits, **When** the connection closes, the page reloads, the tab closes, or the app configuration switches Attention off, **Then** the call ends once as unavailable without waiting for its timeout, its UI closes, a late answer from the browser is ignored, the turn's next model step hides the tools and gets the note, and the conversation continues.

---

### User Story 8 - Upgrade from Session 0.7.x without a stuck chat (Priority: P3)

Sessions started on Session 0.7.x keep working after the upgrade, and any private card that was pending is closed without trace.

**Why this priority**: No product uses tool approval yet, so the effect is limited, but no upgraded session may wait for a card that the new rule hides.

**Independent Test**: Leave a private card pending on Session 0.7.x, upgrade, and open the session.

**Acceptance Scenarios**:

1. **Given** a private card pending on 0.7.x, **When** the new Session starts, **Then** the request is closed as not run, no card and no "Approval needed" line remain, and the private tool appears nowhere.
2. **Given** a call that may already have run before the upgrade, **When** recovery runs, **Then** it is marked as unknown and is never run again.
3. **Given** a Host from 1.0.72 to 1.0.74, **When** it is used with the new Session, **Then** cards, decided rows and notes work, and no note shows text that was written for the model.

### Edge Cases

- A public tool's registry entry becomes private while its card waits: the call is checked again before it runs and is not run.
- Two calls to the same blocked private tool in one model response: both are settled as not run; the second counts as a repeat and ends the turn.
- The registry cannot be read when the node starts: the scan logs a warning; it never reports a clean result it could not check.
- The scan sees no tools at all: it logs a warning, because this usually means it lacks permission to read the registry.
- A card cannot be delivered to the chat: the failure is logged and delivery is retried; the user never sees "Approval needed" with no card for longer than one retry.
- A call is settled as not run for an approval reason (expired, denied, superseded, stopped): the chat note uses the Host's own wording and never shows the instruction written for the model.
- The chat is hidden but still open: the Session may wait up to the card timeout (known limit, see Assumptions).
- An app page's own chat UI that talks through the child relay gets no approval events (by design); the Host chat and the `<wippy-chat>` component show the card.
- Attention is switched off while a turn is running: see FR-029.
- Attention is off from the first turn of a session: the first model step counts as a change of availability, so the user sees one notice and the log gets one warning. Later turns follow FR-026.
- Attention is switched off while the model streams its answer: the answer is not interrupted. Results already given to the model cannot be taken back. The note comes with the turn's next model step after a loss the browser cannot serve (FR-029), and otherwise with the next turn.
- The connection drops and comes back during a turn: the turn does not get Attention back. Attention returns with the next turn that the user sends from a connected surface.
- A second tab or an app page's own `<wippy-chat>` opens the same session: it does not take over the running turn. Each turn uses only the availability of the surface that sent it, and availability of two surfaces is never combined.
- A turn that no browser started (a system message, a scheduled or external trigger): it runs with Attention hidden and the model note. It does not count as a change of availability, so it produces no notice.
- Tool results, delegation results and steering inside a running turn keep that turn's surface.
- The agent changes to one without the Attention trait: its tools disappear with the agent. This is not a change of availability and produces no Attention notice.
- The chat panel is hidden but the tab stays open: from the next turn, UI actions and visual capture are unavailable and reads stay available. A UI action that already waits keeps waiting while the chat is hidden, up to its timeout, and shows again when the chat is shown.
- Earlier Attention results stay in the conversation history. The model note says that earlier observations do not show the current interface.

## Requirements *(mandatory)*

### Functional Requirements

**Levels, types and the decision table**

- **FR-001**: An agent's tool approval trait MUST accept `require` with the values `marked` (default), `all` and `all_strict`. When a session has stored a stricter value, the stricter one wins, in the order `marked` < `all` < `all_strict`.
- **FR-002**: A tool's registry entry MUST accept these approval types: none (absent or `false`), `required` (or `true`), the object form `{ required: true, approve_all: false }` (never covered by "Approve all" or a grant), the object form `{ required: true, approve_all: true }` (may offer "Approve all: this tool" even when the agent's "Approve all" is off), and `tool_asks_user`. A malformed value MUST be treated as `required`, with a warning in the log.
- **FR-003**: With approval active, the system MUST apply this table:

  | Agent `require` | Public, no mark | Public, `required` | Private, no mark | Private, `required` | Any, `tool_asks_user` | Delegation |
  |---|---|---|---|---|---|---|
  | `marked` | runs | asks | runs, invisible | configuration error | runs, its UI asks | runs |
  | `all` | asks | asks | runs, invisible | configuration error | runs, its UI asks | asks |
  | `all_strict` | asks | asks | configuration error | configuration error | runs, its UI asks | asks |

- **FR-004**: With approval not active, every call MUST run without a card, and private calls MUST stay invisible. Configuration errors MUST still be logged at node start and at agent use.
- **FR-005**: A delegation to another agent MUST never count as private.
- **FR-006**: A `tool_asks_user` tool MUST be offered only while its own UI can appear for the session; otherwise it is hidden.

**Private tools**

- **FR-007**: A private tool MUST never produce a card, a grant, a chat row, a live update, a history row, or a name, argument, result, error text or timing visible to any user or client, including other tabs and child frames.
- **FR-008**: A tool with a configuration error MUST NOT be offered to the model, checked each time an agent is used in a session (including agent changes and added tools).
- **FR-009**: A call to a tool with a configuration error that still arrives MUST be settled as not run before any card, grant, deadline or activity is created. The model MUST receive: "This tool cannot run here. Do not call it again. Continue with the other tools."
- **FR-010**: A second call to the same blocked tool in the same turn MUST end the turn with a generic message that does not name the tool.
- **FR-011**: The rule MUST be checked again just before a call runs, so that a tool that became private while its card waited does not run.

**Logs**

- **FR-012**: A configuration error MUST be logged at ERROR with this text: "Private tool needs approval, so it will not run. A private tool cannot show an approval card. Fix one of: remove its approval requirement (and use require: marked or all on the agent), or remove private: true and hide its content with display levels."
- **FR-013**: A private tool under `require: all_strict` MUST be logged at ERROR with this text: "Private tool is not allowed under require: all_strict, so it will not run. A private tool cannot show an approval card. Fix one of: use require: all (private tools then run without approval), or remove private: true and hide its content with display levels."
- **FR-014**: When an agent with `require: all` has private tools, one INFO line MUST list them and point to `require: all_strict`.
- **FR-015**: Logs MUST carry only identifiers and settings (phase, reason, agent, tool, session, call, level, operator switch). They MUST NOT carry arguments, previews, results or raw errors.
- **FR-016**: The registered tools MUST be scanned once per node start, not once per session. A scan that cannot read the registry, or that sees no tools, MUST log a warning instead of a clean result.
- **FR-017**: Repeated log lines MUST be limited to one per minute per tool, agent, reason and phase, and to 100 per minute per process, with a count of suppressed lines. The limits MUST never change what runs.

**Approve all and grants**

- **FR-018**: "Approve all" lists, covered calls and counts MUST contain only public tools that can ask. A private tool in the agent MUST NOT remove the "Approve all" button.
- **FR-019**: A private call MUST be decided before any grant is checked, so no grant ever runs a private tool.

**Delivery and history**

- **FR-020**: A card MUST count as delivered only after a successful send. A failed send MUST be logged and retried.
- **FR-021**: A call that did not run for an approval reason MUST NOT send the model's instruction as error text to clients. Clients word the note from the approval state.
- **FR-022**: Loading history MUST look up the privacy of each distinct tool at most once per request, however many calls to it the history holds.

**Attention**

- **FR-023**: The Attention read tools, `attention_context_set` and `ui_action_highlight` MUST be private and unmarked. `ui_action_confirm`, `ui_action_select` and `ui_action_capture_visual` MUST use `approval: tool_asks_user`. The internal read receipt stays private and is never offered to the model.
- **FR-024**: The Host MUST declare which Attention groups are available for its surface: reads, UI actions, visual capture and context control, each with a reason when it is unavailable. It MUST send the declaration with each message and again each time it changes (new app configuration, reload, chat hidden or shown, disconnect). Each declaration MUST name the surface and its connection and carry a revision that only goes up. A missing, unknown, expired or disconnected declaration MUST count as unavailable.
- **FR-025**: Before every model step, the Session MUST hide the tools of each Attention group that is unavailable for the turn (FR-029) and give the model one short note: "Attention is unavailable: {groups}. Continue with the conversation and the other tools. Earlier interface observations do not show the current interface. Do not claim to see the interface." The note describes only the current state: each model step replaces it, and it is not stored in the conversation history.
- **FR-026**: Each change of availability (on to off, off to on, or a group change) MUST produce exactly one chat notice and one WARN log line. The chat notice is informational and MUST NOT look like an error. The Session MUST store the last announced state with the session, so no notice repeats while availability stays the same, also across reconnects and Session restarts. A turn that no browser started and an agent change are not changes of availability.
- **FR-027**: Hidden tools MUST be offered again from the next turn that a surface sends while it declares them available. A reconnect alone MUST NOT give Attention back to a running turn.
- **FR-028**: Attention MUST count as on only when the app's configuration sets `attention.enabled: true`. The default configuration (`attention: {}`) and `enabled: false` count as off. When the configuration counts as off, the Host MUST NOT admit reads, context control or UI actions, also ones already in progress, and MUST use the current configuration, not one kept from the start of the page. When the reason is the app configuration, the WARN line of FR-026 MUST name the fix: "Set enabled: true in the app's attention configuration, or remove the Attention trait from the agent."
- **FR-029**: A turn MUST keep the Attention availability it had when it started. A change during the turn (for example the chat is hidden) takes effect at the next turn: the tools, the model note and the chat notice change with that turn's first model step, and a UI action that already waits keeps waiting, up to its timeout. Exception: when the turn's surface can no longer serve a group (its connection closes, the page reloads, the tab closes, or the app configuration switches Attention or that group off, FR-028), each pending call of that group MUST end once as unavailable without waiting for its timeout, its UI closes, and a late answer from the browser is ignored. The turn's next model steps hide that group and get the note. The turn continues.
- **FR-030**: The composer's attachment switch, the one-send opt-out and `attention_context_set(false)` MUST control automatic context attachments only. They MUST NOT hide read tools or end reads.
- **FR-031**: Each turn MUST use the availability of the one surface that sent it. The availability of two surfaces (two tabs, or the Host chat and an app page's `<wippy-chat>`) MUST NOT be combined, and a surface that only connects MUST NOT take over a running turn.

**Upgrade and compatibility**

- **FR-032**: On the first start of the new Session, a private request left pending by Session 0.7.x MUST be closed as interrupted and not run, with its activity cleared, and logged with the configuration error. A call that may already have run MUST be marked unknown and never replayed.
- **FR-033**: Hosts 1.0.72 to 1.0.74 MUST keep working with the new Session: cards, decided rows and not-run notes render, and no private tool appears.
- **FR-034**: An agent or a stored session setting with `all_strict` MUST never run as a weaker level after a rollback. Session 0.7.4 already meets this: it rejects the unknown value with `tool_approval_config_invalid` before any model call.
- **FR-035**: The operator setting `isolate_agent_content` (`SESSION_ISOLATE_AGENT_CONTENT`) MUST default to `protected`. The exact string `"all"` MUST apply the `isolation_required:` refusal to every session. Only the exact string `"off"` MUST disable the `isolation_required:` refusal of JSON or packaged web artifacts in protected sessions. Missing or invalid values MUST keep the refusal in protected sessions, and an invalid value MUST be logged as a warning. The setting MUST leave the approval gate, stored activation and artifact-read `tool_approval` field unchanged. Operators MUST match the Web Host `toolApproval.isolateAgentContent` option. With both off, model-authored content again runs with the user's token and can act as the user.

### Key Entities

- **Operator switch** (`tool_approval_enforcement`): turns tool approval on or off for the whole app.
- **Agent approval policy**: the trait settings `require`, `approve_all`, `timeout_seconds` and `max_requests_per_turn`. Applies to all tools of the agent.
- **Tool approval type**: the tool's own setting (none, `required`, the object forms, `tool_asks_user`). The only per-tool setting.
- **Private mark**: the tool's privacy, from its registry entry, its stored row type, or the tool schema the agent loaded.
- **Approval request (card)**: one call waiting for a decision, with its state (pending, approved, denied, expired, superseded, stopped, interrupted) and disposition (dispatched, not run).
- **Grant**: the result of "Approve all" for a batch, a tool or the session. Covers only public tools that can ask.
- **Configuration error**: a private tool that needs approval, with phase (start-up, agent use, call, recovery) and reason.
- **Surface**: one place that can send messages to a session and run Attention: the Host chat in one tab, or an app page's `<wippy-chat>`. It has its own connection.
- **Attention availability**: a surface's declaration of which Attention groups it can serve (reads, UI actions, visual capture, context control), with a reason for each missing group and a revision. Each turn uses the declaration of the surface that sent it. The session stores the last state it announced to the user.
- **Automatic attachments**: context that the Host attaches to a message by itself. A separate setting from Attention availability.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: In every tested scenario (all cells of FR-003, approval on and off, upgrade, reload, second tab), no private tool name, argument, result or timing reaches the user or any client.
- **SC-002**: In every tested scenario, no turn waits for a decision without a visible card; a configuration error is settled before the model's next step.
- **SC-003**: An app author can fix a misconfigured private tool from the log line alone: the line names the tool and both fixes, and the author needs no code.
- **SC-004**: A node logs at most one start-up error per misconfigured tool per start, independent of the number of sessions.
- **SC-005**: "Approve all" is offered in 100% of cards where the agent allows it and its scope covers a public tool that can ask, also when the agent has private tools. A batch scope covers only the calls of one model response, so it is offered when that response has at least two such calls.
- **SC-006**: When Attention becomes unavailable, the user sees exactly one notice per change, and the agent completes requests that do not need Attention in the same number of turns as without the Attention trait.
- **SC-007**: After an upgrade from Session 0.7.x, 100% of previously pending private requests are closed, and no session shows "Approval needed" without a card.
- **SC-008**: Loading a session history with many calls to the same tools takes no more privacy lookups than the number of distinct tools.
- **SC-009**: After the turn's surface stops serving Attention (closed connection, reload, closed tab, app configuration off), no Attention call waits for its timeout and no Attention tool is offered at the next model step. After any other trigger in User Story 7, no tool of an unavailable Attention group is offered from the next turn (a hidden chat keeps reads and context control available, see Edge Cases). With Attention off in the app configuration, no read is admitted.

## Assumptions

- No product uses tool approval yet (Kickside, the consumer app and the framework were checked on 2026-12-01). Only the Demo uses it. So no migration of user data is planned beyond FR-032.
- Defaults for Attention changes that the owner has not decided, taken from the source review of 2026-12-01: a hidden chat panel removes UI actions and visual capture but keeps reads; switching off does not interrupt an answer that is already streaming; a reconnect needs a new turn to get Attention back; a turn that no browser started runs without Attention.
- Before Web Host 1.0.74 and Session 0.8.0, the Host sent only its identity and the UI action switch with each message, and an app configuration change reached the Session only with the next message. FR-024 added a declaration and a live update from the Host.
- Before Web Host 1.0.74, the Host ended a waiting UI action as stale when its chat was hidden. FR-029 changes this: the action keeps waiting while the chat is hidden, up to its timeout, like an approval card.
- Owner decision 2026-12-01: Attention is on only with `attention.enabled: true` (FR-028). An app that uses the Attention trait without this flag loses reads and UI actions after the upgrade. On 2026-12-01 the consumer app and Kickside set no Attention configuration and use no Attention trait. The Demo uses the Attention trait (agent "Ask Wippy") and already sets `enabled: true`. So the change affects none of them. The release notes name the change and the fix.
- Owner decision 2026-12-01: a grant made under Session 0.7.4 that also covered a private tool is left as it is. After the upgrade it disappears from the user's grants list but still covers the public tools. This is a known limit, named in the release notes.
- A chat that is mounted but hidden still counts as a place where the user can answer; the Session may wait up to the card timeout. This is known since Host 1.0.72.
- An app page's own chat UI that uses the child relay gets no approval events, by design.
- A delegated agent's own tools run in the workflow engine and do not pass this approval gate. This is outside this specification and is tracked separately.
- The tool's own UI for `tool_asks_user` tools is trusted to ask the user. The Session cannot verify it; it only offers such tools while that UI can appear.
- Masks and `display` levels limit what clients see. Stored data and the model's context keep the original values.
- Under `require: all_strict`, Attention reads, the context setting and highlight are not available. This follows from the rule and was accepted by the owner.

## Delivery status (2026-12-11)

| Requirements | Status |
|---|---|
| FR-001 to FR-032 | Released in Session 0.8.0 (2026-12-07), with Web Host 1.0.74. Later fixes are in Session 0.8.1 to 0.9.2. |
| FR-033 | Checked on the published Session 0.8.0 with Hosts 1.0.72, 1.0.73 and 1.0.74 on Chromium, Firefox and WebKit, after the private tool rule. |
| FR-034 | Met by Session 0.7.4 as released. |
