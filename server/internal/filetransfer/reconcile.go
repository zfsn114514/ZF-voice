package filetransfer

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

// ReconcileReport summarizes a full-store reconciliation pass. It contains
// only counts and resource identifiers, never filesystem paths or filenames,
// so it can be logged without leaking storage layout details.
type ReconcileReport struct {
	// StrayUploadDirsRemoved is the number of uploads/<id> directories that
	// lacked session.json (leftovers from an interrupted session creation).
	StrayUploadDirsRemoved int
	// TempFilesRemoved counts leftover temporary files removed: chunk
	// *.part files, complete staging assemble.tmp files, atomic-write *.tmp
	// files, chunk files not recorded in an active session, and temporary
	// files left behind by terminal (completed/aborted/expired) sessions.
	TempFilesRemoved int
	// OrphanObjectsRemoved is the number of objects/<uuid> files removed
	// because no attachment metadata record existed for them (crash between
	// object rename and metadata persist).
	OrphanObjectsRemoved int
	// DeletedObjectsRemoved is the number of object files removed because
	// their metadata was already marked deleted (residual bytes after a
	// crash or external restore).
	DeletedObjectsRemoved int
	// OrphanAttachmentsRemoved is the number of live attachment records
	// (metadata + object) removed because no completed upload session
	// references them (crash after metadata persist but before the session
	// was marked completed).
	OrphanAttachmentsRemoved int
	// MetadataMarkedDeleted is the number of live attachment records whose
	// object file was missing; they are tombstoned (DeletedAt set) and their
	// committed bytes are released from quota.
	MetadataMarkedDeleted int
	// QuotaBytesReleased is the total committed bytes released through the
	// injected OnQuotaRelease callback during this pass.
	QuotaBytesReleased int64
	// InconsistentSessions lists active session ids whose recorded chunks are
	// missing or have an unexpected size on disk. Such sessions are left
	// untouched (never silently rewritten); completion will fail until an
	// operator inspects the volume.
	InconsistentSessions []string
	// InconsistentAttachments lists live attachment ids whose object file is
	// not a regular file of the recorded size. They are left untouched.
	InconsistentAttachments []string
}

// Empty reports whether the pass found and fixed nothing. Inconsistent
// entries keep the report non-empty so startup logging surfaces them.
func (r ReconcileReport) Empty() bool {
	return r.StrayUploadDirsRemoved == 0 &&
		r.TempFilesRemoved == 0 &&
		r.OrphanObjectsRemoved == 0 &&
		r.DeletedObjectsRemoved == 0 &&
		r.OrphanAttachmentsRemoved == 0 &&
		r.MetadataMarkedDeleted == 0 &&
		r.QuotaBytesReleased == 0 &&
		len(r.InconsistentSessions) == 0 &&
		len(r.InconsistentAttachments) == 0
}

func removeFileIfExists(path string) (bool, error) {
	err := os.Remove(path)
	if err == nil {
		return true, nil
	}
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	return false, err
}

func parseChunkFileName(name string) (int, bool) {
	if !strings.HasSuffix(name, ".chunk") {
		return 0, false
	}
	base := strings.TrimSuffix(name, ".chunk")
	if base == "" {
		return 0, false
	}
	if len(base) > 1 && base[0] == '0' {
		return 0, false
	}
	for i := 0; i < len(base); i++ {
		if base[i] < '0' || base[i] > '9' {
			return 0, false
		}
	}
	index, err := strconv.Atoi(base)
	if err != nil || index < MinChunkIndex || index > MaxChunkIndex {
		return 0, false
	}
	return index, true
}

// Reconcile walks the storage root and repairs leftovers that a process crash
// or external cleanup can leave behind:
//
//   - upload directories without session.json are deleted;
//   - leftover .part, assemble.tmp and atomic-write *.tmp files are removed;
//   - unrecorded chunk files in active sessions and all temporary files of
//     terminal sessions are removed while recorded chunks of active sessions
//     are preserved;
//   - objects without metadata, and objects whose metadata is already marked
//     deleted, are removed;
//   - live metadata whose object is missing is tombstoned (DeletedAt set) and
//     its committed bytes are released from quota;
//   - live attachments (metadata + object) not referenced by any completed
//     session are removed and their committed bytes are released from quota
//     with ReleaseReasonReconciled.
//
// Recorded chunks that are missing or have the wrong size, and live
// attachments whose object size does not match metadata, are reported as
// inconsistent but never auto-modified. The pass is best-effort: it keeps
// going after individual failures and returns a joined error describing them.
//
// Reconcile must be called while no mutating Engine operation is in flight
// (the host invokes it once at startup before serving requests). It is
// idempotent: a second pass over a consistent store changes nothing and
// returns an empty report.
func (e *Engine) Reconcile(ctx context.Context) (ReconcileReport, error) {
	ctx = nonNilContext(ctx)
	var report ReconcileReport
	var errs []error
	addErr := func(err error) {
		if err != nil {
			errs = append(errs, err)
		}
	}
	canceled := func() error {
		if err := ctx.Err(); err != nil {
			return fmt.Errorf("filetransfer: reconcile canceled: %w", err)
		}
		return nil
	}
	if err := canceled(); err != nil {
		return report, err
	}
	now := e.now()

	// 1. Upload directories: remove stray creation leftovers (no session.json).
	uploadEntries, err := os.ReadDir(e.uploadsDir)
	if err != nil {
		return report, fmt.Errorf("filetransfer: read uploads dir: %w", err)
	}
	for _, entry := range uploadEntries {
		if !entry.IsDir() {
			continue
		}
		if err := canceled(); err != nil {
			addErr(err)
			return report, errors.Join(errs...)
		}
		id := entry.Name()
		if _, statErr := os.Stat(e.sessionFile(id)); errors.Is(statErr, os.ErrNotExist) {
			if rmErr := os.RemoveAll(e.sessionDir(id)); rmErr != nil {
				addErr(fmt.Errorf("remove stray upload directory %s: %w", id, rmErr))
			} else {
				report.StrayUploadDirsRemoved++
			}
			continue
		} else if statErr != nil {
			addErr(fmt.Errorf("stat session file %s: %w", id, statErr))
			continue
		}

		h := e.sessionHandleFor(id)
		if h == nil {
			addErr(fmt.Errorf("session %s is present on disk but was not loaded", id))
			continue
		}
		h.mu.Lock()
		st := cloneState(h.state)
		h.mu.Unlock()

		// session.json.tmp is left by an interrupted atomic session write.
		if removed, rmErr := removeFileIfExists(e.sessionFile(id) + ".tmp"); rmErr != nil {
			addErr(fmt.Errorf("remove session temp file %s: %w", id, rmErr))
		} else if removed {
			report.TempFilesRemoved++
		}

		if st.Status == StatusActive {
			if removed, rmErr := removeFileIfExists(e.stagingPath(id)); rmErr != nil {
				addErr(fmt.Errorf("remove staging file %s: %w", id, rmErr))
			} else if removed {
				report.TempFilesRemoved++
			}
			recorded := make(map[int]int64, len(st.Chunks))
			for _, rec := range st.Chunks {
				recorded[rec.Index] = rec.Size
			}
			seen := make(map[int]bool, len(recorded))
			inconsistent := false
			entries, readErr := os.ReadDir(e.chunksDir(id))
			if readErr != nil && !errors.Is(readErr, os.ErrNotExist) {
				addErr(fmt.Errorf("read chunks dir of session %s: %w", id, readErr))
			} else if readErr == nil {
				for _, ent := range entries {
					path := filepath.Join(e.chunksDir(id), ent.Name())
					if ent.IsDir() {
						if rmErr := os.RemoveAll(path); rmErr != nil {
							addErr(fmt.Errorf("remove unexpected directory in chunks of session %s: %w", id, rmErr))
						} else {
							report.TempFilesRemoved++
						}
						continue
					}
					if idx, ok := parseChunkFileName(ent.Name()); ok {
						if wantSize, isRecorded := recorded[idx]; isRecorded {
							info, infoErr := ent.Info()
							if infoErr != nil {
								addErr(fmt.Errorf("stat chunk %d of session %s: %w", idx, id, infoErr))
								inconsistent = true
								continue
							}
							if info.Mode().IsRegular() && info.Size() == wantSize {
								seen[idx] = true
							} else {
								// Keep the mismatching file as evidence and
								// report the session; never rewrite progress.
								inconsistent = true
							}
							continue
						}
					}
					// *.part files, unrecorded chunk files (crash between
					// rename and session persist) and unknown leftovers.
					if removed, rmErr := removeFileIfExists(path); rmErr != nil {
						addErr(fmt.Errorf("remove temp file in session %s: %w", id, rmErr))
					} else if removed {
						report.TempFilesRemoved++
					}
				}
			}
			for idx := range recorded {
				if !seen[idx] {
					inconsistent = true
				}
			}
			if inconsistent {
				report.InconsistentSessions = append(report.InconsistentSessions, id)
			}
			continue
		}

		// Terminal sessions keep only session.json; remove any temporary
		// files or chunk directories that survived a crash or old cleanup.
		if removed, rmErr := removeFileIfExists(e.stagingPath(id)); rmErr != nil {
			addErr(fmt.Errorf("remove staging file %s: %w", id, rmErr))
		} else if removed {
			report.TempFilesRemoved++
		}
		entries, readErr := os.ReadDir(e.chunksDir(id))
		if readErr != nil && !errors.Is(readErr, os.ErrNotExist) {
			addErr(fmt.Errorf("read chunks dir of session %s: %w", id, readErr))
		} else if readErr == nil {
			for _, ent := range entries {
				path := filepath.Join(e.chunksDir(id), ent.Name())
				if rmErr := os.RemoveAll(path); rmErr != nil {
					addErr(fmt.Errorf("remove temp file of terminal session %s: %w", id, rmErr))
				} else {
					report.TempFilesRemoved++
				}
			}
			_ = os.Remove(e.chunksDir(id))
		}
	}

	// 2. Attachment metadata temporary files.
	metadataEntries, err := os.ReadDir(e.metadataDir)
	if err != nil {
		return report, errors.Join(append(errs, fmt.Errorf("filetransfer: read metadata dir: %w", err))...)
	}
	for _, entry := range metadataEntries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json.tmp") {
			continue
		}
		if removed, rmErr := removeFileIfExists(filepath.Join(e.metadataDir, entry.Name())); rmErr != nil {
			addErr(fmt.Errorf("remove metadata temp file %s: %w", entry.Name(), rmErr))
		} else if removed {
			report.TempFilesRemoved++
		}
	}

	// 3. Collect attachment ids referenced by completed sessions. Session
	// handles are snapshotted under the engine read lock and released before
	// taking any per-session lock so lock order matches the rest of the engine.
	e.mu.RLock()
	sessionHandles := make([]*sessionHandle, 0, len(e.sessions))
	for _, h := range e.sessions {
		sessionHandles = append(sessionHandles, h)
	}
	e.mu.RUnlock()
	referenced := make(map[string]bool, len(sessionHandles))
	for _, h := range sessionHandles {
		h.mu.Lock()
		if h.state.Status == StatusCompleted && h.state.AttachmentID != "" {
			referenced[h.state.AttachmentID] = true
		}
		h.mu.Unlock()
	}

	// 4. Reconcile attachment metadata against the object store.
	e.mu.RLock()
	attachmentIDs := make([]string, 0, len(e.attachments))
	for id := range e.attachments {
		attachmentIDs = append(attachmentIDs, id)
	}
	e.mu.RUnlock()
	sort.Strings(attachmentIDs)
	for _, id := range attachmentIDs {
		if err := canceled(); err != nil {
			addErr(err)
			return report, errors.Join(errs...)
		}
		ah := e.attachmentHandleFor(id)
		if ah == nil {
			continue
		}
		ah.mu.Lock()
		rec := ah.record
		objectPath := e.objectPath(rec.AttachmentID)
		info, statErr := os.Stat(objectPath)
		objectExists := statErr == nil
		if statErr != nil && !errors.Is(statErr, os.ErrNotExist) {
			addErr(fmt.Errorf("stat object of attachment %s: %w", rec.AttachmentID, statErr))
			ah.mu.Unlock()
			continue
		}
		if rec.DeletedAt != nil {
			if objectExists {
				if info.IsDir() {
					report.InconsistentAttachments = append(report.InconsistentAttachments, rec.AttachmentID)
					ah.mu.Unlock()
					continue
				}
				if rmErr := os.Remove(objectPath); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
					addErr(fmt.Errorf("remove object of deleted attachment %s: %w", rec.AttachmentID, rmErr))
				} else {
					report.DeletedObjectsRemoved++
				}
			}
			ah.mu.Unlock()
			continue
		}
		if !objectExists {
			// Live metadata without bytes (crash during delete before the
			// tombstone was persisted, or external file loss): tombstone the
			// record and release its committed bytes.
			updated := rec
			deletedAt := formatTime(now)
			updated.DeletedAt = &deletedAt
			if persistErr := e.persistAttachment(updated); persistErr != nil {
				addErr(fmt.Errorf("mark attachment %s deleted: %w", rec.AttachmentID, persistErr))
				ah.mu.Unlock()
				continue
			}
			ah.record = updated
			report.MetadataMarkedDeleted++
			report.QuotaBytesReleased += rec.SizeBytes
			e.releaseQuota(ctx, QuotaRelease{
				ServerID:     rec.ServerID,
				ChannelID:    rec.ChannelID,
				UploaderID:   rec.UploaderID,
				AttachmentID: rec.AttachmentID,
				Bytes:        rec.SizeBytes,
				Reason:       ReleaseReasonDeleted,
			})
			ah.mu.Unlock()
			continue
		}
		if !referenced[rec.AttachmentID] {
			// Live metadata + object never became a completed session (crash
			// between metadata persist and session persist). Remove both and
			// release the committed bytes.
			if rmErr := os.Remove(objectPath); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
				addErr(fmt.Errorf("remove orphan attachment object %s: %w", rec.AttachmentID, rmErr))
				ah.mu.Unlock()
				continue
			}
			if rmErr := os.Remove(e.metadataPath(rec.AttachmentID)); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
				addErr(fmt.Errorf("remove orphan attachment metadata %s: %w", rec.AttachmentID, rmErr))
				ah.mu.Unlock()
				continue
			}
			ah.mu.Unlock()
			e.mu.Lock()
			delete(e.attachments, rec.AttachmentID)
			e.mu.Unlock()
			report.OrphanAttachmentsRemoved++
			report.QuotaBytesReleased += rec.SizeBytes
			e.releaseQuota(ctx, QuotaRelease{
				ServerID:     rec.ServerID,
				ChannelID:    rec.ChannelID,
				UploaderID:   rec.UploaderID,
				AttachmentID: rec.AttachmentID,
				Bytes:        rec.SizeBytes,
				Reason:       ReleaseReasonReconciled,
			})
			continue
		}
		if !info.Mode().IsRegular() || info.Size() != rec.SizeBytes {
			report.InconsistentAttachments = append(report.InconsistentAttachments, rec.AttachmentID)
		}
		ah.mu.Unlock()
	}

	// 5. Remove object files that have no metadata record at all.
	objectEntries, err := os.ReadDir(e.objectsDir)
	if err != nil {
		return report, errors.Join(append(errs, fmt.Errorf("filetransfer: read objects dir: %w", err))...)
	}
	e.mu.RLock()
	knownAttachments := make(map[string]struct{}, len(e.attachments))
	for id := range e.attachments {
		knownAttachments[id] = struct{}{}
	}
	e.mu.RUnlock()
	for _, entry := range objectEntries {
		if err := canceled(); err != nil {
			addErr(err)
			return report, errors.Join(errs...)
		}
		if entry.IsDir() {
			continue
		}
		name := entry.Name()
		if !IsUUIDv7(name) {
			continue
		}
		if _, ok := knownAttachments[name]; ok {
			continue
		}
		path := filepath.Join(e.objectsDir, name)
		if rmErr := os.Remove(path); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
			addErr(fmt.Errorf("remove orphan object %s: %w", name, rmErr))
			continue
		}
		report.OrphanObjectsRemoved++
	}

	return report, errors.Join(errs...)
}
