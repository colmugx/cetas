package peer

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/colmugx/cetas/cetas-go/internal/peertransport"
)

// Registry is the on-disk `<CETAS_HOME>/peers/` directory. It publishes one
// descriptor per live session and never infers liveness from a PID: a
// descriptor is reachable only while its kernel lease is held and its
// endpoint authenticates the current user.
type Registry struct {
	Dir string
}

// NewRegistry binds the private peer directory.
func NewRegistry(dir string) *Registry { return &Registry{Dir: dir} }

// Ensure creates and verifies the private directory.
func (r *Registry) Ensure() error { return peertransport.EnsurePrivateDir(r.Dir) }

// descriptorPath is the canonical metadata file for one session.
func (r *Registry) descriptorPath(sessionID string) string {
	return filepath.Join(r.Dir, sessionID+".json")
}

// leasePath is the kernel-liveness file for one session.
func (r *Registry) leasePath(sessionID string) string {
	return filepath.Join(r.Dir, sessionID+".lock")
}

// endpointPath is the canonical transport address for one session.
func (r *Registry) endpointPath(sessionID string) string {
	return peertransport.PeerEndpoint(r.Dir, sessionID)
}

// endpointFor returns the wire spelling of this session's endpoint.
func (r *Registry) endpointFor(sessionID string) string {
	return peertransport.EndpointWire(r.endpointPath(sessionID))
}

// Publish atomically replaces the descriptor for its session. The caller must
// already hold the session's lease and listen on the published endpoint.
func (r *Registry) Publish(d Descriptor) error {
	if err := r.Ensure(); err != nil {
		return err
	}
	// The endpoint is derived from the registry and session id, so a
	// descriptor cannot point discovery at an arbitrary path.
	if d.Endpoint != r.endpointFor(d.SessionID) {
		return fmt.Errorf("%w: endpoint does not belong to this session", ErrInvalidField)
	}
	line, err := d.Encode()
	if err != nil {
		return err
	}
	line = append(line, '\n')
	path := r.descriptorPath(d.SessionID)
	tmp, err := os.CreateTemp(r.Dir, "."+d.SessionID+".json.*")
	if err != nil {
		return fmt.Errorf("publish descriptor: %w", err)
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName)
	if err := peertransport.RestrictFile(tmp); err != nil {
		tmp.Close()
		return err
	}
	if _, err := tmp.Write(line); err != nil {
		tmp.Close()
		return fmt.Errorf("publish descriptor: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		return fmt.Errorf("publish descriptor: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmpName, path)
}

// Remove deletes only this session's own files. A descriptor or endpoint that
// belongs to another session (or a symlink) is never touched.
func (r *Registry) Remove(sessionID string) error {
	var first error
	for _, path := range []string{r.descriptorPath(sessionID), r.endpointPath(sessionID)} {
		if err := peertransport.RemoveOwned(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			if first == nil {
				first = err
			}
		}
	}
	return first
}

// Active reports whether this session's endpoint answers an authenticated
// same-user connection.
//
// Reachability is proven by the transport, not by a metadata heuristic: a
// descriptor whose process died, whose socket was replaced, or whose owner is
// another user is not a peer. The kernel lease still serializes ownership at
// bind time (and releases on crash); it is deliberately not required here
// because the JS host uses an exclusive-create lease rather than `flock` and
// the two hosts must discover each other.
func (r *Registry) Active(ctx context.Context, sessionID string) bool {
	return probeEndpoint(ctx, r.endpointPath(sessionID))
}

// List returns every reachable peer except the caller's own session.
func (r *Registry) List(ctx context.Context, self string) ([]Descriptor, error) {
	entries, err := os.ReadDir(r.Dir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}
	peers := make([]Descriptor, 0, len(entries))
	for _, entry := range entries {
		name := entry.Name()
		if entry.IsDir() || !strings.HasSuffix(name, ".json") || strings.HasPrefix(name, ".") {
			continue
		}
		sessionID := strings.TrimSuffix(name, ".json")
		if sessionID == self || !isSessionID(sessionID) {
			continue
		}
		d, err := r.read(ctx, sessionID)
		if err != nil {
			// A stale, foreign, or malformed descriptor is not a peer. It is
			// skipped rather than treated as an error, and never repaired here.
			continue
		}
		peers = append(peers, d)
	}
	sort.Slice(peers, func(i, j int) bool { return peers[i].StartedAtMS < peers[j].StartedAtMS })
	return peers, nil
}

// Inspect returns one reachable peer.
func (r *Registry) Inspect(ctx context.Context, sessionID, self string) (Descriptor, error) {
	if sessionID == self || !isSessionID(sessionID) {
		return Descriptor{}, ErrNotFound
	}
	return r.read(ctx, sessionID)
}

func (r *Registry) read(ctx context.Context, sessionID string) (Descriptor, error) {
	path := r.descriptorPath(sessionID)
	info, err := os.Lstat(path)
	if err != nil {
		return Descriptor{}, ErrNotFound
	}
	if err := peertransport.VerifyOwnedEntry(path, info, 64*1024); err != nil {
		return Descriptor{}, err
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return Descriptor{}, err
	}
	d, err := DecodeDescriptor(rawTrailingNewline(raw))
	if err != nil {
		return Descriptor{}, err
	}
	if d.SessionID != sessionID {
		return Descriptor{}, fmt.Errorf("%w: descriptor identity", ErrInvalidField)
	}
	if d.Endpoint != r.endpointFor(sessionID) {
		return Descriptor{}, fmt.Errorf("%w: endpoint does not match the registry entry", ErrInvalidField)
	}
	if !r.Active(ctx, sessionID) {
		return Descriptor{}, ErrNotFound
	}
	return d, nil
}

func rawTrailingNewline(raw []byte) []byte {
	for len(raw) > 0 && (raw[len(raw)-1] == '\n' || raw[len(raw)-1] == '\r' || raw[len(raw)-1] == ' ') {
		raw = raw[:len(raw)-1]
	}
	return raw
}

// probeEndpoint checks that a claimed endpoint accepts an authenticated
// same-user connection. A stale socket, a foreign owner, or a missing pipe is
// not reachable.
func probeEndpoint(ctx context.Context, path string) bool {
	probeCtx, cancel := context.WithTimeout(ctx, 500*time.Millisecond)
	defer cancel()
	conn, err := peertransport.Dial(probeCtx, path)
	if err != nil {
		return false
	}
	conn.Close()
	return true
}

// descriptorJSON is used by tests to snapshot a descriptor without validation
// shortcuts leaking into production paths.
func descriptorJSON(d Descriptor) string {
	raw, err := json.Marshal(d)
	if err != nil {
		return ""
	}
	return string(raw)
}
