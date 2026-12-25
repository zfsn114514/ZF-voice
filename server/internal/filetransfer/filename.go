package filetransfer

import (
	"strings"
	"unicode/utf8"
)

// SafeFilename separates the original display filename from a derived
// ASCII-safe name. DisplayName is returned to clients and stored as the
// attachment filename; StorageName is only an ASCII fallback suitable for
// Content-Disposition headers and logs. Neither value is ever used as a
// filesystem path component: committed objects are addressed solely by the
// server-generated UUIDv7 attachmentId.
type SafeFilename struct {
	DisplayName string
	StorageName string
}

// windowsReservedNames lists Windows device names that are unsafe with or
// without an extension regardless of case.
var windowsReservedNames = map[string]struct{}{
	"CON": {}, "PRN": {}, "AUX": {}, "NUL": {},
	"COM0": {}, "COM1": {}, "COM2": {}, "COM3": {}, "COM4": {},
	"COM5": {}, "COM6": {}, "COM7": {}, "COM8": {}, "COM9": {},
	"LPT0": {}, "LPT1": {}, "LPT2": {}, "LPT3": {}, "LPT4": {},
	"LPT5": {}, "LPT6": {}, "LPT7": {}, "LPT8": {}, "LPT9": {},
	"CONIN$": {}, "CONOUT$": {},
}

// SanitizeFilename validates an untrusted attachment filename and rejects path
// traversal, absolute or separator-containing paths, drive prefixes, control
// characters, characters forbidden on Windows, trailing dots/spaces, double-dot
// sequences, Windows reserved device names, over-long names and invalid UTF-8.
// It never rewrites a partially valid name: callers either get a SafeFilename
// with DisplayName exactly equal to raw, or a validation_error.
func SanitizeFilename(raw string) (SafeFilename, error) {
	if raw == "" {
		return SafeFilename{}, newError(CodeValidationError, "filename is required", nil)
	}
	if !utf8.ValidString(raw) {
		return SafeFilename{}, newError(CodeValidationError, "filename is not valid UTF-8", nil)
	}
	if utf8.RuneCountInString(raw) > MaxFilenameLength {
		return SafeFilename{}, newError(CodeValidationError, "filename exceeds 255 characters", nil)
	}
	if strings.TrimSpace(raw) == "" {
		return SafeFilename{}, newError(CodeValidationError, "filename must not be blank", nil)
	}
	if raw != strings.TrimSpace(raw) {
		return SafeFilename{}, newError(CodeValidationError, "filename must not have leading or trailing whitespace", nil)
	}
	if strings.HasSuffix(raw, ".") {
		return SafeFilename{}, newError(CodeValidationError, "filename must not end with a dot", nil)
	}
	if raw == "." || raw == ".." || strings.Contains(raw, "..") {
		return SafeFilename{}, newError(CodeValidationError, "filename must not contain path traversal sequences", nil)
	}
	for _, r := range raw {
		if r < 0x20 || r == 0x7f {
			return SafeFilename{}, newError(CodeValidationError, "filename must not contain control characters", nil)
		}
		switch r {
		case '/', '\\', ':', '*', '?', '"', '<', '>', '|':
			return SafeFilename{}, newError(CodeValidationError, "filename contains a forbidden path or Windows character", nil)
		}
	}
	// Windows strips trailing spaces and resolves names against devices using
	// the stem before the first dot, so check the stem case-insensitively.
	stem := raw
	if i := strings.IndexByte(stem, '.'); i >= 0 {
		stem = stem[:i]
	}
	stem = strings.TrimRight(stem, " .")
	if _, reserved := windowsReservedNames[strings.ToUpper(stem)]; reserved {
		return SafeFilename{}, newError(CodeValidationError, "filename is a reserved Windows device name", nil)
	}
	return SafeFilename{DisplayName: raw, StorageName: asciiFallbackName(raw)}, nil
}

// asciiFallbackName derives a printable ASCII fallback from an already
// validated display name. Non-ASCII runes are replaced one-for-one with '_'.
func asciiFallbackName(name string) string {
	var b strings.Builder
	b.Grow(len(name))
	for _, r := range name {
		if r >= 0x20 && r <= 0x7e && r != '"' && r != '\\' {
			b.WriteRune(r)
		} else {
			b.WriteByte('_')
		}
	}
	if b.Len() == 0 {
		return "_"
	}
	return b.String()
}
