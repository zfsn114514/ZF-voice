package filetransfer

import (
	"context"
	"errors"
	"testing"
)

func TestDefaultMIMEValidatorKeepsLegacyWhitelist(t *testing.T) {
	allowed := []struct{ mime, name string }{
		{"image/jpeg", "photo.jpg"},
		{"image/jpeg", "PHOTO.JPEG"},
		{"image/png", "image.png"},
		{"image/webp", "sticker.webp"},
		{"image/gif", "anim.gif"},
		{"application/pdf", "doc.pdf"},
		{"text/plain", "notes.txt"},
		{"text/plain", "notes.log"},
		{"text/plain", "data.csv"},
		{"text/plain", "README.md"},
		{"application/zip", "bundle.zip"},
		{"application/msword", "old.doc"},
		{"application/vnd.ms-excel", "old.xls"},
		{"application/vnd.ms-powerpoint", "old.ppt"},
		{"application/vnd.openxmlformats-officedocument.wordprocessingml.document", "new.docx"},
		{"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", "new.xlsx"},
		{"application/vnd.openxmlformats-officedocument.presentationml.presentation", "new.pptx"},
		{"audio/mpeg", "song.mp3"},
		{"video/mp4", "clip.mp4"},
		{"application/pdf", "报告 2026.pdf"},
	}
	for _, tc := range allowed {
		if err := DefaultMIMEValidator(tc.mime, tc.name); err != nil {
			t.Fatalf("DefaultMIMEValidator(%q, %q) = %v, want nil", tc.mime, tc.name, err)
		}
	}

	rejected := []struct{ mime, name string }{
		{"image/svg+xml", "x.svg"},
		{"text/html", "x.html"},
		{"application/javascript", "x.js"},
		{"application/x-msdownload", "x.exe"},
		{"application/x-sh", "x.sh"},
		{"image/png", "photo.jpg"},   // extension mismatch
		{"image/jpeg", "photo.png"},  // extension mismatch
		{"text/plain", "tool.exe"},   // extension mismatch
		{"application/pdf", "noext"}, // missing extension
		{"IMAGE/PNG", "photo.png"},   // must be canonical lowercase
		{"image/png ", "photo.png"},  // invalid pattern
		{"image/", "photo.png"},
		{"", "photo.png"},
	}
	for _, tc := range rejected {
		if err := DefaultMIMEValidator(tc.mime, tc.name); err == nil {
			t.Fatalf("DefaultMIMEValidator(%q, %q) = nil, want rejection", tc.mime, tc.name)
		}
	}
}

func TestCreateSessionRejectsDisallowedMIME(t *testing.T) {
	e := newTestEngine(t, "", nil, nil)
	for _, tc := range []struct{ mime, name string }{
		{"image/svg+xml", "vector.svg"},
		{"text/html", "page.html"},
		{"image/png", "photo.jpg"},
		{"application/x-msdownload", "setup.exe"},
	} {
		req := defaultCreateRequest()
		req.MimeType = tc.mime
		req.Filename = tc.name
		_, err := e.CreateSession(context.Background(), req)
		requireCode(t, err, CodeUnsupportedMediaType)
		requireSentinel(t, err, ErrUnsupportedMediaType, "mime rejection")
		if got := len(e.sessions); got != 0 {
			t.Fatalf("rejected MIME created %d sessions", got)
		}
	}
}

func TestCreateSessionInjectedMIMEValidator(t *testing.T) {
	var seen []string
	validator := func(mimeType, filename string) error {
		seen = append(seen, mimeType+"|"+filename)
		if mimeType == "application/x-custom" && filename == "data.custom" {
			return nil
		}
		return errors.New("custom policy rejected")
	}
	e := newTestEngine(t, "", nil, func(cfg *Config) { cfg.MIME = validator })

	req := defaultCreateRequest()
	req.MimeType = "application/x-custom"
	req.Filename = "data.custom"
	session := createSessionOK(t, e, req)
	if session.Status != StatusActive {
		t.Fatalf("status = %q", session.Status)
	}
	if len(seen) != 1 || seen[0] != "application/x-custom|data.custom" {
		t.Fatalf("validator calls = %v", seen)
	}

	req2 := defaultCreateRequest()
	req2.MimeType = "application/pdf"
	req2.Filename = "data.pdf"
	_, err := e.CreateSession(context.Background(), req2)
	requireCode(t, err, CodeUnsupportedMediaType)
}
