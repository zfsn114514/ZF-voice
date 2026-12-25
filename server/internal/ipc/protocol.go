package ipc

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
)

const (
	ProtocolVersion    = 1
	MinProtocolVersion = 1
	MaxProtocolVersion = 1

	// MaxMessageBytes caps a single JSON frame payload (64 KiB).
	MaxMessageBytes = 64 * 1024
)

type helloRequest struct {
	Version int    `json:"version"`
	Type    string `json:"type"`
	Client  string `json:"client"`
	Nonce   string `json:"nonce"`
}

type helloResponse struct {
	Version     int           `json:"version"`
	Type        string        `json:"type"`
	OK          bool          `json:"ok"`
	Session     string        `json:"session,omitempty"`
	ServerNonce string        `json:"server_nonce,omitempty"`
	ClientNonce string        `json:"client_nonce,omitempty"`
	ServerTime  string        `json:"server_time"`
	MinVersion  int           `json:"min_version"`
	MaxVersion  int           `json:"max_version"`
	Peer        *PeerIdentity `json:"peer,omitempty"`
	Error       *Error        `json:"error,omitempty"`
}

type apiRequest struct {
	Version   int             `json:"version"`
	Type      string          `json:"type"`
	ID        string          `json:"id"`
	Session   string          `json:"session"`
	Seq       uint64          `json:"seq"`
	Timestamp string          `json:"timestamp"`
	Action    string          `json:"action"`
	Params    json.RawMessage `json:"params,omitempty"`
}

type apiResponse struct {
	Version int             `json:"version"`
	Type    string          `json:"type"`
	ID      string          `json:"id"`
	OK      bool            `json:"ok"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *Error          `json:"error,omitempty"`
}

func writeFrame(w io.Writer, v any) error {
	payload, err := json.Marshal(v)
	if err != nil {
		return fmt.Errorf("encode frame: %w", err)
	}
	if len(payload) == 0 || len(payload) > MaxMessageBytes {
		return fmt.Errorf("frame size %d out of bounds", len(payload))
	}
	buf := make([]byte, 4+len(payload))
	binary.BigEndian.PutUint32(buf[:4], uint32(len(payload)))
	copy(buf[4:], payload)
	_, err = writeFull(w, buf)
	return err
}

func writeFull(w io.Writer, buf []byte) (int, error) {
	total := 0
	for total < len(buf) {
		n, err := w.Write(buf[total:])
		total += n
		if err != nil {
			return total, err
		}
		if n == 0 {
			return total, io.ErrShortWrite
		}
	}
	return total, nil
}

// readFrame reads exactly one length-prefixed frame, never allocating more than
// MaxMessageBytes regardless of what length header a malicious peer sends.
func readFrame(r io.Reader) ([]byte, error) {
	var hdr [4]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(hdr[:])
	if n == 0 || n > MaxMessageBytes {
		return nil, fmt.Errorf("frame length %d outside allowed range", n)
	}
	buf := make([]byte, n)
	if _, err := io.ReadFull(r, buf); err != nil {
		return nil, err
	}
	return buf, nil
}

func decodeStrict(data []byte, v any) error {
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(v); err != nil {
		return err
	}
	var extra any
	if err := dec.Decode(&extra); !errors.Is(err, io.EOF) {
		if err == nil {
			return errors.New("unexpected trailing JSON value")
		}
		return fmt.Errorf("unexpected trailing data: %w", err)
	}
	return nil
}

func randomHex(numBytes int) (string, error) {
	b := make([]byte, numBytes)
	if _, err := rand.Read(b); err != nil {
		return "", fmt.Errorf("generate random bytes: %w", err)
	}
	return hex.EncodeToString(b), nil
}
