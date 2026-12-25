package ipc

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"sync"
	"time"
)

// Client is an authenticated local management IPC client bound to one stream.
// A single Client is safe for concurrent use; sequence numbers and wire writes
// are serialized so requests never arrive out of order.
type Client struct {
	mu         sync.Mutex
	stream     io.ReadWriteCloser
	clientName string
	session    string
	nextSeq    uint64
	closeOnce  sync.Once
}

func NewClientOverStream(stream io.ReadWriteCloser, clientName string) *Client {
	return &Client{stream: stream, clientName: clientName}
}

func (c *Client) Close() error {
	c.closeOnce.Do(func() { _ = c.stream.Close() })
	return nil
}

func (c *Client) Handshake(ctx context.Context) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.session != "" {
		return nil
	}
	nonce, err := randomHex(16)
	if err != nil {
		return err
	}
	req := helloRequest{
		Version: ProtocolVersion,
		Type:    "hello",
		Client:  c.clientName,
		Nonce:   nonce,
	}
	var hr helloResponse
	err = c.roundTrip(ctx, func() error {
		if err := writeFrame(c.stream, req); err != nil {
			return err
		}
		raw, err := readFrame(c.stream)
		if err != nil {
			return err
		}
		return decodeStrict(raw, &hr)
	})
	if err != nil {
		return err
	}
	if !hr.OK {
		if hr.Error != nil {
			return hr.Error
		}
		return errors.New("handshake rejected")
	}
	if hr.Version < MinProtocolVersion || hr.Version > MaxProtocolVersion || hr.Version != ProtocolVersion {
		return newError(ErrUnsupportedVersion, "server selected unsupported protocol version")
	}
	if hr.Session == "" || subtleCompare(hr.ClientNonce, nonce) != 1 {
		return newError(ErrUnauthorized, "server hello response failed nonce verification")
	}
	c.session = hr.Session
	c.nextSeq = 0
	return nil
}

func (c *Client) Call(ctx context.Context, action string, params any, result any) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.session == "" {
		return errors.New("IPC client has not completed handshake")
	}
	var rawParams json.RawMessage
	if params != nil {
		b, err := json.Marshal(params)
		if err != nil {
			return err
		}
		rawParams = b
	}
	c.nextSeq++
	id, err := randomHex(8)
	if err != nil {
		return err
	}
	req := apiRequest{
		Version:   ProtocolVersion,
		Type:      "request",
		ID:        id,
		Session:   c.session,
		Seq:       c.nextSeq,
		Timestamp: time.Now().UTC().Format(time.RFC3339Nano),
		Action:    action,
		Params:    rawParams,
	}
	var resp apiResponse
	err = c.roundTrip(ctx, func() error {
		if err := writeFrame(c.stream, req); err != nil {
			return err
		}
		raw, err := readFrame(c.stream)
		if err != nil {
			return err
		}
		return decodeStrict(raw, &resp)
	})
	if err != nil {
		return err
	}
	if !resp.OK && resp.Error != nil {
		// Surface structured server errors (forbidden / unsupported_version / etc.)
		// even when a protocol-level rejection had no request ID to echo.
		if resp.ID != "" && resp.ID != id {
			return newError(ErrBadRequest, "response id mismatch on error frame")
		}
		return resp.Error
	}
	if resp.Version != ProtocolVersion || resp.Type != "response" || resp.ID != id {
		return newError(ErrBadRequest, "response does not match request id or protocol version")
	}
	if !resp.OK {
		return newError(ErrHandler, "action failed without error detail")
	}
	if result != nil && len(resp.Result) > 0 {
		if err := json.Unmarshal(resp.Result, result); err != nil {
			return err
		}
	}
	return nil
}

func (c *Client) roundTrip(ctx context.Context, fn func() error) error {
	if ctx.Err() != nil {
		return ctx.Err()
	}
	ch := make(chan error, 1)
	go fnSend(fn, ch)
	if _, ok := ctx.Deadline(); !ok {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 15*time.Second)
		defer cancel()
	}
	select {
	case err := <-ch:
		return err
	case <-ctx.Done():
		_ = c.Close()
		<-ch
		return ctx.Err()
	}
}

func fnSend(fn func() error, ch chan<- error) {
	ch <- fn()
}

func subtleCompare(a, b string) int {
	return subtle.ConstantTimeCompare([]byte(a), []byte(b))
}
