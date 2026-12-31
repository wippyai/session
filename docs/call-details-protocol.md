# Call details protocol (wire contract)

The contract defines the target behavior for Session, wippy/llm and clients,
including the Wippy Web Host and headless clients. It defines what to build;
it does not claim that the released Session 0.7.3 implements these fields.
Check `call_details: 1` before using details. JSON fixtures are in
[`test/details/fixtures/`](../test/details/fixtures/).

Phase 1 (P1) adds tool parts, filtered history, metadata allow lists, saved
visibility stamps, capabilities and revision invalidation. Phase 2 (P2) adds
thinking and stream settings. Phase 3 (P3) adds the viewer check and history-read audit.
Tables mark the phase that adds each field. "Existing" means the field
already exists. Its filtering rules take effect in P1.

Fixture `_case` is a test-only string describing the case and its setup.
Remove it before comparing with a wire response. It is never sent by Session.
Each row fixture is one member of a history response's `messages` array.
Event fixtures are complete event payloads. Capabilities and session-read
fixtures include their REST envelope. Nulls required below must be explicit;
optional existing fields can be absent. Clients ignore unknown future fields.

A model step with only private calls and no visible text or thinking has
`metadata.private_step = true` on its stored assistant row. History and live
row projections omit that row, including its date. The stored step remains
available to the model and checkpoints. Session holds `response_started`
until the first visible content or thinking update, or a public call or
delegation event, and sends it before that output with the flush-time
timestamp. A step with no visible output discards the held start and sends
no stream completion marker. Such a step, and a private call row, does not
move the session's `last_message_date`. Empty assistant rows for public calls
remain visible. Steps stored before this release have no marker and keep
their empty rows.

## 1. Settings

Set these package parameters once on the Session dependency. Use `parameters:`
on the app's `ns.dependency`, or pass
`-o wippy.session:<name>:default=<value>` on the command line.
Session reads each parameter's `data.default` from the registry, like the facade
parameters. The settings have no environment variable. The Host reads them from
`GET /api/v1/sessions/capabilities` (also called `/sessions/capabilities`).
There is no corresponding facade setting.

| Parameter name | Values | Default | Phase |
| --- | --- | --- | --- |
| `session_show_tool_details` | `none`, `summary`, `full` | `none` | P1 |
| `session_show_thinking` | `none`, `summary`, `full` | `none` | P2 |
| `session_thinking_stream` | `live`, `after_step` | `live` | P2 |
| `details_viewer_check` | `true`, `false`; invalid: on + WARN | `false` | P3 |

For either visibility switch, boolean `true` and the string
`"true"` read as `full`. Boolean `false` and `"false"` read as `none`.
An absent visibility value uses `none` without a warning. An empty or invalid
visibility value uses `none` and logs one WARN for that setting when parsed.
Values are case sensitive; do not trim or lowercase them. Unset tool visibility
means `none` for arguments, result, error and timing, including decided
approval rows. Pending approval previews have the exception in section 6.

For each row of the table, declare `wippy.session:<name>` as an
`ns.requirement`, with its quoted default and a target that points to its own
entry's `.default`. The parameters have no `env.variable` entry or `env_storage`
target. For example, the P1 requirement is:

```yaml
- name: session_show_tool_details
  kind: ns.requirement
  meta:
    description: "Tool detail visibility: none, summary or full"
  targets:
    - entry: wippy.session:session_show_tool_details
      path: ".default"
  default: "none"
```

A missing registry entry reads as an unset parameter without a warning.
Other registry errors turn `details_viewer_check` on (fail closed). The other
settings read as unset. Each setting logs one WARN for registry errors, even
across repeated reads and recoveries. After recovery, reads use the current
registry value again.

An absent stream mode uses `live` without a warning. An empty or invalid stream
mode, including a boolean, uses `after_step` and logs one WARN for that setting
when parsed. Do not log again for each chunk or row.

An absent `details_viewer_check` uses `false` without a warning. Boolean
`true` and string `"true"` enable it; boolean `false` and string `"false"`
disable it. Values are case sensitive. Do not trim or lowercase them.
A null value is the same as an absent one, because the registry gives no
value for a YAML null. The command-line override
`-o wippy.session:details_viewer_check:default=null` gives the string
`"null"`, which is an invalid value. Every other set value, including an
empty string, enables the check and logs one WARN for that setting when
parsed. The invalid value fails closed. Do not log again for each request,
part, chunk or row.

## 2. Parts, levels and availability

| Part | Row | Phase |
| --- | --- | --- |
| `arguments`, `result`, `error`, `timing` | `function` or `delegation` | P1 |
| `thinking` | `assistant` | P2 |

Levels are ordered `none < summary < full`. At `none` there is no content.
At `summary`, arguments and results have a server-built line from masked
values. Errors have the fixed text `The tool failed`. Thinking has only
a label and duration. Timing at `summary` or `full` allows duration.
At `full`, a part has its masked value and a bounded preview.

| Availability | Meaning |
| --- | --- |
| `available` | A value was captured and the level permits content. A captured JSON null or empty value counts as captured. |
| `restricted` | A value exists, but the effective level is `none`. |
| `provider_withheld` | The provider supplied redacted, encrypted or omitted reasoning instead of readable text. P2 only. |
| `not_captured` | No value was stored for the part. |
| `pending` | The call is running and the result, error or final duration is not yet known. |

Availability describes capture independently of permission. A missing part
stays `not_captured` at every level; it does not become `restricted`.
For thinking without text, `provider_withheld` takes precedence when that
provider fact is known. While a call runs, its result, error and timing are
`pending` even if their level is `none`.
For a completed success, error is `not_captured`. For a completed failure,
result is `not_captured`, because the stored failure value belongs to error.

## 3. Layers and the version 1 stamp

Apply layers in order. An omitted part in a layer places no limit.
The app default is always a limit.

| Layer | Input | Phase |
| --- | --- | --- |
| App | The visibility switches in section 1 | P1 tools, P2 thinking |
| Agent | `wippy.session.traits:call_details` trait context, part levels with optional per-tool overrides | P1 tools, P2 thinking |
| Tool | `meta.display.arguments/result/error/timing` and sensitive paths | P1 |
| Session | `config.call_details`, keyed by part | P1 tools, P2 thinking |
| Viewer | A denial lowers the part to `none` | P3 |
| Host | Browser preferences, and P2 `data-thinking-permission`, can hide more locally | P1 tools, P2 thinking |

The lowest level wins. Only trusted app code can change
`config.call_details`. There is no authenticated owner command for this
setting. Model output never
raises a level. An invalid agent trait hides every part for that agent and
logs a warning. An unknown tool display level reads as `none`.

When writing a row, store the lowest app, agent, tool and session level.
When reading, take the lowest of the saved level and all current layers,
including the current agent limit. Union saved masks with current masks.
Relaxing a setting or removing a sensitive mark never reveals old content.
Host preferences do not change the stored stamp.

The internal call-row stamp is `metadata.details` (P1):

```json
{
  "v": 1,
  "arguments": "full",
  "result": "summary",
  "error": "none",
  "timing": "summary",
  "masks": {
    "arguments": ["/customer/email"],
    "result": ["/token"]
  },
  "policy_revision": 1
}
```

The internal assistant-row stamp is `metadata.details` (P2):

```json
{"v": 1, "thinking": "full", "policy_revision": 1}
```

| Stamp field | Meaning | Phase |
| --- | --- | --- |
| `v` | Integer `1`, the stamp format version | P1, P2 on assistants |
| `arguments`, `result`, `error`, `timing` | Saved tool part levels | P1 |
| `masks.arguments`, `masks.result` | Arrays of concrete JSON Pointers captured at write time | P1 |
| `thinking` | Saved thinking level | P2 |
| `policy_revision` | Positive integer identifying the writer's visibility-policy snapshot; distinct from `details_revision` | P1 |

Stamps are storage-only. REST and events expose effective descriptors, never
the stamp or its `policy_revision`. Unknown stamp versions and malformed
stamps read as `none`. A row without a stamp reads as `none`.
An optional trusted app migration can compute legacy levels from stored
`agent_id` and `registry_id`; there is no browser opt-in and no new
public setting for that migration. Capture still determines availability.

## 4. Masks and safe values

Argument masks come from input-schema properties marked `writeOnly: true`
and from `meta.display.sensitive.arguments`. Result masks come from
`meta.display.sensitive.result`. Meta lists use JSON Pointers, with `~0`
for a tilde and `~1` for a slash. The empty pointer masks the entire value.
Array paths use zero-based indices. Schema array items are expanded to
concrete paths for the captured value. A missing target is ignored.
An invalid mask definition hides the affected part and logs a warning.

Replace a marked value, of any type, with `[hidden: sensitive]`.
Keep its key. Never return the original length, hash, prefix or suffix.
Mask before building summaries, previews, approval display or full values.
The union of saved and current paths applies to every copy of the value.
The result mask list also applies to a structured failure stored in
`metadata.result`, but error visibility still controls that failure.
There is no secret-name or pattern detector in version 1. A scalar error
containing a secret must be hidden or masked at the root.

A tool cannot mark fields that an approval reviewer must always see. A
sensitive field stays masked on the approval card too, and the preview
limits of section 5.2 can cut a long value that the reviewer needs. Keep
consent information short and outside the sensitive paths.

Storage and provider replay retain full original values. Signatures,
encrypted or redacted reasoning payloads, provider metadata and internal
checkpoints never reach clients. A model can still repeat a hidden value
in its visible answer. Titles retain their existing checkpoint input (D12).
The pending approval `intent_digest` remains a plain SHA-256 of the frozen
call including arguments (D7); it is an explicit exception to the rule
against exposing a sensitive value's hash and can disclose short values
through guessing. No new digest of a masked field is added.

## 5. REST history projection

Use the existing history endpoint. No separate details endpoint is added.
Every history response carries a P1 `details_revision` integer, and every
projected row carries the same revision. Apply the projection to every row
read path, including `latest_message` in a session read. With viewer checking
on, every REST path returning details or projected rows uses section 10.
All detail responses, including session reads and capabilities, have
`Cache-Control: no-store`.

### 5.1 Row fields and descriptor

| Field | Type and meaning | Phase |
| --- | --- | --- |
| `message_id`, `session_id` | Existing row and session identifiers | Existing |
| `response_id` | Assistant model step ID for matching thinking chunks to history; null without a Session assistant stamp or saved ID | P2, assistant only |
| `type` | Existing `function`, `delegation` or `assistant` | Existing |
| `date` | Existing stored RFC 3339 timestamp | Existing |
| `data` | Call arguments as masked JSON text at full, otherwise JSON null. Assistant visible answer text is unchanged. | Existing, filtered P1 |
| `metadata` | Only the allow-listed public fields below | Existing, filtered P1 |
| `details` | Part names mapped to descriptors | P1, P2 thinking |
| `details_revision` | Nonnegative integer for the response's visibility configuration | P1 |

Call rows always have all four tool descriptors. Assistant rows have
`details.thinking` from P2. A part descriptor always includes:

| Field | Type and meaning | Phase |
| --- | --- | --- |
| `level` | `none`, `summary` or `full` | P1, P2 thinking |
| `availability` | One value from section 2 | P1, P2 thinking |
| `summary` | Server-built string, or null when content is unavailable or hidden | P1, P2 thinking |
| `preview` | Object `{value, cut, numbers}`, or null below full or when unavailable | P1, P2 thinking |
| `preview.value` | Masked JSON value, thinking text, or duration number, bounded as below; may itself be JSON null | P1, P2 thinking |
| `preview.cut` | JSON Pointer array identifying shortened or replaced values in `preview.value` | P1, P2 thinking |
| `preview.numbers` | JSON Pointer array identifying exact numbers represented as strings in the preview | P1, P2 thinking |
| `has_full` | True only when full content is captured and allowed; true even for a complete uncut preview or a captured JSON null | P1, P2 thinking |
| `masked_paths` | Sorted, unique concrete paths masked in this part; empty when hidden, unavailable or no paths matched | P1, P2 thinking |
| `text` | Full masked thinking text, only at full with readable text. No size truncation. Absent otherwise. | P2, thinking only |

At summary, only `summary` and permitted mask paths carry content.
At none, `summary` and `preview` are null, `has_full` is false and
`masked_paths` is empty. Non-available parts have the same empty content
fields at every level. Captured JSON null is different: at full it has
`availability: available`, `preview: {value: null, cut: [], numbers: []}`
and `has_full: true`.

### 5.2 Preview limits and summaries

`preview.value` uses the shared approval preview rules from
[tool approval protocol, section 4](tool-approval-protocol.md#4-the-tool_approval-event).
Its JSON encoding is at most 8192 UTF-8 bytes, with maximum container depth 6.
The `cut` and `numbers` arrays are descriptors outside that value budget.
Strings above 1024 escaped bytes end with `… [cut, <size>]`.
A container beyond depth 6 becomes `[cut, <size>]`. Remaining members that
cannot fit become one final `[cut, <n> more, <size>]` array item or object
member with key `…` (repeat the ellipsis if the key exists).
Keys longer than 128 characters end with `…`. These cuts are in `cut`.
A size is the original JSON byte count formatted as `512 B`, `1.4 KB`
or `2.0 MB`; binary markers use decoded byte counts.

Base64 and hex runs of at least 128 characters and data URLs use
`[binary, <size>]`, with the same path recorded in `cut`.
Use the existing approval path exclusions and data URL boundaries.
Integers outside the JavaScript safe range become exact decimal strings
in the preview, with their paths in `numbers`. Already rounded runtime
floats use the existing 17-digit representation. Full REST values preserve
their existing JSON types; clients needing exact digits must parse JSON
numbers without rounding.

Escape control, invisible and bidirectional characters as visible text using
the approval preview's Unicode 15.1 set. Render every value, including
`<img>`, `<script>` and `<artifact>`, as text, never HTML.
Masking happens before binary detection, size calculation and cutting, so
markers cannot disclose a masked value's size.

Argument and object-result summaries use sorted keys, quoted keys and string
values, about 80 characters, and ` +<n> more` for omitted keys.
Objects inside a summary use `{<n> keys}`; arrays use `[<n> items]`.
Scalar results use their escaped JSON representation.
The fixtures fix representative summary strings. A complete preview may
still have `has_full: true`; "View all" is needed when `cut` is nonempty.
Full call values stay in `data` and `metadata.result` without preview
truncation. Full thinking stays in `details.thinking.text`.

### 5.3 Status, outcome, timing and value locations

| Field | Rule | Phase |
| --- | --- | --- |
| `metadata.status` | `pending`, `success`, `error`; stored `cancelled` projects as `error` for compatibility | Existing |
| `metadata.outcome` | Null for ordinary success/error/pending, otherwise one of the four values below | Existing, expanded P1 |
| `metadata.duration_ms` | Nonnegative integer at timing summary/full when execution duration is captured, otherwise null | P1 |
| `metadata.result` | Native masked JSON success value at result full; masked failure value at error full; null in every other case | Existing, filtered P1 |

`cancelled` means stopped. `not_approved` means the call was not run due to
approval. `invalid_arguments` means arguments failed validation or decoding
before dispatch. `unknown` means recovery could not establish an outcome.
A disconnection alone never creates `unknown`. These outcomes use projected
status `error`; clients choose labels from status and outcome, without
reading failure text.

A call that did not run for an approval reason (`not_approved`, or `cancelled`
when Stop ended it while its card waited) carries no error value or result to
clients in live events or history, at any detail level. Its `details.error` availability is
`not_captured`, with null summary and preview, `has_full: false`, and no
masked paths. Its `metadata.result` is null, and live events omit `error`.
Clients word the note from the approval state. The stored model instruction
is not client error text.

A successful empty string is stored and returned as `""`; a successful
JSON null is returned as null but has an available descriptor. A missing
result also returns null but has `availability: not_captured`.
A running row returns null with `availability: pending`. Empty arrays and
objects remain available values. Invalid argument text that cannot be
decoded is not echoed as arguments; its arguments part is `not_captured`.
Its failure explanation still follows the error level.

When status is success, `metadata.result` belongs only to the result part.
For other terminal failures it belongs only to error. At error summary, the error
descriptor has `The tool failed`, but `metadata.result` stays null.
In particular, `result: full` with `error: none` returns no error text
through result, error, metadata or an approval display.

Duration measures dispatch to result/error receipt. Approval waiting time
is excluded. No dispatch means no execution duration, not a fabricated zero.
Timing summary/full exposes `Ran for <seconds> s` and the numeric
`duration_ms`; full also exposes that number in `preview.value`.
Format seconds to one decimal, remove a trailing `.0`, and use a period
as decimal separator.

### 5.4 Metadata allow list and private rows

Build a fresh metadata object for every row type. Do not spread stored
metadata. Non-call and non-assistant rows keep only `context_attachments`,
`input`, `session_form`, `file_uuids`, `artifact_id`, `system_action`,
`to_model`, `to_agent`, `from_agent` and `model`. These fields support the
Web Host's attachment, input, form, artifact and agent/model change readers.
A `system` row with `system_action = "turn_failed"` also keeps the scalar
values of `response_id`, `source_id` and `error_code`, so a client can match
the stored failure to the live error of the same reply. When the call to the
model provider failed, `provider_failure` holds its `code`, `message` and
`next_step`; the live error carries the same object in `details.provider_failure`.
Its `error_details`, the rest of its `error_data` and `memory_recall_error` are
not returned.
Internal checkpoint fields are excluded even when their anchor is a user
row or the session read returns it as `latest_message`. The complete
allow list for call and assistant rows is:

| Row | Kept fields | Phase |
| --- | --- | --- |
| Call | `call_id`, `function_name`, `registry_id`, `agent_id`, `batch_id`, `artifact_id`, `status`, `outcome`, filtered `result`, filtered `approval` | Existing, allow list P1 |
| Delegation call | The call fields above, plus `to_agent`, `from_agent`, `model` (old sessions show the agent change from them) | Existing, allow list P1 |
| Call | Filtered `duration_ms` | P1 |
| Assistant | `agent_id`, `model`, `finish_reason`, `usage`, validated `presentation.artifact_refs` | Existing, allow list P1 |
| Assistant | Content-free `reasoning` | P2 |

`presentation.artifact_refs` is an array of objects with only a nonempty
string `artifact_id`. Drop invalid entries, duplicate IDs and unknown fields,
as on the live content path. There is no additional count or ID-length limit.
Omit `presentation` when no valid reference remains.

Before Block 1 ships, check every `metadata.*` read in the
Web Host (`src/features/chat/model/session-manager.ts`) and in the
Session's own UI bundles. Add any call or assistant field that a
client reads. The list above reflects the reads found on 2026-11-25.

Keep only `prompt_tokens`, `completion_tokens` and `total_tokens`
as nonnegative integers in an assistant's optional `usage` object.
Keep only `duration_ms` and `kind` in `reasoning` (section 9).
Approval is recursively projected by section 6 and the existing approval
contract, rather than passed through. Unknown nested fields are dropped.
Omit optional identifiers that were not stored. Assistant `metadata.thinking`
is never returned; P2 text goes through `details.thinking`.

Everything else is dropped, including `metadata.details` (the stamp),
`thinking_blocks`, signatures, redacted payloads, `reasoning_details`,
`provider_metadata`, `control_operations`, `prefix_fingerprint`,
behavior internals and checkpoint summaries. Do not retain `metadata_json`
or any raw metadata alias as a second disclosure path. Future public
metadata requires an explicit allow-list addition.

A tool with `meta.private: true` has no transcript row and no
`function_*` event, name, status, timing or reference in another row.
Remove private calls from approval `display.batch_peers` too.
There is no private approval exception, including for stored 0.7.x records.
Private grant audits are also hidden. Privacy uses the shared rule for registry
`private == true`, stored `private_function` rows, and validated or loaded
schema metadata with `private == true`. A delegation is not private merely
because it delegates; retain its existing descriptive text, such as
`Hands the task to {agent}`, and apply normal detail levels.

## 6. Approval after a decision

The existing [approval contract](tool-approval-protocol.md) defines identifiers,
states, offers, digest, timestamps and decision fields. Its fields remain
P1-compatible existing fields. A pending approval always carries the masked
server-built argument preview, even at arguments none. The exception does
not expose full `data` and does not apply to a decided record.

| Display field after any decision | Required arguments level | Phase |
| --- | --- | --- |
| `arguments`, `cut`, `numbers` | `full` | P1 filtering |
| `summary` | `summary` or `full` | P1 filtering |
| Argument-derived summaries in `batch_peers` | `summary` or `full` | P1 filtering |
| `title`, `description`, `agent`, static scope disclosures | Registry content, independent of arguments level | Existing |

Below a threshold, omit the field, rather than leaving an unfiltered copy.
At or above it, rebuild from filtered arguments. At summary,
`display.summary` remains, but `display.arguments`, `cut` and `numbers`
are absent. At none, all argument-derived display fields are absent and
`data` is null. Private cards are never projected.

With viewer checking on, live decided approvals omit all argument-derived
display fields, even when the descriptor level meets the threshold above.
The pending masked consent preview remains under D7. REST decided approvals
use the reader's checked arguments level from section 10.

The current approval `batch_peers` field is an array of static tool names,
not an array of summary objects. Keep only public names, and do not add a
new peer summary format in v1. If an implementation has argument-derived
peer summaries, apply the threshold above.

Fixtures use the existing approval fields `approval_id`, `batch_id`,
`call_id`, `state`, `revision`, `intent_digest`, `requested_at`,
`expires_at`, `decided_at`, `decided_via`, `then`, `reason`,
`grant_id`, `disposition`, `offered` and `display`.
`offered.decisions` lists permitted decisions and `offered.approve_all`
is null when no bulk approval was offered. The fixtures show a denied
decision with `then: stop`, `disposition: not_run` and no user reason.
Their other field types and meanings are unchanged from that contract.

## 7. Live events and invalidation

Use the existing session topics and event envelopes. Do not stream
`tool_call` chunks to the browser from P1. `function_*` descriptors are
filtered independently; they never contain raw argument or result chunks.

| Field | Events | Phase |
| --- | --- | --- |
| `type`, `session_id`, `message_id`, `function_name` | Existing identity fields on all three events; message_id is the stored row ID | Existing |
| `call_id` | Provider call ID where already supplied, especially function_error | Existing |
| `approval` | Optional existing approval projection, filtered by section 6 | Existing, filtered P1 |
| `details` | Same part descriptors as history, including permitted masked previews | P1 |
| `outcome` | Null or section 5.3 outcome | P1 |
| `duration_ms` | Filtered timing value, null if pending, unavailable or timing none | P1 |
| `details_revision` | Revision used to build the event | P1 |
| `error` | Only function_error, as described below | Existing, filtered P1 |

`function_call` has pending result/error/timing descriptors.
`function_success` has a terminal result descriptor.
`function_error` has a terminal error descriptor. At error summary its
`error` is exactly `The tool failed`; at full it is the masked failure
text (or a safe serialized structured failure). At none, omit `error`
entirely. Do not send it as raw error text or copy it into another part.
Full values for "View all" still come from history; live descriptors carry
only the bounded preview, except for P2 final thinking delivery below.

With viewer checking on, all live parts are descriptor-only under section
10. No preview, summary, full value, error text or duration is sent. The Host
loads content for an opened row or thinking box through the existing REST
history loader. It uses that reader's check, cache and invalidation rules
(details spec 6.5). A part returned at `none` shows the existing restricted
state. A full, available live descriptor does not authorize local content.

A session configuration change sends `{type: "update", session_id,
details_revision}` (P1), with a larger revision. Existing update fields may
also be present under their own protocols. A `details_revision` is a
nonnegative session visibility-configuration counter, not an approval
revision or a stamp version.

The Host clears loaded details on a newer revision, logout, token change or
reconnect. Mark earlier requests as obsolete and discard both their responses
and any response built for an older revision. Include the revision in detail
query keys and keep content out of browser storage. Registry and app-setting
changes require app restart and client reconnect to clear loaded content.

## 8. Capabilities and session read

The capability means protocol support, not permission to read full values.
Keep the existing `{success: true, capabilities: {...}}` envelope and
`schema: "wippy.session.capabilities.v1"`.

| Capability field | Type and meaning | Phase |
| --- | --- | --- |
| `call_details` | Integer `1` | P1 |
| `session_show_tool_details` | Normalized app level | P1 |
| `details_limits` | Object of fixed preview limits below | P1 |
| `details_limits.preview_bytes` | `8192` | P1 |
| `details_limits.preview_depth` | `6` | P1 |
| `details_limits.string_bytes` | `1024` escaped bytes | P1 |
| `details_limits.key_chars` | `128` | P1 |
| `details_limits.summary_chars` | `80`, summary target rather than a full-value cap | P1 |
| `session_show_thinking` | Normalized app level | P2 |
| `session_thinking_stream` | Configured `live` or `after_step` | P2 |
| `thinking_stream` | Boolean, true only when `session_show_thinking` is `full`, `session_thinking_stream` is `live`, and viewer checking is off | P2 |
| `details_viewer_check` | Normalized boolean; true forces descriptor-only live events and `thinking_stream: false` | P3 |

Existing `message_receipt`, `steering` and `tool_approval` remain integer
version capabilities. Other existing keys, such as `attention`, keep their
own contract. Fixtures focus on the fields relevant here. A P1 server omits
P2 and P3 fields. Missing `call_details: 1` or `session_show_thinking` means
thinking is off. Missing `thinking_stream` means false; a missing
`session_thinking_stream` never authorizes live text. Even when
`thinking_stream` is true, the effective level for the particular step must
be full before text can stream. The capability cannot raise an agent limit,
session limit or saved row level. Clients use REST when live text is disabled.
With viewer checking on, advertise `details_viewer_check: true` and
`thinking_stream: false`, even with full app thinking and configured live
mode. `session_thinking_stream` still reports the configured mode.

The session-read response keeps `success`, `server_now` and `session`.
Existing `session_id`, `user_id`, `title`, `kind` and `status`
identify the session. Existing `activity`, `activity_revision` and
`tool_approval` retain their approval contract. `activity` is null when
nothing waits; `tool_approval` has `active`, `revision` and `grants`.

| Session field | Meaning | Phase |
| --- | --- | --- |
| `session.details.arguments/result/error/timing` | Effective default tool levels for this reader and current session agent | P1 |
| `session.details.thinking` | `none`, `summary` or `full`, after current app, agent and session limits and any viewer denial | P2 |
| `session.details_revision` | Revision for this projection | P1 |
| Response `details_revision` | Same revision, including for optional projected latest_message | P1 |

Session levels are ceilings before a particular row's stamp or tool-specific
limits. Per-row descriptors are authoritative. Optional existing
`latest_message` uses the same projection and `message_count` remains
a count; private rows must not be disclosed through either.

## 9. Thinking (phase 2)

Session captures thinking, stamps assistant permissions and projects readable
text through `details.thinking`. The app and effective permissions control
which markers and text reach clients.

### 9.1 Capture and REST

wippy/llm supplies internal `metadata.thinking` (readable text) and
`metadata.thinking_kind`. Session stores the unmasked display text in
`metadata.thinking` (internal; section 9.3 masks it on every send and
projection), the normalized kind in `metadata.thinking_kind`, the
content-free `metadata.reasoning = {duration_ms, kind}`, the step's internal
`metadata.response_id`, and the assistant stamp from section 3. Project the
saved step ID only as top-level `response_id`, never through metadata. Use
null when a row has no saved ID or no Session assistant stamp
(`metadata.details.thinking`). Legacy provider response IDs are not Session
step IDs. Original signed blocks and opaque
replay metadata remain internal and unchanged (D9). Masking the display
capture never rewrites those replay blocks. Every client copy is masked by
section 9.3, so a reload cannot restore a sensitive value.

| `kind` | Meaning |
| --- | --- |
| `summary` | A provider's reasoning summary, including OpenAI Responses and Gemini thought summaries. |
| `text` | Readable reasoning that the provider identifies as text rather than a summary. |
| `progress` | Provider progress notes, including readable Claude `updates` blocks. |
| `withheld` | Known provider omission, redaction or encryption with no readable text. |
| `none` | No readable thinking or known withholding was captured. |

Use the provider's actual output, not the requested display mode, to decide
capture. A request accepted with `summarized` does not prove that text exists.
For mixed readable kinds in one step, use `text` if any text exists, otherwise
`summary` if any summary exists, otherwise `progress`. Readable output takes
precedence over opaque blocks in the same step. Missing or invalid kind with
nonempty readable text normalizes to `text`; without readable text it becomes
`withheld` only with evidence of withholding, otherwise `none`. An empty
thinking string alone is not evidence of withholding. These rules avoid
labelling unknown capture as a provider decision.

Every projected assistant row has `metadata.reasoning` with exactly
`duration_ms` and `kind`. The duration is a nonnegative integer or explicit
null when unmeasured, using section 9.2. A legacy row without timing evidence
has `duration_ms: null`; its `kind` follows the capture rules above (a
legacy row without any capture has `kind: "none"`). No text, signature, error or nested
provider field is allowed in `reasoning`. Extend the fresh assistant
metadata object in `src/details/projection.lua`; never copy stored metadata.

The thinking descriptor has the section 5.1 keys `level`, `availability`,
`summary`, `preview`, `has_full` and `masked_paths`. Only a full, available
descriptor adds `text`. Full readable thinking occurs only in
`details.thinking.text`, never `metadata.thinking`, `data` or another alias.
The assistant's `data` remains its visible answer.

| Capture | Effective level | Availability | Content |
| --- | --- | --- | --- |
| Nonempty readable text | `full` | `available` | Full masked `text`, bounded preview, label in `summary`, `has_full: true`. |
| Nonempty readable text | `summary` | `available` | Label in `summary`, null preview, no `text`, `has_full: false`. |
| Nonempty readable text | `none` | `restricted` | Null summary and preview, no `text`, `has_full: false`. |
| Known withholding without readable text | Any | `provider_withheld` | Null summary and preview, no `text`, `has_full: false`. |
| No capture, including legacy rows without capture | Any | `not_captured` | Null summary and preview, no `text`, `has_full: false`. |

A row with `not_captured` thinking, `reasoning.kind` `none` and a null
`reasoning.duration_ms` is a step that did not think. A client shows no
thinking box for it. A `not_captured` row with a measured duration (a
stopped or failed step) shows the "not available" state.

A legacy row with captured text but no section 3 stamp uses the lowest
level of section 3 (no saved level), so it projects as `restricted` unless
the current level and a saved stamp both allow more.

`masked_paths` is always `[]` for thinking because text has no schema paths.
Thinking history rows are terminal; `pending` is not used for them. Running
thinking uses stream markers instead of a provisional stored row.
Withheld and missing capture retain their availability even at level none,
as required by section 2. Content-free `reasoning` may remain at every level.
With viewer checking on, REST still applies the thinking denial in section
10. With the viewer check on, live finish markers use `duration_ms: null`.

For available thinking at summary/full, `summary` is
`Thought for <seconds> s` when duration exists. Format seconds as in section
5.3. Without duration, use `Reasoning summary` for kind summary,
`Model reasoning. It may be wrong.` for text, or `Progress notes` for progress.
A permission level of full does not change a provider summary into original
reasoning. The preview uses section 5.2; full `text` has no truncation.

Use the lowest saved and current thinking levels from section 3. The session
ceiling is `session.details.thinking` (section 8); each row can be lower.
History envelopes, rows and session reads use the same `details_revision`.
Session reads thinking limits once at the start of each model step. Changes
during a step apply from the next step. The start marker and text chunks keep
the step's start revision; the closing marker carries the newest revision,
never an older revision than the step snapshot. A client that knows a newer
revision drops older chunks. When the step starts with app thinking `none`,
Session makes no further limits read and emits no thinking events.
`thinking_stream: true` never raises a row or step below full.
Revision changes invalidate content by section 7, not by changing a kind.

### 9.2 Stream ownership, identity and timing

Session's stream filter, `src/details/stream.lua`, creates the `started` and
`finished` thinking markers. wippy/llm supplies thinking chunks with
`content`; it does not create Session markers. Session keeps `content` on
the wire to match the existing llm shape and avoid a second delta field.
`text` is reserved for the complete REST display value. The filter drops
every `tool_call` chunk unconditionally, including after P2 is enabled.

Each thinking chunk uses the existing stream reply target and topic
`session:<session_id>:message:<response_id>`. All thinking chunks also carry
`session_id`, `response_id` and `details_revision`. `response_id` is the
model step ID from `response_started`, not its source user `message_id` or
a tool call ID. The writer generates a separate assistant `message_id`.
Match history to the live box with the projected row's `response_id`.
The explicit mapping avoids guessing from row order. Do not invent a stored
row ID for a step that is not persisted.

| Chunk | Required fields in addition to the three identity/revision fields |
| --- | --- |
| Start | `type: "thinking"`, `state: "started"` |
| Text delta | `type: "thinking"`, `content: <nonempty string>`, optional `kind` |
| Finish | `type: "thinking"`, `state: "finished"`, `duration_ms: <integer or null>`, `outcome: "completed"`, `"stopped"` or `"error"` |

Markers never contain `content` or `text`. Text deltas never contain `state`.
A text delta carries `kind` only when the llm chunk names one of `summary`,
`text` or `progress`; the Session drops any other value. The Host uses the
latest `kind` of the step for the live caption ("Reasoning summary" for
`summary`, "Progress notes" for `progress`) and shows the text disclaimer
"Model reasoning. It may be wrong." while no kind has arrived. After the
step, the stored row's `metadata.reasoning.kind` decides the caption.
Construct each chunk afresh; provider fields, signatures and errors cannot
be copied through. `outcome` describes how the thinking interval ended,
not the final outcome of the model step: `completed` when the thinking end
event of section 9.2 closed it, `stopped` or `error` only when the step
was stopped or failed while the pair was still open. A stop or failure after
the finish sends no second finish; the existing terminal turn notifications
report it. It is independent of tool outcomes in section 5.3.

For a step with an observed thinking chunk, including an empty chunk that
signals omitted reasoning, send exactly one start before any thinking text
and exactly one finish at the thinking end event below. Drain queued
thinking before the finish. Multiple provider blocks belong to
the same step and never add marker pairs. Flush the held `response_started`
before the start marker. The two messages use different routes:
`response_started` goes through the session host and user hub to every
connection, and stream chunks go straight to the connection that sent the
input and to every other connection that shows the session, which are its
approval surfaces. Each gets an event once. The second part holds for a
session that the owner's session plugin runs: a session that a channel or
automation bridge runs receives no surface declarations, so a window that
follows it gets the stored updates and the complete answer, but no stream
chunks. A connection that starts to show
the session during the thinking or the answer gets no chunk of that running
text, because the beginning would be missing: it gets the next text live and
the complete answer with `content`. One that leaves and comes back during a
running text gets no more of it, and after thinking only the finish marker.
A command from another connection does not move a turn's chunks, nor does a
message that waits for the next turn: it gets the chunks of the turn it starts.
A message that steers the turn moves them at the step that applies it. Send order
is therefore not delivery order, and a client can receive a stream chunk
before its `response_started`. Clients match both by `response_id` and must
accept either order. The same holds for answer content chunks. A step without thinking evidence sends no markers.
The app switch at none suppresses all thinking chunks. When the app switch
is on, lower agent/session levels still permit content-free markers.

Measure `duration_ms` on the Session's monotonic clock from receipt of the
first thinking chunk to the thinking end event, rounded down to whole
milliseconds. The thinking end event is the first of: the first answer
content chunk or `tool_call` chunk of the same step received after the first
thinking chunk, an `error` chunk, or filter closure after `agent.step` settles.
An `error` chunk ends the open interval with `outcome: error`. llm supplies no
thinking-finished boundary, and the first non-thinking output is the point
where the Host closes the view ("The view closes when the answer starts",
spec 7.1). The interval therefore excludes answer generation, earlier request
waiting, and later tool execution or approval waits. It is an observed
window, not provider CPU or billed thinking time. Store the same measurement
in `metadata.reasoning` when an assistant row is stored. A thinking chunk of
the same step that arrives after the finish is added to the stored capture
and, in live mode, sent as a text delta; it sends no second marker pair and
does not change `duration_ms`. A metadata-only/non-streaming capture has no
measured interval and uses null; do not fabricate markers or a zero-duration
interval from a completed response.

Live text requires all of: app `thinking_stream: true`, effective step level
full and effective mode live. In after_step mode or below full, the filter
still consumes thinking internally but forwards only markers. Do not drop
the internal llm input before the filter: doing so loses timing evidence.
Viewer checking also suppresses all text deltas, including late deltas.
It keeps content-free markers under the same app switch and evidence rules,
but replaces the finish marker's duration with null. Internal measurement
and stored timing are unchanged; checked REST controls their disclosure.
The finish marker arrives when the answer or the first tool call starts, so
the Host closes the visual thinking view and stops its live timer on that
marker.

On Stop while thinking, close the pair with `outcome: stopped` before the
existing turn termination or invalidation. Stream chunks go straight to the
client connections, and the invalidation goes through the session relay; a
send on one path can overtake a send on the other. So a finish marker that
closes the step at its end is sent through the relay, the same path as the
invalidation and the turn end that follow it. On provider failure or a caught
step exception, close it with `outcome: error` through the relay, before the
relayed `message_error` and the turn end. The sanitized error chunk of the
stream goes straight to the client, so it can arrive before or after that
finish. A client can receive `started` after its relayed finish
or after the invalidation of its response and must accept either order.
Remember closed responses by `response_id`. Ignore a late `started` for an
invalidated response. Apply a remembered finish to a late `started` with the
same `details_revision`.

Discard partial display capture on both paths; after_step sends no text, and
no partial thinking is stored for reload.
Any live text already delivered cannot be recalled; the Host follows the
existing invalidation and history refresh. A row retained for other output
has `not_captured` thinking and kind none, with an observed duration if one
was measured. No observed start means no synthetic finish. A lost connection
is not a provider failure; delivery is best effort, and reconnect uses REST.
Process death cannot guarantee a finish marker.

### 9.3 Masking and final delivery

With `session_thinking_stream: after_step`, only markers reach clients while
the model step runs. Concatenate all provider thinking chunks in order with
no inserted separator before masking. Use the complete llm metadata capture
when available; do not append it to the streamed copy and duplicate text.

For a successful stored step, replace every exact occurrence of every
sensitive string of at least four Unicode code points with
`[hidden: sensitive]` before sending the display capture to any client.
The stored `metadata.thinking` keeps the unmasked capture, like stored tool
arguments and results (spec 6.1); it is internal and is never copied into a
projection. Masking runs on every send and every history projection, so a
mark found later masks the whole original value, also where it overlaps a
value that was masked earlier.
Use values from tool arguments and results anywhere in the session,
including earlier turns and private tools. Sources are the saved and current
marks in section 4, including `writeOnly` input properties. A marked object
or array contributes its string descendants. Non-string values and strings
shorter than four characters do not enter this text replacement set.
Remember previously marked values even after a mark is removed. Reapply
current session masks on every history projection, including latest_message,
so values discovered in later turns also mask earlier captured thinking.

Match case-sensitively with no normalization, decoding or word-boundary
requirement. Find every occurrence of every sensitive string in the original
text, including occurrences that overlap or touch each other. Merge
overlapping and touching spans into one span, then replace each merged span
with one `[hidden: sensitive]`. Example: with marked values `ABCD` and
`CDEF`, `xABCDEFy` becomes `x[hidden: sensitive]y`. Never match against an
inserted placeholder. The rule masks repeated copies and transport splits
across chunks. It does not catch a value the model rewrites, inserts spaces
into, splits in the generated text, or paraphrases. There is no automatic
secret detector. `thinking_after_step_split.json` fixes the transport-split
case and the earlier-turn input value.
When one thinking text holds more than 10 000 occurrences of sensitive
strings, replace the whole text with one `[hidden: sensitive]`. A long run of
one character can hold an occurrence at every offset, and the limit bounds
the work of each projection. The limit fails closed: it hides more, never
less.

Both stream modes use the complete capture, masked at projection, for REST
thinking. Live deltas remain unmasked and can reveal split values before
the step completes; use after_step when that is unacceptable. Full provider
replay data remains internal under section 9.1.

Final text is delivered through the existing assistant history projection,
not a new text event. Finish does not contain final text or a descriptor,
and does not promise that persistence has completed. The Host refreshes on
the following existing content, function-call or terminal turn notification;
successful row persistence must be visible before that notification.
No text is sent at summary/none. The viewer check forces effective after_step
delivery and checked REST as in section 10. Its finish markers have null
duration, and the configured stream mode remains unchanged.

### 9.4 Thinking-only storage limit

At historical base commit `5ed0d84`, `src/process/message_handlers.lua:2168-2171` calls
`writer:add_response` only for visible answer text, tool calls, a behavior
round or terminal artifact presentation. Thinking metadata alone does not
qualify. The Stop path at lines 1976-2002 likewise requires answer text.
P2 retains this storage rule to avoid changing empty-step persistence.
A normal step with only thinking and no answer, calls, behavior round or
terminal presentation has no assistant row, stamp or reasoning record.
It uses the existing invalidation path. Live thinking can have appeared,
but it cannot be restored after reload. After_step delivers markers and
no final text for that step. `thinking_only_step.json` fixes this limit.
An assistant row already justified by a tool call can still have empty data
and stored thinking; the limit is not a ban on all empty assistant data.

### 9.5 Provider display requests (spike d)

`thinking_display` is optional and unset by default. It controls requested
provider output, not Session permission. The following mappings were
checked against official documentation on 2026-12-07. They apply only to
routes/models that support the relevant thinking configuration; preserve
the existing effort/budget configuration.

| Provider/API | `summarized` | `omitted` | `updates` |
| --- | --- | --- | --- |
| Claude, Anthropic Messages | `thinking.display: "summarized"` | `thinking.display: "omitted"` | `thinking.display: "updates"`, with `anthropic-beta: thinking-display-updates-2026-08-18` |
| Bedrock Claude, Converse/ConverseStream used by this mapper | `additionalModelRequestFields.thinking.display: "summarized"` | Same path, `"omitted"` | Same path, `"updates"`; add `"thinking-display-updates-2026-08-18"` to `additionalModelRequestFields.anthropic_beta` |
| OpenAI Responses | `reasoning.summary: "auto"` | Omit `reasoning.summary`, retaining any effort | No native updates mode; map to summarized and log one WARN |
| Generic OpenAI-compatible Chat Completions | No portable display parameter; ignore with one WARN | No portable display parameter; ignore with one WARN | No portable display parameter; ignore with one WARN |
| Google Gemini generateContent/streamGenerateContent | `generationConfig.thinkingConfig.includeThoughts: true` | Same path, `false` | No native updates mode; map to summarized and log one WARN |

For Claude, `display` belongs inside an enabled/adaptive thinking object;
disabled/between_tools configurations reject it. Unset preserves the model's
default, which is not uniformly summarized on pre-5 models (Opus 4.7 and
4.8 also default to omitted). `updates` exposes progress notes while hiding
reasoning. See [Claude thinking](https://platform.claude.com/docs/en/build-with-claude/thinking)
and [beta transport](https://platform.claude.com/docs/en/api/beta-headers).

The local Bedrock mapper uses Converse, so its wrapper above is required.
InvokeModel instead uses body `thinking.display` and body `anthropic_beta`,
not the Anthropic HTTP header. Merge beta names with existing names rather
than replacing them. Summarized/omitted need no beta. Acceptance does not
guarantee readable output. See [Bedrock thinking](https://docs.aws.amazon.com/bedrock/latest/userguide/claude-messages-adaptive-thinking.html).

OpenAI returns summaries only when requested, with model-dependent support;
auto chooses the supported summary detail. There is no native updates or
omitted display enum in this mapping. See [OpenAI reasoning](https://developers.openai.com/api/docs/guides/reasoning).
Gemini's flag requests thought summaries when available, not raw reasoning.
See [Google ThinkingConfig](https://ai.google.dev/api/generate-content#ThinkingConfig)
and [thought summaries](https://firebase.google.com/docs/ai-logic/thinking).

OpenAI compatibility alone does not establish a display API. For example,
[OpenRouter](https://openrouter.ai/docs/guides/best-practices/reasoning-tokens)
supports `reasoning.exclude: true` on Chat Completions, while
[DeepSeek](https://api-docs.deepseek.com/guides/thinking_mode/) documents
`thinking.type: enabled/disabled` to control thinking computation. Neither
is a portable summary/progress display switch. P2's generic mapper ignores
all three display requests with one WARN; endpoint-specific mappings require
an explicit adapter contract. Preserve any reasoning the endpoint returns
and normalize its kind from the actual output.

The mapper files live under framework `src/llm/src/` in `claude/mapper.lua`,
`bedrock/mapper.lua`, `openai/mapper.lua`, `openai_compat/mapper.lua` and
`google/mapper.lua`. Google capture requires both response paths to separate
`thought: true` parts from the visible answer, and the route must declare the
supported thinking capability. Session filtering cannot repair thinking
already concatenated into answer text.

### 9.6 Client display

Render thinking as text and exclude details and thinking from conversation
copy, UI-built prompts, edited messages, exports and Attention capture.
An explicit Copy action on one permitted detail box can copy that box.
Use `data-wippy-attention="exclude"`; child relays strip `details`,
thinking chunks and error text. Tool rows start collapsed and use one row
after an approval decision, with an inline panel and optional dialog (D10).

## 10. Viewer check and audit (phase 3)

Phase 3 follows details spec 4.2 (effective levels), 5.3 (viewer check),
6.5 (history loading and cache) and 6.6 (history-read audit).
The setting and its fail-closed parser are defined in section 1.

### 10.1 Checked REST projection

With `details_viewer_check` on, run the check inside the HTTP request in
`src/api/session_messages.lua`. Apply it to every other REST path that
returns details or a projected assistant or call row. The paths include
`get_session`'s `latest_message` and history summary, and list paths when
they project rows. The check uses the authenticated reader's actor and
scope from the request. Never use a model-supplied identity.

For each part of each row, call:

```lua
security.can("session.details.read", "session:<id>", {
    part = part,
    agent_id = agent_id,
    tool_id = tool_id,
    viewer_is_owner = viewer_is_owner,
})
```

`part` is `arguments`, `result`, `error` or `timing` on a call row, and
`thinking` on an assistant row. `agent_id` is the row's agent ID.
`tool_id` is the registry ID; a thinking part has none. An absent ID is
left out of the metadata map, so a policy reads it as a missing field
(`nexists`), never as a placeholder value or an identity from model output.
`viewer_is_owner` is the boolean comparison of the reader's actor ID with
the session's user ID. The Lua example names the values passed in the
metadata map.

Cache the decision per HTTP request for the same tuple
`(part, agent_id, tool_id, viewer_is_owner)` within the checked session
resource. Never reuse a decision across requests or session resources.
A false result, an error (returned or raised), or a missing actor lowers
that part to `none`. Cache failures as denials for the request too.
If the actor is missing, do not call with an alternate identity.

A true result permits only the lowest stamped and current level:
`effective(part) = lowest(stamp, app, session, tool, viewer)` (spec 4.2).
The viewer limit is `full` for true and `none` for denial. Reapply the
current agent limit too, as required by section 3 and the section 13
resolution of the spec formula. A true result never raises any limit.
Availability still follows capture under section 2. Rebuild all content
and approval display copies using the checked levels.

The session's existing owner-access check is not broadened. Readers other
than the session owner remain out of scope (spec open question 2; owner
decision at gate G1). A positive details check cannot grant session access.

### 10.2 Live delivery and Host loading

With the check on, every live part is descriptor-only, even when its level
is `full` and availability is `available`. Set `summary` and `preview` to
null, `masked_paths` to `[]` and `has_full` to false. Omit thinking `text`
and all `error` text. Set `duration_ms` to null. The level and availability
describe the session ceiling and captured state, not the reader's access.

Strip argument-derived decided approval display fields, including
`arguments`, `cut`, `numbers`, `summary` and any argument-derived peer
summaries. Static registry display fields can remain. The pending masked
consent preview retains D7's authorized approval exception.

Thinking uses effective `after_step` delivery. Send no text deltas, including
late deltas. Keep content-free start and finish markers under section 9.2's
app switch and evidence rules. The finish marker has `duration_ms: null`.
Advertise `details_viewer_check: true` and `thinking_stream: false`.

On a descriptor-only event, the Host loads an opened row or thinking box
from REST history with the authenticated reader's check. Use the existing
history loader, cache and invalidation rules (spec 6.5 and section 7).
Do not treat a live descriptor as cached content. A part that REST returns
at `none` shows the existing restricted state.

### 10.3 History-read audit

With the check on, write one structured INFO record per history read.
Use logger name `session.details.audit` and message `history read`.
The record has exactly these fields (spec 6.6):

| Field | Value |
| --- | --- |
| `reader_id` | Authenticated reader's actor ID |
| `session_id` | Session ID |
| `details_revision` | Revision used for the projection |
| `rows` | Count of projected rows in the returned history page |
| `at` | UTC time in RFC 3339 format |

Write the record after projection and before the response, including for
an empty history page. Count returned rows after private-row filtering.
Do not log content, part names or a claim about which detail was opened.
If the record cannot be written, the read fails with HTTP 500 and the error
`Failed to write the history-read audit record`, and returns no history
(Session 0.9.1 and later). With the check off, write no
audit record. A projected latest row alone is not a history-read audit.

## 11. Compatibility

| Combination | Behavior |
| --- | --- |
| New Host, older Session | No call_details capability means existing badges only. Never interpret raw history fields as details. |
| Older Host, new Session | Approval View all gets masked JSON text in data at full and null below full. Unknown event fields are ignored. |
| Web Host 1.0.74 and older, viewer check on | Permitted live tool content appears unavailable until a history read because these releases have no checked details loader. Enable the check only with the Web Host release that loads checked details. |
| Custom REST client | Same row structure, with masked full values or null. Server code requiring originals reads server storage. |
| Older Session, new thinking Host | Missing session_show_thinking means off. |
| Legacy unstamped row | All levels none unless a trusted app migration computes them. Stored content is restricted; absent content is not_captured. |
| Pending approval card | Masked preview remains available whatever the normal arguments level. |

## 12. Fixed server texts

These English strings are fixed for v1 fixtures. Clients may localize their
own labels from status, outcome and availability; those labels are not error
content. Do not copy a full failure into an error summary.

| Use | Exact text or template | Phase |
| --- | --- | --- |
| Error summary for every failure outcome | `The tool failed` | P1 |
| No argument members | `no arguments` | P1 |
| JSON null result summary | `null` | P1 |
| Empty string result summary | `""` | P1 |
| Masked field | `[hidden: sensitive]` | P1 |
| Timing summary | `Ran for <seconds> s` | P1 |
| Thinking duration summary | `Thought for <seconds> s` | P2 |
| Thinking kind labels without duration | `Reasoning summary`, `Model reasoning. It may be wrong.`, `Progress notes` | P2 |
| Preview cut and binary markers | Section 5.2, same bytes as approval previews | P1 |

Full failure text is diagnostic content, not fixed across tools. Fixtures
use safe representative values, such as `Invoice service timed out.`.
The Host derives `Stopped`, `Outcome unknown`,
`Not run. The arguments were not valid.`, `Done. No result.`,
`Checking…`, `Some fields are hidden`,
`The model provider did not share this reasoning.` and
`Details are not available for this step.` from state. They are not sent
as raw failures. A failed detail load shows `Could not load details.`
with Retry and does not change the tool's outcome.

## 13. Contract choices

Version 1 uses the following choices for encodings left open in the source
spec, so independent implementations have concrete test data. The choices
were accepted at gate C0 on 2026-11-25, along with `artifact_id` and the
delegation fields in the call and assistant allow list (section 5.4).
Non-call rows also use an allow list to exclude internal checkpoint metadata.

| Point | Choice and reason |
| --- | --- |
| Read formula omits agent while prose says current layers | Reapply the current agent limit so tightening an agent cannot leave old rows visible. |
| Preview wrapper and capability limit names unspecified | Use the shared value/cut/numbers wrapper and details_limits keys in sections 5 and 8. |
| Full thinking location unspecified | Use details.thinking.text, because metadata.thinking is forbidden in REST and no new endpoint is allowed. |
| Full argument type versus "masked JSON" wording | Preserve the existing JSON string in data; preserve the native JSON value in metadata.result. |
| Stamp exposure and timing location unspecified | Keep the stamp internal, use metadata.duration_ms in history and duration_ms on events, matching existing metadata/event placement. |
| Peer summaries versus current string array | Keep the existing public-name string array and gate any argument-derived summaries without inventing a new peer format. |
| Other public assistant metadata unspecified | Use the explicit minimal allow list in section 5.4. Extend it only after checking a client requirement. |
| has_full and content-free live descriptors unspecified | has_full means an allowed full value is present in this delivery path; P3 live descriptors set it false. |
| Invalid mask, stream and check settings unspecified | Use the restrictive defaults in sections 1 and 4 rather than expose content after malformed configuration. |

## 14. Fixtures and verification

Each JSON filename names one case. The fixtures include full and reduced
visibility, masks, all outcomes, decided and pending approvals, missing and
legacy content, a result exceeding the preview budget, thinking capture
states, live events, invalidation, capabilities and session read.

Tool payload keys are examples, not additional protocol fields. In these
fixtures, arguments have an invoice identifier, `invoice_id`, and an
authentication value, `api_key`, marked `writeOnly` in the input schema.
The input schema requires `invoice_id` to be a string; the invalid-arguments
fixture sends the number 42. Results have `invoice_id`, payment `status`
and an `access_token` masked through tool meta. The large-result array
uses `invoice_id`, a text `description` and payment `status` on each item.
The two sample tools are `lookup_invoice` and `delete_invoice`.

For each file, run:

```text
node -e "JSON.parse(require('fs').readFileSync(process.argv[1],'utf8'))" <file>
```

Parsing validates JSON syntax. Contract review must also compare field
placement, content thresholds, preview size, masked copies and the phase
rules above. The fixtures describe expected projections and do not imply
that runtime implementation or integration tests have run.

Phase 2 fixtures are listed below. `thinking_after_step_split.json`,
`thinking_mask_overlap.json` and `thinking_only_step.json` are scenario fixtures: `setup`, `input` and
`expected` are test-only objects, not Session payloads. All other thinking
fixtures are complete stream chunks or individual projected assistant rows.
`thinking_capabilities.json` and `thinking_session_read.json` are REST
envelopes, following section 8.

| Fixture | Contract case |
| --- | --- |
| `assistant_thinking_full.json` | Full readable provider summary and content-free reasoning. |
| `assistant_thinking_summary.json` | Summary permission exposes only the label and duration. |
| `assistant_thinking_none.json` | None permission restricts captured text. |
| `assistant_thinking_not_captured.json` | Missing capture retains its availability at full. |
| `assistant_thinking_provider_withheld.json` | Known provider withholding has no text. |
| `assistant_thinking_after_step_masked.json` | Full display capture masks an exact sensitive value. |
| `thinking_started.json`, `thinking_text.json`, `thinking_finished.json` | One step's markers and live content with the same identity and revision. |
| `thinking_finished_stopped.json`, `thinking_finished_error.json` | An observed thinking interval closes without partial final text. |
| `thinking_after_step_split.json` | An earlier-turn sensitive value split across chunks is masked after concatenation. |
| `thinking_mask_overlap.json` | Overlapping and touching marked values merge into one masked span; the stored capture stays unmasked. |
| `thinking_only_step.json` | Thinking alone creates no stored or history row. |
| `thinking_capabilities.json`, `thinking_session_read.json` | App live capability with a lower effective session ceiling. |

`test/details/protocol_test.lua` consumes P1 fixtures, and
`test/details/thinking_test.lua` consumes P2 fixtures. Both are registered in
`test/details/_index.yaml` and require Wippy modules and a test database.
There is no separate offline fixture/doc test in this checkout. JSON parsing
and contract inspection can run without Wippy.

Phase 3 adds the fixtures below. The live, REST-denied, failed-check and
settings fixtures use test-only `setup`, `input` and `expected` objects.
The REST fixtures contain one stored history page before projection and
the expected REST envelope after projection. The audit fixture is a
structured log record, not a Session wire payload.
The live call result uses the existing `function_success` event name.

| Fixture | Contract case |
| --- | --- |
| `viewer_check_live_descriptor.json` | Live call result and thinking markers carry no detail content. |
| `viewer_check_rest_denied.json` | Arguments allowed; result and thinking denied on one history page. |
| `viewer_check_failed_check.json` | A raised security check lowers all five parts to none. |
| `viewer_check_audit_record.json` | Exact history-read audit logger, level, message and fields. |
| `viewer_check_settings.json` | Case-sensitive boolean parsing, defaults and one WARN for invalid values. |

`test/details/viewer_check_test.lua` consumes the P3 fixtures registered in
`test/details/_index.yaml`. The suite covers live stripping, checked REST
projection, failed checks, audit records and setting parsing.
