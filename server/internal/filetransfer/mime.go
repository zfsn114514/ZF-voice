package filetransfer

import (
	"fmt"
	"path"
	"regexp"
	"strings"
)

// mimeTypePattern mirrors docs/contracts/schemas/common.json#/$defs/mimeType:
// canonical lowercase type/subtype only.
var mimeTypePattern = regexp.MustCompile(`^[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+$`)

// defaultMIMEAllowedExtensions is the default legacy attachment whitelist
// recorded in docs/MIGRATION_AUDIT.md §10.2 and §12. It must not be narrowed:
// JPEG, PNG, WebP, GIF, PDF, plain text, ZIP, legacy Word/Excel/PowerPoint,
// OOXML DOCX/XLSX/PPTX, MP3 and MP4 remain accepted. Binary signature checks
// are intentionally not part of this default validator; a later task can
// inject a validator that adds signature verification without shrinking this
// list.
var defaultMIMEAllowedExtensions = map[string][]string{
	"image/jpeg": {".jpg", ".jpeg"},
	"image/png":  {".png"},
	"image/webp": {".webp"},
	"image/gif":  {".gif"},

	"application/pdf": {".pdf"},

	// Legacy plain-text formats; MIME-based acceptance without signature checks.
	"text/plain": {".txt", ".text", ".log", ".csv", ".md"},

	"application/zip": {".zip"},

	// Legacy binary Office formats.
	"application/msword":            {".doc"},
	"application/vnd.ms-excel":      {".xls"},
	"application/vnd.ms-powerpoint": {".ppt"},

	// OOXML formats.
	"application/vnd.openxmlformats-officedocument.wordprocessingml.document":   {".docx"},
	"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet":         {".xlsx"},
	"application/vnd.openxmlformats-officedocument.presentationml.presentation": {".pptx"},

	"audio/mpeg": {".mp3"},
	"video/mp4":  {".mp4"},
}

// DefaultMIMEValidator validates a canonical lowercase MIME type against the
// legacy whitelist and requires the sanitized filename extension to match one
// of the extensions listed for that MIME type (case-insensitive).
func DefaultMIMEValidator(mimeType, filename string) error {
	if !mimeTypePattern.MatchString(mimeType) {
		return fmt.Errorf("mime type is not a canonical lowercase type/subtype")
	}
	allowed, ok := defaultMIMEAllowedExtensions[mimeType]
	if !ok {
		return fmt.Errorf("mime type is outside the legacy attachment whitelist")
	}
	ext := strings.ToLower(path.Ext(filename))
	if ext == "" {
		return fmt.Errorf("filename has no extension")
	}
	for _, want := range allowed {
		if ext == want {
			return nil
		}
	}
	return fmt.Errorf("filename extension does not match mime type")
}

func (e *Engine) validateMIME(mimeType, displayName string) error {
	if err := e.mimeValidator(mimeType, displayName); err != nil {
		return newError(CodeUnsupportedMediaType, "attachment media type is not allowed", err)
	}
	return nil
}
