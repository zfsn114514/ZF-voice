package filetransfer

import (
	"crypto/rand"
	"encoding/hex"
	"sync"
	"time"
)

// uuidRandMu serializes UUIDv7 generation so identifiers created within the
// same millisecond are strictly monotonic within this process.
var (
	uuidMu       sync.Mutex
	uuidLastMS   int64
	uuidSequence uint16
)

// newUUIDv7 generates an RFC 9562 UUIDv7 lowercase hyphenated string. The
// 48-bit timestamp comes from now; the remaining 74 bits are random except for
// a small intra-millisecond sequence to keep IDs time ordered.
func newUUIDv7(now time.Time) (string, error) {
	ms := now.UnixMilli()
	if ms < 0 {
		ms = 0
	}

	uuidMu.Lock()
	var seq uint16
	if ms == uuidLastMS {
		uuidSequence++
		if uuidSequence > 0x0fff {
			// Exhausted the 12-bit rand_a space in this millisecond: advance
			// the logical timestamp so IDs stay strictly increasing.
			ms++
			uuidSequence = 0
		}
		seq = uuidSequence
	} else if ms < uuidLastMS {
		ms = uuidLastMS
		uuidSequence++
		if uuidSequence > 0x0fff {
			ms++
			uuidSequence = 0
		}
		seq = uuidSequence
	} else {
		uuidSequence = 0
		seq = 0
	}
	uuidLastMS = ms
	uuidMu.Unlock()

	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	b[0] = byte(ms >> 40)
	b[1] = byte(ms >> 32)
	b[2] = byte(ms >> 24)
	b[3] = byte(ms >> 16)
	b[4] = byte(ms >> 8)
	b[5] = byte(ms)
	// Version 7 + 12-bit rand_a carrying the intra-millisecond sequence.
	b[6] = 0x70 | byte((seq>>8)&0x0f)
	b[7] = byte(seq & 0xff)
	// Variant 10 + 62 random bits in b[8..15].
	b[8] = (b[8] & 0x3f) | 0x80

	var dst [36]byte
	hex.Encode(dst[0:8], b[0:4])
	dst[8] = '-'
	hex.Encode(dst[9:13], b[4:6])
	dst[13] = '-'
	hex.Encode(dst[14:18], b[6:8])
	dst[18] = '-'
	hex.Encode(dst[19:23], b[8:10])
	dst[23] = '-'
	hex.Encode(dst[24:36], b[10:16])
	return string(dst[:]), nil
}
