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
- **Live output**: text and thinking are streamed to the connection that sent the message. The complete answer is stored in the history.
- **Messages during a turn**: a message sent while the agent answers is accepted and answered next.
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
| `max_repeated_failed_tool_calls` | `5` | Identical failed tool calls in a row before the turn stops |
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
| `GET`, `POST`, `DELETE` | `/sessions/context` | Read and change the session context |
| `GET` | `/artifacts` | List artifacts |
| `GET` | `/artifact/{id}` | Read an artifact |
| `GET` | `/artifact/{id}/content` | Read the content of an artifact |
| `GET`, `POST` | `/artifact/{id}/state` | Read and store the state of an artifact |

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

With `require: marked`, only tools with `approval: required` in their registry meta ask.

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
