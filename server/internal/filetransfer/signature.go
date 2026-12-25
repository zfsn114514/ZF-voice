package filetransfer

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
	"os"
)

// maxSignatureProbeBytes is the largest leading prefix required to verify any
// whitelisted binary signature (WebP inspects bytes 0..11, MP4 bytes 0..7).
const maxSignatureProbeBytes = 16

// ContentValidator validates the leading bytes of uploaded content against the
// declared MIME type. It is invoked with at most maxSignatureProbeBytes bytes
// when chunk 0 is written and again when a session is completed, so a legacy
// or resumed session with an invalid signature cannot be committed.
//
// Return nil to accept and any non-nil error to reject; every rejection maps to
// the contract error unsupported_media_type (HTTP 415).
type ContentValidator func(mimeType string, prefix []byte) error

var oleCompoundFileSignature = []byte{0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1}

// DefaultContentValidator enforces the legacy server-side binary file
// signature checks (docs/MIGRATION_AUDIT.md §10.2) without narrowing the MIME
// whitelist:
//
//   - image/jpeg:      FF D8 FF
//   - image/png:       89 50 4E 47 0D 0A 1A 0A
//   - image/webp:      RIFF....WEBP
//   - image/gif:       GIF87a or GIF89a
//   - application/pdf: %PDF-
//   - application/zip: PK 03 04, PK 05 06 (empty archive) or PK 07 08
//   - OOXML (docx/xlsx/pptx): ZIP local file header PK 03 04
//   - legacy Word/Excel/PowerPoint: OLE compound file D0 CF 11 E0 A1 B1 1A E1
//   - audio/mpeg:      ID3 tag or an MPEG audio frame sync
//   - video/mp4:       ISO BMFF ftyp box with a box size of at least 8 bytes
//
// text/plain is accepted through its MIME type and extension without a
// signature. MIME types outside the whitelist (for example custom types
// admitted by an injected MIMEValidator) are left to that validator.
func DefaultContentValidator(mimeType string, prefix []byte) error {
	if len(prefix) > maxSignatureProbeBytes {
		prefix = prefix[:maxSignatureProbeBytes]
	}
	check := binarySignatureChecker(mimeType)
	if check == nil || check(prefix) {
		return nil
	}
	return fmt.Errorf("content signature is missing or does not match mime type %q", mimeType)
}

func binarySignatureChecker(mimeType string) func([]byte) bool {
	switch mimeType {
	case "image/jpeg":
		return func(p []byte) bool {
			return bytes.HasPrefix(p, []byte{0xFF, 0xD8, 0xFF})
		}
	case "image/png":
		return func(p []byte) bool {
			return bytes.HasPrefix(p, []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A})
		}
	case "image/webp":
		return func(p []byte) bool {
			return len(p) >= 12 && string(p[:4]) == "RIFF" && string(p[8:12]) == "WEBP"
		}
	case "image/gif":
		return func(p []byte) bool {
			return bytes.HasPrefix(p, []byte("GIF87a")) || bytes.HasPrefix(p, []byte("GIF89a"))
		}
	case "application/pdf":
		return func(p []byte) bool {
			return bytes.HasPrefix(p, []byte("%PDF-"))
		}
	case "application/zip":
		return isZIPSignature
	case "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
		"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
		"application/vnd.openxmlformats-officedocument.presentationml.presentation":
		return func(p []byte) bool {
			// A valid OOXML package is a non-empty ZIP archive and must start
			// with a local file header (not an empty-archive or spanned marker).
			return bytes.HasPrefix(p, []byte{0x50, 0x4B, 0x03, 0x04})
		}
	case "application/msword", "application/vnd.ms-excel", "application/vnd.ms-powerpoint":
		return func(p []byte) bool {
			return bytes.HasPrefix(p, oleCompoundFileSignature)
		}
	case "audio/mpeg":
		return isMP3Signature
	case "video/mp4":
		return isMP4Signature
	default:
		// text/plain has no signature; unknown types are decided by the MIME
		// validator (including custom validators injected through Config).
		return nil
	}
}

func isZIPSignature(p []byte) bool {
	return bytes.HasPrefix(p, []byte{0x50, 0x4B, 0x03, 0x04}) ||
		bytes.HasPrefix(p, []byte{0x50, 0x4B, 0x05, 0x06}) ||
		bytes.HasPrefix(p, []byte{0x50, 0x4B, 0x07, 0x08})
}

func isMP3Signature(p []byte) bool {
	if bytes.HasPrefix(p, []byte("ID3")) {
		return true
	}
	if len(p) < 2 || p[0] != 0xFF {
		return false
	}
	// 11-bit frame sync, MPEG version bits not reserved (01), layer bits not
	// reserved (00).
	return p[1]&0xE0 == 0xE0 && p[1]&0x18 != 0x08 && p[1]&0x06 != 0x00
}

func isMP4Signature(p []byte) bool {
	if len(p) < 8 || string(p[4:8]) != "ftyp" {
		return false
	}
	size := binary.BigEndian.Uint32(p[:4])
	// size 1 means a 64-bit largesize follows; 0 ("to end of file") and
	// 2..7 are not valid first-box sizes.
	return size == 1 || size >= 8
}

func (e *Engine) validateContent(mimeType string, prefix []byte) error {
	if e.contentValidator == nil {
		return nil
	}
	if err := e.contentValidator(mimeType, prefix); err != nil {
		return newError(CodeUnsupportedMediaType, "attachment content signature does not match its declared mime type", err)
	}
	return nil
}

// validateCompletedContent re-validates the stored leading bytes at completion
// so sessions created before signature enforcement or written out of order
// cannot be committed with an invalid signature. A zero-byte binary upload is
// rejected because it cannot carry the required signature; zero-byte
// text/plain remains valid.
func (e *Engine) validateCompletedContent(sessionID, mimeType string, total int64) error {
	if e.contentValidator == nil {
		return nil
	}
	if total == 0 {
		return e.validateContent(mimeType, []byte{})
	}
	f, err := os.Open(e.chunkPath(sessionID, MinChunkIndex))
	if err != nil {
		return newError(CodeInternalError, "open first chunk for content validation", err)
	}
	defer f.Close()
	buf := make([]byte, maxSignatureProbeBytes)
	n, rerr := io.ReadFull(f, buf)
	if rerr != nil && rerr != io.EOF && rerr != io.ErrUnexpectedEOF {
		return newError(CodeInternalError, "read first chunk for content validation", rerr)
	}
	if int64(n) > total {
		n = int(total)
	}
	return e.validateContent(mimeType, buf[:n])
}
