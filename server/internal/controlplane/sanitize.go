package controlplane

import "strings"

const (
	// maxReasonLength bounds surfaced error text and status reasons (contract
	// §1.12 requires reason / last_error to be at most 512 characters).
	maxReasonLength = 512
	// maxTokenValueLength bounds bearer token strings accepted by this package.
	maxTokenValueLength = 4096
	// maxPublicHostLength mirrors the HostEnrollRequest schema (maxLength 253).
	maxPublicHostLength = 253
)

// sanitizeText removes secrets from s, replaces control characters with
// spaces, collapses whitespace, and truncates the result to at most maxBytes
// bytes on a UTF-8 rune boundary. It is used for every error message, status
// reason and log field that may contain server-provided or transport text.
func sanitizeText(s string, maxBytes int, secrets ...string) string {
	for _, secret := range secrets {
		if secret != "" {
			s = strings.ReplaceAll(s, secret, "[REDACTED]")
		}
	}
	s = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return ' '
		}
		return r
	}, s)
	s = strings.Join(strings.Fields(s), " ")
	if maxBytes <= 0 || len(s) <= maxBytes {
		return s
	}
	cut := 0
	for i := range s {
		if i > maxBytes {
			break
		}
		cut = i
	}
	return strings.TrimSpace(s[:cut])
}
