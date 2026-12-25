package filetransfer

import "testing"

func TestParseRangeValidSingleRanges(t *testing.T) {
	const size = int64(100)
	cases := []struct {
		header    string
		wantStart int64
		wantEnd   int64
	}{
		{"bytes=0-0", 0, 0},
		{"bytes=0-99", 0, 99},
		{"bytes=0-1000", 0, 99}, // end clamped
		{"bytes=10-19", 10, 19},
		{"bytes=10-", 10, 99},
		{"bytes=99-", 99, 99},
		{"bytes=-1", 99, 99},
		{"bytes=-10", 90, 99},
		{"bytes=-100", 0, 99},
		{"bytes=-1000", 0, 99}, // suffix larger than representation
		{"BYTES=5-9", 5, 9},
		{" bytes=5-9 ", 5, 9},
	}
	for _, tc := range cases {
		rng, ok, err := ParseRange(tc.header, size)
		if err != nil || !ok {
			t.Fatalf("ParseRange(%q, %d) = (%v, %v, %v), want ok", tc.header, size, rng, ok, err)
		}
		if rng.Start != tc.wantStart || rng.End != tc.wantEnd {
			t.Fatalf("ParseRange(%q, %d) = [%d,%d], want [%d,%d]", tc.header, size, rng.Start, rng.End, tc.wantStart, tc.wantEnd)
		}
		if rng.Length() != tc.wantEnd-tc.wantStart+1 {
			t.Fatalf("Length() = %d", rng.Length())
		}
	}
}

func TestParseRangeAbsentHeader(t *testing.T) {
	rng, ok, err := ParseRange("", 100)
	if err != nil || ok || rng != (ByteRange{}) {
		t.Fatalf("ParseRange(empty) = (%v, %v, %v), want zero, false, nil", rng, ok, err)
	}
}

func TestParseRangeInvalidAndUnsatisfiable(t *testing.T) {
	const size = int64(100)
	bad := []string{
		"bytes=100-",    // start at size
		"bytes=100-100", // start at size
		"bytes=101-",
		"bytes=5-4", // reversed
		"bytes=-0",  // zero suffix
		"bytes=-",   // empty
		"bytes=",    // empty spec
		"bytes=0",   // missing dash
		"bytes=abc", // non-numeric
		"bytes=0-abc",
		"bytes=+0-1",
		"bytes=0 - 1",
		"bytes=1-2-3",
		"bytes=0-1,3-4", // multi-range
		"bytes=0-1, 3-4",
		"items=0-1",                         // unknown unit
		"0-1",                               // missing unit
		"bytes=99999999999999999999999999-", // overflow
		"bytes=-99999999999999999999999999",
		"bytes=-5-10",
	}
	for _, header := range bad {
		if _, _, err := ParseRange(header, size); err == nil {
			t.Fatalf("ParseRange(%q, %d) succeeded, want range_not_satisfiable", header, size)
		} else {
			requireCode(t, err, CodeRangeNotSatisfiable)
		}
	}
}

func TestParseRangeEmptyRepresentation(t *testing.T) {
	for _, header := range []string{"bytes=0-0", "bytes=0-", "bytes=-1"} {
		if _, _, err := ParseRange(header, 0); err == nil {
			t.Fatalf("ParseRange(%q, 0) succeeded, want range_not_satisfiable", header)
		} else {
			requireCode(t, err, CodeRangeNotSatisfiable)
		}
	}
	// Without a Range header the empty representation is a normal full response.
	if _, ok, err := ParseRange("", 0); err != nil || ok {
		t.Fatalf("ParseRange(empty, 0) = ok=%v err=%v", ok, err)
	}
}
