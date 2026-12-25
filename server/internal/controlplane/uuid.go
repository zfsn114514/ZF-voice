package controlplane

import (
	"crypto/rand"
	"encoding/hex"
	"io"
	"regexp"
	"time"
)

// uuid7Re is the frozen RFC 9562 UUIDv7 canonical lowercase pattern from
// docs/contracts/schemas/common.json.
var uuid7Re = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`)

// isUUIDv7 reports whether s is a lowercase canonical UUIDv7 string.
func isUUIDv7(s string) bool {
	return uuid7Re.MatchString(s)
}

// generateUUIDv7 builds an RFC 9562 UUIDv7 (48-bit Unix millisecond timestamp,
// version 7, variant 10) from now and random bytes read from r. It never uses a
// third-party dependency.
func generateUUIDv7(now time.Time, r io.Reader) (string, error) {
	if r == nil {
		r = rand.Reader
	}
	var b [16]byte
	if _, err := io.ReadFull(r, b[:]); err != nil {
		return "", err
	}
	ms := uint64(now.UnixMilli())
	b[0] = byte(ms >> 40)
	b[1] = byte(ms >> 32)
	b[2] = byte(ms >> 24)
	b[3] = byte(ms >> 16)
	b[4] = byte(ms >> 8)
	b[5] = byte(ms)
	// Version 7 in the high nibble of byte 6; variant 10 in the high bits of byte 8.
	b[6] = (b[6] & 0x0f) | 0x70
	b[8] = (b[8] & 0x3f) | 0x80

	var out [36]byte
	hex.Encode(out[0:8], b[0:4])
	out[8] = '-'
	hex.Encode(out[9:13], b[4:6])
	out[13] = '-'
	hex.Encode(out[14:18], b[6:8])
	out[18] = '-'
	hex.Encode(out[19:23], b[8:10])
	out[23] = '-'
	hex.Encode(out[24:36], b[10:16])
	return string(out[:]), nil
}
