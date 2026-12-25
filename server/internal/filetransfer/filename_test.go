package filetransfer

import (
	"strings"
	"testing"
	"unicode/utf8"
)

func TestSanitizeFilenameAcceptsLegitimateNames(t *testing.T) {
	good := []string{
		"photo.jpg",
		"My Report (final).pdf",
		"数据 2026.txt",
		"archive-v1_2.zip",
		"track #1 (live).mp3",
		"a+b=c,d;e!f@#$.txt",
		".hidden.txt",
		strings.Repeat("a", 251) + ".txt", // exactly 255 runes
	}
	for _, name := range good {
		safe, err := SanitizeFilename(name)
		if err != nil {
			t.Fatalf("SanitizeFilename(%q) unexpected error: %v", name, err)
		}
		if safe.DisplayName != name {
			t.Fatalf("DisplayName = %q, want original %q", safe.DisplayName, name)
		}
		if safe.StorageName == "" || !utf8.ValidString(safe.StorageName) {
			t.Fatalf("StorageName(%q) = %q, want non-empty valid UTF-8", name, safe.StorageName)
		}
		if len(safe.StorageName) != len([]rune(safe.StorageName)) {
			t.Fatalf("StorageName(%q) = %q, want ASCII only", name, safe.StorageName)
		}
		for _, r := range safe.StorageName {
			if r > 0x7e || r < 0x20 || r == '"' || r == '\\' {
				t.Fatalf("StorageName(%q) contains unsafe ASCII rune %q", name, r)
			}
		}
	}
}

func TestSanitizeFilenameRejectsTraversalAndUnsafeNames(t *testing.T) {
	bad := map[string]string{
		"empty":              "",
		"blank":              "   ",
		"dot":                ".",
		"dotdot":             "..",
		"parent traversal":   "../evil.txt",
		"windows traversal":  `..\evil.txt`,
		"nested traversal":   "a/../../evil.txt",
		"double dot inline":  "a..b.txt",
		"unix absolute":      "/etc/passwd",
		"windows absolute":   `C:\Windows\system.ini`,
		"unc path":           `\\server\share\file.txt`,
		"drive relative":     "C:evil.txt",
		"forward slash":      "a/b.txt",
		"backslash":          `a\b.txt`,
		"nul byte":           "file\x00.txt",
		"newline":            "file\n.txt",
		"carriage return":    "file\r.txt",
		"tab":                "file\t.txt",
		"control char":       "file\x1f.txt",
		"delete char":        "file\x7f.txt",
		"less than":          "a<b.txt",
		"greater than":       "a>b.txt",
		"quote":              `a"b.txt`,
		"pipe":               "a|b.txt",
		"question":           "a?b.txt",
		"asterisk":           "a*b.txt",
		"trailing dot":       "name.txt.",
		"trailing space":     "name.txt ",
		"leading space":      " name.txt",
		"reserved CON":       "CON",
		"reserved con ext":   "con.txt",
		"reserved Con mixed": "Con.tar.gz",
		"reserved PRN":       "prn",
		"reserved AUX":       "AUX.log",
		"reserved NUL":       "nul.pdf",
		"reserved COM1":      "COM1",
		"reserved com9 ext":  "com9.txt",
		"reserved LPT1":      "LPT1.log",
		"reserved lpt9":      "lpt9",
		"reserved COM0":      "com0.txt",
		"reserved CONIN$":    "CONIN$",
		"reserved CONOUT$":   "conout$.txt",
		"too long":           strings.Repeat("a", 252) + ".txt",
		"invalid utf8":       string([]byte{0xff, 0xfe}) + ".txt",
		"overlong multibyte": strings.Repeat("数", 252) + ".txt",
	}
	for label, name := range bad {
		if _, err := SanitizeFilename(name); err == nil {
			t.Fatalf("SanitizeFilename(%s: %q) succeeded, want validation_error", label, name)
		} else {
			requireCode(t, err, CodeValidationError)
		}
	}
}

func TestSafeFilenameSeparatesDisplayAndStorageNames(t *testing.T) {
	safe, err := SanitizeFilename("报告 2026.pdf")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if safe.DisplayName != "报告 2026.pdf" {
		t.Fatalf("DisplayName = %q", safe.DisplayName)
	}
	if safe.StorageName != "__ 2026.pdf" {
		t.Fatalf("StorageName = %q, want ASCII fallback", safe.StorageName)
	}
	ascii, err := SanitizeFilename("My Report (final).pdf")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if ascii.StorageName != ascii.DisplayName {
		t.Fatalf("ASCII fallback = %q, want %q", ascii.StorageName, ascii.DisplayName)
	}
}
