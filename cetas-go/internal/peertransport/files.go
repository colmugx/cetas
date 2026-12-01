package peertransport

import (
	"fmt"
	"io"
	"os"
)

func readBoundedEntry(f *os.File, limit int64) ([]byte, error) {
	b, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err == nil && int64(len(b)) > limit {
		return nil, fmt.Errorf("peer metadata exceeds %d bytes: %s", limit, f.Name())
	}
	return b, err
}
