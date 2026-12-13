<a href="https://agentclientprotocol.com/" >
  <img alt="Agent Client Protocol" src="https://zed.dev/img/acp/banner-dark.webp">
</a>

# ACP Go SDK

Go library for the Agent Client Protocol (ACP) - a standardized communication protocol
between code editors and AI‑powered coding agents.

Learn more about the protocol itself at <https://agentclientprotocol.com>.

## Installation

<!-- `$ printf 'go get github.com/coder/acp-go-sdk@v%s\n' "$(cat version)"` as bash -->

```bash
go get github.com/coder/acp-go-sdk@v0.20.0
```

The SDK has its own semver, separate from the ACP schema version.
`acp.SchemaVersion` names the ACP schema release that an SDK version targets.

Upgrading from v0.19.x? v0.20.0 makes every planned API break at once:
follow [MIGRATION_v0.20.md](MIGRATION_v0.20.md).

## Get Started

### Understand the Protocol

Start by reading the [official ACP documentation](https://agentclientprotocol.com)
to understand the core concepts and protocol specification.

### Try the Examples

The [examples directory](https://github.com/coder/acp-go-sdk/tree/main/example)
contains simple implementations of both Agents and Clients in Go.
You can run them from your terminal or connect to external ACP agents.

- `go run ./example/agent` starts a minimal ACP agent over stdio.
- `go run ./example/claude-code` demonstrates bridging to Claude Code.
- `go run ./example/client` connects to a running agent and streams a sample turn.
- `go run ./example/gemini` bridges to the Gemini CLI in ACP mode (flags: -model, -sandbox, -yolo, -debug, -gemini /path/to/gemini).
- `go run ./example/proxy` is a proxy for a conductor to run between a client and an agent (see [Proxy role (unstable)](#proxy-role-unstable)).

You can watch the interaction by running `go run ./example/client` locally.

### Explore the API

Browse the Go package docs on pkg.go.dev for detailed API documentation:

- <https://pkg.go.dev/github.com/coder/acp-go-sdk>

If you're building an [Agent](https://agentclientprotocol.com/protocol/overview#agent):

- Implement the `acp.Agent` interface. Every other agent method has its own
  optional interface, such as `acp.AgentLoader` for `session/load` and
  `acp.AgentUnstableForkSession` for the unstable `session/fork`. Implement the
  ones you support: the connection answers the others with `-32601` (method not
  found), and ignores their notifications with a Debug log record. Assert each one you implement, for example
  `var _ acp.AgentLoader = (*myAgent)(nil)`: when a schema release changes
  the method, your build fails, instead of the method turning into `-32601`.
- Create a connection with `acp.NewAgentSideConnection(agent, os.Stdout, os.Stdin)`.
  Until your `Initialize` returns without an error, the connection answers
  every other request with `-32600` (invalid request) and drops every
  notification, so your agent sees nothing before `initialize`.
- Send updates and make client requests using the returned connection.

If you're building a [Client](https://agentclientprotocol.com/protocol/overview#client):

- Implement the `acp.Client` interface. It includes the terminal methods
  (`CreateTerminal`, `TerminalOutput`, `ReleaseTerminal`, `WaitForTerminalExit`,
  `KillTerminal`) and the elicitation methods (`CreateElicitation`,
  `CompleteElicitation`). A client that does not offer a capability returns
  `acp.NewMethodNotFound` from its methods and leaves the capability out of
  `ClientCapabilities`. Every other client method, such as the unstable
  `mcp/message`, has its own optional interface (`acp.ClientUnstableMessageMcp`).
- Launch or connect to your Agent process (stdio), then create a connection with
  `acp.NewClientSideConnection(client, stdin, stdout)`.
- Call `Initialize`, `NewSession`, and `Prompt` to run a turn and stream updates.

Helper constructors are provided to reduce boilerplate when working with union types:

- Content blocks: `acp.TextBlock`, `acp.ImageBlock`, `acp.AudioBlock`,
  `acp.ResourceLinkBlock`, `acp.ResourceBlock`.
- Tool content: `acp.ToolContent`, `acp.ToolDiffContent`, `acp.ToolTerminalRef`.
- Utility: `acp.Ptr[T]` for pointer fields in request/update structs.

### Extension methods

ACP supports **extension methods** for custom JSON-RPC methods whose names start with `_`.
Use them to add functionality without conflicting with future ACP versions.

#### Handling inbound extension methods

Implement `acp.ExtensionMethodHandler` on your Agent or Client. Your handler will be
invoked for any incoming method starting with `_`.

```go
// HandleExtensionMethod handles ACP extension methods (names starting with "_").
func (a MyAgent) HandleExtensionMethod(ctx context.Context, method string, params json.RawMessage) (any, error) {
	switch method {
	case "_example.com/hello":
		var p struct {
			Name string `json:"name"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, err
		}
		return map[string]any{"greeting": "hello " + p.Name}, nil
	default:
		return nil, acp.NewMethodNotFound(method)
	}
}
```

> Note: Per the ACP spec, unknown extension notifications should be ignored.
> This SDK suppresses noisy logs for unhandled extension notifications that return
> “Method not found”.

#### Calling extension methods

From either side, use `CallExtension` / `NotifyExtension` on the connection.

```go
raw, err := conn.CallExtension(ctx, "_example.com/hello", map[string]any{"name": "world"})
if err != nil {
	return err
}

var resp struct {
	Greeting string `json:"greeting"`
}
if err := json.Unmarshal(raw, &resp); err != nil {
	return err
}

if err := conn.NotifyExtension(ctx, "_example.com/progress", map[string]any{"pct": 50}); err != nil {
	return err
}
```

> Note: A request returns after the handlers of all notifications that arrived
> before its response have returned. To make a request from a notification
> handler, such as `SessionUpdate`, pass the handler's `ctx` or a ctx derived
> from it. With any other ctx, the request waits for the handler that made it,
> so it returns only when that ctx ends or the peer disconnects. A goroutine
> that the handler starts with the handler's `ctx` also skips the wait for
> later notifications while the handler runs: give it a ctx that does not
> derive from the handler's `ctx` if it needs the full wait.

#### Advertising extension support via `_meta`

ACP uses the `_meta` field inside capability objects as the negotiation/advertising
surface for extensions.

- Client -> Agent: `InitializeRequest.ClientCapabilities.Meta`
- Agent -> Client: `InitializeResponse.AgentCapabilities.Meta`

`Meta` keeps each value as raw JSON. `Set` encodes a Go value and `Get` decodes one:

```go
caps := acp.ClientCapabilities{}
if err := caps.Meta.Set("example.com/feature", map[string]any{"version": 2}); err != nil {
	return err
}

var feature struct{ Version int }
if err := resp.AgentCapabilities.Meta.Get("example.com/feature", &feature); err == nil {
	// The agent supports the extension.
}
```

The [ACP spec](https://agentclientprotocol.com/protocol/extensibility#the-_meta-field)
reserves the root-level `_meta` keys `traceparent`, `tracestate`, and `baggage` for W3C
trace context/OpenTelemetry compatibility. This SDK does not read or set these keys.

### Proxy role (unstable)

In an [ACP proxy chain](https://agentclientprotocol.com/rfds/proxy-chains), a
conductor stands between a client and a chain of components: proxies, then the
agent. Each proxy can read and change the messages that pass it. The RFD is a
draft, so this API is unstable.

A proxy talks only to its conductor. Messages from the client side arrive as
they are, and messages to and from the proxy's successor travel wrapped in
`proxy/successor`. `acp.NewUnstableProxySideConnection` speaks both, so a
handler sees plain typed messages:

```go
conn := acp.NewUnstableProxySideConnection(func(c *acp.UnstableProxySideConnection) acp.UnstableProxyHandlers {
	return acp.UnstableProxyHandlers{FromSuccessor: acp.UnstableProxyFromSuccessor{
		SessionUpdate: func(ctx context.Context, n acp.SessionNotification) error {
			// Change n, then send it on to the client.
			return c.Client().SessionUpdate(ctx, n)
		},
	}}
}, os.Stdout, os.Stdin)
<-conn.Done()
```

- `FromClient` handles the messages from the client side, `FromSuccessor`
  those from the successor. Each field is named and typed as the `Agent` or
  `Client` method, so `FromClient.Prompt = c.Successor().Prompt` compiles.
- A nil handler forwards its message unchanged, so the zero handlers pass
  everything through. Messages of unknown and extension methods are forwarded
  too. The result of a forwarded request comes back unchanged, and an error
  comes back with its `code`, `message` and `data`; other members of the error
  object are dropped.
- `c.Client()` sends to the client side as it is. `c.Successor()` sends to the
  successor, wrapped in `proxy/successor`.
- The conductor initializes a proxy with `proxy/initialize`. Without an
  `UnstableInitializeProxy` handler, the proxy sends it on as `initialize`. A
  handler must send `initialize` with `c.Successor().Initialize` before it
  answers, and must not change `protocolVersion`. A plain `initialize` gets
  `-32600`.
- A handler gets its message decoded into this SDK's Go types, so members that
  those types do not know are lost. A nil handler keeps the bytes. A message
  that does not decode for its handler, such as a `session/update` of a kind
  from a newer schema, goes on unchanged as with a nil handler, with a Debug
  log. With `RejectUndecodable`, such a request gets `-32602` and such a
  notification is dropped instead.
- `$/cancel_request` is per hop and never forwarded. A plain one or one
  wrapped in `proxy/successor` cancels the handler of the request it names,
  and a request that the handler sent with its ctx gets the proxy's own
  `$/cancel_request`. `session/cancel` is forwarded like any notification.
- Each side keeps its order: what the proxy sends on for the messages of one
  side, including what a handler sends with its ctx in place of its message,
  goes out in the order those messages arrived. So a `session/cancel` sent
  right after its `session/prompt` reaches the agent second. A handler holds
  back the later messages of its side until it sends a request and waits for
  the answer, or returns, so one that answers a request itself or works long
  before it sends delays them, and notifications queued behind them count
  against `WithMaxQueuedNotifications`.
- The proxy knows which handler sends only by the ctx of the send, so a
  handler must send with its ctx or one derived from it, such as
  `context.WithoutCancel(ctx)`. A handler that sends a request with
  `context.Background()` keeps holding back its side until it returns, so the
  proxy deadlocks when the answer needs a later message of that side, such as
  the client's answer to a permission request that the agent sends before it
  answers the prompt.

[`example/proxy`](./example/proxy) adds `[proxy] ` in front of each agent
message chunk. Run it in a chain with the Rust conductor
(`cargo install agent-client-protocol-conductor`):

```sh
agent-client-protocol-conductor agent "go run ./example/proxy" "go run ./example/agent"
```

### Study a Production Implementation

For a complete, production‑ready integration, see the
[Gemini CLI Agent](https://github.com/google-gemini/gemini-cli) which exposes an
ACP interface. The Go example client `example/gemini` demonstrates connecting
to it via stdio.

## System Overview

Package `acp` (module `github.com/coder/acp-go-sdk`, `go 1.21`, no `require` directives) implements both ends of ACP as JSON-RPC 2.0 messages, one JSON object per line.
`Connection` reads lines from the peer, routes requests, responses, and notifications, and serializes writes [connection.go:Connection].
`AgentSideConnection` and `ClientSideConnection` wrap a `Connection` and dispatch inbound methods to your `Agent` or `Client` implementation [agent.go:AgentSideConnection] [client.go:ClientSideConnection].
The wire types, method-name constants, inbound dispatch switches, outbound wrapper methods, and union constructors live in the `*_gen.go` files.
`cmd/generate` writes these files from the schemas in `schema/`, and `schema/version` pins the ACP release.
The hand-written files add errors, extension methods, and builder helpers.

## Local Interface & Invariants

### Interface

- Connections: `NewAgentSideConnection(agent Agent, peerInput io.Writer, peerOutput io.Reader, opts ...ConnectionOption) *AgentSideConnection` and `NewClientSideConnection(client Client, peerInput io.Writer, peerOutput io.Reader, opts ...ConnectionOption) *ClientSideConnection`. Both types have `Done() <-chan struct{}` and `SetLogger(*slog.Logger)` [agent.go:NewAgentSideConnection] [client.go:NewClientSideConnection]
- Connection limits: each `ConnectionOption` sets one limit on what a connection holds from the peer. `WithByteBudget(n)` sets the bytes of held requests, of held notifications, and of rejections that wait to be written, n for each (64 MiB by default), `WithMaxInboundRequests(n)` the held requests (1024), and `WithMaxQueuedNotifications(n)` the notifications that wait for the running notification handler (1024). Each panics when n < 1 [limits.go:ConnectionOption, WithByteBudget, WithMaxInboundRequests, WithMaxQueuedNotifications]
- Interfaces you implement: `Agent` and `Client`, whose methods are the stable methods of ACP schema 1.25.0, and one optional interface for each other method, named after the side and the Go method, such as `AgentUnstableForkSession` and `ClientUnstableMessageMcp`. The optional interface of `LoadSession` keeps its name `AgentLoader`. A schema release never adds a method to `Agent` or `Client`: a method that it adds or makes stable gets its own optional interface [types_gen.go:Agent, AgentLoader, Client] [cmd/generate/internal/ir/baseline.go:requiredMethods]. Optionally `ExtensionMethodHandler` for `_`-prefixed methods [extensions.go:ExtensionMethodHandler]
- Outbound calls: `ClientSideConnection` has one method per agent method, for example `Initialize`, `NewSession`, `Prompt`, and `Cancel` [client_gen.go:Initialize, NewSession, Prompt, Cancel]. `AgentSideConnection` has one method per client method, for example `SessionUpdate`, `RequestPermission`, `ReadTextFile`, and `CreateTerminal` [agent_gen.go:SessionUpdate, RequestPermission, ReadTextFile, CreateTerminal]. Both types have `CallExtension` and `NotifyExtension` [extensions.go:CallExtension, NotifyExtension]
- `mcp/message` (unstable) has two forms. An agent sends the request with `(*AgentSideConnection).UnstableMessageMcp`, and a client answers it in `ClientUnstableMessageMcp`. A client sends the notification with `(*ClientSideConnection).UnstableMessageMcp`, and an agent receives it in `AgentUnstableMessageMcp` [agent_gen.go:handle, UnstableMessageMcp] [client_gen.go:handle, UnstableMessageMcp]
- Proxy role (unstable): `NewUnstableProxySideConnection(handlers func(*UnstableProxySideConnection) UnstableProxyHandlers, peerInput io.Writer, peerOutput io.Reader, opts ...ConnectionOption)`. `UnstableProxyHandlers` holds `FromClient` (`proxy/initialize` and every agent method but `initialize`) and `FromSuccessor` (every client method), structs of func fields where nil forwards the message unchanged, and `RejectUndecodable`. `Client()` has one method per client method, and `Successor()` one per agent method, `initialize` included, each wrapped in `proxy/successor` [proxy.go] [proxy_gen.go]
- Low-level transport: `Connection`, `NewConnection(handler MethodHandler, peerInput io.Writer, peerOutput io.Reader, opts ...ConnectionOption)`, `MethodHandler`, `SendRequest[T]` (a generic function that takes the `*Connection`), `(*Connection).SendRequestNoResult`, `(*Connection).SendNotification`, `(*Connection).SetLogger`, and `(*Connection).Done` [connection.go:NewConnection, MethodHandler, SendRequest, SendRequestNoResult, SendNotification, SetLogger, Done]
- Wire types: one struct per request, response, and notification, union wrappers with one pointer field per variant, and named `string` enums with constants such as `StopReason`, `ToolKind`, `ToolCallStatus`, and `PermissionOptionKind` [types_gen.go:StopReason, ToolKind, ToolCallStatus, PermissionOptionKind]. `ExtNotification`, `ExtRequest`, and `ExtResponse` are aliases of `json.RawMessage`, so they have no generated fields and no `Validate` [types_gen.go:ExtNotification, ExtRequest, ExtResponse]
- Free-form values: a value that the schema leaves free holds the JSON as it was read, so a number keeps every digit. `_meta` is a `Meta`, a `map[string]json.RawMessage` with `NewMeta`, `Get`, and `Set`, and an empty one is left out of the message. `Get` of a missing key returns an error that wraps `ErrMetaKeyNotFound`. `rawInput`, `rawOutput`, the `data` of an error (`RequestError.Data` included), and the result of `mcp/message` are `json.RawMessage`, and the params of `mcp/message` are a `map[string]json.RawMessage` [meta.go:Meta, NewMeta, Get, Set] [types_gen.go:ToolCall, UnstableMcpError] [errors.go:RequestError]. `RequestError.Data` keeps `"data": null`, while the generated `Error` reads it as no data, as its schema asks with `x-deserialize-default-on-error` [errors_test.go:TestRequestError_KeepsNullDataThatErrorDrops]
- Typed maps: a map whose members have a schema takes their Go type. `ElicitationSchema.Properties` is a `map[string]ElicitationPropertySchema`, the `Content` of an accepted elicitation is a `map[string]ElicitationContentValue`, and `env` and `headers` are `map[string]string`. `NewElicitationContentValueString`, `...Integer` (an `int64`, as the schema's `format: int64` asks), `...Number`, `...Boolean`, and `...StringArray` build a content value [types_gen.go:ElicitationSchema, ElicitationAcceptAction] [helpers.go:NewElicitationContentValueString]
- Integers: each integer has the Go type of the Rust type that its schema `format` names, `int32`, `int64`, `uint16`, `uint32` or `uint64`, such as `uint32` for `ReadTextFileRequest.Line`, `uint64` for the token counts of `Usage` and `uint16` for `ProtocolVersion`. A value out of that range, a negative value or `-0` in an unsigned integer, and a number with a fraction or an exponent fail to decode, as in the Rust SDK, and no generated field can hold one. `-0` in a signed integer reads as 0, where the Rust SDK rejects it in most fields. `RequestError.Code` stays an `int`, so a handler can send a code outside `int32`, which the Rust SDK rejects [errors.go:RequestError]. A `uint64` takes every value up to 2^64-1; a TypeScript peer reads one above 2^53 rounded to a JavaScript number [types_gen.go:ReadTextFileRequest, Usage, ProtocolVersion] [integer_test.go:TestIntegers_ReadTheRangeOfTheirFormat]
- Patch fields: the optional fields of an update that changes a stored value, such as `ToolCallUpdate`, `SessionInfoUpdate`, `CompactionUpdate`, `SubagentUpdate` and `SessionMessage`, are `Patch[T]`. Its zero value is unset (the member is absent: unchanged), `PatchNull[T]()` writes `null` (clear), `PatchSet(v)` writes `v`, a nil slice or map as `[]` or `{}` (but a nil `json.RawMessage` as `null`), and `PatchFromPtr(p)` sets `*p`, or leaves the field unset for a nil `p`. Read one with `Value() (T, bool)`, `Ptr()` (nil unless set), `IsNull()`, and `IsUnset()`. ACP v1 defines no clear for the fields of a `ToolCallUpdate`, for `_meta` of a `SessionInfoUpdate` and for `anchor` of the unstable `CursorUpdate`: `null` there leaves the stored value unchanged, as the protocol docs say for `name`, `rawInput`, `rawOutput` and `anchor`, and as the Rust SDK reads it. So the SDK reads such a `null` as unset, and leaves the member out for `PatchNull` there. A set `Patch` whose value encodes as JSON `null`, such as a nil `json.RawMessage`, is `null` on the wire and reads back as `IsNull()`, or as unset in such a field. The generated structs leave an unset field out; in a struct of your own, tag a `Patch` field `omitzero` (Go 1.24 or later), since `omitempty` writes an unset one as `null`. The `WithUpdate*` options set their field with `PatchSet`, except that a nil slice to `WithUpdateContent` or `WithUpdateLocations`, or a nil value to `WithUpdateRawInput` or `WithUpdateRawOutput`, leaves it unset. A value that `json.Marshal` cannot encode, such as a channel or a NaN, makes an update from `WithUpdateRawInput` or `WithUpdateRawOutput` fail to encode, so sending it returns the error, while `WithStartRawInput` and `WithStartRawOutput` leave it out, because their field is a plain `json.RawMessage` [patch.go:Patch, PatchFromPtr] [helpers.go:WithUpdateContent, WithUpdateRawInput, WithStartRawInput] [patch_test.go:TestPatch_NullWhereTheSchemaDefinesNoClearIsUnset]
- Unstable types: one Go type per shape. The Request, Response, and Notification types of unstable-only methods, and the definitions that only they reach, get the `Unstable` prefix, such as `UnstableForkSessionRequest` and `UnstableProviderInfo`. A type that stable and unstable methods share keeps its name and carries the unstable additions, each with a doc comment that starts with `**UNSTABLE**`, as the Rust SDK gates them behind a feature: `SessionConfigOption`, `McpServer` with its `Acp` variant, and the constant `SessionConfigOptionCategorySpeed`. Definitions that exist only in `schema/schema.unstable.json` and that stable methods reach keep their names too, for example `CursorUpdate` and `SessionCursorsCapabilities` [cmd/generate/internal/load/merge.go:buildUnstableDuplicateSet, promoteChangedSharedDefs, markUnstableAdditions, ensureRefsAvailable]
- Constants: `ProtocolVersionNumber` (`1`), `SchemaVersion` (the ACP schema release in `schema/version`), plus 24 `AgentMethod*`, 13 `ClientMethod*`, 1 `ProtocolMethod*`, and 2 `ProxyMethod*` wire-name constants, for example `AgentMethodSessionPrompt` (`session/prompt`) and `ProtocolMethodCancelRequest` (`$/cancel_request`) [constants_gen.go:ProtocolVersionNumber, AgentMethodSessionPrompt]
- Errors: `RequestError` (`Code`, `Message`, and `Data`, the raw JSON of the error's data) and its constructors `NewRequestError(code, message, data)`, `NewParseError` (-32700), `NewInvalidRequest` (-32600), `NewMethodNotFound` (-32601), `NewInvalidParams` (-32602), `NewInternalError` (-32603), `NewRequestCancelled` (-32800), `NewAuthRequired` (-32000), and `NewResourceNotFound` (-32002, for a session or file that does not exist; for a session, set `data.sessionId`) [errors.go:RequestError]. Each constructor encodes its `data` argument as JSON; a nil one, or one that does not encode, gives no `Data`. `NewMethodNotFound` sets `Data` to `{"method": method}` [errors.go:NewRequestError, NewMethodNotFound]. `(*RequestError).Error` returns the JSON of code, message, and data, `<nil>` for a nil receiver, and the text `code %d: %s` (with ` (data: %s)` appended when `Data` is set) when `Data` is not valid JSON [errors.go:Error]
- Builders: content blocks (`TextBlock`, `ImageBlock`, `AudioBlock`, `ResourceLinkBlock`, `ResourceBlock`), tool content (`ToolContent`, `ToolDiffContent`, `ToolTerminalRef`), session updates (`UpdateUserMessage`, `UpdateAgentMessage`, `UpdateAgentThought`, their `*Text` forms, and `UpdatePlan`), tool calls (`StartToolCall`, `StartReadToolCall`, and `StartEditToolCall` with `WithStart*` options, `UpdateToolCall` with `WithUpdate*` options), and `Ptr[T]` [helpers.go]. Generated `New<Union><Variant>` constructors, for example `NewRequestPermissionOutcomeSelected` [helpers_gen.go:NewRequestPermissionOutcomeSelected]

### Invariants

- The `*_gen.go` files, and `types_gen_test.go` with the type lists that the tests check, start with `Code generated by acp-go-generator; DO NOT EDIT.` Change `cmd/generate` instead of editing them, then run `make generate` [Makefile:generate] [constants_gen.go] [types_gen.go] [decode_fast_gen.go] [types_gen_test.go] [agent_gen.go] [client_gen.go] [proxy_gen.go] [helpers_gen.go]
- Notifications from the peer run one at a time, in arrival order, on one goroutine [connection.go:processNotifications]
- A request from the peer starts its handler only after the handlers of all notifications that arrived before it have finished, so a slow notification handler delays every later request. Notifications that arrive after the request do not delay it. There are two exceptions. First, it also starts while the running notification handler waits for a peer response, because the peer can need this answer first. Second, when the peer disconnects during the wait, the handler starts at once with a cancelled ctx, so it can clean up while earlier notification handlers still run [connection.go:receive, waitInboundBarrier, waitNotifications, startPeerWait] [connection_inbound_request_barrier_test.go:TestConnection_SlowNotificationDelaysLaterMessages]
- After a response arrives, `SendRequest` and `SendRequestNoResult` return only after the handlers of all notifications that arrived before the response have finished, or when the ctx ends or the peer disconnects. Before a response, they return at once when the params do not marshal (`-32602`) or the write fails (`-32603`). In a notification handler, a request made with the handler's ctx (or a ctx derived from it) waits only for the earlier notifications. While the handler of a request from the peer runs, a request made with the handler's ctx (or a ctx derived from it) also returns while the running notification handler waits for a peer response, as the handler's start does [connection.go:SendRequest, SendRequestNoResult, prepareRequest, waitNotificationsUpTo, runningRequestHandler]
- A response that does not decode, such as one whose error `code` is not an integer or does not fit an `int` (2^63 on amd64, 2^31 on 386), still ends its call: `SendRequest` and `SendRequestNoResult` return a `-32603` error whose data holds the decode error (`error`) and the error object as it was read (`response`). A line that does not decode and is not a JSON object with an `id` and no `method` is logged and skipped [connection.go:receive, readUnreadableResponse] [connection_error_response_test.go:TestConnection_SendRequest_FailsOnAnErrorObjectThatDoesNotDecode]
- The read loop handles a `$/cancel_request` notification (a message without an id) from the peer at once, outside notification order. It cancels the in-flight request with the same id and ignores an unknown id. When that request still waits for earlier notification handlers, the peer gets a `-32800` error response and the handler never runs. A cancel that arrives after that wait has ended, even just before the handler starts, only cancels the handler's ctx. When the peer disconnects right after the cancel, the waiting request can see the disconnect first, and its handler then starts with a cancelled ctx, as on any disconnect during the wait. A `$/cancel_request` notification never reaches the `MethodHandler`; a `$/cancel_request` sent with an id goes to the `MethodHandler` as an ordinary request [connection.go:receive, handleCancelRequest, waitInboundBarrier] [connection_inbound_request_barrier_test.go:TestConnection_InboundRequestBarrierCancelThenDisconnect]
- When the ctx of an outbound request ends before the response, the connection sends `$/cancel_request` for that id to the peer with `context.Background()`. At most 1024 cancels wait in the queue (`maxPendingCancelRequests`). Extra cancels are dropped with a Debug log [connection.go:waitForResponse, sendCancelRequest, sendCancelRequests]
- JSON-RPC ids must be a string or a number. A `null` id unmarshals as no id: a request with `"id": null` runs as a notification and gets no reply, and a response with `"id": null` is logged and skipped. Numeric ids are canonicalized, so equal values match one pending request. A numeric id can have at most 4096 digits in canonical form and an exponent magnitude of at most 4096 (`maxCanonicalJSONRPCIDKeyLen`, `maxCanonicalJSONRPCIDAbsExp10`). When an inbound request id fails this check, the connection logs it and uses the raw id text [connection.go:canonicalJSONRPCIDKey, receive]
- A connection holds each request from the peer from when it reads it until its reply is written, each notification until its handler returns, and each rejection until it is written. Requests, notifications, and rejections each count against their own byte budget (`WithByteBudget`, 64 MiB by default), so held requests never close the connection on a notification such as `session/cancel`, and what the connection counts stays within three times the budget. A message counts the length of its line, and a request also the length of its canonical id, which the connection keeps a second time. A request that does not fit the budget, or that arrives while the connection holds the most requests (`WithMaxInboundRequests`, 1024 by default), gets a `-32603` reply, and its handler does not run. Responses and `$/cancel_request` notifications count against no limit [limits.go:peerBudget, holdRequest, holdNotification, holdRejection] [connection.go:receive, processNotifications]
- The read loop never blocks on writing a rejection: it queues the `-32603` reply for one writer goroutine with a non-blocking send, so two connections that flood each other with requests both go on reading. When 1024 rejections wait to be written (`maxQueuedRejections`), or a rejection does not fit the byte budget while another waits, the connection closes, because the peer does not read its replies [limits.go:maxQueuedRejections, holdRejection] [connection.go:receive, queueRejection, writeRejections]
- The connection closes when a notification from the peer does not fit the byte budget, when more notifications are queued than `WithMaxQueuedNotifications` allows (1024 by default), when the rejection queue is full, or when an input line, without its newline, is 10 MiB (`maxBufSize`) or longer. Other bad input does not close it: the read loop skips blank lines, and it logs and skips a line that is not valid JSON or a message with neither id nor method. Every log record of the connection carries at most the first 1 KiB of each text value, such as that line, an id, a method, or an error that quotes the peer (a decode error copies a number that does not fit), and then the value's length (`maxLoggedPeerBytes`) [connection.go:log, logValue, peerText]
- On disconnect, `Done()` closes at once. Waiting callers fail, and the contexts of inbound request handlers (derived from the connection context) are cancelled at the same time. Queued notifications then drain for up to 5 s, and only then are the contexts of notification handlers cancelled [connection.go:shutdownReceive, receive, processNotifications, notificationQueueDrainTimeout]
- The connection never closes `peerInput` or `peerOutput`. A write to a peer that stopped reading blocks, every later write waits behind it, and neither `Done()` nor a ctx ends it. `Done()` closes when the peer's output ends or the connection closes itself on a limit, so a hung peer that sends nothing may never close it. Closing the transport ends the write: an `io.Pipe`, an `os.Pipe`, a `net.Conn` or a child's stdin. Close it once you are done with the connection (after `Done()` and the handlers that still reply, or on a deadline of your own), not at once when `Done()` closes, because a peer that closed only its output still reads its replies. Closing `os.Stdout` ends the write only in non-blocking mode. A child's stdout pipe from os/exec, Node or Python is in blocking mode, so `Close` returns nil and the write stays blocked: an agent on stdout must exit to end it [connection.go:NewConnection, writeLine] [connection_transport_test.go:TestConnection_CloseTransportEndsBlockedWrite] [connection_stdout_test.go:TestConnection_CloseStdoutEndsBlockedWriteOnlyIfNonBlocking]
- For the generated ACP methods, inbound params are unmarshalled into the generated type and checked with `Validate()`. Extension methods (`_`-prefixed) reach `ExtensionMethodHandler` as the raw `json.RawMessage`, so the handler must decode and validate them itself [extensions.go:handleWithExtensions]. For a request, a failure returns `-32602` (`NewInvalidParams`), and an unknown method returns `-32601` (`NewMethodNotFound`), as does a method of an optional interface that your implementation does not have. A notification never gets a reply: the connection logs a decode or handler failure at Error instead, and an unknown or unimplemented notification (`-32601`) at Debug as `ignored unhandled notification` [agent_gen.go:handle] [client_gen.go:handle] [connection.go:handleInbound]
- Handler errors pass through `toReqErr`. A direct or wrapped `*RequestError` keeps its code, message and data. An error matching `context.Canceled` takes precedence and becomes `-32800`. Other errors become `-32603` [errors.go:toReqErr]. A `*RequestError` whose `Data` is not valid JSON does not encode, so the request gets a `-32603` response instead [connection.go:handleInbound]
- Extension method names must start with `_`. `CallExtension` and `NotifyExtension` reject other names before they send. Inbound `_` methods go to `ExtensionMethodHandler`. When it is not implemented, a `_` request gets `-32601`, and a `_` notification is dropped with no reply and no log line. Other unhandled notifications are logged at Debug [extensions.go:validateExtensionMethodName, handleWithExtensions] [connection.go:handleInbound]
- Agent side: until the `Agent`'s `Initialize` returns without an error, every other request from the client, `_` extension requests included, gets `-32600` with data `{"error": "initialize must complete before <method>"}`, and every notification is dropped with a Debug log record. Neither reaches the `Agent`. A message that arrived before the `initialize` that succeeded is held back the same way even when its handler runs after that `initialize` returned, and a request whose handler starts while `initialize` runs gets `-32600` too, so a client sends other requests only after the `initialize` reply; a failed `initialize` leaves the connection uninitialized, and an `initialize` after a successful one reaches the `Agent` again. The read loop still handles `$/cancel_request` before `initialize` [agent.go:handleBeforeInitialize] [extensions.go:handleWithExtensions]
- Agent side: each inbound `session/prompt` runs with its own cancellable ctx, and an inbound `session/cancel` cancels that ctx before `Agent.Cancel` runs. A prompt that arrived before a cancel but registers after it is cancelled at once. At most 1024 of these cancel markers are kept. The connection keys them by the SHA-256 of the sessionId, so a marker has a fixed size whatever the length of the id. The cancel runs in notification order, so it can reach a running prompt late: when an earlier notification handler waits for a client response, a `RequestPermission` in `Prompt` can return the client's answer, sent after the cancel, while the prompt's ctx is still live. The ctx ends once the earlier handler returns and the cancel runs [agent_gen.go:handle] [agent.go:registerPrompt, cancelPrompt, maxCancelMarkers, sessionKey] [connection.go:waitNotificationsUpTo, runningRequestHandler] [agent_session_cancel_test.go:TestAgentSideConnection_SessionCancelReachesPromptLateAfterPeerWait]
- Client side: when `ClientSideConnection.Prompt` fails after its ctx ended, it sends `session/cancel` with `context.Background()` [client_gen.go:Prompt]
- Union wrappers: `Validate` on a `oneOf` union requires exactly one variant to be set, and on an `anyOf` union one at least. It then validates the set variant, which rejects a missing required member at any depth, such as the `serverId` of an `acp` MCP server, and an empty `message` of `CreateElicitationRequest`. `MarshalJSON` of a union with no variant set returns the error `<Union> has no variant set`, so `json.Marshal` and the connection's send methods fail on it as `Validate` does. `UnmarshalJSON` returns `no matching variant for union` when no variant fits [types_gen.go:ContentBlock.Validate, McpServer.Validate, CreateElicitationRequest.Validate, SessionUpdate.MarshalJSON, SessionUpdate.UnmarshalJSON]
- Capability structs fill schema defaults on decode when a key is missing or `null`. For example, a missing `ClientCapabilities.fs` becomes `{"readTextFile":false,"writeTextFile":false}` [types_gen.go:ClientCapabilities.UnmarshalJSON]
- `StartReadToolCall` applies kind `read`, status `pending`, one location, and `rawInput {"path"}` before the caller's options. `StartEditToolCall` applies kind `edit`, status `pending`, one location, and `rawInput {"content", "path"}` [helpers.go:StartReadToolCall, StartEditToolCall]

### Side Effects

- `NewConnection` starts 5 goroutines: a ctx-done broadcaster, the cancel sender, the read loop, the notification processor, and the rejection writer. Each inbound request that the connection holds runs in its own goroutine [connection.go:NewConnection, receive]
- The read loop reads the peer output with a `bufio.Scanner` (1 MiB initial buffer, 10 MiB maximum line). `sendMessage` and `writeRejections` write each message plus `\n` to the peer input while they hold `writeMu` [connection.go:receive, sendMessage, writeRejections, writeLine]
- Diagnostics go to the logger from `SetLogger`, or to `slog.Default()` when none is set [connection.go:loggerOrDefault]
- The connection panics when an internal sequence invariant breaks, for example a notification that would run out of order [connection.go:processNotifications, startPeerWait]
- `WithStartLocations` with exactly one location that has a non-empty `Path` mirrors that path into `RawInput`. It creates `{"path": ...}` when `RawInput` is nil, adds a `path` member to a `RawInput` object that has none, and leaves any other `RawInput` unchanged [helpers.go:WithStartLocations, withPath]

## Subdirectories & System Boundaries

- cmd: [./cmd/README.md](./cmd/README.md) - Command-line programs. `cmd/generate` is a separate Go module that reads `schema/` and writes the root `*_gen.go` files.
- example: [./example/README.md](./example/README.md) - Five `package main` programs on the public `acp` API: a scripted agent, a demo client, REPL clients for Claude Code and the Gemini CLI, and a proxy.
- schema (no contract file): the ACP JSON schemas (`meta.json`, `schema.json`, `meta.unstable.json`, `schema.unstable.json`) and the `version` pin. Input of `cmd/generate`.
- testdata (no contract file): golden JSON payloads in `testdata/json_golden`, used by `json_parity_test.go`.

## Global Invariants

- `version` holds the SDK's own semver, and `schema/version` pins the ACP schema release. They move apart: a release can change the SDK without a new schema. `make generate` and `make release` never derive one from the other. `cmd/generate` writes `schema/version` into the `SchemaVersion` constant, and the `mdsh` block in this README prints the `go get` line from `version`. A schema bump commits the schemas, the generated Go, and `schema/version` together [Makefile:generate, release] [cmd/generate/main.go:main]
- The generated `handle` switches use unexported names from the hand-written root files: `registerPrompt`, `cancelPrompt`, `sessionCancels`, and `mu` [agent.go], `handlers`, `isNotification`, `forward`, `undecodable`, `decodeParams`, `notify`, `proxyRequest`, `clientSide`, and `successorSide` [proxy.go], and `toReqErr` [errors.go]. Rename them only together with `cmd/generate/internal/emit` [cmd/generate/internal/emit/dispatch.go] [cmd/generate/internal/emit/dispatch_helpers.go] [cmd/generate/internal/emit/proxy.go]
- `cmd/generate` emits no constructors for `ContentBlock`, `ToolCallContent`, and `SessionUpdate`. Their builders are hand-written in `helpers.go` [cmd/generate/internal/emit/helpers.go:WriteHelpersJen]
- The root module uses only the standard library. Only `cmd/generate` depends on `github.com/dave/jennifer` [go.mod] [cmd/generate/go.mod]
- The examples import only `github.com/coder/acp-go-sdk` from this module, so they exercise the public API only [example/agent/main.go] [example/client/main.go] [example/claude-code/main.go] [example/gemini/main.go] [example/proxy/main.go]

## Global Side Effects

- `make generate` downloads a schema file from `https://github.com/agentclientprotocol/agent-client-protocol/releases` only when that file is older than `schema/version`. A 0.x schema comes from the `v<version>` release tag, and 1.0 or later from `schema-v<version>`. When the release has no unstable schema file (HTTP 404), it writes an empty placeholder (`{"agentMethods":{},"clientMethods":{},"protocolMethods":{}}` or `{"$defs":{}}`) and continues. It then runs `cmd/generate`, which overwrites the five `*_gen.go` files. `make release VERSION=<sdk> [SCHEMA=<schema>]` writes `version` (and `schema/version`), then runs `generate`, `fmt`, and `test` [Makefile:generate, release]
- The SDK speaks ACP only over the `io.Reader` and `io.Writer` you pass in. Its diagnostics (for example an Info line on every disconnect, and Error lines for malformed input) go to `slog.Default()`, which writes to stderr unless you change it, or to the logger set with `SetLogger`. The root package opens no file, network connection, or subprocess. The examples do: they start child processes (`npx`, `gemini`, `go run`) and read and write local files when the agent asks

## System Verification

- Run: `make test` (runs `go vet ./...`, `go test ./...`, `go build ./example/...`, `go vet` and `go test` in the separate `cmd/generate` module, and the `acpwire` driver tests)
- Run: `make check` (runs `treefmt`, then `git diff --exit-code`. It needs the formatters from `mise install`)

## Resources

- [Go package docs](https://pkg.go.dev/github.com/coder/acp-go-sdk)
- [Examples (Go)](https://github.com/coder/acp-go-sdk/tree/main/example)
- [Protocol Documentation](https://agentclientprotocol.com)
- [Agent Client Protocol GitHub Repository](https://github.com/agentclientprotocol/agent-client-protocol)

## License

Apache 2.0. See [LICENSE](./LICENSE).
