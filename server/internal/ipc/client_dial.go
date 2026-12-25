package ipc

import (
	"context"
	"time"
)

// DialClient opens the platform local management transport and completes the
// authenticated handshake. The underlying stream is closed if handshake fails.
func DialClient(ctx context.Context, endpoint string, clientName string) (*Client, error) {
	if clientName == "" {
		clientName = "zfvoice-client"
	}
	dialCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	stream, err := DialStream(dialCtx, endpoint)
	if err != nil {
		return nil, err
	}
	cli := NewClientOverStream(stream, clientName)
	if err := cli.Handshake(dialCtx); err != nil {
		_ = cli.Close()
		return nil, err
	}
	return cli, nil
}
