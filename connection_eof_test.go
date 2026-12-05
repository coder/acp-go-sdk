package acp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"
)

// eofPeer delivers its last frames and closes its output before the request
// writer returns. The response (if complete) and EOF are both ready to observe.
type eofPeer struct {
	output *io.PipeWriter
	frames string
	done   <-chan struct{}
}

func (p *eofPeer) Write(request []byte) (int, error) {
	if _, err := io.WriteString(p.output, p.frames); err != nil {
		return 0, err
	}
	if err := p.output.Close(); err != nil {
		return 0, err
	}
	<-p.done
	return len(request), nil
}

func connectionAtEOF(t *testing.T, frames string, handler MethodHandler, logs io.Writer) *Connection {
	t.Helper()
	r, w := io.Pipe()
	p := &eofPeer{output: w, frames: frames}
	c := NewConnection(handler, p, r)
	c.SetLogger(slog.New(slog.NewJSONHandler(logs, &slog.HandlerOptions{Level: slog.LevelError})))
	p.done = c.Done()
	t.Cleanup(func() { r.Close(); w.Close() })
	return c
}

const finalReply = `{"jsonrpc":"2.0","id":1,"result":42}` + "\n"

func TestBufferedReplyAtEOF(t *testing.T) {
	for i := 0; i < 64; i++ {
		c := connectionAtEOF(t, finalReply, nil, io.Discard)
		got, err := SendRequest[int](c, context.Background(), "example", nil)
		if got != 42 || err != nil {
			t.Fatalf("iteration %d: got %d, %v", i, got, err)
		}
	}
}

func TestReplyAtEOFWaitsForPrecedingNotification(t *testing.T) {
	for _, cancelWait := range []bool{false, true} {
		name := "drain"
		if cancelWait {
			name = "cancel"
		}
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			release := make(chan struct{})
			defer close(release)
			started := make(chan struct{})
			finished := make(chan struct{})
			c := connectionAtEOF(t, `{"jsonrpc":"2.0","method":"update"}`+"\n"+finalReply, func(context.Context, string, json.RawMessage) (any, *RequestError) {
				close(started)
				<-release
				close(finished)
				return nil, nil
			}, io.Discard)
			result := make(chan error, 1)
			go func() { result <- c.SendRequestNoResult(ctx, "example", nil) }()
			<-started
			<-c.Done()
			select {
			case err := <-result:
				t.Fatalf("returned before notification finished: %v", err)
			case <-time.After(25 * time.Millisecond):
			}
			if cancelWait {
				cancel()
			} else {
				release <- struct{}{}
			}
			select {
			case err := <-result:
				if cancelWait {
					var re *RequestError
					if !errors.As(err, &re) || re.Code != -32800 {
						t.Fatalf("expected canceled request: %v", err)
					}
					return
				}
				if err != nil {
					t.Fatal(err)
				}
				select {
				case <-finished:
				default:
					t.Fatal("notification unfinished")
				}
			case <-time.After(time.Second):
				t.Fatal("request did not return")
			}
		})
	}
}

func TestEOFWithoutCompleteReply(t *testing.T) {
	for _, frames := range []string{"", strings.TrimSuffix(finalReply, "42}\n")} {
		var logs bytes.Buffer
		c := connectionAtEOF(t, frames, nil, &logs)
		_, err := SendRequest[int](c, context.Background(), "example", nil)
		var re *RequestError
		if !errors.As(err, &re) || re.Code != -32603 {
			t.Fatalf("expected disconnect for %q, got %v", frames, err)
		}
		if frames == "" {
			if logs.Len() > 0 {
				t.Fatal(logs.String())
			}
		} else {
			var diagnostic struct{ Raw string }
			if err := json.Unmarshal(logs.Bytes(), &diagnostic); err != nil || diagnostic.Raw != frames {
				t.Fatalf("missing malformed-frame diagnostic for %q: %s", frames, &logs)
			}
		}
	}
}
