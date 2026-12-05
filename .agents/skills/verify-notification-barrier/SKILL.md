---
name: verify-notification-barrier
description: Model-check the notification barrier in connection.go with TLA+ (TLC). The barrier makes SendRequest (and so Prompt and every other request) return only after the handlers of all notifications that arrived before its response have finished, and makes shutdown drain those handlers. It also makes the handler of a request from the peer start only after the handlers of notifications read before that request. Use before you finish any change to NewConnection, receive, cancelRequestParams, handleCancelRequest, shutdownReceive, processNotifications, handleResponse, SendRequest, SendRequestNoResult, sendRequest, sentRequest.wait, waitForResponse, waitNotificationsUpTo, runningRequestHandler, waitNotifications, startPeerWait, waitInboundBarrier, notificationSeq, handleInbound, sendInboundRequestError, queueRejection, cleanupPending, Done, waitForNotificationDrain, defaultMaxQueuedNotifications, notificationQueueDrainTimeout or maxQueuedRejections, and when a bug report says that Prompt returned before its session/update handlers finished, that a request hangs, or that a handler context ended too early.
---

# Verify the notification barrier

`connection.go` has one reader goroutine, one goroutine that runs notification handlers in order, any number of goroutines that wait in `SendRequest`, and one goroutine for each request from the peer. Eight fixes already went into this code (#5, #8, #10, #30, #56, #68, #71, #129), and unit tests reach few of its interleavings. For example, `go test ./...` still passes when `SendRequestNoResult` stops waiting for earlier handlers, when the wait loop stops checking for a disconnect, or when the drain loop stops checking its timeout. `check.sh` fails on all three. This skill checks every interleaving of a small model of that code with TLC.

The model is a hand translation. `check.sh` reads twenty facts from `connection.go` on every run and sets the model from them, so a change to one of those lines changes what TLC checks. Any other change inside a covered function, or to a covered constant, makes `check.sh` report STALE until you review the model against the code.

## What it proves

Each property is one promise to SDK users. The config names show where TLC checks it.

| Property | Promise | Harm if broken | Configs |
| --- | --- | --- | --- |
| `BarrierHolds` | When `SendRequest` returns a response, the handler of every notification that the peer sent before that response has returned. A request that a handler makes with its own ctx waits only for the notifications before that handler's own, as the `SendRequest` doc comment says. A request that the handler of a request from the peer makes with its ctx also returns while the running handler waits on the peer. | `Prompt()` returns while `session/update` handlers still run, so a client renders the end of a turn before its last chunks. | all |
| `InboundCtxOutlivesDrain` | After a disconnect, handlers of notifications that were already read keep a live ctx until they return, or until the 5 s drain timeout. | Handlers that respect ctx drop the last messages of a session. | all |
| `ResponseReturnsCaller` | Once the response is read, the caller returns. It needs no disconnect, no ctx cancel and no timeout. This includes a request that a notification handler makes on the same connection with its own ctx, and a request that the handler of a request from the peer makes with its ctx while the running handler waits on the peer. The configs that check it have only handlers that return in the end, so nested-handler.cfg assumes that the peer answers the handler's request in the end. | A request hangs although its answer arrived. When a handler's request hangs, the client also handles no later notification until the peer exits (`TestSendRequest_FromNotificationHandlerReturns`). When a request handler's request hangs, the peer's request hangs too (`TestConnection_RequestHandlerGetsResponseWhileHandlerWaitsOnPeer`). | barrier, deep-two-callers, nested-handler, inbound-nested, inbound-call, inbound-call-peer, deep-peer-wait |
| `CancelReturnsCaller` | A canceled ctx makes the caller return, also while a handler that it waits for never finishes. For a request from the peer, `$/cancel_request` is the cancel. | Cancel does not stop a stuck request. | slow-handler, inbound-slow-handler, deep-peer-wait |
| `ReceivedReplySurvivesEOF` | An uncancelled app caller with a read response cannot report disconnect before the drain timeout. | EOF loses the final response (`TestBufferedReplyAtEOF`, `TestReplyAtEOFWaitsForPrecedingNotification`). | barrier, slow-handler, drain-timeout |
| `MissingReplyReturnsCaller` | An app caller without a response returns on disconnect even if the drain never finishes. | A pending request hangs after EOF (`TestEOFWithoutCompleteReply`). | slow-handler |
| `DisconnectReturnsCaller` | A disconnect releases inbound requests. An ordinary caller with a received response waits for its watermark, its own cancellation, or the end of the shutdown drain. | A caller hangs after shutdown. | drain-timeout, inbound-slow-handler, deep-peer-wait |
| `InboundHandlerAfterNotes` | When a request from the peer leaves its wait with no error while the connection is up, the handler of every notification read before that request has returned, or the handler that runs at that moment waits on the peer's response to a request that it made with its ctx. The peer can need our answer before it sends that response. The promise is about the end of the wait. The handler starts later, and by then that peer wait can have ended. | The client shows the permission prompt before the tool call that it asks about. | inbound-*, deep-peer-wait |
| `CancelBeforeCheckSkipsHandler` | A request from the peer whose ctx has ended when `waitInboundBarrier` checks it does not start its handler as usual. After a `$/cancel_request`, it gets the cancel error. Only a disconnect starts the handler, with the ended ctx. A cancel that lands after the check can still meet a running handler. | A cancelled request still runs its handler, and the peer gets a result for a request that it cancelled. | inbound-request, deep-peer-wait |
| `NoWatermarkPanic` | No wait target exceeds `lastEnqueuedNotificationSeq`, so the panics in `waitNotifications` cannot fire. | The SDK panics. | inbound-*, deep-peer-wait |
| `InboundHandlerStarts` | The handler of a request from the peer starts when the earlier handlers return, unless the peer canceled the request first. | A request from the peer hangs. | inbound-request, deep-peer-wait |
| `InboundRequestAnswered` | Every request from the peer gets one reply: the handler's result or the cancel error. This includes a request that the peer must get an answer to before it answers the running handler's request. | The peer waits forever. When the running handler waits on the peer, the handler, the peer's request and every later notification hang. | inbound-request, inbound-nested, inbound-nested-peer, inbound-call, inbound-call-peer, deep-peer-wait |
| `ShutdownCompletes` | After a disconnect, handler contexts end in the end. | Goroutines and handler work leak after every session. | barrier, drain-timeout, deep-two-callers, inbound-request, deep-peer-wait |
| `NoDeadlock` (`CHECK_DEADLOCK`) | No state exists where every goroutine is stuck and nothing can move. | The connection freezes. | all |

After a disconnect, the handler of a request from the peer starts with a canceled ctx, also while an earlier notification handler still runs. The code comment in `receive` says so, and no property promises the order then.

A slow notification handler delays every later request from the peer until it returns, the peer cancels the request, or the peer disconnects. That is the price of the order. `inbound-slow-handler.cfg` does not check `InboundHandlerStarts`, because the slow handler makes it fail.

A request from the peer leaves its wait early while the running handler waits on the peer, from `startPeerWait` to `donePeerWait`. `inbound-nested-peer.cfg` checks the cycle that this breaks:

1. The peer sends a `session/update`. `processNotifications` calls its handler with `handlerCtx`, and the handler calls a request on the same connection with that ctx, such as `CallExtension`. `startPeerWait` counts it in `c.peerWaits[1]`.
2. The peer sends its own request, and answers step 1 only after our reply. `receive` reads watermark 1 and starts the request goroutine.
3. `waitNotifications(ctx, 1, true)` returns, because `c.peerWaits[completedNotificationSeq+1]` is 1. The handler runs and replies, and the peer answers step 1.

Without step 3, the handler and the peer's request wait for each other until the peer closes the stream. The early start also skips the notifications between the running one and the watermark, and the wait can end after the response arrived but before `donePeerWait` runs. The handler starts in a later step, so it can start after the peer wait ended, while the earlier handler still runs. The rule in the code allows all three.

The same release ends the wait of a request that the handler of the peer's request makes with its `reqCtx`, after that request's response (`waitNotificationsUpTo`). `inbound-call-peer.cfg` checks the cycle that this breaks (#72 item 3). In step 3 the handler calls `SendRequest` with its ctx before it replies, and the response gets watermark 1. Without the release, that request waits for the handler of step 1, which waits on the peer, which waits for our reply. The peer's request can also arrive before the notification and start at once: the cycle and the release are the same.

## When to run it

Run it when `git diff` touches any covered function (see the coverage record at the end), or when the code that you changed writes `lastEnqueuedNotificationSeq`, `completedNotificationSeq`, `notificationQueue`, `pending`, `notifyCond`, `inboundCtx`, `c.ctx`, `c.inflight`, `c.peerWaits` or the handler ctx values `handlingNotification` and `handlingRequest`. Run it once before your change, so that you know the starting result, and once after it.

## Run

From the repository root:

```bash
.agents/skills/verify-notification-barrier/check.sh --out "$OUT_DIR"
```

- It needs Java 11 or newer, `curl`, `sha256sum` and `awk`.
- The first run downloads `tla2tools.jar` 1.7.4 into `${ACP_TLA_CACHE:-${XDG_CACHE_HOME:-~/.cache}/acp-go-sdk-tla}` and checks its sha256 on every run. To use a copy that you already have, set `TLA2TOOLS_JAR`. To pick a JVM, set `JAVA`. The default heap is 4 GB: set `TLC_HEAP` to change it.
- It took 7 to 11 minutes on a busy shared host, most of it in `inbound-nested.cfg` and `nested-handler.cfg`. `--deep` adds `deep-two-callers.cfg`: two app goroutines call at once, which took about 15 more minutes in an earlier run. It also adds `deep-peer-wait.cfg`: the peer-wait release with `$/cancel_request`, an app caller and `InReqCalls`, which took 67 minutes on one TLC worker (1,113,727 states). Most of that time goes into the properties: the same config checks its invariants alone in under a minute.
- `--out` keeps each config's TLC output, the effective config (`<config>.effective.cfg`, the static config plus the facts) and `facts.cfg`. Without `--out`, the script makes a temporary folder and prints its path.

## Read the result

| Exit | Meaning | Next step |
| --- | --- | --- |
| 0 | Every config passed, and the covered code matches `fingerprint.txt`. | Done. |
| 1 | A property failed that holds at the sync commit. | The `rule:` line under the row names a broken invariant. For a property, TLC does not say which one broke: `/statechart` names it. If `/statechart` is not available, read the error trace in `<config>.out`. Then follow "Bug or model error". |
| 2 | Setup error, or DRIFT: a line that the model depends on is gone or has a new form, or a covered function or constant is gone. `--update-fingerprint` then writes nothing. | Install the missing tool, or update the model and `check.sh` for the new code shape. |
| 3 | TLC found nothing, but covered code changed since the sync commit. This is not a pass: TLC checked the old model, and a change outside the facts is invisible to it. | Follow "Update the verification" before you trust the result. |

Read every TLC result with the `/statechart` skill. It is hidden from the default skill list, so load it by name. Its first run can install Java and TLC, which needs the network: its own instructions say how to use a TLC that you already have. Give it `NotificationBarrier.tla`, the `<config>.effective.cfg` from the output folder and the view module `statechart-view.mjs` in this folder. Work in a scratch folder outside the repository. For a failure, its report tells the shortest path to the broken rule in plain words. For a pass on `chart.cfg` (one update, one request), it draws how a request waits for an earlier handler. The other configs pass with too many states for a chart, and the report then lists the rules that hold. If `/statechart` rejects the view module because its interface changed, rewrite the module from `/statechart`'s instructions. If `/statechart` is not available, read the error trace in `<config>.out`: TLC prints each state on the path to the broken rule.

## Bug or model error

1. Tell the counterexample as steps with `/statechart`.
2. For each step, open the code in the mapping table, and check that the step can happen there in that order.
3. If one step cannot happen, the model is wrong. Fix the model, and say what was wrong.
4. If every step can happen, replay the path against the real code in a scratch `_test.go` file in the package, as `TestSendRequest_FromNotificationHandlerReturns` in `connection_notification_barrier_test.go` does for a request from a handler. Then delete the file. A failing replay is a bug in the code. Report it with the steps and the harm. Do not change the property or the model to make it pass.

## Update the verification

Do this after every change to covered code, on purpose or not, and always after exit 3:

1. Find each model action whose code changed, with the mapping table below. Edit the model from the code, not from the result. Keep one indivisible step of the code as one action: one critical section under `notifyMu`, one channel operation, or one `select`.
2. If you change a fact that `check.sh` reads, update its extraction and the facts table below.
3. Change a property only when the promise changed on purpose, and cite the doc comment, test or commit that says so.
4. Rerun `check.sh`. Then break the new code the way the property guards against, such as removing a check or reordering a step, and confirm that `check.sh` exits 1. Drop the break.
5. Run `check.sh --update-fingerprint` only after you confirm that the model describes the code. Commit `fingerprint.txt` in the same commit as the model change. That commit becomes the sync commit.

## Model to code

Each row names the function and quotes the code, never a line number: `check.sh` finds each line by its text, so an edit elsewhere in `connection.go` leaves this table true. `make check` fails on a line-number citation here (`scripts/check-code-citations`).

| Model action | Code in `connection.go` |
| --- | --- |
| `PeerSendsNote`, `PeerResponds`, `PeerCloses` | The peer writes a notification, a response or EOF to the stream. They have no fairness: the peer can stop at any time. In nested-handler.cfg (`NestedSpec`), the peer answers the handler's request in the end, or closes. Without that, the handler waits on the peer as a slow handler does, and so does a request that waits for that handler. |
| `RecvNotification` | `receive`: `lastEnqueuedNotificationSeq++` and the non-blocking send under `notifyMu`. On a full queue: rollback, then `shutdownReceive(errNotificationQueueOverflow)`. A notification that does not fit the byte budget closes the connection before it is numbered: the overflow branch without the bump and the rollback, so the model's overflow covers it. |
| `RecvResponse` | `handleResponse`: take `c.pending[idStr]` under `c.mu`, number the response and call its `arrived` func when set (the proxy's hook, which takes only the proxy's own lock), read the watermark under `notifyMu`. |
| `RecvDeliver` | `handleResponse`: `pr.ch <- responseEnvelope{...}`. |
| `RecvEOF` | `receive`: `scanner.Scan()` ends. |
| `ShutdownCancel` | `shutdownReceive`: `c.cancel(cause)`. |
| `ShutdownClose` | `shutdownReceive`: close the queue (and the rejection queue, which only `writeRejections` reads), read `finalEnqueuedSeq`, start the drain goroutine. One action, because only `receive` writes `lastEnqueuedNotificationSeq`. |
| `WorkerDequeue`, `WorkerExit` | `processNotifications`: `for queued := range c.notificationQueue`. |
| `PlainHandlerReturns`, `SlowHandlerReturns`, `NestedHandlerCalls`, `NestedHandlerReturns` | `processNotifications`: `c.handleInbound(handlerCtx, queued.msg)` runs the user's handler. `handlerCtx` is `c.inboundCtx` with a `handlingNotification` value that names this connection and `queued.seq`. Plain handlers return promptly (fair). Slow handlers return after any time (no fairness). A nested handler calls `SendRequest` on this goroutine with `handlerCtx`. Then `c.budget.releaseNotification(queued.size)` frees the notification's bytes, which no barrier state reads. |
| `WorkerComplete` | `processNotifications`: `completedNotificationSeq = queued.seq` and `Broadcast` under `notifyMu`. |
| `AppCalls` | `SendRequest` and `SendRequestNoResult` call `sendRequest`: register `c.pending[idKey]`. The app decides when, so no fairness. A proxy can run its own code between `sendRequest` and `sentRequest.wait`. The model already lets any step run between `SendsRequest` and `StartsPeerWait`, and that code touches no barrier state. |
| `SendsRequest` | `sendRequest`: `c.sendMessage(msg)`. |
| `StartsPeerWait` | `sentRequest.wait`, where `SendRequest` and `SendRequestNoResult` wait: `startPeerWait(ctx)`. For the ctx of this connection's running handler (`notificationSeq`, which `startPeerWait` calls), `c.peerWaits[seq]++` and `Broadcast` under `notifyMu`. Only the nested request has such a ctx, so app callers and `InCall` skip this step. |
| `EndsPeerWait` | `sentRequest.wait`: `donePeerWait()` after `waitForResponse` returns, which decrements `c.peerWaits[seq]` under `notifyMu`. A request that recorded nothing gets a no-op func. |
| `GetsResponse`, `SeesCtxDone`, `CtxBranchChecksDone`, `SeesDisconnect`, `CleansUp` | `waitForResponse`. `CleansUp` is `cleanupPending`. Both disconnect branches check `pr.ch` before cleanup. `GetsResponse` consumes a buffered response on either path. |
| `EntersBarrier` | `waitNotifications`. `waitNotificationsUpTo` (called in `sentRequest.wait`) calls it with `stopAtPeerWait` true for the ctx of a running handler of a request from the peer (`runningRequestHandler`, `InCall`) and false for any other ctx. When the handler has returned by the end of that wait, it waits again with false. `InCall`'s handler waits for `InCall`, so the model leaves out that second wait. `waitInboundBarrier` calls it with true. `WaitsForBarrier` decides whether a `SendRequest` caller waits. A request from the peer always reaches this step, and `InboundWaits` sets its target. Return for target 0, else lock, cap the target at `h.seq-1` for the ctx of this connection's running handler (`CappedTarget`), and start the ctx waker. |
| `BarrierLoop` | `waitNotifications`: the loop condition `completedNotificationSeq < target`, and with `stopAtPeerWait` also `!(c.peerWaits[c.completedNotificationSeq+1] > 0)` (`StopsAtPeerWait`). |
| `BarrierChecksDone` | `waitNotifications`: `select { case <-disconnected: ... default: }`. `BarrierDone` uses `c.Done()` for `InReq` and `InCall` (both stop at peer waits), and `c.inboundCtx.Done()` after drain for the other callers. |
| `BarrierChecksCtxOrWaits` | `waitNotifications`: the `ctx.Done()` select, then `notifyCond.Wait()`, which releases the lock and sleeps in one step. |
| `BarrierRelocks` | `waitNotifications`: `Wait()` returns after a broadcast and takes the lock again. |
| `CtxWakerFires`, `CtxWakerStops` | `waitNotifications`: the goroutine that broadcasts on `ctx.Done()` or the selected disconnect signal. |
| `ConnWatcherFires` | `NewConnection`: the goroutine that broadcasts on `c.ctx.Done()`. |
| `DrainStarts` | `waitForNotificationDrain`: return for target 0, else lock and start the timeout waker. |
| `DrainLoop` | `waitForNotificationDrain`: the loop condition. |
| `DrainChecksTimeoutOrWaits` | `waitForNotificationDrain`: `if ctx.Err() != nil { return }`, then `notifyCond.Wait()`. |
| `DrainRelocks` | `waitForNotificationDrain`: `Wait()` returns and takes the lock again. |
| `DrainWakerFires`, `DrainWakerStops` | `waitForNotificationDrain`: the goroutine that broadcasts on the timeout. |
| `DrainTimerFires` | `waitForNotificationDrain`: `context.WithTimeout`, with `notificationQueueDrainTimeout` (5 s). |
| `InboundCancel` | `shutdownReceive`: `c.inboundCancel(cause)`. |
| `AppCancelsCtx` | The caller's ctx ends. No fairness. |
| `PeerSendsInReq`, `PeerCancelsInReq` | The peer writes a request or a `$/cancel_request` for it. No fairness, except that `PeerSendsSpec` (deep-peer-wait.cfg) makes the peer send its request in the end. With `PeerNeedsInboundAnswer`, the peer answers the nested request only after our reply to its request. |
| `RecvRequest` | `receive`, the branch for a request. First, a request that the connection cannot hold (`c.budget.holdRequest`) is skipped: `queueRejection` hands its `-32603` reply to `writeRejections` with a non-blocking send, or `receive` closes the connection through `shutdownReceive(errRejectionQueueOverflow)` when the queue is full, as at `RecvEOF`. Either way it reads no watermark, starts no goroutine and touches no barrier state, so the model leaves it out (the peer did not send it). `receive` itself writes nothing to the peer, so the model's `receive` never waits for the peer to read. Then the watermark under `notifyMu`, `c.inflight[idKey] = cancel` under `c.mu`, the proxy's `requestArrived` hook when set, then `go func`. The hook takes only the proxy's own lock, and the func that it returns runs last in the goroutine's defer. Neither touches barrier state. The goroutine runs the caller actions above, from `EntersBarrier`, with its `reqCtx`. `reqCtx` derives from `c.ctx`, so a disconnect cancels it, and it carries no `handlingNotification`, so the cap does not apply. It carries a `handlingRequest` value, which `waitNotificationsUpTo` reads. |
| `RecvCancel` | `receive`, `cancelRequestParams`, and `handleCancelRequest`: a plain `$/cancel_request`, or one that the proxy's `wrappedCancel` hook finds in a `proxy/successor` notification, then look up `c.inflight[idKey]` under `c.mu`, then `cancel(context.Canceled)`. |
| `InAfterBarrier` | `receive`, and `waitInboundBarrier`: the wait's error, else the cancel error when `context.Cause(ctx)` is set, else nil. |
| `InChecksDone` | `receive`: `select { case <-c.Done(): c.handleInbound(reqCtx, m) ... default: }`, else `c.sendInboundRequestError(m, toReqErr(err))` (`sendInboundRequestError`). The deferred `delete(c.inflight, idKey)` and `c.budget.releaseRequest(size)` run after the reply. The model folds it into the reply step. |
| `InHandlerStarts` | `receive`: `c.handleInbound(reqCtx, m)` after a nil error. A `$/cancel_request` or `EndsPeerWait` can run between `InAfterBarrier` and this step. |
| `InHandlerCalls` | `handleInbound`: with `InReqCalls`, the request handler calls `SendRequest` with its `reqCtx`, as a `session/prompt` handler calls `session/request_permission`. That request (`InCall`) runs the caller actions above, from `SendsRequest`. The handler waits for it, so `runningRequestHandler` is true for it. |
| `InHandlerReturns` | `handleInbound`: the request handler returns, after `InCall` returns with `InReqCalls`, and the reply goes out. The model gives request handlers fairness. |

## Facts that check.sh reads

Each fact sets one model constant. The last column is the result of setting the fact to its broken value at the sync commit, which shows that each property can fail. A fact that names a position reads TRUE only for that exact code. `WaitErrorReplies` needs the whole wait-error branch of the `InChecksDone` row, comment lines aside: the `c.Done()` case that starts the handler and returns, an empty `default`, the reply, a `return` right after it, and the handler call after the branch. Dropping that `return`, or swapping what the two branches do, makes it FALSE.

| Fact | Code at the sync commit | Broken value makes this fail |
| --- | --- | --- |
| `WaitsForBarrier` | `sentRequest.wait`, where `SendRequest` and `SendRequestNoResult` wait, calls `waitNotificationsUpTo(ctx, resp.notificationWatermark)`, which calls `waitNotifications(ctx, target, ...)` | `BarrierHolds` in barrier.cfg (the bug of #5) |
| `WatermarkSource` | `handleResponse`: `watermark := c.lastEnqueuedNotificationSeq` | `BarrierHolds` in barrier.cfg (with `completedNotificationSeq`) |
| `CompletesAfterHandler` | `processNotifications`: `handleInbound` before `completedNotificationSeq = queued.seq` | `InboundCtxOutlivesDrain` in barrier.cfg |
| `WorkerBroadcasts` | `processNotifications`: `Broadcast` after the count | `ResponseReturnsCaller` in barrier.cfg |
| `RollsBackOnOverflow` | `receive`: `lastEnqueuedNotificationSeq--` | `NoDeadlock` in barrier.cfg: the drain waits for a notification that was never queued |
| `DrainBeforeInboundCancel` | `shutdownReceive`: `c.waitForNotificationDrain(finalEnqueuedSeq, notificationQueueDrainTimeout)` before `c.inboundCancel(cause)` | `InboundCtxOutlivesDrain` in barrier.cfg |
| `CtxWakerSpawned` | `waitNotifications`: the `go func() {` that calls `c.notifyCond.Broadcast()` on `ctx.Done()` or the selected disconnect signal, started before the wait loop | `CancelReturnsCaller` in slow-handler.cfg |
| `ConnDoneWaker` | `NewConnection`: the `go func() {` that calls `c.notifyCond.Broadcast()` after `<-c.ctx.Done()` | The per-wait disconnect waker also wakes inbound waiters. |
| `DrainTimerWaker` | `waitForNotificationDrain`: the `go func() {` that calls `c.notifyCond.Broadcast()` when the timeout fires, started before the wait loop | `ShutdownCompletes` in drain-timeout.cfg |
| `WaitChecksDisconnect` | `waitNotifications`: `case <-disconnected:` before the loop's `case <-ctx.Done():` | `DisconnectReturnsCaller` in drain-timeout.cfg |
| `DrainChecksTimeout` | `waitForNotificationDrain`: `if ctx.Err() != nil {` before `Wait()` | `ShutdownCompletes` in drain-timeout.cfg |
| `InboundWaits` | `receive`: `watermark := c.lastEnqueuedNotificationSeq`, and `if err := c.waitInboundBarrier(reqCtx, watermark); err != nil {` | `InboundHandlerAfterNotes` in inbound-request.cfg: the permission prompt shows before its tool call |
| `RequestCtxStopsAtPeerWait` | `waitNotificationsUpTo`: `waitNotifications(ctx, target, true)` when `c.runningRequestHandler(ctx)` holds before and after it, else `waitNotifications(ctx, target, false)`. `runningRequestHandler` reads the `handlingRequest` value of ctx, which `receive` puts on `reqCtx` and passes to the handler, and finds its arrival in `c.inflightArrivals`, and the loop checks `c.peerWaits[c.completedNotificationSeq+1]` | `ResponseReturnsCaller` in inbound-call-peer.cfg: the request handler's request, the notification handler and the peer wait for each other (#72 item 3) |
| `InboundStopsAtPeerWait` | `waitInboundBarrier` calls `waitNotifications(ctx, watermark, true)`, and the loop checks `c.peerWaits[c.completedNotificationSeq+1]` | `InboundRequestAnswered` in inbound-nested-peer.cfg: the handler and the peer's request wait for each other |
| `PeerWaitCounts` | `startPeerWait`: `c.peerWaits[seq]++`, with `startPeerWait(ctx)` before `waitForResponse` in `sentRequest.wait` | `InboundRequestAnswered` in inbound-nested-peer.cfg |
| `PeerWaitBroadcasts` | `startPeerWait`: `Broadcast` after the count | `InboundRequestAnswered` in inbound-nested-peer.cfg: a request that already sleeps never sees the count |
| `PeerWaitEnds` | `startPeerWait`: the decrement, with `donePeerWait()` after `waitForResponse` in `sentRequest.wait` | `InboundHandlerAfterNotes` in inbound-nested.cfg: a request starts after the handler's request returned, while the handler still runs |
| `PostWaitChecksCtx` | `waitInboundBarrier`: `if cause := context.Cause(ctx); cause != nil {` after the wait, and `return toReqErr(cause)` on the next line | `CancelBeforeCheckSkipsHandler` in inbound-request.cfg: a `$/cancel_request` that lands as the wait clears still runs the handler |
| `WaitErrorReplies` | `receive`: `c.sendInboundRequestError(m, toReqErr(err))` after a wait error while connected | `CancelBeforeCheckSkipsHandler` in inbound-request.cfg: a `$/cancel_request` starts the handler with the ended ctx |
| `HandlerCtxCapsWait` | `processNotifications` passes `handlerCtx`, and `waitNotifications` sets `target = min(target, h.seq-1)` before the loop | `ResponseReturnsCaller` in nested-handler.cfg: a handler's request on the same connection never returns, and the client handles no later notification |

`check.sh` also refuses to run (DRIFT, exit 2) when the code no longer has the shape that the model assumes: one `receive` goroutine, one `processNotifications` goroutine, handlers that get `c.inboundCtx` or a `handlerCtx` made from it, handlers and responses handled inline, and a non-blocking queue send. A `receive` that waits other than with `waitInboundBarrier`, a new form of the cap in `waitNotifications`, a `waitNotificationsUpTo` that calls `waitNotifications` other than with `false` alone or in the `runningRequestHandler` form, a `runningRequestHandler` that does not read the `handlingRequest` value and look up `c.inflightArrivals`, and a `startPeerWait` that does not find the running handler with `notificationSeq(ctx)` are DRIFT too. So are a request over the limits that `receive` rejects, or closes the connection on, after it reads the watermark, and a notification over the byte budget that closes the connection after `receive` numbers it: the model has no action for either. So are a write to the peer in the read loop of `receive` (`c.sendMessage(`, `c.writeLine(`, `c.sendInboundRequestError(&msg`) and a `queueRejection` without its non-blocking send, because the model's `receive` never waits for the peer to read.

## Bounds and assumptions

State counts below are from the pre-EOF model at `3527267`; see the current TLC output for this run.

- barrier.cfg: 3 notifications, queue capacity 2, one app caller, ctx cancel and EOF allowed, 48,455 states.
- slow-handler.cfg: 2 notifications, plain and slow handlers, no drain timeout, 36,602 states.
- drain-timeout.cfg: as slow-handler, and the timeout fires in the end, 83,448 states.
- nested-handler.cfg: 2 notifications, one of them with a handler that calls a request with its ctx. The peer answers that request in the end, or closes (`NestedSpec`). 183,065 states.
- deep-two-callers.cfg (`--deep`): 2 notifications, two app callers, 1,127,364 states.
- deep-peer-wait.cfg (`--deep`): as inbound-call-peer, and the peer can send `$/cancel_request`, and one app caller calls at any time. The peer sends its request in the end, or closes (`PeerSendsSpec`). Without that, a peer that answers the handler's request only after our reply can also never send its request: it then never answers, and the app caller waits for the handler as it waits on a slow handler. 1,113,727 states.
- inbound-request.cfg: 2 notifications, one request from the peer, `$/cancel_request` and EOF allowed, no app caller, 19,895 states.
- inbound-slow-handler.cfg: as inbound-request, with plain and slow handlers, 51,756 states.
- inbound-nested.cfg: 2 notifications, plain and nested handlers, one request from the peer, a peer that answers the nested request in the end (`NestedSpec`), 102,633 states.
- inbound-nested-peer.cfg: 1 notification with a nested handler, one request from the peer, and a peer that answers the nested request only after our reply (`NestedSpec`), 5,386 states.
- inbound-call.cfg: as inbound-nested, and the handler of the request from the peer makes a request with its ctx (`InReqCalls`). The peer answers both requests in the end (`NestedSpec`) and does not close. 11,957 states.
- inbound-call-peer.cfg: as inbound-nested-peer, and the handler of the request from the peer makes a request with its ctx before it replies. The peer answers that request in the end (`NestedSpec`), and can close. 17,124 states.

- The real queue holds `WithMaxQueuedNotifications` notifications (1024 by default, `defaultMaxQueuedNotifications` in `limits.go`). The model uses 2, and overflow takes the same code path. The byte budget (`WithByteBudget`) closes the connection on the same path, and the model does not count bytes. A full rejection queue closes it before the request reads the watermark, through the `shutdownReceive` of `RecvEOF`. The rejection queue holds `maxQueuedRejections` (`limits.go`). `fingerprint.txt` records both constants, so a new capacity reports STALE.
- Time is not modeled. "5 s" means "in the end", and fairness gives each goroutine its turn.
- Mutexes, channels and `sync.Cond` act as the Go documentation says. `Wait` has no spurious wakeups.
- A nested handler makes one request. Only that request counts in `c.peerWaits`.
- With `InReqCalls`, there is one request from the peer, and its handler makes one request (`InCall`) with its `reqCtx` before it replies, also when it starts after a disconnect. The model has no ctx that outlives the request handler, such as one from `context.WithoutCancel`. It gets the full wait, also when the handler returns during that wait. `TestConnection_RequestHandlerCtxGetsFullWaitAfterHandlerReturns` and `TestConnection_RequestHandlerCtxGetsFullWaitWhenHandlerReturnsDuringWait` cover it.
- A request from a handler uses that handler's ctx. The model has one connection, and it does not model a ctx that another connection's handler passes in, a ctx that outlives its handler, or a request from a handler with an unrelated ctx. `TestSendRequest_WithOtherHandlerCtxWaitsForPreResponseNotification` covers the first two. Both keep the full wait. The `SendRequest` doc comment says that the third waits for the handler that made it.

Not covered: a goroutine other than the handler that makes a request with a running handler's ctx (the code caps its wait too, by design, and the `SendRequest` doc comment says so), JSON parsing, request ID canonicalization (`canonicalJSONRPCIDKey`), request IDs (`prepareRequest`), the error that `toReqErr` in `errors.go` builds, the `$/cancel_request` that we send (`sendCancelRequests`), `sendMessage` (the model takes every write as done, and write errors are not modeled), a request id that the peer reuses while its first request is still in `c.inflight`, a request handler that makes more than one request, or one with a ctx that does not derive from its `reqCtx` (it then gets the full wait), the arrival bookkeeping (`inflightArrivals`, which `runningRequestHandler` reads and the model takes as true for `InCall`, `oldestInflightArrival` and the arrival in the `handlingRequest` and `handlingNotification` ctx values), and the generated handlers in `agent_gen.go` and `client_gen.go`, such as the `sessionCancels` map and the session/cancel markers in `agent.go`, which `verify-session-cancel` checks, and the proxy role's order of forwards (`forwardOrder` in `proxy.go`). Its waits run in handler code, before `sendRequest` and before a handler returns, through the hooks that touch no barrier state, and `proxy_order_test.go` covers them. A pass covers the model within these bounds, not the whole SDK.

## Files

- `NotificationBarrier.tla`: the model and the properties.
- `barrier.cfg`, `slow-handler.cfg`, `drain-timeout.cfg`, `nested-handler.cfg`, `inbound-request.cfg`, `inbound-slow-handler.cfg`, `inbound-nested.cfg`, `inbound-nested-peer.cfg`, `inbound-call.cfg`, `inbound-call-peer.cfg`: the configs that `check.sh` runs. `deep-two-callers.cfg` and `deep-peer-wait.cfg` run with `--deep`.
- `chart.cfg`: a small config for a `/statechart` chart. `check.sh` does not run it. Append `facts.cfg` from a `check.sh` output folder to it before you use it.
- `statechart-view.mjs`: labels for `/statechart`.
- `check.sh`: reads the facts, runs TLC, compares `fingerprint.txt`.
- `fingerprint.txt`: sha256 of each covered function and constant at the sync commit.

## Coverage record

- File: `connection.go`.
- Functions: `NewConnection`, `receive`, `cancelRequestParams`, `handleCancelRequest`, `shutdownReceive`, `processNotifications`, `handleResponse`, `SendRequest`, `SendRequestNoResult`, `sendRequest`, `sentRequest.wait`, `waitForResponse`, `waitNotificationsUpTo`, `waitNotifications`, `waitInboundBarrier`, `startPeerWait`, `waitForNotificationDrain`, and the helpers that the model relies on: `notificationSeq`, `runningRequestHandler`, `handleInbound`, `sendInboundRequestError`, `queueRejection`, `cleanupPending` and `Done`.
- Constants: `defaultMaxQueuedNotifications` (`limits.go`, the default queue capacity that `QueueCap` bounds), `maxQueuedRejections` (`limits.go`, the capacity of the rejection queue) and `notificationQueueDrainTimeout` (`connection.go`).
- Sync commit: the last commit that changed `fingerprint.txt`, which `git log -1 --format=%H -- .agents/skills/verify-notification-barrier/fingerprint.txt` prints. The model was last confirmed to describe these functions at that commit. A squash merge keeps the rule true, because the merged commit changes `fingerprint.txt` too.
- To see what changed since then: `git diff "$(git log -1 --format=%H -- .agents/skills/verify-notification-barrier/fingerprint.txt)" -- connection.go`. `check.sh` exit 3 names the changed functions and constants.
