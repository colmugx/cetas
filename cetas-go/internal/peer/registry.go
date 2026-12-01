package peer

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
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

func validRegistrySession(sessionID string) bool {
	// In particular, Windows must not interpret a session as a device name
	// or its colon as the start of an alternate data stream.
	return isSessionID(sessionID) && filepath.IsLocal(sessionID+".lock")
}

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
	if !validRegistrySession(d.SessionID) {
		return fmt.Errorf("%w: session_id", ErrInvalidField)
	}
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
	tmp, err := peertransport.CreatePrivateTemp(r.Dir, "."+d.SessionID+".json.")
	if err != nil {
		return fmt.Errorf("publish descriptor: %w", err)
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName)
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

// Remove deletes this session's descriptor. The listener owns endpoint cleanup,
// and the lock file stays in place so future owners lock the same entry.
func (r *Registry) Remove(sessionID string) error {
	if !validRegistrySession(sessionID) {
		return fmt.Errorf("%w: session_id", ErrInvalidField)
	}
	err := peertransport.RemoveOwned(r.descriptorPath(sessionID))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	return err
}

// dial requires both the active OS lease and a same-user connection to the
// exact endpoint derived from the registry and session ID.
func (r *Registry) dial(ctx context.Context, sessionID, endpoint string) (net.Conn, error) {
	if !validRegistrySession(sessionID) || endpoint != r.endpointFor(sessionID) {
		return nil, fmt.Errorf("%w: target endpoint is not the registry endpoint", ErrInvalidField)
	}
	checkLease := func() error {
		active, err := peertransport.LeaseActive(r.leasePath(sessionID))
		if err != nil {
			return fmt.Errorf("%w: verify target lease: %v", ErrUnavailable, err)
		}
		if !active {
			return fmt.Errorf("%w: target has no active lease", ErrUnavailable)
		}
		return nil
	}
	if err := checkLease(); err != nil {
		return nil, err
	}
	conn, err := peertransport.Dial(ctx, r.endpointPath(sessionID))
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	// The OS owner may have left while the dial was pending.
	if err := checkLease(); err != nil {
		conn.Close()
		return nil, err
	}
	return conn, nil
}

// List returns every reachable peer except the caller's own session.
func (r *Registry) List(ctx context.Context, self string) ([]Descriptor, error) {
	if err := peertransport.VerifyPrivateDir(r.Dir); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}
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
		if sessionID == self || !validRegistrySession(sessionID) {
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
	if sessionID == self || !validRegistrySession(sessionID) {
		return Descriptor{}, ErrNotFound
	}
	return r.read(ctx, sessionID)
}

func (r *Registry) read(ctx context.Context, sessionID string) (Descriptor, error) {
	if err := peertransport.VerifyPrivateDir(r.Dir); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return Descriptor{}, ErrNotFound
		}
		return Descriptor{}, err
	}
	raw, err := peertransport.ReadOwnedEntry(r.descriptorPath(sessionID), 64*1024)
	if errors.Is(err, os.ErrNotExist) {
		return Descriptor{}, ErrNotFound
	}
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
	probeCtx, cancel := context.WithTimeout(ctx, 500*time.Millisecond)
	defer cancel()
	conn, err := r.dial(probeCtx, sessionID, d.Endpoint)
	if errors.Is(err, ErrUnavailable) {
		return Descriptor{}, ErrNotFound
	}
	if err != nil {
		return Descriptor{}, err
	}
	conn.Close()
	return d, nil
}

func rawTrailingNewline(raw []byte) []byte {
	for len(raw) > 0 && (raw[len(raw)-1] == '\n' || raw[len(raw)-1] == '\r' || raw[len(raw)-1] == ' ') {
		raw = raw[:len(raw)-1]
	}
	return raw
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
