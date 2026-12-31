# Session

Chat sessions for Wippy applications: conversations between a user and an agent, with stored history, live answers, tool calls, artifacts and forms.

## Installation

```yaml
entries:
  - name: session
    kind: ns.dependency
    component: wippy/session
    version: "*"
    parameters:
      - name: api_router
        value: app:api
      - name: env_storage
        value: app.env:store
      - name: database_resource
        value: app:db
      - name: default_host
        value: app:processes
```

`api_router` and `env_storage` have no default. Session stores its data in SQLite or PostgreSQL and brings its own migrations.

## How it works

- **Session process**: one process per open session runs its turns.
- **Live output**: the answer is streamed to one connection, the one that sent the latest message. The complete answer is stored in the history. Thinking is hidden unless `session_show_thinking` allows it.
- **Messages during a turn**: a message sent while the agent answers is accepted. By default it is answered next; with `while_running: steer` it joins the running turn.
- **Stop**: ends the running turn. Closing the chat does not; the accepted turn finishes first.
- **Checkpoints**: long conversations are summarized once they pass a token threshold.

## Configuration

| Parameter | Default | Description |
| --- | --- | --- |
| `database_resource` | `app:db` | Database for sessions, messages and artifacts |
| `default_host` | `app:processes` | Process host of the sessions |
| `token_checkpoint_threshold` | `50000` | Tokens after which a checkpoint is created |
| `checkpoint_function_id` | `wippy.session.funcs:checkpoint` | Function that writes checkpoint summaries |
| `title_function_id` | `wippy.session.funcs:title` | Function that writes session titles |
| `max_turn_iterations` | `1000` | Agent steps one message may trigger; `0` disables the limit |
| `max_repeated_tool_calls` | `50` | Identical tool rounds in a row before the turn stops |
| `max_repeated_failed_tool_calls` | `5` | Rounds in which the same tool call may fail before the turn stops; a success of that call resets the count |
| `session_show_tool_details` | `none` | Tool details in the chat: `none`, `summary` or `full` |
| `session_show_thinking` | `none` | Thinking in the chat: `none`, `summary` or `full` |
| `session_thinking_stream` | `live` | Thinking delivery: `live` or `after_step` |
| `tool_approval_enforcement` | `enforce` | Operator switch for tool approval: `enforce` or `off` |
| `delegation_func_id` | empty | Function that handles delegation calls |
| `on_session_end_func_id` | empty | Function called when a session ends |

## HTTP API

The endpoints are registered on `api_router`.

| Method | Path | Purpose |
| --- | --- | --- |
| `GET` | `/sessions` | List sessions |
| `GET` | `/sessions/get` | Read a session |
| `GET` | `/sessions/messages` | Read the message history |
| `GET` | `/sessions/capabilities` | Read what the session supports |
| `POST` | `/sessions/rename` | Rename a session |
| `DELETE` | `/sessions/delete` | Delete a session |
| `GET` | `/sessions/context` | Read what context attachments are supported |
| `POST` | `/sessions/context` | Stage a context attachment for a message |
| `DELETE` | `/sessions/context` | Cancel a staged attachment |
| `GET` | `/artifacts` | List artifacts |
| `GET` | `/artifact/{id}` | Read an artifact |
| `GET` | `/artifact/{id}/content` | Read the content of an artifact |
| `GET` | `/artifact/{id}/state` | Read the state of a form |
| `POST` | `/artifact/{id}/state` | Submit the answers of a form |

## Agent traits

### Tool approval

Asks the user before a tool call runs.

```yaml
traits:
  - id: wippy.session.traits:tool_approval
    context:
      require: marked
      timeout_seconds: 900
```

With `require: marked`, a tool asks when its registry meta sets `approval: required` or `approval: { required: true }`. The second form can limit approval to certain actions of the tool. `require: all` asks for every public tool call.

### Forms

Lets an agent ask structured questions in the chat. The answer comes back as a user message.

```yaml
traits:
  - id: wippy.session.forms:ask_user
```

`wippy.session.forms:ask_user` offers choice questions. `wippy.session.forms:ask_user_fields` adds text, number, email, date and checkbox fields.

## Sessions from other modules

Modules that run their own conversations use the contract `wippy.session:session_service` instead of the session tables.

## More

- [Full documentation](https://github.com/wippyai/session/blob/master/README.md)
- [Call details protocol](https://github.com/wippyai/session/blob/master/docs/call-details-protocol.md)
- [Tool approval protocol](https://github.com/wippyai/session/blob/master/docs/tool-approval-protocol.md)
- [Changelog](https://github.com/wippyai/session/blob/master/CHANGELOG.md)
