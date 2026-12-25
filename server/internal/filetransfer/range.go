package filetransfer

import (
	"strconv"
	"strings"
)

// ByteRange is an inclusive byte range [Start, End] of a representation.
type ByteRange struct {
	Start int64
	End   int64
}

// Length returns the number of bytes covered by the range.
func (r ByteRange) Length() int64 {
	if r.End < r.Start {
		return 0
	}
	return r.End - r.Start + 1
}

func rangeError(reason string) error {
	return newError(CodeRangeNotSatisfiable, "requested byte range is not satisfiable", errReason(reason))
}

type errReason string

func (e errReason) Error() string { return string(e) }

// ParseRange parses a single HTTP Range header value against a representation
// of size bytes. It accepts only the "bytes" unit and a single spec of the
// forms "start-end", "start-" or "-suffix". A missing header returns ok=false
// and no error. Malformed values, multi-range requests, ranges starting at or
// beyond size, reversed ranges and any range on an empty representation return
// a range_not_satisfiable error. End values beyond size-1 are clamped.
func ParseRange(header string, size int64) (ByteRange, bool, error) {
	if header == "" {
		return ByteRange{}, false, nil
	}
	if size < 0 {
		return ByteRange{}, false, rangeError("negative representation size")
	}
	value := strings.TrimSpace(header)
	unit, spec, found := strings.Cut(value, "=")
	if !found || !strings.EqualFold(strings.TrimSpace(unit), "bytes") {
		return ByteRange{}, false, rangeError("unsupported range unit")
	}
	spec = strings.TrimSpace(spec)
	if spec == "" || strings.Contains(spec, ",") {
		return ByteRange{}, false, rangeError("only a single byte range is supported")
	}
	startText, endText, found := strings.Cut(spec, "-")
	if !found || strings.Contains(endText, "-") {
		return ByteRange{}, false, rangeError("malformed range spec")
	}
	if startText == "" && endText == "" {
		return ByteRange{}, false, rangeError("empty range spec")
	}
	if size == 0 {
		return ByteRange{}, false, rangeError("empty representation has no satisfiable range")
	}

	if startText == "" {
		// Suffix range: last N bytes.
		suffix, err := parseRangeInt(endText)
		if err != nil || suffix <= 0 {
			return ByteRange{}, false, rangeError("invalid suffix length")
		}
		start := size - suffix
		if start < 0 {
			start = 0
		}
		return ByteRange{Start: start, End: size - 1}, true, nil
	}

	start, err := parseRangeInt(startText)
	if err != nil {
		return ByteRange{}, false, rangeError("invalid range start")
	}
	if start >= size {
		return ByteRange{}, false, rangeError("range start is beyond the representation")
	}
	if endText == "" {
		return ByteRange{Start: start, End: size - 1}, true, nil
	}
	end, err := parseRangeInt(endText)
	if err != nil {
		return ByteRange{}, false, rangeError("invalid range end")
	}
	if end < start {
		return ByteRange{}, false, rangeError("range end precedes start")
	}
	if end >= size {
		end = size - 1
	}
	return ByteRange{Start: start, End: end}, true, nil
}

// parseRangeInt accepts only ASCII digits (no sign, spaces or underscores) and
// rejects overflow.
func parseRangeInt(s string) (int64, error) {
	if s == "" {
		return 0, errReason("empty number")
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, errReason("non-digit in range")
		}
	}
	v, err := strconv.ParseInt(s, 10, 64)
	if err != nil {
		return 0, errReason("range number overflow")
	}
	return v, nil
}
