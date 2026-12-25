package hostdata

import (
	"fmt"
	"net/http"
	"strconv"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
	"github.com/zfsn114514/ZF-voice/server/internal/ratelimit"
)

const (
	headerRateLimitLimit     = "X-RateLimit-Limit"
	headerRateLimitRemaining = "X-RateLimit-Remaining"
	headerRateLimitReset     = "X-RateLimit-Reset"
	headerRetryAfter         = "Retry-After"

	// requestRateLimitWindow is the fixed window used by request-level rate
	// limiting. Config fields are expressed "per minute" to match this window.
	requestRateLimitWindow = time.Minute

	rateLimitExceededMessage = "Rate limit exceeded"
)

// directionRateLimits groups the three independent request-rate buckets of one
// data-plane direction. Each limiter keeps its own key space, so a server ID,
// channel ID and user ID never collide and each dimension can have its own
// configured limit. A nil limiter means that dimension is disabled.
type directionRateLimits struct {
	server  *ratelimit.Limiter
	channel *ratelimit.Limiter
	user    *ratelimit.Limiter
}

func newDirectionRateLimits(now func() time.Time, serverLimit, channelLimit, userLimit int64) (directionRateLimits, error) {
	var out directionRateLimits
	for _, item := range []struct {
		name  string
		limit int64
		dst   **ratelimit.Limiter
	}{
		{"server", serverLimit, &out.server},
		{"channel", channelLimit, &out.channel},
		{"user", userLimit, &out.user},
	} {
		limiter, err := ratelimit.New(ratelimit.Config{
			Limit:  int(item.limit),
			Window: requestRateLimitWindow,
			Now:    now,
		})
		if err != nil {
			return directionRateLimits{}, fmt.Errorf("%s: %w", item.name, err)
		}
		*item.dst = limiter
	}
	return out, nil
}

type dimensionCheck struct {
	limiter *ratelimit.Limiter
	key     string
}

// setUnratedHeaders writes the 0/0/0 sentinel used for responses that did not
// pass through a rate-limit bucket (unauthenticated requests, unsupported
// protocol version, unknown routes, 405s, validation failures before the
// limiter, disabled dimensions, or a dimension whose key was not available).
// It satisfies the contract requirement that every data-plane response carries
// the X-RateLimit-* headers without ever attaching Retry-After outside a 429.
func setUnratedHeaders(hdr http.Header) {
	hdr.Set(headerRateLimitLimit, "0")
	hdr.Set(headerRateLimitRemaining, "0")
	hdr.Set(headerRateLimitReset, "0")
}

// enforceUploadRateLimit counts an authenticated upload request against the
// upload token's serverId, channelId and userId dimensions. The check runs
// after token verification and before idempotency handling, validation or
// reading any request body, so a 429 never consumes chunk bytes or mutates a
// session. It returns false after writing the canonical 429 envelope when the
// request must stop.
func (h *handler) enforceUploadRateLimit(w http.ResponseWriter, reqID string, claims uploadClaims) bool {
	return h.evaluateRateLimit(w, reqID,
		dimensionCheck{h.uploadRateLimits.server, claims.ServerID},
		dimensionCheck{h.uploadRateLimits.channel, claims.ChannelID},
		dimensionCheck{h.uploadRateLimits.user, claims.UserID},
	)
}

// enforceDownloadRateLimit counts an authenticated download/delete request
// against the dimensions confirmed by the injected AttachmentPolicy's
// AccessRequest. The server dimension always exists (falling back to this
// host's bound server when the policy leaves it empty); channel and user
// dimensions are checked only when the policy returned them and the dimension
// is enabled.
func (h *handler) enforceDownloadRateLimit(w http.ResponseWriter, reqID string, access filetransfer.AccessRequest) bool {
	serverID := access.ServerID
	if serverID == "" {
		serverID = h.serverID
	}
	checks := []dimensionCheck{{h.downloadRateLimits.server, serverID}}
	if access.ChannelID != "" {
		checks = append(checks, dimensionCheck{h.downloadRateLimits.channel, access.ChannelID})
	}
	if access.UploaderID != "" {
		checks = append(checks, dimensionCheck{h.downloadRateLimits.user, access.UploaderID})
	}
	return h.evaluateRateLimit(w, reqID, checks...)
}

// evaluateRateLimit checks every enabled dimension that has a key, writes the
// effective bucket's X-RateLimit-* headers and returns false after writing
// the canonical 429 rate_limited envelope when any dimension is exhausted.
//
// All enabled dimensions are evaluated (and counted) even if an earlier one
// rejects, so retries cannot bypass the remaining dimensions. The reported
// headers come from the tightest bucket: any rejecting bucket wins, then the
// smallest Remaining, then the smallest Limit. When no dimension is active
// the sentinel headers set in ServeHTTP are kept and the request is allowed.
func (h *handler) evaluateRateLimit(w http.ResponseWriter, reqID string, checks ...dimensionCheck) bool {
	decisions := make([]ratelimit.Decision, 0, len(checks))
	for _, check := range checks {
		if check.limiter == nil || check.key == "" {
			continue
		}
		decisions = append(decisions, check.limiter.Check(check.key))
	}
	if len(decisions) == 0 {
		return true
	}
	effective := decisions[0]
	for _, decision := range decisions[1:] {
		if preferRateLimitDecision(decision, effective) {
			effective = decision
		}
	}
	hdr := w.Header()
	hdr.Set(headerRateLimitLimit, strconv.Itoa(effective.Limit))
	hdr.Set(headerRateLimitRemaining, strconv.Itoa(effective.Remaining))
	hdr.Set(headerRateLimitReset, strconv.FormatInt(effective.ResetUnix, 10))
	if effective.Allowed {
		return true
	}
	hdr.Set(headerRetryAfter, strconv.Itoa(effective.RetryAfterSeconds))
	writeHTTPError(w, reqID, &httpError{Code: "rate_limited", Message: rateLimitExceededMessage})
	return false
}

// preferRateLimitDecision reports whether candidate describes a tighter
// constraint than current, so the response headers represent the bucket that
// actually limits the caller.
func preferRateLimitDecision(candidate, current ratelimit.Decision) bool {
	if candidate.Allowed != current.Allowed {
		// Never mask a rejection behind an allowed bucket.
		return !candidate.Allowed
	}
	if !candidate.Allowed {
		if candidate.RetryAfterSeconds != current.RetryAfterSeconds {
			return candidate.RetryAfterSeconds > current.RetryAfterSeconds
		}
	}
	if candidate.Remaining != current.Remaining {
		return candidate.Remaining < current.Remaining
	}
	if candidate.Limit != current.Limit {
		return candidate.Limit < current.Limit
	}
	if candidate.ResetUnix != current.ResetUnix {
		return candidate.ResetUnix > current.ResetUnix
	}
	return false
}
