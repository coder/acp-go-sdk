#!/usr/bin/env bash
# Model-check the notification barrier in connection.go with TLC.
#
#   check.sh [--deep] [--out DIR]   run the checks, keep TLC output in DIR
#   check.sh --update-fingerprint   record the covered code as synced
#
# Exit codes:
#   0  every config passed and the covered code matches
#      fingerprint.txt
#   1  a property failed: read the TLC output named in the summary
#   2  setup or drift error: a tool is missing, or check.sh cannot find a
#      line of connection.go that the model depends on
#   3  every config passed, but covered code changed since the sync
#      commit: review the mapping in SKILL.md
set -euo pipefail
# shellcheck disable=SC2329 # called by the ERR trap
on_err() {
	local rc=$?
	[ "$rc" = 2 ] || echo "check.sh: unexpected failure (exit $rc) near line $1" >&2
	exit 2
}
trap 'on_err $LINENO' ERR

SKILL_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$SKILL_DIR/../../.." && pwd)
SRC=$REPO/connection.go
SPEC=NotificationBarrier

# TLC 1.7.4 is the last immutable TLA+ release.
TLA_VERSION=1.7.4
TLA_SHA256=936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88
TLA_URL=https://github.com/tlaplus/tlaplus/releases/download/v$TLA_VERSION/tla2tools.jar

# Every config must pass.
CONFIGS=(barrier.cfg slow-handler.cfg drain-timeout.cfg nested-handler.cfg
	inbound-request.cfg inbound-slow-handler.cfg inbound-nested.cfg inbound-nested-peer.cfg
	inbound-call.cfg inbound-call-peer.cfg)
DEEP_CONFIGS=(deep-two-callers.cfg deep-peer-wait.cfg)

COVERED=(
	"func NewConnection("
	"func (c *Connection) receive("
	"func (c *Connection) cancelRequestParams("
	"func (c *Connection) handleCancelRequest("
	"func (c *Connection) shutdownReceive("
	"func (c *Connection) processNotifications("
	"func (c *Connection) handleResponse("
	"func SendRequest[T any](c *Connection,"
	"func (c *Connection) SendRequestNoResult("
	"func (c *Connection) sendRequest("
	"func (r *sentRequest) wait("
	"func (c *Connection) waitForResponse("
	"func (c *Connection) waitNotificationsUpTo("
	"func (c *Connection) runningRequestHandler("
	"func (c *Connection) waitNotifications("
	"func (c *Connection) startPeerWait("
	"func (c *Connection) waitInboundBarrier("
	"func (c *Connection) notificationSeq("
	"func (c *Connection) handleInbound("
	"func (c *Connection) sendInboundRequestError("
	"func (c *Connection) queueRejection("
	"func (c *Connection) cleanupPending("
	"func (c *Connection) Done("
	"func (c *Connection) waitForNotificationDrain("
)
# Constants that no covered function holds: the default notification queue
# capacity, which the model bounds at QueueCap, the drain timeout, and the
# capacity of the rejection queue that receive sends to without blocking.
COVERED_CONSTS=(defaultMaxQueuedNotifications notificationQueueDrainTimeout maxQueuedRejections)
# Files that declare them.
CONST_SRCS=("$SRC" "$REPO/limits.go")

die() {
	echo "check.sh: $*" >&2
	exit 2
}

drift() {
	echo "DRIFT: $*" >&2
	echo "The model no longer matches connection.go. Re-read the mapping in SKILL.md." >&2
	exit 2
}

# body SIGNATURE: print a top-level Go func from its signature line to its
# closing brace (gofmt puts it alone in column 1).
body() {
	SIG="$1" awk 'index($0, ENVIRON["SIG"]) == 1 { on = 1 } on { print } on && /^}$/ { exit }' "$SRC"
}

need_body() {
	local b
	b=$(body "$1")
	[ -n "$b" ] || drift "function not found: $1"
	printf '%s\n' "$b"
}

# need_const NAME: print the declaration of the constant NAME as "NAME = value",
# alone or in a const block, with gofmt's alignment squeezed out.
need_const() {
	local l
	l=$(NAME="$1" awk '{ sub(/^[ \t]*const[ \t]+/, ""); $1 = $1 } $1 == ENVIRON["NAME"] && $2 == "="' "${CONST_SRCS[@]}")
	[ "$(grep -c . <<<"$l")" = 1 ] || drift "constant not found once: $1"
	printf '%s\n' "$l"
}

has() { grep -Fq -- "$2" <<<"$1"; }
# code_from BODY TEXT N: the first N code lines of BODY from the first line
# that holds TEXT, with indentation and comment-only lines dropped.
code_from() {
	TEXT="$2" N="$3" awk '!on && index($0, ENVIRON["TEXT"]) { on = 1 }
		on { sub(/^[ \t]+/, "") }
		on && !/^\/\// && n < ENVIRON["N"] + 0 { print; n++ }' <<<"$1"
}
line_of() { { grep -Fn -- "$2" <<<"$1" || true; } | head -n 1 | cut -d: -f1; }
count() { grep -Fc -- "$2" <<<"$1" || true; }

# fingerprint: one sha256 per covered function and constant. A lookup that
# fails exits 2: inside $(...) its DRIFT exit ends only the subshell, so each
# lookup checks its own status (pipefail carries need_*'s through sha256sum).
fingerprint() {
	local sig h
	for sig in "${COVERED[@]}"; do
		h=$(need_body "$sig" | sha256sum | cut -d' ' -f1) || exit 2
		printf '%s  %s\n' "$h" "$sig"
	done
	for sig in "${COVERED_CONSTS[@]}"; do
		h=$(need_const "$sig" | sha256sum | cut -d' ' -f1) || exit 2
		printf '%s  %s\n' "$h" "$sig"
	done
}

[ -f "$SRC" ] || die "missing $SRC"

# Read every covered function and constant before anything else, so that a
# missing one exits 2 here, before the file is written and before TLC runs.
FINGERPRINT=$(fingerprint)

if [ "${1:-}" = "--update-fingerprint" ]; then
	printf '%s\n' "$FINGERPRINT" >"$SKILL_DIR/fingerprint.txt"
	echo "wrote $SKILL_DIR/fingerprint.txt"
	echo "Commit it with the model change. That commit becomes the sync commit."
	exit 0
fi

DEEP=0
OUT=""
while [ $# -gt 0 ]; do
	case "$1" in
	--deep) DEEP=1 ;;
	--out)
		shift
		OUT=${1:?--out needs a directory}
		;;
	*) die "unknown argument: $1" ;;
	esac
	shift
done
[ -n "$OUT" ] || OUT=$(mktemp -d "${TMPDIR:-/tmp}/acp-barrier-tlc.XXXXXX")
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

# ---- Read the facts that the model depends on from connection.go ----------

B_new=$(need_body "func NewConnection(")
B_recv=$(need_body "func (c *Connection) receive(")
B_shut=$(need_body "func (c *Connection) shutdownReceive(")
B_proc=$(need_body "func (c *Connection) processNotifications(")
B_resp=$(need_body "func (c *Connection) handleResponse(")
B_send=$(need_body "func SendRequest[T any](c *Connection,")
B_sendnr=$(need_body "func (c *Connection) SendRequestNoResult(")
B_sent=$(need_body "func (r *sentRequest) wait(")
B_upto=$(need_body "func (c *Connection) waitNotificationsUpTo(")
B_running=$(need_body "func (c *Connection) runningRequestHandler(")
B_wait=$(need_body "func (c *Connection) waitNotifications(")
B_peer=$(need_body "func (c *Connection) startPeerWait(")
B_inb=$(need_body "func (c *Connection) waitInboundBarrier(")
B_drain=$(need_body "func (c *Connection) waitForNotificationDrain(")
B_queue=$(need_body "func (c *Connection) queueRejection(")

# Shape the model assumes. A change here needs a new model, not a flag.
B_waitresp=$(need_body "func (c *Connection) waitForResponse(")
[ "$(code_from "$B_waitresp" 'atDisconnect := func()' 6)" = 'atDisconnect := func() (responseEnvelope, error) {
select {
case resp := <-pr.ch:
return resp, nil
default:
c.cleanupPending(idKey)' ] && [ "$(count "$B_waitresp" 'return atDisconnect()')" = 2 ] ||
	drift "waitForResponse no longer checks for a buffered response on both disconnect paths"
[ "$(code_from "$B_wait" 'disconnected := ' 4)" = 'disconnected := c.inboundCtx.Done()
if stopAtPeerWait {
disconnected = c.Done()
}' ] || drift "waitNotifications selects its disconnect signal in a new way"
[ "$(code_from "$B_wait" 'go func() {' 4)" = 'go func() {
select {
case <-ctx.Done():
case <-disconnected:' ] || drift "waitNotifications wakes on different signals"
[ "$(count "$B_new" "go c.receive()")" = 1 ] || drift "NewConnection must start receive() once"
[ "$(count "$B_new" "go c.processNotifications()")" = 1 ] ||
	drift "NewConnection must start one processNotifications() worker"
# Handlers get c.inboundCtx, or handlerCtx, which adds the notification to it.
HANDLER_CTX="handlerCtx := context.WithValue(c.inboundCtx, handlingNotificationKey{}, handlingNotification{conn: c, seq: queued.seq, arrival: queued.arrival})"
if has "$B_proc" "c.handleInbound(handlerCtx, queued.msg)" && has "$B_proc" "$HANDLER_CTX"; then
	HANDLE_CALL="c.handleInbound(handlerCtx, queued.msg)"
elif has "$B_proc" "c.handleInbound(c.inboundCtx, queued.msg)"; then
	HANDLE_CALL="c.handleInbound(c.inboundCtx, queued.msg)"
else
	drift "processNotifications no longer calls handleInbound with c.inboundCtx or handlerCtx"
fi
! has "$B_proc" "go c.handleInbound" || drift "processNotifications runs handlers concurrently"
has "$B_recv" "c.handleResponse(&msg)" || drift "receive() no longer calls handleResponse(&msg)"
! has "$B_recv" "go c.handleResponse" || drift "receive() handles responses concurrently"
has "$B_recv" "case c.notificationQueue <- queuedNotification{seq: seq, arrival: c.inboundMessages, msg: &m, size: size}:" ||
	drift "receive() no longer queues notifications with a non-blocking send"
has "$B_recv" "c.lastEnqueuedNotificationSeq++" || drift "receive() no longer numbers notifications"
# The model lets receive read whenever the peer sends, so the read loop must
# never wait for the peer to read: it writes nothing itself (its request
# goroutines do), and queueRejection hands each rejection to writeRejections
# with a non-blocking send.
for w in "c.sendMessage(" "c.writeLine(" "c.sendInboundRequestError(&msg"; do
	! has "$B_recv" "$w" || drift "receive() writes to the peer ($w), so it can wait for the peer to read"
done
has "$B_queue" "case c.rejections <- line:" && has "$B_queue" "default:" ||
	drift "queueRejection no longer queues with a non-blocking send"
# The limits on what the connection holds from the peer act before a message
# touches barrier state, so the model needs no action for them. A request that
# does not fit queues its reply, or closes the connection when the queue is
# full, before it reads the watermark, and it never starts a goroutine. A
# notification that does not fit closes the connection before it is numbered:
# the overflow path without the rollback.
l_hold_req=$(line_of "$B_recv" "if rejection := c.budget.holdRequest(size); rejection != nil {")
l_reject=$(line_of "$B_recv" "if !c.queueRejection(&msg, rejection) {")
l_reject_close=$(line_of "$B_recv" "c.shutdownReceive(errRejectionQueueOverflow)")
l_watermark=$(line_of "$B_recv" "watermark := c.lastEnqueuedNotificationSeq")
l_hold_note=$(line_of "$B_recv" "if !c.budget.holdNotification(size) {")
l_budget_close=$(line_of "$B_recv" "c.shutdownReceive(errByteBudgetExceeded)")
l_number=$(line_of "$B_recv" "c.lastEnqueuedNotificationSeq++")
{ [ -n "$l_hold_req" ] && [ -n "$l_reject" ] && [ -n "$l_reject_close" ] && [ -n "$l_watermark" ] &&
	[ "$l_hold_req" -lt "$l_reject" ] && [ "$l_reject" -lt "$l_reject_close" ] &&
	[ "$l_reject_close" -lt "$l_watermark" ]; } ||
	drift "receive() no longer rejects a request that it cannot hold before the request reads the watermark"
{ [ -n "$l_hold_note" ] && [ -n "$l_budget_close" ] && [ -n "$l_number" ] &&
	[ "$l_hold_note" -lt "$l_budget_close" ] && [ "$l_budget_close" -lt "$l_number" ]; } ||
	drift "receive() no longer closes on a notification over the byte budget before it numbers the notification"

# The wait loop, with or without the release while the running handler waits
# on the peer.
FOR_PLAIN="for c.completedNotificationSeq < target {"
FOR_PEER="for c.completedNotificationSeq < target && !(stopAtPeerWait && c.peerWaits[c.completedNotificationSeq+1] > 0) {"
if has "$B_wait" "$FOR_PEER"; then
	FOR_WAIT=$FOR_PEER
	LoopStopsAtPeerWait=TRUE
elif has "$B_wait" "$FOR_PLAIN"; then
	FOR_WAIT=$FOR_PLAIN
	LoopStopsAtPeerWait=FALSE
else
	drift "waitNotifications no longer loops on completedNotificationSeq < target"
fi

WAIT_CALL="if err := c.waitNotificationsUpTo(ctx, resp.notificationWatermark); err != nil {"
barrier_fact() {
	if has "$1" "$WAIT_CALL"; then
		echo TRUE
	elif has "$1" "waitNotificationsUpTo"; then
		drift "$2 calls waitNotificationsUpTo in a new form"
	else
		echo FALSE
	fi
}
# SendRequest and SendRequestNoResult write the request with sendRequest and
# then wait in sentRequest.wait, so the facts of their wait come from wait.
for fn in SendRequest SendRequestNoResult; do
	b=$B_send
	[ "$fn" = SendRequest ] || b=$B_sendnr
	l_sreq=$(line_of "$b" "sent, err := c.sendRequest(method, params, nil)")
	l_swait=$(line_of "$b" "sent.wait(ctx)")
	{ [ -n "$l_sreq" ] && [ -n "$l_swait" ] && [ "$l_sreq" -lt "$l_swait" ]; } ||
		drift "$fn no longer writes with sendRequest and then waits with sentRequest.wait"
done
WaitsForBarrier=$(barrier_fact "$B_sent" sentRequest.wait)

if has "$B_resp" "watermark := c.lastEnqueuedNotificationSeq"; then
	WatermarkSource='"enqueued"'
elif has "$B_resp" "watermark := c.completedNotificationSeq"; then
	WatermarkSource='"completed"'
else
	drift "handleResponse sets the watermark in a new way"
fi

l_handle=$(line_of "$B_proc" "$HANDLE_CALL")
l_complete=$(line_of "$B_proc" "c.completedNotificationSeq = queued.seq")
[ -n "$l_complete" ] || drift "processNotifications no longer sets completedNotificationSeq = queued.seq"
if [ "$l_handle" -lt "$l_complete" ]; then CompletesAfterHandler=TRUE; else CompletesAfterHandler=FALSE; fi

l_bc=$(line_of "$B_proc" "c.notifyCond.Broadcast()")
if [ -n "$l_bc" ] && [ "$l_bc" -gt "$l_complete" ]; then WorkerBroadcasts=TRUE; else WorkerBroadcasts=FALSE; fi

# A broadcaster goroutine started before the wait loop.
waker_fact() {
	local go_l bc_l for_l
	for_l=$(line_of "$1" "$3")
	[ -n "$for_l" ] || drift "$2 no longer loops on completedNotificationSeq < target"
	go_l=$(line_of "$1" "go func() {")
	bc_l=$(line_of "$1" "c.notifyCond.Broadcast()")
	if [ -n "$go_l" ] && [ -n "$bc_l" ] && [ "$go_l" -lt "$bc_l" ] && [ "$bc_l" -lt "$for_l" ]; then
		echo TRUE
	else
		echo FALSE
	fi
}
CtxWakerSpawned=$(waker_fact "$B_wait" waitNotifications "$FOR_WAIT")
DrainTimerWaker=$(waker_fact "$B_drain" waitForNotificationDrain "$FOR_PLAIN")

l_done=$(line_of "$B_new" "<-c.ctx.Done()")
l_newbc=$(line_of "$B_new" "c.notifyCond.Broadcast()")
if [ -n "$l_done" ] && [ -n "$l_newbc" ] && [ "$l_done" -lt "$l_newbc" ]; then
	ConnDoneWaker=TRUE
else
	ConnDoneWaker=FALSE
fi

l_cancel=$(line_of "$B_shut" "c.inboundCancel(cause)")
[ -n "$l_cancel" ] || drift "shutdownReceive no longer calls c.inboundCancel(cause)"
l_drain=$(line_of "$B_shut" "c.waitForNotificationDrain(finalEnqueuedSeq, notificationQueueDrainTimeout)")
if [ -n "$l_drain" ] && [ "$l_drain" -lt "$l_cancel" ]; then
	DrainBeforeInboundCancel=TRUE
else
	DrainBeforeInboundCancel=FALSE
fi

if has "$B_recv" "c.lastEnqueuedNotificationSeq--"; then RollsBackOnOverflow=TRUE; else RollsBackOnOverflow=FALSE; fi

# An inbound request goroutine waits for the notifications that receive()
# had queued when the request arrived.
# With stopAtPeerWait, it also starts while the running notification
# handler waits on the peer. waitInboundBarrier then turns an ended ctx into
# the cancel error.
IN_BARRIER="if err := c.waitInboundBarrier(reqCtx, watermark); err != nil {"
INB_WAIT="if err := c.waitNotifications(ctx, watermark, true); err != nil {"
INB_WAIT_FULL="if err := c.waitNotifications(ctx, watermark, false); err != nil {"
INB_CAUSE="if cause := context.Cause(ctx); cause != nil {"
PostWaitChecksCtx=FALSE
if has "$B_recv" "$IN_BARRIER"; then
	InboundWaits=TRUE
	if has "$B_inb" "$INB_WAIT"; then
		in_stop=TRUE
		l_iw=$(line_of "$B_inb" "$INB_WAIT")
	elif has "$B_inb" "$INB_WAIT_FULL"; then
		in_stop=FALSE
		l_iw=$(line_of "$B_inb" "$INB_WAIT_FULL")
	else
		drift "waitInboundBarrier calls waitNotifications in a new form"
	fi
	l_cause=$(line_of "$B_inb" "$INB_CAUSE")
	l_ret=$(line_of "$B_inb" "return toReqErr(cause)")
	if [ -n "$l_cause" ] && [ "$l_cause" -gt "$l_iw" ] && [ "$l_ret" = $((l_cause + 1)) ]; then
		PostWaitChecksCtx=TRUE
	fi
elif has "$B_recv" "waitNotifications" || has "$B_recv" "waitInboundBarrier"; then
	drift "receive() waits for earlier notifications in a new form"
else
	InboundWaits=FALSE
	in_stop=FALSE
fi
if [ "$InboundWaits" = TRUE ]; then
	has "$B_recv" "watermark := c.lastEnqueuedNotificationSeq" ||
		drift "receive() waits for a watermark that it no longer reads from lastEnqueuedNotificationSeq"
fi
# While connected, a wait error gets the error reply, not the handler: the
# whole branch after the wait, with the disconnect check first and a return
# right after the reply, then the handler call for a nil error.
WAIT_ERR_BRANCH="$IN_BARRIER
select {
case <-c.Done():
c.handleInbound(reqCtx, m)
return
default:
}
c.sendInboundRequestError(m, toReqErr(err))
return
}
c.handleInbound(reqCtx, m)"
if [ "$(code_from "$B_recv" "$IN_BARRIER" 11)" = "$WAIT_ERR_BRANCH" ]; then WaitErrorReplies=TRUE; else WaitErrorReplies=FALSE; fi
if [ "$in_stop" = TRUE ] && [ "$LoopStopsAtPeerWait" = TRUE ]; then
	InboundStopsAtPeerWait=TRUE
else
	InboundStopsAtPeerWait=FALSE
fi

# After its response, a request that a running request handler makes with its
# reqCtx also stops at a peer wait. That needs the handlingRequest value on
# reqCtx, the handler call with reqCtx, and waitNotificationsUpTo setting
# stopAtPeerWait while the handler's arrival is in flight, before and after the
# wait. The model's InCall runs while its handler runs, so both checks hold and
# the full wait after them never runs.
UPTO_IF="if c.runningRequestHandler(ctx) {"
UPTO_STOP="err := c.waitNotifications(ctx, target, true)"
UPTO_RECHECK="if err != nil || c.runningRequestHandler(ctx) {"
UPTO_FULL="return c.waitNotifications(ctx, target, false)"
RUNNING_CTX="h, ok := ctx.Value(handlingRequestKey{}).(handlingRequest)"
RUNNING_LOOKUP="_, running := c.inflightArrivals[h.arrival]"
REQ_CTX="reqCtx = context.WithValue(reqCtx, handlingRequestKey{}, handlingRequest{conn: c, arrival: arrival})"
if has "$B_upto" "$UPTO_IF" && has "$B_upto" "$UPTO_STOP" && has "$B_upto" "$UPTO_RECHECK" && has "$B_upto" "$UPTO_FULL"; then
	if ! has "$B_running" "$RUNNING_CTX" || ! has "$B_running" "$RUNNING_LOOKUP"; then
		drift "runningRequestHandler no longer looks up the handler's arrival in c.inflightArrivals"
	fi
	upto_stop=TRUE
elif has "$B_upto" "runningRequestHandler" || ! has "$B_upto" "$UPTO_FULL"; then
	drift "waitNotificationsUpTo calls waitNotifications in a new form"
else
	upto_stop=FALSE
fi
if [ "$upto_stop" = TRUE ] && [ "$LoopStopsAtPeerWait" = TRUE ] &&
	has "$B_recv" "$REQ_CTX" && has "$B_recv" "c.handleInbound(reqCtx, m)"; then
	RequestCtxStopsAtPeerWait=TRUE
else
	RequestCtxStopsAtPeerWait=FALSE
fi

# startPeerWait around waitForResponse, in the wait that both request
# functions share.
has "$B_peer" "seq, ok := c.notificationSeq(ctx)" ||
	drift "startPeerWait no longer finds the running handler with notificationSeq(ctx)"
peer_call_fact() {
	local start_l wfr_l done_l starts=FALSE ends=FALSE
	start_l=$(line_of "$1" "donePeerWait := c.startPeerWait(ctx)")
	wfr_l=$(line_of "$1" "resp, err := c.waitForResponse(ctx, pr, idKey)")
	done_l=$(line_of "$1" "donePeerWait()")
	[ -n "$wfr_l" ] || drift "$2 no longer calls waitForResponse(ctx, pr, idKey)"
	if [ -n "$start_l" ] && [ "$start_l" -lt "$wfr_l" ]; then starts=TRUE; fi
	if [ -n "$done_l" ] && [ "$done_l" -gt "$wfr_l" ]; then ends=TRUE; fi
	echo "$starts $ends"
}
# Assign first: a DRIFT exit inside the $(...) of a here-string is lost.
pc1=$(peer_call_fact "$B_sent" sentRequest.wait)
read -r s1 e1 <<<"$pc1"
l_inc=$(line_of "$B_peer" "c.peerWaits[seq]++")
l_pbc=$(line_of "$B_peer" "c.notifyCond.Broadcast()")
if [ -n "$l_inc" ] && [ "$s1" = TRUE ]; then PeerWaitCounts=TRUE; else PeerWaitCounts=FALSE; fi
if [ -n "$l_pbc" ] && { [ -z "$l_inc" ] || [ "$l_pbc" -gt "$l_inc" ]; }; then PeerWaitBroadcasts=TRUE; else PeerWaitBroadcasts=FALSE; fi
if has "$B_peer" "if c.peerWaits[seq]--; c.peerWaits[seq] == 0 {" && [ "$e1" = TRUE ]; then
	PeerWaitEnds=TRUE
else
	PeerWaitEnds=FALSE
fi

# loop_of BODY: the lines from the wait loop to the end of the function.
loop_of() { sed -n "/for c.completedNotificationSeq < target/,\$p" <<<"$1"; }
L_wait=$(loop_of "$B_wait")
l_cdone=$(line_of "$L_wait" "case <-disconnected:")
l_cctx=$(line_of "$L_wait" "case <-ctx.Done():")
[ -n "$l_cctx" ] || drift "the waitNotifications loop no longer selects on ctx.Done()"
if [ -n "$l_cdone" ] && [ "$l_cdone" -lt "$l_cctx" ]; then WaitChecksDisconnect=TRUE; else WaitChecksDisconnect=FALSE; fi
L_drain=$(loop_of "$B_drain")
l_err=$(line_of "$L_drain" "if ctx.Err() != nil {")
l_dwait=$(line_of "$L_drain" "c.notifyCond.Wait()")
[ -n "$l_dwait" ] || drift "the waitForNotificationDrain loop no longer waits on notifyCond"
if [ -n "$l_err" ] && [ "$l_err" -lt "$l_dwait" ]; then DrainChecksTimeout=TRUE; else DrainChecksTimeout=FALSE; fi

# The cap needs both halves: the handler ctx names the notification, and the
# wait lowers its target for that ctx before the loop.
CAP_IF="if h, ok := ctx.Value(handlingNotificationKey{}).(handlingNotification); ok && h.conn == c && c.completedNotificationSeq < h.seq {"
l_capif=$(line_of "$B_wait" "$CAP_IF")
l_cap=$(line_of "$B_wait" "target = min(target, h.seq-1)")
l_for=$(line_of "$B_wait" "$FOR_WAIT")
if [ -n "$l_capif" ] && [ -n "$l_cap" ] && [ "$l_cap" = $((l_capif + 1)) ] && [ "$l_cap" -lt "$l_for" ]; then
	caps=TRUE
elif has "$B_wait" "handlingNotification"; then
	drift "waitNotifications reads the handler ctx in a new form"
else
	caps=FALSE
fi
if [ "$caps" = TRUE ] && [ "$HANDLE_CALL" = "c.handleInbound(handlerCtx, queued.msg)" ]; then
	HandlerCtxCapsWait=TRUE
else
	HandlerCtxCapsWait=FALSE
fi

FACTS="CONSTANTS
    WaitsForBarrier = $WaitsForBarrier
    WatermarkSource = $WatermarkSource
    CompletesAfterHandler = $CompletesAfterHandler
    WorkerBroadcasts = $WorkerBroadcasts
    CtxWakerSpawned = $CtxWakerSpawned
    ConnDoneWaker = $ConnDoneWaker
    DrainBeforeInboundCancel = $DrainBeforeInboundCancel
    DrainTimerWaker = $DrainTimerWaker
    RollsBackOnOverflow = $RollsBackOnOverflow
    WaitChecksDisconnect = $WaitChecksDisconnect
    DrainChecksTimeout = $DrainChecksTimeout
    HandlerCtxCapsWait = $HandlerCtxCapsWait
    InboundWaits = $InboundWaits
    InboundStopsAtPeerWait = $InboundStopsAtPeerWait
    PeerWaitCounts = $PeerWaitCounts
    PeerWaitBroadcasts = $PeerWaitBroadcasts
    PeerWaitEnds = $PeerWaitEnds
    PostWaitChecksCtx = $PostWaitChecksCtx
    WaitErrorReplies = $WaitErrorReplies
    RequestCtxStopsAtPeerWait = $RequestCtxStopsAtPeerWait"
printf '%s\n' "$FACTS" >"$OUT/facts.cfg"
echo "Facts read from connection.go:"
sed -n '2,$p' "$OUT/facts.cfg"

# ---- TLC --------------------------------------------------------------------

JAVA=${JAVA:-java}
"$JAVA" -version >/dev/null 2>&1 || die "java not found: install Java 11 or newer, or set JAVA"

JAR=${TLA2TOOLS_JAR:-}
if [ -z "$JAR" ]; then
	CACHE=${ACP_TLA_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/acp-go-sdk-tla}
	JAR=$CACHE/tla2tools-$TLA_VERSION.jar
	if [ ! -f "$JAR" ]; then
		mkdir -p "$CACHE"
		echo "Downloading $TLA_URL"
		tmp=$(mktemp "$CACHE/tla2tools.XXXXXX")
		curl -fsSL -o "$tmp" "$TLA_URL" || {
			rm -f "$tmp"
			die "download failed: $TLA_URL"
		}
		# Check the download before it enters the cache, so that a bad file
		# never stays there.
		if ! echo "$TLA_SHA256  $tmp" | sha256sum -c --quiet - >/dev/null 2>&1; then
			rm -f "$tmp"
			die "the download from $TLA_URL is not tla2tools $TLA_VERSION (sha256 mismatch)"
		fi
		mv "$tmp" "$JAR"
	fi
fi
echo "$TLA_SHA256  $JAR" | sha256sum -c --quiet - || die "$JAR is not tla2tools $TLA_VERSION (sha256 mismatch)"

run_list=("${CONFIGS[@]}")
[ "$DEEP" = 1 ] && run_list+=("${DEEP_CONFIGS[@]}")

failed=0
broken=0
stale=0
echo
printf '%-24s %-9s %s\n' CONFIG RESULT "TLC OUTPUT"
for cfg in "${run_list[@]}"; do
	work=$(mktemp -d "${TMPDIR:-/tmp}/acp-barrier-run.XXXXXX")
	cp "$SKILL_DIR/$SPEC.tla" "$work/"
	cat "$SKILL_DIR/$cfg" "$OUT/facts.cfg" >"$work/$cfg"
	# A non-zero TLC exit is a result, not an error: "|| got=$?" keeps the
	# ERR trap from firing.
	got=0
	(cd "$work" && "$JAVA" -XX:+UseParallelGC "-Djava.io.tmpdir=$work" "-Xmx${TLC_HEAP:-4g}" -cp "$JAR" tlc2.TLC \
		-workers 1 -cleanup -metadir "$work/meta" -config "$cfg" "$SPEC.tla") >"$OUT/${cfg%.cfg}.out" 2>&1 || got=$?
	cp "$work/$cfg" "$OUT/${cfg%.cfg}.effective.cfg"
	rm -rf "$work"
	case $got in
	0) res=pass ;;
	11) res=deadlock ;;
	12) res=invariant ;;
	13) res=liveness ;;
	*) res="error($got)" ;;
	esac
	printf '%-24s %-9s %s\n' "$cfg" "$res" "$OUT/${cfg%.cfg}.out"
	case $got in
	11) echo "  rule: NoDeadlock" ;;
	12) sed -n 's/^Error: Invariant \(.*\) is violated.*/  rule: \1/p' "$OUT/${cfg%.cfg}.out" | head -n 1 ;;
	13) echo "  rule: one of the PROPERTIES in $cfg (TLC does not say which; /statechart names it)" ;;
	esac
	case $got in
	0) ;;
	11 | 12 | 13) failed=1 ;;
	*)
		echo "  TLC did not finish. Read the output: this is a model or setup error." >&2
		broken=1
		;;
	esac
done

# ---- Is the covered code still the code that was synced? -------------------

echo
# Read the code again: an edit while TLC ran means TLC checked other code.
FINGERPRINT_END=$(fingerprint)
if [ "$FINGERPRINT_END" != "$FINGERPRINT" ]; then
	echo "STALE: covered code changed while check.sh ran. Run it again."
	stale=1
elif [ ! -f "$SKILL_DIR/fingerprint.txt" ]; then
	echo "No fingerprint.txt. Run check.sh --update-fingerprint after you review the mapping."
	stale=1
elif ! diff <(printf '%s\n' "$FINGERPRINT") "$SKILL_DIR/fingerprint.txt" >"$OUT/fingerprint.diff"; then
	echo "STALE: this covered code changed since the sync commit:"
	grep '^<' "$OUT/fingerprint.diff" | sed 's/^< [0-9a-f]*  /  /'
	echo "Review the mapping in SKILL.md before you trust a pass."
	stale=1
else
	echo "Covered functions match fingerprint.txt."
fi

echo "TLC output kept in $OUT"
if [ "$broken" = 1 ]; then exit 2; fi
if [ "$failed" = 1 ]; then exit 1; fi
if [ "$stale" = 1 ]; then exit 3; fi
exit 0
