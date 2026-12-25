package controlplane

import (
	"bytes"
	"crypto/rand"
	"errors"
	"io"
	"testing"
	"time"
)

func TestGenerateUUIDv7Deterministic(t *testing.T) {
	now := time.UnixMilli(0x0123456789AB)
	randomBytes := []byte{0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f}
	got, err := generateUUIDv7(now, bytes.NewReader(randomBytes))
	if err != nil {
		t.Fatalf("generateUUIDv7: %v", err)
	}
	// Timestamp 0x0123456789AB, random 0x00..0x0f, version nibble 7, variant 10.
	const want = "01234567-89ab-7607-8809-0a0b0c0d0e0f"
	if got != want {
		t.Fatalf("generateUUIDv7 = %q, want %q", got, want)
	}
	if !isUUIDv7(got) {
		t.Fatalf("isUUIDv7(%q) = false", got)
	}
}

func TestGenerateUUIDv7RandomAndOrdered(t *testing.T) {
	first := time.Date(2026, 12, 25, 8, 5, 0, 0, time.UTC)
	second := first.Add(1 * time.Millisecond)
	seen := make(map[string]bool, 64)
	previous := ""
	for i := 0; i < 64; i++ {
		id, err := generateUUIDv7(first, rand.Reader)
		if err != nil {
			t.Fatalf("generateUUIDv7: %v", err)
		}
		if !uuid7TestRe.MatchString(id) {
			t.Fatalf("generated id %q does not match UUIDv7 pattern", id)
		}
		if seen[id] {
			t.Fatalf("duplicate UUIDv7 generated: %q", id)
		}
		seen[id] = true
		if ms := uuid7Millis(t, id); ms != first.UnixMilli() {
			t.Fatalf("timestamp bits = %d, want %d", ms, first.UnixMilli())
		}
		previous = id
	}
	later, err := generateUUIDv7(second, rand.Reader)
	if err != nil {
		t.Fatalf("generateUUIDv7: %v", err)
	}
	if later <= previous {
		t.Fatalf("later timestamp should sort after earlier timestamp: %q vs %q", later, previous)
	}
	if uuid7Millis(t, later) != second.UnixMilli() {
		t.Fatalf("later timestamp bits = %d, want %d", uuid7Millis(t, later), second.UnixMilli())
	}
}

type failingReader struct{}

func (failingReader) Read([]byte) (int, error) { return 0, errors.New("entropy source unavailable") }

func TestGenerateUUIDv7ReaderFailure(t *testing.T) {
	if _, err := generateUUIDv7(time.Now(), failingReader{}); err == nil {
		t.Fatal("expected error when the random source fails")
	}
	if _, err := generateUUIDv7(time.Now(), io.LimitReader(rand.Reader, 4)); err == nil {
		t.Fatal("expected error when fewer than 16 random bytes are available")
	}
}

func TestIsUUIDv7(t *testing.T) {
	valid := []string{
		testServerUUID,
		"01234567-89ab-7607-8809-0a0b0c0d0e0f",
		"ffffffff-ffff-7fff-bfff-ffffffffffff",
	}
	for _, id := range valid {
		if !isUUIDv7(id) {
			t.Errorf("isUUIDv7(%q) = false, want true", id)
		}
	}
	invalid := []string{
		"",
		"not-a-uuid",
		"019A0000-0000-7000-8000-000000000003", // uppercase
		"019a0000-0000-4000-8000-000000000003", // version 4
		"019a0000-0000-7000-c000-000000000003", // wrong variant
		"019a0000-0000-7000-8000-00000000000",  // too short
		"019a0000-0000-7000-8000-0000000000030",
		"019a0000-0000-7000-8000-00000000000g",
	}
	for _, id := range invalid {
		if isUUIDv7(id) {
			t.Errorf("isUUIDv7(%q) = true, want false", id)
		}
	}
}
