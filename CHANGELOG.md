# Changelog

## [0.9.24](https://github.com/wippyai/session/compare/v0.9.23...v0.9.24) (2026-12-31)


### Bug Fixes

* **session:** show the readme on the registry page ([#207](https://github.com/wippyai/session/issues/207)) ([ff0f1cc](https://github.com/wippyai/session/commit/ff0f1cc896405e77ace69908d29ba38e7ae5a85c))

## [0.9.23](https://github.com/wippyai/session/compare/v0.9.22...v0.9.23) (2026-12-31)


### Bug Fixes

* **session:** live output goes to the connection that sent the message ([#205](https://github.com/wippyai/session/issues/205)) ([ccbfc4e](https://github.com/wippyai/session/commit/ccbfc4ec38f8a66870bb4a101c95f12494f4a4dd))

## [0.9.22](https://github.com/wippyai/session/compare/v0.9.21...v0.9.22) (2026-12-31)


### Bug Fixes

* keep the live output with the sender of a waiting message ([#204](https://github.com/wippyai/session/issues/204)) ([22a3f7f](https://github.com/wippyai/session/commit/22a3f7f437cc65ab31fb2010ba1172ce63e9234f))
* **session:** move the live output with the message that enters the turn ([#202](https://github.com/wippyai/session/issues/202)) ([c03e5b1](https://github.com/wippyai/session/commit/c03e5b1a2d0979078cf1adfee6ea12363b00f7f8))

## [0.9.21](https://github.com/wippyai/session/compare/v0.9.20...v0.9.21) (2026-12-31)


### Bug Fixes

* **session:** keep the live output with the sender when another message is refused ([#200](https://github.com/wippyai/session/issues/200)) ([4a1858e](https://github.com/wippyai/session/commit/4a1858e469f12fb63dfbcbb1afc1810e9ef76e93))

## [0.9.20](https://github.com/wippyai/session/compare/v0.9.19...v0.9.20) (2026-12-31)


### Bug Fixes

* stream thinking and answers to every connection that shows the session ([#197](https://github.com/wippyai/session/issues/197)) ([4ca00a7](https://github.com/wippyai/session/commit/4ca00a7d8a389244d000ab43010fd124d68f2bb8))

## [0.9.19](https://github.com/wippyai/session/compare/v0.9.18...v0.9.19) (2026-12-30)


### Bug Fixes

* **session:** accept messages sent while a turn runs ([#195](https://github.com/wippyai/session/issues/195)) ([d35e943](https://github.com/wippyai/session/commit/d35e943ab8499d9f41844835fe6da384a7b1c6c5))

## [0.9.18](https://github.com/wippyai/session/compare/v0.9.17...v0.9.18) (2026-12-28)


### Bug Fixes

* **details:** only bump details_revision on visibility-affecting config changes ([#194](https://github.com/wippyai/session/issues/194)) ([f2f46bb](https://github.com/wippyai/session/commit/f2f46bbec1e796d9faa256007bfed1412ce6014a))
* **session:** cap repeated identical failed tool calls and enrich invalid_arguments feedback ([#192](https://github.com/wippyai/session/issues/192)) ([013e522](https://github.com/wippyai/session/commit/013e5224c69549b148faa2cee7bd5c200d1b60ff))

## [0.9.17](https://github.com/wippyai/session/compare/v0.9.16...v0.9.17) (2026-12-26)


### Bug Fixes

* **session:** unpack start tokens with dedicated ENCRYPTION_KEY policy ([#190](https://github.com/wippyai/session/issues/190)) ([c8d5a30](https://github.com/wippyai/session/commit/c8d5a30b02825dc0445a5e9a7c07d984dd1bdf1b))

## [0.9.16](https://github.com/wippyai/session/compare/v0.9.15...v0.9.16) (2026-12-24)


### Features

* **approval:** accept component tags in chats with tool approval again ([#186](https://github.com/wippyai/session/issues/186)) ([099e094](https://github.com/wippyai/session/commit/099e09454b38d3bdcc640e29496a5848c0d9c4f2))

## [0.9.15](https://github.com/wippyai/session/compare/v0.9.14...v0.9.15) (2026-12-23)


### Bug Fixes

* **session:** register session and session_plugin hubs in EVENTUAL scope and handle MONITOR_DOWN ([#187](https://github.com/wippyai/session/issues/187)) ([af591a3](https://github.com/wippyai/session/commit/af591a3bb9a2c629e83884cd2b0b34c0400f874f))

## [0.9.14](https://github.com/wippyai/session/compare/v0.9.13...v0.9.14) (2026-12-22)


### Bug Fixes

* **approval:** resolve delegation targets through the app's agent resolver ([#184](https://github.com/wippyai/session/issues/184)) ([72902b7](https://github.com/wippyai/session/commit/72902b79790bf96e820acebcd7932c5db210c4f8))

## [0.9.13](https://github.com/wippyai/session/compare/v0.9.12...v0.9.13) (2026-12-22)


### Features

* **approval:** name the arguments of a delivered request ([#176](https://github.com/wippyai/session/issues/176)) ([945e220](https://github.com/wippyai/session/commit/945e220b8d3d331330547b50609b17b23b8b6500))
* **approval:** tell whether approval requests have a delivery function ([#179](https://github.com/wippyai/session/issues/179)) ([5455e7e](https://github.com/wippyai/session/commit/5455e7e627130557948a9b6ab85b314477e6246e))
* **approval:** the card asks for the action by its title and names its object ([#168](https://github.com/wippyai/session/issues/168)) ([a875f4d](https://github.com/wippyai/session/commit/a875f4d905a67234f3345c90ca1ed9a8cfd52894))
* **approval:** work a released call starts can't run a tool that asks for approval ([#162](https://github.com/wippyai/session/issues/162)) ([3d26418](https://github.com/wippyai/session/commit/3d2641857edda3a980876d545c57b806495608a3))

## [0.9.12](https://github.com/wippyai/session/compare/v0.9.11...v0.9.12) (2026-12-22)


### Features

* **approval:** agents are told when an artifact cannot be shown ([#175](https://github.com/wippyai/session/issues/175)) ([ff9ca26](https://github.com/wippyai/session/commit/ff9ca26605933f1672667ddfcab51b8526652fe1))
* **session:** a failed turn describes the failed provider call ([#177](https://github.com/wippyai/session/issues/177)) ([cdfa805](https://github.com/wippyai/session/commit/cdfa80574250557e4e3566e0b5fcf7c174add06e))


### Bug Fixes

* **approval:** refuse component tags in chats with tool approval until the Web Host can show them ([df4c535](https://github.com/wippyai/session/commit/df4c535fc4cfb9bb62feda8ab1de17d99a454573))
* **approval:** the grace period of a closed chat window lasts its full length ([#180](https://github.com/wippyai/session/issues/180)) ([d365a3c](https://github.com/wippyai/session/commit/d365a3c822d9b198558117afbe7ceba5f0f98718))
* **process:** the private tools scan runs on the process host the app names ([2d847be](https://github.com/wippyai/session/commit/2d847bed6278bc0d52131caf5925bd0e91a6bc66))
* **process:** the private tools scan runs on the process host the app names ([a83c469](https://github.com/wippyai/session/commit/a83c469aba6606e1c6f6e044a0fb1af3ba93605b))


### Updating

* Chats that are open during the update switch to the new version after all your KickSide windows have been closed for half a minute, or after 30 minutes without activity. Reloading the page is not enough

## [0.9.11](https://github.com/wippyai/session/compare/v0.9.10...v0.9.11) (2026-12-21)


### Features

* **approval:** store component-tag packages without on* props in protected sessions ([#171](https://github.com/wippyai/session/issues/171)) ([1232afd](https://github.com/wippyai/session/commit/1232afd954fc394dd276205320ef1eb012384502))

## [0.9.10](https://github.com/wippyai/session/compare/v0.9.9...v0.9.10) (2026-12-21)


### Bug Fixes

* **attention:** answer a connection that cannot be monitored with its own code ([8339172](https://github.com/wippyai/session/commit/8339172433743ba90c3b88dd2da0f26ea66c63b9))

## [0.9.9](https://github.com/wippyai/session/compare/v0.9.8...v0.9.9) (2026-12-21)


### Features

* **approval:** isolate_agent_content setting turns the package refusal off ([#167](https://github.com/wippyai/session/issues/167)) ([cb5f2bb](https://github.com/wippyai/session/commit/cb5f2bb9ed79a7283fc94be8ff5a35b0e2567a3c))

## [0.9.8](https://github.com/wippyai/session/compare/v0.9.7...v0.9.8) (2026-12-21)


### Bug Fixes

* **approval:** a chat window decides and follows a conversation another process runs ([#165](https://github.com/wippyai/session/issues/165)) ([63f3526](https://github.com/wippyai/session/commit/63f35267025754847981750b8c8a43a64fa89947))
* **approval:** an approval names an agent the app supplies by its title, not its id ([#163](https://github.com/wippyai/session/issues/163)) ([511226b](https://github.com/wippyai/session/commit/511226bbd300d33bc7a7626ee96be480c538a48c))

## [0.9.7](https://github.com/wippyai/session/compare/v0.9.6...v0.9.7) (2026-12-20)


### Features

* **approval:** requests no chat window can show go to approval_delivery and are decided through wippy.session.approval:decide ([#158](https://github.com/wippyai/session/issues/158)) ([d34b187](https://github.com/wippyai/session/commit/d34b187b0735daf385c77198004a2034618c5fa1))


### Bug Fixes

* **artifacts:** serve artifact content sandboxed with nosniff ([#155](https://github.com/wippyai/session/issues/155)) ([b58d138](https://github.com/wippyai/session/commit/b58d138274b651017d61c2ab2d2b9bd4714fdbe4))
* **session:** store the artifacts a delegated agent created in the chat that delegated ([#160](https://github.com/wippyai/session/issues/160)) ([d43d06c](https://github.com/wippyai/session/commit/d43d06c25de087f030164ee6d79b03d5f77b2fe5))

## [0.9.6](https://github.com/wippyai/session/compare/v0.9.5...v0.9.6) (2026-12-20)


### Features

* **approval:** the card shows the tool's sentence and note, and action tools ask only for their critical actions ([#156](https://github.com/wippyai/session/issues/156)) ([b0a7e00](https://github.com/wippyai/session/commit/b0a7e00e79cb64a735ef516cb2a63eb9c0eb12da))

## [0.9.5](https://github.com/wippyai/session/compare/v0.9.4...v0.9.5) (2026-12-20)


### Bug Fixes

* **approval:** steering supersedes only the calls that ask ([#154](https://github.com/wippyai/session/issues/154)) ([0adb76b](https://github.com/wippyai/session/commit/0adb76b1952c5d5397ee2a6b3d48e70b8a639e58))

## [0.9.4](https://github.com/wippyai/session/compare/v0.9.3...v0.9.4) (2026-12-19)


### Bug Fixes

* **approval:** read the loaded agent's traits for tool approval activation ([#151](https://github.com/wippyai/session/issues/151)) ([c0035c2](https://github.com/wippyai/session/commit/c0035c2a8933bfa4b019ec5e98aaa2ce8b1b1305))
* **session:** carry the structured agent load error with the turn failure ([#152](https://github.com/wippyai/session/issues/152)) ([747dd9d](https://github.com/wippyai/session/commit/747dd9deb9392528513f7828874385f9d79d5483))

## [0.9.3](https://github.com/wippyai/session/compare/v0.9.2...v0.9.3) (2026-12-11)


### Performance Improvements

* **details:** read thinking limits once per model step ([#146](https://github.com/wippyai/session/issues/146)) ([d7fc5ec](https://github.com/wippyai/session/commit/d7fc5eca3d45736772e5ca1c6d39614af91ad5f5))

## [0.9.2](https://github.com/wippyai/session/compare/v0.9.1...v0.9.2) (2026-12-10)


### Bug Fixes

* **details:** fail closed on registry errors and keep turn failure IDs ([#143](https://github.com/wippyai/session/issues/143)) ([a20c5d3](https://github.com/wippyai/session/commit/a20c5d3d1c6b55b66857e91364237731a971bfcd))

## [0.9.1](https://github.com/wippyai/session/compare/v0.9.0...v0.9.1) (2026-12-10)


### Bug Fixes

* **details:** release-review fixes for Session 0.9.1 ([#141](https://github.com/wippyai/session/issues/141)) ([80b4a8a](https://github.com/wippyai/session/commit/80b4a8a19d318e55887f93ad080ffd5c98f54226))

## [0.9.0](https://github.com/wippyai/session/compare/v0.8.2...v0.9.0) (2026-12-10)


### ⚠ BREAKING CHANGES

* **details:** SESSION_SHOW_TOOL_DETAILS is no longer read. Set the package parameter session_show_tool_details on the Session dependency instead. The four details settings are package parameters only.

### Features

* **details:** show provider thinking and check readers of call details ([#138](https://github.com/wippyai/session/issues/138)) ([05d1b36](https://github.com/wippyai/session/commit/05d1b36933ec35ac543661a580c79765999a41ff))


### Bug Fixes

* **attention:** settle context controls by commit, limit delivery warnings, prune availability ([#135](https://github.com/wippyai/session/issues/135)) ([ca96965](https://github.com/wippyai/session/commit/ca969654aa6a2632983b45014f2d41574e33dcf3))

## [0.8.2](https://github.com/wippyai/session/compare/v0.8.1...v0.8.2) (2026-12-09)


### Features

* **session:** give a capture image to the model after the tool result ([#133](https://github.com/wippyai/session/issues/133)) ([2e9b186](https://github.com/wippyai/session/commit/2e9b18670d1101783dbd7da9ddbde445d861679d))

## [0.8.1](https://github.com/wippyai/session/compare/v0.8.0...v0.8.1) (2026-12-07)


### Bug Fixes

* **traits:** add an icon to the call_details trait ([#136](https://github.com/wippyai/session/issues/136)) ([b496520](https://github.com/wippyai/session/commit/b49652039a31a408ef58f893726b392f75f90251))

## [0.8.0](https://github.com/wippyai/session/compare/v0.7.4...v0.8.0) (2026-12-07)

All changes come from [#130](https://github.com/wippyai/session/issues/130) ([6e29032](https://github.com/wippyai/session/commit/6e29032d7d8e63e0ec64078d9f18118e9f279262)). It needs Web Host 1.0.74 and, with tool approval active, `wippy/agent` 0.5.17.

### ⚠ BREAKING CHANGES

* A tool `_control` trait overlay or an agent switch that removes the approval trait turns native approval off until the trait returns. The stricter stored requirement applies again when the trait returns.
* Raw tool details are hidden from clients by default. Configure `session_show_tool_details` to permit summaries or full details. Agent, tool and session settings can lower that limit.
* Upgrade: The chat UI shows nothing new or less for apps that do not use the new features. An app that displays stored tool values outside the chat, for example an admin message view that prints REST history `data` or `metadata.result`, sets `session_show_tool_details: full` to keep seeing those values. Private tools and fields marked sensitive stay hidden.
* `require: all` permits unmarked private tools to run invisibly. Use `all_strict` to forbid them. Private tools that need native approval are hidden before dispatch. A repeated blocked call ends the turn with a generic message.
* Attention is enabled only when the app sets `attention.enabled: true`. Missing configuration, `{}`, and truthy non-booleans count as off. Actions and capture also require their nested `agentActions.enabled` and `visualCapture.enabled` flags to be strictly true.
* Attention needs the Host availability declaration from Web Host 1.0.74. Hosts 1.0.72 and 1.0.73 lose Attention and do not display the new informational notice. Their child relay cannot enforce the declaration boundary; Host 1.0.74 closes that route. Deploy Host first, Session second, and the agent module with the new marks last.
* The Host keeps a waiting UI action and its deadline while the chat is hidden. It shows the same action when the chat returns. New turns from a hidden chat have no UI actions or capture.

### Features

* Add `approval: tool_asks_user` for tools that ask for consent in their own UI. It works on public and private tools under every requirement mode, with no native card or Approve all grant. Generic tools require a mounted approval surface on the turn's own connection. Attention tools require their declared UI group to be available.
* Add Attention availability declarations and the relay-only `attention_availability` command. Turns filter unavailable tool groups, receive a temporary model note, and store one informational notice per availability change. Configuration losses and disconnects settle affected pending calls as unavailable.
* Add the `call_details: 1` capability. Arguments, results, errors and timing have `none`, `summary` and `full` levels, sensitive-field masks and policy revisions. Stored and current limits both apply.
* Scan private tool approval settings at node start. Configuration diagnostics share a rate limit and report suppressed lines.

### Bug Fixes

* Keep waiting session starts after reconnect or explicit reopen, and forward their queued requests once the old holder exits.
* Send `response_started` before the first public approval card, call failure or delegation output, using the originating response ID. Private-only steps stay silent.
* Preserve validated inline artifact references in REST history and `latest_message`, matching live content.
* Count history with privacy checks and fully project only the latest visible row on session reads.
* Retry live call-event projection reads once and rate-limit delivery failures. Responses without calls skip the call-policy session read.
* Keep tool-result prompt replay identical before and after checkpoints, including Session 0.7.4's scalar and nested null behavior.
* Defer form-answer wakes and scans while a session waits for its old holder. The replacement admits pending answers on startup.
* Filter replayed approval and revocation receipts and refusal replies using current privacy rules and stored approval and grant identities. Receipt read failures expose no stored details.
* Share the history privacy memo across all pages and pending inputs in each HTTP request, including private rows and batch peer names.
* Remove tool names from repeated-round stop errors and stored notices, and redact the equivalent notices from older sessions in history.
* Warn about an incomplete Attention settlement only for the connection that owns the pending binding. Availability losses still settle its pending calls at once.
* Keep committed config writes successful when their notification fails, so runtime and stored agent settings agree. Notification failures use the shared log limiter and exclude raw errors.
* Retry a refused session start when its previous holder has already exited, within the existing handover deadline, and forward queued requests once.
* Retry retained UI action settlements on loss and expiry ticks without changing their original result or correlation IDs.
* An empty model step with only private calls and no visible output or presentation no longer appears in client history or live updates, and does not change the session's last message date (FR-007). Its response start is held until visible output and dropped when there is none. Steps stored before this release keep their empty rows.
* Filter provider reasoning, metadata and tool-argument chunks from client streams. Stream failures use a generic message.
* Close legacy pending private approval cards during recovery. Hidden legacy grants still cover eligible public calls.
* Retry approval card delivery failures. History projection caches tool privacy once per distinct tool in each request.
* Approval command, session-field, finish-fence, activation and grant-restoration logs use fixed reasons and safe error classes. Repeated diagnostics use the shared limiter and exclude raw error text.
* Recheck tool UI availability at executor launch. A generic `tool_asks_user` call whose originating surface was withdrawn settles as unavailable, while unrelated calls continue.
* Keep queued authenticated Attention intents across the quick-reopen wait. Bind them to the confirmed replacement process and use the originating connection's latest declaration and disconnect state at activation.
* Keep the Session's instruction to the model out of client errors and results for a call that did not run for an approval reason (`not_approved`, or Stop while its card waited), in live events and history. Clients word the note from the approval state.
* A Host answer to a UI action that has already ended (a repeat, or an answer after the action expired) is now logged as `UI action result ignored: the action already ended`. Before, it was logged as `UI action result accepted` with the Host's status, although the waiting tool kept the earlier result.
* Opening a session right after the relay replaced the user hub (for example a new sign-in within 10 seconds of closing the session's last tab) no longer fails the first message with "Failed to create session: name already registered". The start waits until the old hub's plugin releases the session, at most 20 seconds, and then starts it.

### Rollback

* Lock `wippy/agent` to 0.5.16 first, then `wippy/session` to 0.7.4. The stored call-detail stamps are extra metadata that 0.7.4 ignores. The rollback also removes the leak fixes, the private tool rules and the `all_strict` refusal.

## [0.7.4](https://github.com/wippyai/session/compare/v0.7.3...v0.7.4) (2026-11-30)


### Bug Fixes

* **forms:** in the read-only view of a form, "Skipped" lines up with the other answers (it had a leading space), and a choice question has the same space under its label as the other fields. The answered time is written like the chat's message times (`Answered Nov 25, 2026 12:47`) instead of in the browser's locale format with seconds. Like the Web Host chat (1.0.65 and later), it shows the stored time in the browser's time zone, so it matches the answer message beside it; a stored value the chat would not show the same way, or one written before the year 2000, gets no answered time. ([#129](https://github.com/wippyai/session/issues/129)) ([5c4006a](https://github.com/wippyai/session/commit/5c4006a93c05c3dfc5c8ca0e66e6e36b98d6d448))
* **forms:** the long text box of a fields form carries the `textarea` state of its input part (`part="field-input field-input-textarea"`, class `w-form__field-input--textarea`), like the date picker's `date` state, so a theme can style it apart from the other inputs. ([#129](https://github.com/wippyai/session/issues/129)) ([5c4006a](https://github.com/wippyai/session/commit/5c4006a93c05c3dfc5c8ca0e66e6e36b98d6d448))

## [0.7.3](https://github.com/wippyai/session/compare/v0.7.2...v0.7.3) (2026-11-25)


### Features

* **approval:** add native tool-call approval ([#127](https://github.com/wippyai/session/issues/127)) ([75077ba](https://github.com/wippyai/session/commit/75077bab1fc0fb2e65eb22657cbdaa7c9df80dfe)). When an agent lists the trait `wippy.session.traits:tool_approval`, the Session asks the user before a call runs. By default (`require: marked`) this covers calls to tools that set `approval` in their registry meta; `require: all` covers every call. The user approves, approves all, or denies each call. The setting is sticky for the session. The capability `tool_approval: 1` tells clients that the Session supports it. Approval cards need Web Host 1.0.72 or newer. See the "Tool approval" section of the README for the options and [docs/tool-approval-protocol.md](https://github.com/wippyai/session/blob/v0.7.3/docs/tool-approval-protocol.md) for the messages.
* **approval:** in a protected session, refuse `_control.artifacts` items that hold JSON or packaged web content, which the Web Host cannot isolate. The call fails with an error that starts with `isolation_required:`.
* **forms:** add standard input fields ([#127](https://github.com/wippyai/session/issues/127)) ([75077ba](https://github.com/wippyai/session/commit/75077bab1fc0fb2e65eb22657cbdaa7c9df80dfe)). The new trait `wippy.session.forms:ask_user_fields` lets an agent ask for text, long text, number, email, date and checkbox fields next to choice questions. The server validates every answer. `ask_user` stays choice-only, and a choice-only form is stored as before.


### Bug Fixes

* **test:** pass test filters the way runtime 0.3.63a reads them ([#127](https://github.com/wippyai/session/issues/127)) ([75077ba](https://github.com/wippyai/session/commit/75077bab1fc0fb2e65eb22657cbdaa7c9df80dfe)). The `make` and `make.ps1` test targets run only the suites they name.


### Rollback

* Downgrading the Session drops enforcement and content isolation. The old Session ignores the trait and the approval tables, and it sends no `tool_approval` in artifact reads, so the Web Host reads the session as not protected. The migrations only add tables and columns, so a downgrade needs no schema change. An old Session leaves approval rows behind when it deletes a session. These rows are harmless.
* The operator switch `tool_approval_enforcement: off` is the safer rollback. It keeps the new Session and logs every skipped check. It skips only the gate: the trait is still validated, so an invalid context still fails the turn, and the activation is still stored, so the Web Host still isolates content and the `isolation_required` refusal still applies.
* Grants stay with their session. A rollback (`off` or a downgrade) does not remove them, and they apply again when enforcement returns.

## [0.7.2](https://github.com/wippyai/session/compare/v0.7.1...v0.7.2) (2026-11-20)


### Features

* record traits loaded by a tool call ([#123](https://github.com/wippyai/session/issues/123)) ([0e8e075](https://github.com/wippyai/session/commit/0e8e07562ab8e6ec9f2ed0fe21ff19deba55fef7))

## [0.7.1](https://github.com/wippyai/session/compare/v0.7.0...v0.7.1) (2026-11-19)


### Bug Fixes

* **session:** publish committed inventory changes in real time (EE2-2887) ([#122](https://github.com/wippyai/session/issues/122)) ([a8c1d94](https://github.com/wippyai/session/commit/a8c1d94c681150db4f23c6e796e1e9b776d2629a))

## [0.7.0](https://github.com/wippyai/session/compare/v0.6.21...v0.7.0) (2026-11-17)


### ⚠ BREAKING CHANGES

* **forms:** reading another user's artifact returns 404 instead of 403. An enforced Stop stores the session as idle instead of failed, and a session stored as running with no live process reads as idle. Sessions finish 10 seconds after the last client leaves. The forms UI needs the ui_server requirement (default app:gateway).

### Features

* **forms:** Session Forms V1 (ask_user trait and form state API) ([fc2cf42](https://github.com/wippyai/session/commit/fc2cf425c7db12d3887f0600c247ae761efd4695))

## [0.6.21](https://github.com/wippyai/session/compare/v0.6.20...v0.6.21) (2026-11-10)


### Bug Fixes

* preserve cache lifetimes and require agent opt-in for thinking expiry ([#117](https://github.com/wippyai/session/issues/117)) ([ddf73cd](https://github.com/wippyai/session/commit/ddf73cd29591c6bc146179c693391462094ec5cc))

## [0.6.20](https://github.com/wippyai/session/compare/v0.6.19...v0.6.20) (2026-11-09)


### Bug Fixes

* **run_context:** retain tool identity in checkpoint text ([#114](https://github.com/wippyai/session/issues/114)) ([a02fc2e](https://github.com/wippyai/session/commit/a02fc2e7bb604793ce689c7cef69673393e28766))

## [0.6.19](https://github.com/wippyai/session/compare/v0.6.18...v0.6.19) (2026-11-04)


### Bug Fixes

* let an agent's checkpoint options beat the session default ([#111](https://github.com/wippyai/session/issues/111)) ([ee30d96](https://github.com/wippyai/session/commit/ee30d96789c3478b91f061cec4fcd7386235406d))

## [0.6.18](https://github.com/wippyai/session/compare/v0.6.17...v0.6.18) (2026-11-04)


### Features

* adopt the stable request prefix ([#107](https://github.com/wippyai/session/issues/107)) ([a35f07f](https://github.com/wippyai/session/commit/a35f07f381a7f10c3446c44eaa5da12036c8b39e))


### Bug Fixes

* keep compaction safe and prompt reads bounded ([#108](https://github.com/wippyai/session/issues/108)) ([09e5498](https://github.com/wippyai/session/commit/09e5498957077e2d577d9d9f9111fc1766816503))

## [0.6.17](https://github.com/wippyai/session/compare/v0.6.16...v0.6.17) (2026-10-30)


### Bug Fixes

* persist session timestamps in UTC ([#105](https://github.com/wippyai/session/issues/105)) ([a1c7cb0](https://github.com/wippyai/session/commit/a1c7cb0a0bf8427091ce559e00306be577bb9218))

## [0.6.16](https://github.com/wippyai/session/compare/v0.6.15...v0.6.16) (2026-10-28)

### Bug Fixes

* Persist and publish standalone artifact references immediately while a tool call is running, preserving their place in conversation history ([#103](https://github.com/wippyai/session/pull/103)).
* Carry inline artifact references as server-owned `presentation.artifact_refs` metadata on the next terminal assistant record and live CONTENT update. Preserve references across tool rounds and truncated responses, clear them for a new turn, and reject model-supplied presentation references ([#97](https://github.com/wippyai/session/pull/97)).

### Client compatibility

* Inline fallback display requires a renderer that consumes `presentation.artifact_refs` and deduplicates references against successfully rendered authored artifact tags. This backend release does not add that renderer; existing clients continue using authored tags and standalone artifact messages.

## [0.6.15](https://github.com/wippyai/session/compare/v0.6.14...v0.6.15) (2026-10-27)


### Bug Fixes

* **session:** preserve outgoing history across agent handoffs ([6d17020](https://github.com/wippyai/session/commit/6d17020cce699b3a4460a38a6efbf976d8a0af7e))

## [0.6.14](https://github.com/wippyai/session/compare/v0.6.13...v0.6.14) (2026-10-26)


### Bug Fixes

* **session:** report non-strict lifecycle failures without blocking the host ([#98](https://github.com/wippyai/session/issues/98)) ([312e8cc](https://github.com/wippyai/session/commit/312e8ccea744e959a22582f928de76e8bf080de6))

## [0.6.13](https://github.com/wippyai/session/compare/v0.6.12...v0.6.13) (2026-10-22)


### Bug Fixes

* **session:** preserve the task across outgoing checkpoints ([#88](https://github.com/wippyai/session/issues/88)) ([5f970bd](https://github.com/wippyai/session/commit/5f970bd5eb3a4e48aeb74a2937d96838eb9ba096))

## [0.6.12](https://github.com/wippyai/session/compare/v0.6.11...v0.6.12) (2026-10-22)


### Bug Fixes

* **session:** preserve message recency on metadata edits ([#92](https://github.com/wippyai/session/issues/92)) ([c4a168b](https://github.com/wippyai/session/commit/c4a168b1724b7d4c019ded9f45a7199a0a498635))
* **session:** retain checkpoint binding diagnostics ([#93](https://github.com/wippyai/session/issues/93)) ([2e1480b](https://github.com/wippyai/session/commit/2e1480ba3151815020cd192fc38eb468f2b0791f))

## [0.6.11](https://github.com/wippyai/session/compare/v0.6.10...v0.6.11) (2026-10-22)


### Bug Fixes

* **session:** report pre-start session exits as start failures ([#90](https://github.com/wippyai/session/issues/90)) ([17fec9d](https://github.com/wippyai/session/commit/17fec9d5610cd00e35f432d5d5dbc9fc994847ea))

## [0.6.10](https://github.com/wippyai/session/compare/v0.6.9...v0.6.10) (2026-10-22)


### Features

* **process:** dispatch after_persist and report recall failures ([#89](https://github.com/wippyai/session/issues/89)) ([1a30458](https://github.com/wippyai/session/commit/1a30458d7ea79805ebb1833ed0282c8fa99a6ea2))


### Bug Fixes

* pass session context to agent usage tracking ([#83](https://github.com/wippyai/session/issues/83)) ([2a9521c](https://github.com/wippyai/session/commit/2a9521c6fbbd9ffea488b10db19edbc13c219a99))
* **session:** return committed Attention state and validate full PostgreSQL suite ([#86](https://github.com/wippyai/session/issues/86)) ([409b631](https://github.com/wippyai/session/commit/409b63105641acd6fcef53bfef5bf223e4802517))

## [0.6.9](https://github.com/wippyai/session/compare/v0.6.8...v0.6.9) (2026-10-20)


### Features

* keep the route pinned by an llm fallback for the rest of the turn ([fbe2e84](https://github.com/wippyai/session/commit/fbe2e845d9896101f32356532a7910b9a2e8c8cc))
* **session:** apply agent behavior controls after tool settlement ([#40](https://github.com/wippyai/session/issues/40)) ([e9d3dd2](https://github.com/wippyai/session/commit/e9d3dd29846c064cdb5de7424a676e5fb32e6e37))
* **session:** send outcome cancelled on cancelled function_error events ([555d61b](https://github.com/wippyai/session/commit/555d61b1f5929342f57df9e2e12bde5d5a79b893))


### Bug Fixes

* clear pinned routes after committed model switches ([def8fbb](https://github.com/wippyai/session/commit/def8fbbb0263f2107388df42924759806fbc627b))
* close stopped steps through the lifecycle hooks ([5182fbb](https://github.com/wippyai/session/commit/5182fbbd10f7d9fe301d9af153a6fa9cf890c760))
* persist checkpoint state atomically ([4280dad](https://github.com/wippyai/session/commit/4280dadb05b09348a449d81d47b19bf47450c38c))
* persist checkpoint state atomically ([c1182af](https://github.com/wippyai/session/commit/c1182afe82562c3af8e1b337bf6f70fa7fe47ed5))
* preserve end-hook status for deleted sessions ([f24631c](https://github.com/wippyai/session/commit/f24631ccd1cffa50e3ffcce4da873ac972cf0185))
* preserve explicitly named session titles ([42ac5fb](https://github.com/wippyai/session/commit/42ac5fbaa0539d0b9a6e4a6c11b631ff1870080f))
* publish all titles through the owner and allow offline renames ([b04304d](https://github.com/wippyai/session/commit/b04304dfba29d69151dbec7e0aa2c505cc1c3c41))
* publish authoritative session state for delayed external events ([2b02223](https://github.com/wippyai/session/commit/2b02223a99403fc178de1e62c0d9683dc572e987))
* require Agent 0.5.5 for complete checkpoint continuation ([b06a379](https://github.com/wippyai/session/commit/b06a37905f269343ad29d77fd73ee1d20c810652))
* require Agent memory labeling for checkpoint continuation ([30fbe96](https://github.com/wippyai/session/commit/30fbe96a45b0de88c27bcb8be6bcb5d64bf045ba))
* retain canonical lifecycle finish and clarify explicit continuation ([d52c9c1](https://github.com/wippyai/session/commit/d52c9c159480010e2498534e3b515b844b2fb104))
* retire deleted session owners without recovery notices ([1c8fb10](https://github.com/wippyai/session/commit/1c8fb10225d54a74762f1d7de37479860d765304))
* retire deleted session owners without recovery notices ([52a4a9a](https://github.com/wippyai/session/commit/52a4a9a83866d7335fac7f29208155e2a364333f))
* **session:** cancel in-flight model and tool calls on Stop ([0798126](https://github.com/wippyai/session/commit/079812607eac76a0ce0161bc72474ef18425c3ec))
* **session:** cancel in-flight model and tool calls on Stop ([714d733](https://github.com/wippyai/session/commit/714d733d4da120eaed211f5d987c473773f20774))
* **session:** preserve Stop and recovery intent in subsequent prompts ([321cf12](https://github.com/wippyai/session/commit/321cf1288dddd90837de2b14071748f8df3178da))
* **session:** preserve task ordering and bound checkpoint excerpts ([599b1b4](https://github.com/wippyai/session/commit/599b1b42629834c26cdb25286874098a93397a0f))
* **session:** retain the active user request across checkpoints ([a0c322a](https://github.com/wippyai/session/commit/a0c322a40a00baed48b5cbd1157c88fde4aeecf6))
* **session:** retain the user task across mid-turn checkpoints ([485bc9f](https://github.com/wippyai/session/commit/485bc9f551838d37c854a1a6e6b014c1d0f8093e))
* **session:** send only outcome on cancelled function_error events ([#82](https://github.com/wippyai/session/issues/82)) ([9a579cf](https://github.com/wippyai/session/commit/9a579cf343df3b2fe7641129aa5c27f4864effff))
* **session:** unify title updates and preserve offline renames ([807f73c](https://github.com/wippyai/session/commit/807f73cfef343956ff9741e0ca9d40c9c9458eda))

## [0.6.8](https://github.com/wippyai/session/compare/v0.6.7...v0.6.8) (2026-10-14)


### Bug Fixes

* Disconnect, chat close, inactivity, and session-capacity retirement let accepted turns finish and persist their model, tool, and handoff results before exit. Reconnecting cancels pending retirement; explicit Stop remains effective. Cancelled public calls settle through a terminal error event and through the history API.
* With Relay 0.3.17 and Session 0.6.8 installed, affected users can remove the local backend wind-down and cancellation-settlement patches after checking the published versions in their environment.

* harden tool controls and persisted handoffs ([#61](https://github.com/wippyai/session/issues/61)) ([e8cce7c](https://github.com/wippyai/session/commit/e8cce7c0d2507bf897724f955f991b1dbf5caf92))
* **session:** drain accepted work before lifecycle retirement ([#65](https://github.com/wippyai/session/issues/65)) ([7b7e2b4](https://github.com/wippyai/session/commit/7b7e2b413b0ccf34f1d5e2cd9113d57794b6d0d3))

### Dependencies

* Require Agent 0.5.4 and LLM 0.5.7 so Stop during prompt construction prevents another provider call and positional conversation messages retain their order.

## [0.6.7](https://github.com/wippyai/session/compare/v0.6.6...v0.6.7) (2026-10-09)


### Features

* add Attention context and compatible optimistic delivery ([#60](https://github.com/wippyai/session/issues/60)) ([1eb65e7](https://github.com/wippyai/session/commit/1eb65e7e02859e0b042509832e46bddd434dba6f))

## [0.6.7] (2026-10-07)

Attention features require Web Host 1.0.61, Agent 0.5.3 and LLM 0.5.5. Use Relay 0.3.16 to forward the initial Attention setting through WebSocket session opening.

### Features

* Sessions support per-session Attention settings and authorized browser reads and actions. Fresh explicit reads remain available when automatic context attachment is off.
* Context attachments use a kind/version envelope with strict payload validation. The receiver supports inline delivery and authenticated HTTP staging.
* Approved PNG and WebP captures can supply image content through `wippy.attention.visual` attachments. Capture approval creates a removable Host draft, and the image is submitted only on a later explicit Send.

### Bug fixes

* Message admission validates and persists user text, file references and required context atomically. Committed permission and status are announced before the one existing correlated `received` response.
* Attention inspection keeps its existing time limit and now uses fractional server receive times, avoiding deadline loss from whole-second rounding.
* Prompt construction lists ordinary files instead of automatically inlining every image. Image content is included only through authorized visual context attachments.

### Changed

* Attention traits withdraw expired or superseded observations through existing message-ID metadata updates and `metadata.stale`. Prompt construction preserves matching tool calls and results while replacing stale observations with a bounded notice.
* Authenticated capability discovery lets the Host select supported Attention features. Ordinary chat keeps its existing commands and receipts, and browser-operation terminal results remain separate from message acceptance.
* V1 does not collect page URLs, route owners or Vue renderer details. Context kind/version handling preserves extension without adding those fields to V1.
## [0.6.6](https://github.com/wippyai/session/compare/v0.6.5...v0.6.6) (2026-10-06)


### Bug Fixes

* continue the turn with the new agent after a tool-driven handoff ([#59](https://github.com/wippyai/session/issues/59)) ([f0219a6](https://github.com/wippyai/session/commit/f0219a628b148306a9a06f3926fef006d69c76cd))
* preserve tool feedback chronology and failed-action loop accounting ([#55](https://github.com/wippyai/session/issues/55)) ([06464d1](https://github.com/wippyai/session/commit/06464d1c7a8b807068a10c4b1a36662ba5c4b966))


### Performance Improvements

* **process:** reuse session receive cases ([#56](https://github.com/wippyai/session/issues/56)) ([4393c3a](https://github.com/wippyai/session/commit/4393c3a04c40bd83342ad0b5935baff8849684c5))

## [0.6.5](https://github.com/wippyai/session/compare/v0.6.4...v0.6.5) (2026-10-01)


### Bug Fixes

* **process:** correlate tool events with persisted message IDs ([#52](https://github.com/wippyai/session/issues/52)) ([34652b8](https://github.com/wippyai/session/commit/34652b814e4566d987cfbb6685e4bf0462350518))
* **process:** trigger checkpoints on the full context size ([#47](https://github.com/wippyai/session/issues/47)) ([83566b5](https://github.com/wippyai/session/commit/83566b55d66b71dc7be312d67fabccb8abb79367))

## [0.6.4](https://github.com/wippyai/session/compare/v0.6.3...v0.6.4) (2026-10-01)


### Bug Fixes

* apply the initial agent and model before the first turn ([#50](https://github.com/wippyai/session/issues/50)) ([da1eaca](https://github.com/wippyai/session/commit/da1eacad68c22f3c43978df616c1a4aecc45f347))

## [0.6.3](https://github.com/wippyai/session/compare/v0.6.2...v0.6.3) (2026-09-29)


### Features

* **EE2-2448:** add session-owned steering policy ([#48](https://github.com/wippyai/session/issues/48)) ([bd7fffd](https://github.com/wippyai/session/commit/bd7fffd45705f1184a2434fa863e89f408b055b7))

## [0.6.2](https://github.com/wippyai/session/compare/v0.6.1...v0.6.2) (2026-09-28)


### Bug Fixes

* announce SESSION_OPENED before the first upstream event ([#44](https://github.com/wippyai/session/issues/44)) ([15e9da3](https://github.com/wippyai/session/commit/15e9da3264e7ebe15c1fe4ae00e2367bdc33f403))
* **process:** send message_received after the message is persisted ([#45](https://github.com/wippyai/session/issues/45)) ([4fded17](https://github.com/wippyai/session/commit/4fded17e60373a13a5d9fefc6f05cca7133f4f9c))

## [0.6.1](https://github.com/wippyai/session/compare/v0.6.0...v0.6.1) (2026-09-28)


### Bug Fixes

* **process:** keep user input out of an in-flight agent turn and make stop escalate ([#38](https://github.com/wippyai/session/issues/38)) ([e45d2cd](https://github.com/wippyai/session/commit/e45d2cd67cce1fba9fb7f8cd845cd386e6891e35))

## [0.6.0](https://github.com/wippyai/session/compare/v0.5.0...v0.6.0) (2026-09-26)


### Features

* **prompt:** cache the conversation history with a rolling history_tail marker ([#39](https://github.com/wippyai/session/issues/39)) ([7ef1613](https://github.com/wippyai/session/commit/7ef1613b4bb60f362daa61cc11d23ce7a6b9a568))

## [0.5.0](https://github.com/wippyai/session/compare/v0.4.1...v0.5.0) (2026-09-23)


### Features

* **api:** actor-scoped artifact catalog, plus artifact creation and metadata fixes ([#30](https://github.com/wippyai/session/issues/30)) ([ce4a496](https://github.com/wippyai/session/commit/ce4a496b7439a7bad015becdd39481bb11dd9716))
* **artifacts:** store content_version instead of returning a literal ([#34](https://github.com/wippyai/session/issues/34)) ([fe8847c](https://github.com/wippyai/session/commit/fe8847c68eec05fefe376d3aef3677ec733a0f13))
* **prompt:** let a tool withdraw its own result with metadata.stale ([#35](https://github.com/wippyai/session/issues/35)) ([e91ff31](https://github.com/wippyai/session/commit/e91ff31e33e0f310fb5f2fa0b9b17fed5f6675c8))


### Bug Fixes

* checkpoint on every agent step and drop the 250-message limit ([#37](https://github.com/wippyai/session/issues/37)) ([28f7c6a](https://github.com/wippyai/session/commit/28f7c6a9b540c01269e4ecfea966d18391db3be4))

## [0.4.1](https://github.com/wippyai/session/compare/v0.4.0...v0.4.1) (2026-08-17)


### Bug Fixes

* **artifacts:** render standalone artifacts (emit type=artifact message) ([5cd464b](https://github.com/wippyai/session/commit/5cd464bdbffb4f0c8f0e90e687641ad085cb1083))

## [0.4.0](https://github.com/wippyai/session/compare/v0.3.8...v0.4.0) (2026-07-09)


### Features

* add basic implementation ([e3bc3d7](https://github.com/wippyai/session/commit/e3bc3d7a0c3fb73823b9648cc8a961c0e4a3b041))
* add dependencies for LLM, migration, actor, agent, and testing components ([800e9d3](https://github.com/wippyai/session/commit/800e9d3dc3a8caec11e8fc09cf508de8e6ec67fb))
* add user_id to artifacts and make session_id optional ([#1](https://github.com/wippyai/session/issues/1)) ([0c4d40b](https://github.com/wippyai/session/commit/0c4d40bb19640c43d873361eecde6c1030a262f4))
* Add user_id to artifacts and make session_id optional ([#10](https://github.com/wippyai/session/issues/10)) ([cfd82e4](https://github.com/wippyai/session/commit/cfd82e403690ee0e397a0592b97186ce52e7daea))
* **ci:** adopt release-please for automated releases ([#27](https://github.com/wippyai/session/issues/27)) ([3cb35d9](https://github.com/wippyai/session/commit/3cb35d9b97a9ee82884a07d807b6318c18153441))
* implement artifact handling and metadata updates ([5636912](https://github.com/wippyai/session/commit/56369125da94305b5ff280ad1b1e3a04e18a0860))
* migrate hardcoded `app:*` values to environment variables ([db4d320](https://github.com/wippyai/session/commit/db4d3201522c31ff85cf8c370633903289214591))
* polishing ([61f1fa7](https://github.com/wippyai/session/commit/61f1fa7d5ee75b94ed6d441da48c8087674447f7))
* **session:** route checkpoints through agent contract bindings ([1154f48](https://github.com/wippyai/session/commit/1154f48c97ba366082f24bb0cea047e1c605e2bd))
* update module ([#7](https://github.com/wippyai/session/issues/7)) ([7d6d6cd](https://github.com/wippyai/session/commit/7d6d6cdb815caf1e1214f721ea462c54a0bac9da))


### Bug Fixes

* artifacts automatically stick to user session ([#11](https://github.com/wippyai/session/issues/11)) ([260db86](https://github.com/wippyai/session/commit/260db8627de613dfc18c9ac1a5af22ad8e8625b9))
* Fix the initialization function execution ([#12](https://github.com/wippyai/session/issues/12)) ([7a3d8f5](https://github.com/wippyai/session/commit/7a3d8f5e7c9bf4e7d8ee1da732e797345ffc7de0))
* Fix users table name in migrations ([#13](https://github.com/wippyai/session/issues/13)) ([790175e](https://github.com/wippyai/session/commit/790175eaa4992085e6d7d64b67c4c014531ffb08))
* Improve order of operations with the session context ([1d538d5](https://github.com/wippyai/session/commit/1d538d56b3f27273faa5101a5b61937c9a810fb4))
* make on_session_end_func_id optional with an empty default ([128f1c6](https://github.com/wippyai/session/commit/128f1c62302cf202af133818f239944c61e30541))
* **session:** remove duplicate file provider contract ([77274b1](https://github.com/wippyai/session/commit/77274b12e2a37ffebde8a75ff4315b4c81aec35e))
* stability and simplification ([#9](https://github.com/wippyai/session/issues/9)) ([18b63ec](https://github.com/wippyai/session/commit/18b63ec5b5404b847e1e0136b70c20df6111639f))
* Stabilizes session statuses ([#8](https://github.com/wippyai/session/issues/8)) ([c7ef819](https://github.com/wippyai/session/commit/c7ef8196d62d83dabdc051798bbec9a13501995b))
