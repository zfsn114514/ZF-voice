package filetransfer

import (
	"context"
	"regexp"
	"time"
)

// Contract hard limits (docs/contracts/conventions.json, uploadSession.json and
// attachment.json). MaxUploadBytes is a fixed decimal 5 GB ceiling, not a
// tunable configuration value.
const (
	// MaxUploadBytes is the single-attachment hard ceiling: 5,000,000,000 bytes.
	MaxUploadBytes int64 = 5000000000
	// MinChunkSize is the smallest configurable chunk size (1 MiB).
	MinChunkSize int64 = 1 << 20
	// DefaultChunkSize is the default chunk size (8 MiB).
	DefaultChunkSize int64 = 8 << 20
	// MaxChunkSize is the largest configurable chunk size (16 MiB).
	MaxChunkSize int64 = 16 << 20
	// MinChunkIndex is the first chunk index of an upload session.
	MinChunkIndex = 0
	// MaxChunkIndex is the last permitted chunk index (0..596, 597 chunks).
	MaxChunkIndex = 596
	// MaxChunkCount is the maximum number of chunks in a session.
	MaxChunkCount = MaxChunkIndex + 1
	// DefaultSessionTTL is the default upload session lifetime (24 hours).
	DefaultSessionTTL = 24 * time.Hour
	// MaxFilenameLength is the maximum attachment filename length in runes.
	MaxFilenameLength = 255
)

// Internal implementation constants.
const (
	formatVersion = 1
	copyBufSize   = 32 * 1024
	timeLayout    = "2006-01-02T15:04:05.000Z"
)

// Status is the upload session state machine, collapsed to the four contract
// values active|completed|aborted|expired.
type Status string

const (
	StatusActive    Status = "active"
	StatusCompleted Status = "completed"
	StatusAborted   Status = "aborted"
	StatusExpired   Status = "expired"
)

// Operation identifies the file transfer action being authorized. The
// permission callback is invoked for every operation, including each chunk.
type Operation string

const (
	OpCreate     Operation = "create"
	OpWriteChunk Operation = "write_chunk"
	OpQuery      Operation = "query"
	OpComplete   Operation = "complete"
	OpAbort      Operation = "abort"
	OpDownload   Operation = "download"
	OpDelete     Operation = "delete"
)

// AccessRequest is passed to the injected Authorize callback. ChunkIndex is -1
// for operations other than OpWriteChunk. At OpCreate, UploadSessionID is the
// identifier that will be assigned if creation is allowed, and Filename is the
// raw (not yet sanitized) request value.
type AccessRequest struct {
	Operation       Operation
	UploadSessionID string
	AttachmentID    string
	ServerID        string
	ChannelID       string
	UploaderID      string
	ChunkIndex      int
	Filename        string
	MimeType        string
}

// AuthorizeFunc re-evaluates current server/channel/member permissions for one
// operation. It must return nil to allow and any non-nil error to deny; a
// denial is surfaced as a forbidden contract error. A nil callback allows all
// operations, so production wiring must always inject an authoritative check.
type AuthorizeFunc func(ctx context.Context, req AccessRequest) error

// QuotaRequest is passed to the injected QuotaChecker callback.
type QuotaRequest struct {
	ServerID        string
	ChannelID       string
	UploaderID      string
	UploadSessionID string
	// AdditionalBytes is the new storage reservation to admit. At creation it
	// is the declared totalBytes, or MaxUploadBytes when the total is unknown
	// (worst-case reservation). At completion it is 0 (the reservation is
	// already held) and the callback re-verifies that storage is still allowed.
	AdditionalBytes int64
	// TotalBytes is the declared total when known, otherwise nil.
	TotalBytes *int64
}

// QuotaChecker reports whether additional server storage may be reserved or
// whether a completion is still within quota. Return nil to allow and any
// non-nil error to reject; every rejection maps to quota_exceeded.
type QuotaChecker func(ctx context.Context, req QuotaRequest) error

// Quota release reasons reported through QuotaReleaseFunc.
const (
	ReleaseReasonAborted = "aborted"
	ReleaseReasonExpired = "expired"
	ReleaseReasonDeleted = "deleted"
	// ReleaseReasonCompleted reports the excess of a worst-case reservation
	// (unknown total at creation) that is returned once the actual committed
	// size is known. The committed bytes remain accounted until deletion.
	ReleaseReasonCompleted = "completed"
	// ReleaseReasonReconciled reports committed bytes released because a
	// startup reconciliation pass removed an attachment that no completed
	// upload session referenced (crash leftover).
	ReleaseReasonReconciled = "reconciled"
)

// QuotaRelease describes storage reservation or committed bytes that no longer
// count against server quota.
type QuotaRelease struct {
	ServerID        string
	ChannelID       string
	UploaderID      string
	UploadSessionID string
	AttachmentID    string
	Bytes           int64
	Reason          string
}

// QuotaReleaseFunc is notified after an aborted/expired upload session releases
// its reservation, when completion shrinks a worst-case unknown-total
// reservation to the actual committed size, after a committed attachment is
// deleted, and when Engine.Reconcile tombstones or removes orphan attachments.
// It runs synchronously after the state change; errors cannot be returned.
type QuotaReleaseFunc func(ctx context.Context, release QuotaRelease)

// MIMEValidator validates an attachment MIME type together with its sanitized
// filename. Return nil to allow and any non-nil error to reject; every
// rejection maps to unsupported_media_type. A nil validator in Config uses
// DefaultMIMEValidator. Binary signature validation is enforced separately by
// Config.Content (DefaultContentValidator).
type MIMEValidator func(mimeType, filename string) error

// Config configures an Engine. RootDir is required; every other field has a
// safe default (clock=time.Now, chunkSize=8 MiB, sessionTTL=24h,
// MIME=DefaultMIMEValidator, no quota, allow-all authorization).
type Config struct {
	// RootDir is the data volume directory for temporary chunks, committed
	// objects, metadata and session state. Created if missing.
	RootDir string
	// ChunkSize is the default chunk size in bytes (0 means 8 MiB; otherwise
	// must be within 1 MiB..16 MiB).
	ChunkSize int64
	// SessionTTL is the default upload session lifetime (0 means 24 hours).
	SessionTTL time.Duration
	// Clock returns the current time; nil uses time.Now.
	Clock func() time.Time
	// Authorize is re-checked for every operation. nil allows all.
	Authorize AuthorizeFunc
	// Quota checks server storage quota at creation and completion. nil skips.
	Quota QuotaChecker
	// OnQuotaRelease is notified when reservations or committed bytes are
	// released. nil skips.
	OnQuotaRelease QuotaReleaseFunc
	// MIME validates MIME type and filename. nil uses DefaultMIMEValidator.
	MIME MIMEValidator
	// Content validates the leading content bytes against the declared MIME
	// type (binary file signature verification). It is checked when chunk 0 is
	// written and again at completion. nil uses DefaultContentValidator.
	Content ContentValidator
}

// CreateRequest creates a resumable upload session. TotalBytes and SHA256Hex
// are optional when the client does not know them yet; they must then be
// supplied at completion. ChunkSize and TTL of zero use the engine defaults.
type CreateRequest struct {
	ServerID   string
	ChannelID  string
	UploaderID string
	Filename   string
	MimeType   string
	TotalBytes *int64
	SHA256Hex  string
	ChunkSize  int64
	TTL        time.Duration
}

// CompleteRequest completes an upload session. TotalBytes may be nil only when
// the total was already declared at creation. SHA256Hex is required. Filename
// and MimeType are optional; when present they must equal the session values.
type CompleteRequest struct {
	TotalBytes *int64
	SHA256Hex  string
	Filename   string
	MimeType   string
}

// UploadSession is the client-visible resumable session snapshot
// (docs/contracts/schemas/uploadSession.json).
type UploadSession struct {
	UploadSessionID      string `json:"uploadSessionId"`
	ServerID             string `json:"serverId"`
	ChannelID            string `json:"channelId"`
	UploaderID           string `json:"uploaderId"`
	Status               Status `json:"status"`
	MaxBytes             int64  `json:"maxBytes"`
	ChunkSize            int64  `json:"chunkSize"`
	TotalBytes           *int64 `json:"totalBytes"`
	UploadedBytes        int64  `json:"uploadedBytes"`
	ReceivedChunkIndexes []int  `json:"receivedChunkIndexes"`
	CreatedAt            string `json:"createdAt"`
	ExpiresAt            string `json:"expiresAt"`
}

// UploadChunkResult is returned after a chunk is durably accepted
// (uploadSession.json#/$defs/UploadChunkResult).
type UploadChunkResult struct {
	ChunkIndex     int   `json:"chunkIndex"`
	ChunkSizeBytes int64 `json:"chunkSizeBytes"`
	UploadedBytes  int64 `json:"uploadedBytes"`
}

// UploadCompleteResult is returned after atomic commit
// (uploadSession.json#/$defs/UploadCompleteResult).
type UploadCompleteResult struct {
	AttachmentID string `json:"attachmentId"`
	SizeBytes    int64  `json:"sizeBytes"`
	SHA256Hex    string `json:"sha256Hex"`
	MimeType     string `json:"mimeType"`
	Filename     string `json:"filename"`
	CommittedAt  string `json:"committedAt"`
}

// Attachment is the client-visible attachment metadata
// (docs/contracts/schemas/attachment.json). The internal storage key is never
// part of this struct and is never serialized to clients.
type Attachment struct {
	AttachmentID string  `json:"attachmentId"`
	ServerID     string  `json:"serverId"`
	ChannelID    string  `json:"channelId"`
	UploaderID   string  `json:"uploaderId"`
	Filename     string  `json:"filename"`
	MimeType     string  `json:"mimeType"`
	SizeBytes    int64   `json:"sizeBytes"`
	SHA256Hex    string  `json:"sha256Hex"`
	DownloadURL  string  `json:"downloadUrl,omitempty"`
	CreatedAt    string  `json:"createdAt"`
	DeletedAt    *string `json:"deletedAt"`
}

// chunkRecord is the persisted per-chunk metadata.
type chunkRecord struct {
	Index     int    `json:"index"`
	Size      int64  `json:"size"`
	SHA256Hex string `json:"sha256Hex"`
}

// sessionState is the self-describing session.json persisted inside each
// session's temporary directory. Reopening the store restores sessions from it.
type sessionState struct {
	FormatVersion   int           `json:"formatVersion"`
	UploadSessionID string        `json:"uploadSessionId"`
	ServerID        string        `json:"serverId"`
	ChannelID       string        `json:"channelId"`
	UploaderID      string        `json:"uploaderId"`
	Filename        string        `json:"filename"`
	StorageName     string        `json:"storageName"`
	MimeType        string        `json:"mimeType"`
	Status          Status        `json:"status"`
	MaxBytes        int64         `json:"maxBytes"`
	ChunkSize       int64         `json:"chunkSize"`
	TotalBytes      *int64        `json:"totalBytes"`
	SHA256Hex       string        `json:"sha256Hex,omitempty"`
	UploadedBytes   int64         `json:"uploadedBytes"`
	Chunks          []chunkRecord `json:"chunks"`
	ReservedBytes   int64         `json:"reservedBytes"`
	AttachmentID    string        `json:"attachmentId,omitempty"`
	CommittedAt     string        `json:"committedAt,omitempty"`
	CreatedAt       string        `json:"createdAt"`
	UpdatedAt       string        `json:"updatedAt"`
	ExpiresAt       string        `json:"expiresAt"`
}

// attachmentRecord is the persisted host-side attachment metadata. StorageKey
// is internal and only used for audit/self-description; the engine resolves
// object paths from the validated attachmentId alone.
type attachmentRecord struct {
	FormatVersion int     `json:"formatVersion"`
	AttachmentID  string  `json:"attachmentId"`
	ServerID      string  `json:"serverId"`
	ChannelID     string  `json:"channelId"`
	UploaderID    string  `json:"uploaderId"`
	Filename      string  `json:"filename"`
	StorageName   string  `json:"storageName"`
	MimeType      string  `json:"mimeType"`
	SizeBytes     int64   `json:"sizeBytes"`
	SHA256Hex     string  `json:"sha256Hex"`
	StorageKey    string  `json:"storageKey"`
	CreatedAt     string  `json:"createdAt"`
	DeletedAt     *string `json:"deletedAt,omitempty"`
}

func (r attachmentRecord) public() Attachment {
	return Attachment{
		AttachmentID: r.AttachmentID,
		ServerID:     r.ServerID,
		ChannelID:    r.ChannelID,
		UploaderID:   r.UploaderID,
		Filename:     r.Filename,
		MimeType:     r.MimeType,
		SizeBytes:    r.SizeBytes,
		SHA256Hex:    r.SHA256Hex,
		CreatedAt:    r.CreatedAt,
		DeletedAt:    r.DeletedAt,
	}
}

var (
	uuidV7Pattern  = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`)
	sha256HexRegex = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

// IsUUIDv7 reports whether s is a canonical lowercase RFC 9562 UUIDv7 string
// as required for all contract resource identifiers.
func IsUUIDv7(s string) bool { return uuidV7Pattern.MatchString(s) }

func validSHA256Hex(s string) bool { return sha256HexRegex.MatchString(s) }
