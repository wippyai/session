# Attention availability protocol

This contract defines the target behavior for the Session build (B-S), Host
build (B-H), agent module change (B-F), and Demo tests. Released modules do not
yet implement the contract. The seven C1 decisions remain fixed.

## 1. Scope and terms

The contract controls which tools the model can use and which browser can serve
them. It applies even when native tool approval is inactive.

| Term | Meaning |
| --- | --- |
| Surface | One Host chat or `<wippy-chat>` that submits a turn, with its own authenticated connection. |
| Group | One of `reads`, `ui_actions`, `visual_capture`, and `context_control`. |
| Declaration | A complete statement of availability for one surface, with a revision. |
| Turn snapshot | The declaration selected when an accepted input activates its turn, plus the authenticated connection and Host binding. |
| Forced loss | Loss caused by `disconnected`, `config_off`, `actions_off`, or `capture_off`. It can reduce a running turn's snapshot. |
| Notice | An informational system row stored in history, with a live event for the same row. |

Availability grants no tool or agent authority. The effective agent must contain
the tool, approval policy must allow it, and the browser operation must pass its
existing identity, target, privacy, expiry, and consent checks.

## 2. Groups and tools

Every registry tool below keeps `private: true`. `none` means that the `approval`
key is absent, not a string value. Libraries and test functions are not tools.

| Registry id | Group | Private | Approval after this change |
| --- | --- | --- | --- |
| `wippy.agent.tools:attention_find_semantic` | `reads` | `true` | none |
| `wippy.agent.tools:attention_find_css` | `reads` | `true` | none |
| `wippy.agent.tools:attention_get_node` | `reads` | `true` | none |
| `wippy.agent.tools:attention_get_tree` | `reads` | `true` | none |
| `wippy.agent.tools:attention_get_geometry` | `reads` | `true` | none |
| `wippy.agent.tools:attention_get_cursor` | `reads` | `true` | none |
| `wippy.agent.tools:attention_get_focus` | `reads` | `true` | none |
| `wippy.agent.tools:attention_get_selection` | `reads` | `true` | none |
| `wippy.agent.tools:attention_hit_test` | `reads` | `true` | none |
| `wippy.agent.tools:attention_context_set` | `context_control` | `true` | none |
| `wippy.agent.tools:ui_action_highlight` | `ui_actions` | `true` | none |
| `wippy.agent.tools:ui_action_confirm` | `ui_actions` | `true` | `tool_asks_user` |
| `wippy.agent.tools:ui_action_select` | `ui_actions` | `true` | `tool_asks_user` |
| `wippy.agent.tools:ui_action_capture_visual` | `visual_capture` | `true` | `tool_asks_user` |
| `wippy.agent.tools:attention_read_receipt` | internal receipt, no offered group | `true` | none |

`attention_read_receipt` is never offered, including under inactive approval.
The agent registry identifies it as an internal refusal handler in
`src/agent/src/tools/_index.yaml:214` and `:219`. Its Attention trait lists the
other fourteen tools in `src/agent/src/traits/_index.yaml:22` to `:36`.

With approval active, `marked` and `all` offer all fourteen tools when their
groups are available, without cards. `all_strict` offers only confirm, select,
and visual capture after the new marks are installed. Group filtering can
remove any of those three too. Approval being inactive does not bypass group
filtering or advertise the receipt.

## 3. The tool_asks_user approval type

The accepted registry form is the exact, case-sensitive short string:

```yaml
meta:
  private: true
  approval: tool_asks_user
```

The mark also works on a public tool. It states that the tool's own UI asks for
consent. The Session trusts that implementation; the mark is not permission to
skip the tool's own question.

There is no object form for this type. In particular, `{tool_asks_user: true}`
and `{type: "tool_asks_user"}` are malformed, not aliases. FR-002 defines object
forms for `required` and `approve_all` only. Adding another object form would
create an unnecessary combination with those settings. Malformed approval
values follow FR-002: treat them as `required` and log a warning. A malformed
attempt to use this type does not receive its exemption.

For a valid `tool_asks_user` mark, the FR-003 column is:

| Agent `require`, approval active | Public or private, `tool_asks_user` |
| --- | --- |
| `marked` | Runs; its own UI asks. |
| `all` | Runs; its own UI asks. |
| `all_strict` | Runs; its own UI asks. |

A valid mark is never a private approval configuration error, including at
startup, bind, dispatch, recovery, and the recheck before release. It creates
no native card, grant, approval deadline, or approval activity. It is never in
"Approve all" lists, covered calls, counts, or grants, even when public.
Evaluate the mark before the private conflict rule and before grant matching.
Private tool rows, names, arguments, results, errors, and timing remain hidden
in live tool events and history. The intended browser control exchange and
the tool's own UI still occur.

FR-006 applies with approval active or inactive. An Attention tool is offered
only when its group is available for the turn. For any other `tool_asks_user`
tool, its UI can appear only with a mounted approval surface on the turn's own
connection, using the existing approval surface tracker. A hidden but mounted
chat counts as a place where the user can answer, as it does for approval
cards. Visibility is not a condition. Another connection's surface and the
approval no-surface grace period cannot satisfy
that condition. Recheck at dispatch; an unavailable stale call does not run
or create a native card. It gets an internal unavailable result, not a private
configuration error. The snapshot rules below apply specifically to Attention.

For a `tool_asks_user` tool outside the Attention map, the Session checks the
mounted approval surface when it builds the batch and again immediately before
launch, for both `async` and `call` execution. If the surface disappears in that
window, the call settles as unavailable without launching. Unrelated calls
continue.

## 4. Declaration in runtime_context.attention.availability

Each browser message carries a complete declaration. The value of
`runtime_context.attention.availability` is:

```json
{
  "surface_id": "host-chat-1",
  "revision": 1,
  "groups": {
    "reads": { "available": true },
    "ui_actions": { "available": true },
    "visual_capture": { "available": true },
    "context_control": { "available": true }
  }
}
```

The message placement, with the existing routing fields, is:

```json
{
  "type": "session_message",
  "session_id": "session-1",
  "request_id": "message-request-1",
  "data": {
    "text": "Continue",
    "runtime_context": {
      "attention": {
        "host_instance_id": "host-1",
        "agent_actions_enabled": true,
        "availability": {
          "surface_id": "host-chat-1",
          "revision": 1,
          "groups": {
            "reads": { "available": true },
            "ui_actions": { "available": true },
            "visual_capture": { "available": true },
            "context_control": { "available": true }
          }
        }
      }
    }
  }
}
```

The connection is transport identity, not a client field. Session attaches
the authenticated relay's `conn_pid` and user to the declaration. No client
`conn_pid`, user id, or claimed connection id grants authority. A declaration
cannot create the existing Host delivery binding by itself.

| Field | Type and limit |
| --- | --- |
| `surface_id` | String of 1 to 160 ASCII characters matching `[A-Za-z0-9._:-]+`. Opaque id, no user or page data. |
| `revision` | JSON integer from 1 to 9007199254740991 inclusive. No coercion from strings, booleans, or fractions. |
| `groups` | Object with exactly the four group keys above. No missing or extra group. |
| Each group | Object with `available`, and `reason` only when unavailable. No other keys. |
| `available` | Boolean, strictly `true` or `false`. |
| `reason` | Required when `available` is false; absent when true. Exact member of the closed list below, at most 21 ASCII characters. No free text or null. |

Only `surface_id`, `revision`, and `groups` are accepted in the declaration.
Arrays, null, wrong types, out-of-range values, unknown fields, unknown reasons,
missing groups, and inconsistent `available`/`reason` pairs make the whole
declaration malformed. Do not retain the valid subset. Duplicate object keys
are invalid JSON protocol input and must not be used by a sender.
Duplicate keys are not detectable after decoding; a sender able to send them
can send a valid declaration with the same effect, so they grant nothing extra.

The closed reason list and its ownership are:

| Reason | Meaning | Origin |
| --- | --- | --- |
| `config_off` | Master `attention.enabled` is not strictly true. | Host |
| `actions_off` | `agentActions.enabled` is not strictly true. | Host |
| `capture_off` | `visualCapture.enabled` is not strictly true. | Host |
| `no_action_host` | The surface has no installed provider for the group. | Host |
| `chat_hidden` | Chat is hidden but its connection and handlers remain mounted. | Host |
| `disconnected` | The bound connection or usable runtime route ended. | Session, or Host before transport closes |
| `host_unsupported` | A browser message supplies no availability declaration. | Session |
| `not_browser_turn` | Trusted ingress identifies a turn with no submitting browser. | Session |
| `malformed_declaration` | The supplied declaration fails validation. | Session |

Host declarations may use the first six reasons only. The last three are
Session-derived reasons, not client claims. Sending one of them is malformed.
A missing browser declaration makes every group unavailable with
`host_unsupported`. If the latest input before activation is malformed, every
group is unavailable with `malformed_declaration`, even if an earlier
declaration on that connection was valid. A later valid declaration on the
same surface before activation supersedes the earlier malformed input.
Neither failure rejects the conversation message. A trusted non-browser
turn uses `not_browser_turn` for every group instead of either browser fallback.

After schema validation, the Session normalizes cross-group inconsistencies
before use. Normalization can only remove availability, never grant it. Apply
the following rules in order:

1. `config_off` on any group makes all four groups unavailable with `config_off`.
2. `actions_off` on any group makes `ui_actions` and `visual_capture` unavailable with `actions_off`.
3. If `ui_actions` is unavailable, make `visual_capture` unavailable with the same reason.
4. `capture_off` affects only `visual_capture`; it never reduces the other three groups.

Use the normalized groups for activation, broker authorization, forced loss,
tool filtering, model notes, and notice comparisons. Keep the submitted
declaration for equal-revision content comparisons.

The existing `host_instance_id` is an opaque string of 1 to 160 bytes, and
`agent_actions_enabled` is a boolean. Keep their existing validation and
delivery binding. At activation, the selected normalized declaration controls
the binding's action and capture authorization as specified in section 7.
An all-off declaration is useful even without a Host runtime identity, as in
standalone `<wippy-chat>`. A group cannot be effectively
available without its required authenticated runtime binding; an unknown or
expired route is unavailable as `disconnected`.

## 5. Live command attention_availability

Use the existing session-command envelope. The declaration is `data.availability`:

```json
{
  "type": "session_command",
  "session_id": "session-1",
  "request_id": "availability-request-2",
  "data": {
    "command": "attention_availability",
    "availability": {
      "surface_id": "host-chat-1",
      "revision": 2,
      "groups": {
        "reads": { "available": false, "reason": "config_off" },
        "ui_actions": { "available": false, "reason": "config_off" },
        "visual_capture": { "available": false, "reason": "config_off" },
        "context_control": { "available": false, "reason": "config_off" }
      }
    }
  }
}
```

`session_id` is a nonempty string, at most 128 bytes. The Host supplies a
nonempty `request_id`, at most 128 bytes, for command correlation. The
declaration has the exact validation from section 4. No other command fields
are accepted in `data`.

The current pattern is `tool_approval_surface`. Host
`src/features/chat/model/session-manager.ts:2842` to `:2846` sends
`{type: "session_command", session_id, request_id, data: {command:
"tool_approval_surface", enabled}}`. The relay module's
`src/relay/src/user.lua:443` removes the `session_` prefix, so the plugin inbox
topic is `command`, not `session_command` or `tool_approval_surface`.
`route_to_plugin` at `:281` to `:292` sends `conn_pid` from the sender plus
`request_id`, `session_id`, `type`, `data`, `start_token`,
`attention_context_enabled`, and `context`. Optional values can be absent.
Session `src/process/plugin.lua:347` to `:350` authenticates the relay sender;
`:399` to `:428` handles the surface command in the plugin. Its direct reply
topic is `session:<session_id>`. `session_open` supplies no surface declaration.

Handle `attention_availability` in the same plugin boundary, never as an
arbitrary command forwarded to the session command bus. Accept it only from
the owning authenticated relay and bind it to that relay's sending connection.
Keep one surface id per `(user, session, connection)` until disconnect. A
different surface id on that same tuple is refused. A separate connection may
declare its own surface. No declaration transfers a running turn.

Store the latest accepted revision per `(user, session, connection, surface)`.
A live command must have a strictly higher revision. An equal or lower
revision is stale and leaves the stored declaration and running snapshot
unchanged. The fixtures apply revision 2 before stale revision 1.

Every message repeats the complete declaration, even if unchanged. A message
may repeat the latest revision only with identical contents; it then uses the
stored declaration. A higher revision updates it. A lower revision or an equal
revision with different contents cannot roll it back and marks that input
as malformed. An already accepted message retry neither starts
a new turn nor changes its authority. Malformed updates never install a new
revision. For an identifiable owned surface, invalidate its next-turn state
as `malformed_declaration`; a malformed command without a usable surface id
invalidates that connection's existing declaration. Non-relay input cannot
invalidate another connection's declaration.

Keep the last accepted revision separately from the latest input's validity.
A later valid declaration on the same connection and surface before activation
clears the malformed state if it meets the revision rules. A stale live command
does not clear it. `malformed_declaration` applies at activation only when the
latest input is still malformed; an earlier malformed input does not override
a later valid declaration.

With `request_id`, reply on `session:<session_id>` with:

```json
{"type":"command_response","session_id":"session-1","request_id":"availability-request-2","success":true}
```

An invalid authenticated command replies `success: false`,
`code: "invalid_attention_availability"`, and
`message: "attention_availability needs a valid session_id and availability declaration"`.
A stale command uses `code: "stale_attention_availability"` and
`message: "Attention availability revision must increase"`.
A changed surface id uses `code: "attention_surface_mismatch"` and
`message: "Attention surface belongs to a different connection binding"`.
A connection the session cannot monitor uses
`code: "attention_connection_unmonitorable"` and
`message: "The session could not monitor the connection that sent the declaration"`.
Non-relay commands are refused without a reply, matching the current boundary.

Monitor the sending connection. Its close invalidates every declaration it
owns, settles its pending group calls, and applies `disconnected` to its active
turn. A disconnect needs no final client command. Reload and tab close use
the same monitor path. Resend current declarations after `welcome` on reconnect,
as the approval-surface code does; a new connection starts a new revision
sequence and does not restore an existing turn. Declaration lifetime is the
monitored connection lifetime; there is no new time lease or heartbeat. An
expired broker route is unusable even while a declaration is retained.

## 6. Capability

Add `availability: 1` to the existing `attention` object in
`GET /api/v1/sessions/capabilities`:

```json
{"success":true,"capabilities":{"schema":"wippy.session.capabilities.v1","attention":{"availability":1}}}
```

The example is a fragment. Preserve `attention.context`, `browser_operations`,
`context_attachments`, and all other capabilities. Their current location is
`src/api/get_capabilities.lua:40` to `:51`.

The Host sends the message field and live command only when
`capabilities.attention.availability` is a number at least 1. Missing, null,
wrong-type, or lower values mean unsupported. Keep legacy wire messages when
unsupported. Never infer support from `tool_approval`, Host version, or the
presence of the other Attention keys.

## 7. Per-turn rules

At activation of an accepted browser input, resolve the latest input for that
input's authenticated connection and surface. Use its valid normalized
declaration, or the section 4 fallback if the latest input is malformed or
missing. A later valid declaration supersedes an earlier malformed input.
The declaration carried by the message enters that tracker before activation.
A queued input therefore
uses newer valid changes received on its own surface before it starts. Never
select the last surface that happened to connect or update the session.
Activation occurs before the first model step, at the existing
`src/process/message_handlers.lua:1632` binding point. Strip `runtime_context`
before durable input storage, as `src/process/plugin.lua:1078` to `:1089` does.

The selected declaration is authoritative for authorization. At activation,
set the existing broker binding's action authorization for the turn to the
selected `ui_actions.available`; capture authorization follows
`visual_capture.available`. Do so regardless of the `agent_actions_enabled`
value staged with the queued message. A queued message with actions off can
therefore activate with actions on after a valid update on its own surface.
Execution requires both availability in the turn snapshot and authorization
in its authenticated binding. A declaration cannot create a missing binding
or change its connection or Host identity.

Keep the surface id, connection identity, Host delivery binding, starting
revision, and complete groups in turn-local state. Before each model step,
intersect the effective agent's tools with the turn's remaining available
groups. Copy before filtering so cached agents and later turns can recover
their tools. Recheck at execution for a call generated before a loss.

Ordinary changes, including `chat_hidden`, `no_action_host`, and malformed
updates, affect the next turn. They do not cancel current work, alter the
current model note, or announce a change during the current turn. No change,
including an improvement, can add availability to a running snapshot.

Forced reasons reduce the owning turn immediately:

| Reason | Groups the Host must mark unavailable |
| --- | --- |
| `disconnected` | All groups on the lost connection or runtime route. |
| `config_off` | All four groups. |
| `actions_off` | `ui_actions` and `visual_capture`, since capture uses the action host. |
| `capture_off` | `visual_capture`. |

For each pending call of an affected group, atomically claim its terminal
settlement and finish once on its existing reply path. Browser broker results
use `status: "unavailable"` and `reason` equal to the forced code above.
Cancel browser work and close its UI. The broker sends the terminal result
before removing the pending entry, or retains the entry until the send
succeeds. A send failure is logged at WARN with identifiers only and retried
once using the same terminal result and correlation ids. The forced-loss path
completes only after successful delivery or confirmed receiver death; it cannot
return leaving a live receiver waiting. When the receiving process no longer exists, no
waiter remains. No path may leave a live waiter without either a delivered
result or a dead receiver. After delivery, remove the waiter and timer so no
call waits for timeout. Results arriving after the terminal claim, from the
old connection, or with an old delivery identity are
ignored. A call completed before the loss stays completed. Calls of other
groups and ordinary conversation work continue.

Use the existing operation result envelopes and correlation fields. For UI
actions the envelope remains `wippy.ui-action.v1`, `message_type: "result"`,
with `result_id`, `in_reply_to_action_id`, `request_id`, `session_id`,
`host_instance_id`, `completed_at`, `status`, and `reason`. Reads also end with
an unavailable outcome on their existing reply paths. The new status is not
an approval denial or user cancellation. B-F must preserve the reason in the
model-facing unavailable result. The existing action tool accepts `unavailable`
in `src/agent/src/tools/ui_action_tool.lua:20`, but `:159` returns the result;
do not assume that it already converts every unavailable result to the error
helper at `:44` to `:45`.

Context control is served by the Session, not a browser responder. Admit a
context-control request only while its turn snapshot has `context_control`
available. After forced loss of that group, refuse new requests and any request
still in flight on that turn immediately, without waiting for a timer. Recheck
before the state write commits. A state write that already committed stays
committed, even if its reply was still in flight at the loss.

Use the existing context-control error reply shape from
`src/process/session.lua:1125`, with schema
`wippy.attention.session-control.v1`, `request_id`, `session_id`, and `error`.
Send it to the requesting process on
`session_attention_context_result:<sha256(request_id)>`. For forced loss,
the target error code is `ATTENTION_CONTEXT_UNAVAILABLE`, with
`reason: "unavailable"` and `forced_reason` set to the forced reason:

```json
{"schema":"wippy.attention.session-control.v1","request_id":"context-call-1","session_id":"session-1","error":"ATTENTION_CONTEXT_UNAVAILABLE","reason":"unavailable","forced_reason":"config_off"}
```

The agent module's `src/agent/src/tools/attention_context_tool.lua` checks
sender, schema, request, and session, then maps `result.error` to
`nil, "Attention context update rejected: " .. tostring(result.error)`.
B-F must preserve `reason` and `forced_reason` in that model-facing error.
Context-control loss uses this Session reply path, never a UI-action status
or an action timer. Only one terminal reply may settle the request.

At the next model step after forced loss, hide the affected tools and add the
current note. Announce the resulting group change at that boundary. Settlement
itself does not wait for generation. If the turn ends without another model
step, compare and announce at its next eligible browser turn. Streaming output
already in progress is not interrupted. Evidence already supplied to the model
cannot be taken back.

The following cases are normative:

| Case | Required behavior |
| --- | --- |
| Off at the first browser turn | Hide all Attention tools, add the note, announce once against the all-on baseline, and warn with the configuration fix if applicable. |
| Off between turns | The next turn uses off. It produces one notice and WARN if the group vector changed. |
| Several turns remain off | Keep tools hidden and refresh the note each model step. No repeated notice or WARN, including after reconnect or Session restart. |
| On again | Only the next turn submitted by an available surface restores its tools and announces the change. |
| Partial availability | Hide only tools of unavailable groups. Name those groups in the model note and notice. Approval can further hide tools independently. |
| Chat hidden during a turn | Keep the snapshot and a pending UI action until its normal timeout. Show the same waiting action when chat is shown again. The next turn has reads and context control but no UI actions or capture. |
| Chat shown again | Update the declaration. Restore interactive groups only on a later turn, not the running one. |
| Composer automatic-context switch, one-send opt-out, or `attention_context_set(false)` | Stop only the applicable automatic attachments. Keep reads, group availability, and in-progress reads unchanged. |
| App config off, including `attention: {}` | Admit no read, context control, or UI action. End in-progress work immediately as unavailable, even during generation. |
| Connection closes, page reloads, or tab closes | Settle pending work once as unavailable, close UI, ignore late answers, and hide groups at the next model step. No timeout wait. |
| Disconnect and reconnect in one turn | Keep the running turn unavailable. Reconnection alone does not restore or rebind it. |
| Second tab, or Host chat plus `<wippy-chat>` | Keep separate declarations. Connecting or declaring never takes over a turn. A later accepted input from the other surface starts its own snapshot; availability is never combined. |
| Tool result, delegation result, handoff continuation, or steering | Keep the original running turn's surface, snapshot, and forced losses, even when steering came from another tab. A result is not fresh browser intent. |
| System, scheduled, or external turn with no browser | All groups use `not_browser_turn`, with the model note. No notice, WARN transition, or change to `attention_announced`. Do not reuse the previous browser's declaration. |
| Agent changes to one without Attention | Remove its trait tools and availability note. Do not announce or change the availability baseline merely because the agent changed. |
| Agent changes to one with Attention | Apply that turn's retained snapshot and approval policy. The agent change alone produces no notice or availability WARN. The next browser turn compares normally. |
| Earlier Attention results | Keep stored history. Existing stale-observation withdrawal can still limit model replay. The availability note warns that earlier observations do not show the current interface. |
| Host or Session restart | Do not recover browser authority from stored session config or history. Require a connected surface and fresh declaration for a new turn; retain only the last announced state. |

A system/developer message alone is context, not a generation trigger in the
current code (`src/process/message_handlers.lua:1337` to `:1342`). For an e2e
test of a turn without a browser, a trusted runtime test endpoint can resolve
`process.registry.lookup("session." .. session_id)` for an already open idle
session, then call:

```lua
process.send(session_pid, "message", {
    request_id = unique_request_id,
    data = { type = "user", text = "Continue without the interface" },
})
```

The endpoint must authorize the session's user and must omit browser runtime
authority. Session admits the `message` topic in `src/process/session.lua:469`
to `:505`; `src/process/message_handlers.lua:1550` creates the first agent step.
The new resolver classifies trusted internal ingress as `not_browser_turn`.
No public REST send-message route or scheduled generation implementation is
established by A1. The Demo test build must add its test-only bridge if it
uses this runtime API; sending `type: "system"` is not a substitute.

## 8. Model note

Use the exact FR-025 text:

> Attention is unavailable: {groups}. Continue with the conversation and the other tools. Earlier interface observations do not show the current interface. Do not claim to see the interface.

Render `{groups}` as the comma-and-space-separated unavailable group ids in
this order: `reads`, `ui_actions`, `visual_capture`, `context_control`. For
example, a hidden chat renders `ui_actions, visual_capture`. Include no reason,
tool name, surface id, or prose label in the placeholder.

Before each model step of an agent with the Attention trait, add exactly one
current note when at least one group is unavailable. Omit it when all groups
are available. Rebuild the note each step; never append previous versions.
Use prompt-note insertion beside `append_notes` in
`src/process/message_handlers.lua:1802` to `:1812`. The note is neither a
stored message nor client error text. Do not show it as the notice. Filtering
under `all_strict` alone does not make an available group unavailable and does
not create this note.

## 9. Notice and stored last announced state

Persist one ordinary system row for each announced transition. A REST history
row has the existing row fields, with `metadata.system_action` and JSON text
in `data`:

```json
{
  "message_id": "notice-1",
  "session_id": "session-1",
  "type": "system",
  "date": "2026-12-01T10:00:00Z",
  "data": "{\"state\":\"unavailable\",\"unavailable_groups\":[\"reads\",\"ui_actions\",\"visual_capture\",\"context_control\"],\"reasons\":{\"reads\":\"config_off\",\"ui_actions\":\"config_off\",\"visual_capture\":\"config_off\",\"context_control\":\"config_off\"}}",
  "metadata": { "system_action": "attention_availability" }
}
```

After commit, send the same row identity on
`session:<session_id>:message:<message_id>`:

```json
{
  "type": "attention_availability",
  "session_id": "session-1",
  "message_id": "notice-1",
  "date": "2026-12-01T10:00:00Z",
  "data": {
    "state": "unavailable",
    "unavailable_groups": ["reads", "ui_actions", "visual_capture", "context_control"],
    "reasons": {"reads":"config_off","ui_actions":"config_off","visual_capture":"config_off","context_control":"config_off"}
  }
}
```

`state` is `available` when all four groups are available, `unavailable` when
none are, and `partial` otherwise. `unavailable_groups` is a unique array in
the section 8 order. `reasons` maps exactly those groups to their reason
codes. For `available`, use `[]` and `{}`. No private tool identity, call data,
arguments, selectors, page content, model note, or error text enters the row
or event. The public group state is informational, not a private tool event.

Host renders localized informational wording from these fields, for example
"Attention is unavailable", "Attention is available again", or "Some Attention
features are unavailable", with the missing groups for partial state. Do not
use the existing error styling or model instruction. Deduplicate live/history
delivery by `message_id`; loading history must not add another row. Exclude
this informational row from model conversation replay; section 8 supplies
the current model state.

Store `attention_announced` inside the session's existing config JSON:

```json
{
  "attention_announced": {
    "groups": {"reads":false,"ui_actions":false,"visual_capture":false,"context_control":false},
    "message_id": "notice-1"
  }
}
```

Only the four booleans determine equality. Surface id, connection, revision,
reason changes, and approval filtering are not availability changes. Thus
switching from `config_off` to `disconnected` while all groups remain off
produces no further notice or transition WARN. Reasons in a notice describe
the transition when it was announced; they are not a live configuration view.

Before the first comparison, an absent `attention_announced` means all four
groups on. A first fully available turn produces no notice. A first off or
partial browser turn with an Attention agent produces one. Store the all-on
baseline on the first eligible comparison even when no notice is needed.

Serialize comparisons with a session-row lock and locked read-modify-write,
following `approval_repo.update_tool_approval` in
`src/persist/approval_repo.lua:1081` to `:1106`. Preserve all unrelated config
keys. Insert the notice row and store its group vector and `message_id` in
one database transaction. A rollback must do neither. No migration or new
session column is required. Publish only committed rows; a delivery retry
uses the original row id. History supplies the committed row after a reload,
even if live delivery was lost. Persisted state prevents repeated transitions
after Session restart, including recovery of the same row.

A database failure while committing the notice and `attention_announced` fails
the model step. After a successful commit, live delivery gets one retry with
the same row id. If both sends fail, log a WARN and continue the turn. Recheck
any group change that occurred during persistence or delivery before continuing.

Compare at the first model step of an eligible browser turn, and at the next
model boundary after a forced loss during such a turn. Live changes while idle
only update declarations; they do not themselves create chat rows. Turns with
no browser, agents without Attention, mere connections, tool/steering
continuations without a forced group loss, and agent changes produce no notice
and do not reset `attention_announced`.

## 10. Logs

For an announced change, submit one WARN using exactly:

```text
Attention availability changed.
```

If any group in the new state has a configuration reason (`config_off`,
`actions_off`, or `capture_off`), use this exact WARN text instead:

```text
Attention availability changed. Set enabled: true in the app's attention configuration, or remove the Attention trait from the agent.
```

The second sentence is the FR-028 fix text. For `actions_off` and `capture_off`,
the structured `reason` identifies the nested switch; enabling the master
flag alone does not enable that nested switch. The Host configuration and
release notes must name those nested switches too.

Reuse the small shared limiter extracted from
`src/approval/private_tools.lua:41` to `:64`. Use only these fields:
`phase`, `reason`, `agent_id`, `tool_id`, `session_id`, `call_id`, `require`,
`enforcement`, and `suppressed`. Unknown ids/settings are null. For an
availability transition, `phase` is `attention_availability`, `tool_id` and
`call_id` are null, and `reason` is a stable settings string such as
`reads=config_off,ui_actions=config_off,visual_capture=config_off,context_control=config_off`.
Include only unavailable groups in the section 8 order; for recovery to all
available, use `available`. The values are group and reason constants, never
client text. Do not log raw malformed declarations, arguments, previews,
results, raw errors, surface contents, or the model note (FR-015).

The limiter key is `(tool_id, agent_id, reason, phase)`, not session or call.
For availability, the null tool id groups transitions across sessions for that
agent and reason. Emit the first line immediately, then at most once per 60
seconds per key and at most 100 lines per rolling 60 seconds per process,
shared with private-tool diagnostics. Add per-key and process-cap suppressed
counts to the next emitted line. Do not change tool behavior, row persistence,
or state comparison because a log is suppressed. FR-026 requests one WARN per
transition; FR-017 can suppress its physical emission. No unchanged turn
requests another WARN. Database transactions cannot guarantee exactly-once
external logging across a crash; the durable notice and announced state are
the recovery authority. A1 does not add a log outbox.

An exhausted live notice delivery logs a separate WARN using
`Attention availability live notice delivery failed.` Its only fields are
`session_id`, `message_id`, and `phase: attention_availability`. Do not include
the send error or notice payload. The committed row remains available in history.

## 11. Host obligations

The master switch is strictly `getAppConfig().attention?.enabled === true`.
Missing config, `{}`, false, null, and truthy non-booleans count as off.
Read live config at declaration construction and at operation use, including
after awaits. Do not rely on the captured `activeConfig` or constant
`enabled: true` in `src/proxy/shared/attention.ts:1045` and `:2685`.

Build groups independently from current config and installed providers:

| Group | All conditions required |
| --- | --- |
| `reads` | Master on, connected valid coordinator and inspection responder. Chat visibility and message-context attachment settings do not matter. |
| `context_control` | Master on, connected valid coordinator and Session context-control support. Automatic attachments may currently be off. |
| `ui_actions` | Master on, `agentActions.enabled === true`, connected action host mounted for the surface, and chat visible for a new turn. |
| `visual_capture` | All UI-action conditions plus `visualCapture.enabled === true` and a usable capture provider. |

For each unavailable group choose the first applicable reason in this order:
`config_off`, `actions_off` (actions and capture only), `capture_off` (capture
only), `disconnected`, `no_action_host`, `chat_hidden`. A group that passes
its conditions has no reason. `no_action_host` also covers a missing inspection
or capture provider, or missing Session context-control support. It does not
mean that reads need a
confirmation overlay. Master off must consistently declare all four groups
as `config_off`.

Send with each message and on every declaration change. Increment revision
when group state or reasons change; unchanged messages repeat the revision.
Send initial state after session open, resend on `welcome`, and send config,
provider, and chat visibility changes while a turn is running. An all-off
surface must still declare; do not omit `attention` merely because no runtime
identity exists. Treat ids and revisions as transport state, never as session
history. Do not send a declaration through `session_open`.

Check live config at admission for explicit reads and all UI actions.
Recheck after asynchronous work before returning or applying a result.
On master off, cancel or invalidate pending inspection and
finish pending actions as unavailable. Context-control requests are served by
the Session under section 7; the Host declares their current availability and
delivers forced loss immediately. On actions off, finish actions and capture;
on capture off, finish capture. Ignore their
late callbacks. Deliver the live declaration so Session applies the same
forced loss. Reject new work even if that declaration is still in transit.
Existing node, mount, generation, replay, and consent checks remain required.

Hiding a still-mounted chat must not invoke the current
`revalidateSession()` stale termination at
`src/shared/attention/ui-action-controller.ts:438` to `:442`. Keep its waiting
UI action and deadline, hide its presentation, and show it again when chat is
visible. Hiding does not remount the provider or replace target identity.
Actual navigation, target invalidation, and remount still follow their
existing stale checks. Merely switching browser focus is not a chat visibility
change unless the app actually hides the chat.

A standalone `<wippy-chat>` has its own surface and connection. Its bootstrap
(`src/web-components/chat/bootstrap-chat-app.ts:52` to `:87`) installs no
Attention coordinator or action host. With master and nested flags on, it
therefore declares all groups unavailable with `no_action_host`, as the fixture
does. Master off takes precedence as `config_off`. A component with explicitly
installed providers may declare only those groups it can serve. It cannot
borrow another surface's declaration. Its `@config` listener must notify live
config consumers so off cancels pending work too.

Extend the child-command guard in `src/shared/api/ws/tool-approval-guard.ts`
to drop `attention_availability`, regardless of a forged envelope type. Also
drop a child message's `runtime_context.attention.availability` so it cannot
declare through that route. The Host's own chat and a separately authenticated
`<wippy-chat>` socket use their own declarations. The child relay is not an
alternate path for claiming either surface. No private call content can cross
it. Existing approval events remain excluded from child relay delivery.

For Demo cells, `e2e/helpers/attention.ts:484` reads `WIPPY_ATTENTION_MODE` to
select expectations, not to boot or modify the server. The disabled test at
`e2e/attention-agent.spec.ts:1919` explicitly requires a separately launched
disabled runtime. The documented cell override in `e2e/README.md:125` to `:148`
sets `wippy.facade:attention:default` to the cell's JSON, with CSV quoting.
Yes, the documented workflow overrides the materialized `.default` entry,
including the dependency's Attention value in
`src/app/deps/_index.yaml:274` to `:278`. Override precedence is supported by
the documented cell workflow, not a runtime experiment in A1.
The facade requirement targets `.default` in the agent checkout's
`src/facade/_index.yaml:390` to `:400`, and its dependency test checks values
materialized into `data.default` in `src/facade/test/config_dependency_test.lua:8`.
The Demo run card `.local/wippy-run.md:21` and `:23` to `:65` identifies the
normal cell and launch settings; it has no Attention-off instance. The Demo
test build must use an isolated cell with matching runtime and test settings.

## 12. Compatibility

| Combination | Required behavior and limit |
| --- | --- |
| New Host with Session 0.7.4 | No `attention.availability` capability, so send neither the new field nor command. Continue the legacy wire shape and Host-side strict admission. Old Session cannot hide unavailable groups or emit the new notice. |
| Host 1.0.72 or 1.0.73 with new Session | Their own chat supplies no availability declaration. Hide all Attention groups as `host_unsupported` on browser turns, with the model note, stored notice state, and one initial WARN. These Hosts show no Attention notice row. Ordinary chat, public approval cards, decided rows, and not-run wording must still work without private data or model-note text leaking. Do not infer availability from their legacy Host identity. The child relay limit below also applies. |
| Agent module without the new marks, new Session | Existing Attention tools remain private and unmarked. Availability still filters by registry id. At active `marked` or `all`, available tools run invisibly. At `all_strict`, all fourteen are excluded by private policy, including confirm/select/capture. Do not synthesize marks based on tool names. |
| Agent module with the marks, Session 0.7.4 | The old metadata parser treats the unknown short string as required and warns. It cannot provide the exemption or safe new availability behavior. Do not deploy this combination as support for `tool_asks_user`. |

Release in this order: Host 1.0.74 first, then this Session, then the agent
module with the marks. Roll back in the reverse order:

1. Roll the agent module back to 0.5.16, the latest published version without
   the marks. Version 0.5.15 also drops 0.5.16's Bedrock guardrails.
   Do this before the Session rollback, because the row above shows
   that the marks with Session 0.7.4 turn confirm, select and capture into
   required approvals with cards.
2. Roll the Session back to 0.7.4. Sessions and agents with `require:
   all_strict` then fail the turn with `tool_approval_config_invalid` before
   any model call (FR-034); `marked` and `all` keep the 0.7.4 behavior.
3. Roll the Host back last, if needed.

Hosts 1.0.72 and 1.0.73 cannot stop a child frame from sending a declaration
through the Host's relay. The effect is at most the Session 0.7.4 behavior,
where Attention reads stay available. A child holding the user's token can
already reach the Session directly, as the Host README's security rules and
"Isolation of model-authored content" limits state.
Host 1.0.74 closes the relay route with the section 11 guards. The release
notes must name this known limit and the version that closes it.

Hosts 1.0.72 and 1.0.73 also show no notice row for FR-026. The WARN line,
stored notice and `attention_announced` state, and model note still work.
Release notes must name this display limit. The Host ships first so the new
notice renderer is available before the Session starts publishing the rows.

The `git show v0.7.4:src/process/plugin.lua` check confirms that an extra
availability field is accepted but ignored. At line 987 it reads:

```lua
local attention = runtime_context and runtime_context.attention
```

Lines 998 and 999 pass only the known fields to the binder:

```lua
host_instance_id = attention.host_instance_id,
agent_actions_enabled = attention.agent_actions_enabled,
```

There is no unknown-key rejection in that resolver. Capability gating is still
required, so a new Host normally does not send the extra field to 0.7.4.

The old short-string behavior is exact source evidence from
`git show v0.7.4:src/approval/tool_meta.lua:41` to `:45`:

```lua
if type(approval) == "string" then
    out.required = true
    if approval ~= tool_meta.SHORT_REQUIRED then
        out.warnings[#out.warnings + 1] = "meta.approval '" .. approval
            .. "' is not a known short form; the tool is treated as required"
```

Release Host first, Session second, and the agent module last. Capability
gating lets the new Host wait safely on old Session. Deploying Session next
lets that Host declare groups and provides the exemption before new registry
marks arrive. Deploying the marks first exposes the old parser's required-tool
path. Existing `all_strict` rollback protection in 0.7.4 remains separate.

The compatibility table is a build requirement, not an A1 runtime result.
Demo's older disabled test still expects a legacy read binding
(`e2e/attention-agent.spec.ts:1943` to `:1952`); B-H and Demo tests must replace
that expectation under strict master-off behavior. Test Host 1.0.72 and 1.0.73
explicitly for FR-033 rather than treating source inspection as release proof.

## 13. Fixture index

Files live in [`test/attention/fixtures/`](../test/attention/fixtures/).
Declaration files contain the raw `availability` value, not a message wrapper.
Apply them at the section 4 message path. Notice files contain one REST history
row with JSON text in `data`. Command files contain complete client envelopes.
Sequence fixtures are JSON objects with exactly `steps` and `expect`.
`steps` is an ordered array of scenario operations; `expect` contains the
required observations, including snapshots, settlements, and notice ids.
These scenario fields are test data, not additions to any wire envelope.
`availability_fixture` loads a raw declaration from the named file in this
directory. A step's `connection` identifies authenticated transport context,
not a client identity field. Each scenario starts with empty volatile state
unless its setup supplies stored state or a binding. Existing declaration,
command, capability, and notice fixtures retain their wire shapes.
Sequence turns use an agent with the Attention trait and section 2 marks,
with approval active at `require: marked`. A `connect` step establishes the
authenticated connection and existing Host route named by its fields.
`terminal_send_outcomes` supplies send failures and successes plus a fixed
result id and completion time for the test. It does not send a wire command.

- `declaration_full.json` declares all four groups available at revision 1.
- `declaration_reads_only.json` declares only reads available; action/capture flags and context provider disable the other groups.
- `declaration_config_off.json` declares all groups off due to the master configuration.
- `declaration_chat_hidden.json` keeps reads and context control, with actions and capture hidden for the next turn.
- `declaration_wippy_chat_no_action_host.json` declares a standalone component with no providers.
- `malformed_wrong_type.json` uses a string instead of a boolean and makes every group malformed.
- `malformed_unknown_reason.json` uses a reason outside the closed list and makes every group malformed.
- `malformed_missing_group.json` omits context control and makes every group malformed.
- `command_live.json` changes the full declaration to config off at revision 2 on the same connection.
- `command_stale.json` tries to restore full availability at revision 1 after the live command; reject it without mutation.
- `notice_unavailable.json` stores the transition from all on to config off.
- `notice_available_again.json` stores the return to all available.
- `notice_partial.json` stores only visual capture unavailable due to `capture_off`.
- `capabilities.json` is the response fragment advertising `attention.availability: 1`.
- `sequence_equal_revision_conflict.json` rejects an equal-revision live conflict as stale, then resolves an equal-revision message conflict as malformed without rolling back the accepted declaration.
- `sequence_reconnect.json` starts a new revision sequence on a new connection, keeps the old turn unavailable, and restores availability only for a new turn from that connection.
- `sequence_forced_loss_waiting_action.json` settles a waiting UI action once, retries a failed terminal send before cleanup, and ignores a late browser answer.
- `sequence_malformed_then_valid.json` activates with a later valid declaration rather than an earlier malformed input on the same surface.
- `sequence_queued_authorization.json` replaces a queued message's actions-off authorization with the selected actions-on declaration at activation.
- `sequence_normalization.json` supplies inconsistent inputs and their normalized results for configuration, action, capture dependency, and capture-only loss.
- `sequence_restart_announced.json` retains stored `attention_announced` across Session restart and produces no repeated notice or WARN for the same group vector.
