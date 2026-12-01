package peertransport

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"io"
)

// MaxFrameBytes is the hard ceiling for one NDJSON line, excluding the
// terminating newline. A payload above it is refused before it is buffered.
const MaxFrameBytes = 1 << 20

// WriteFrame writes one NDJSON payload followed by a newline.
func WriteFrame(w io.Writer, payload []byte) error {
	if len(payload) > MaxFrameBytes {
		return fmt.Errorf("frame exceeds %d-byte limit", MaxFrameBytes)
	}
	if len(payload) == 0 || bytes.IndexAny(payload, "\r\n") >= 0 {
		return errors.New("frame must be a non-empty single line")
	}
	frame := make([]byte, len(payload)+1)
	copy(frame, payload)
	frame[len(payload)] = '\n'
	return writeAll(w, frame)
}

// ReadFrame reads one bounded NDJSON line. Reuse the reader for a connection
// and close that connection after a framing error.
func ReadFrame(r *bufio.Reader) ([]byte, error) {
	var frame []byte
	for {
		chunk, err := r.ReadSlice('\n')
		if err == nil {
			chunk = chunk[:len(chunk)-1]
		}
		if len(chunk) > MaxFrameBytes-len(frame) {
			return nil, fmt.Errorf("frame exceeds %d-byte limit", MaxFrameBytes)
		}
		frame = append(frame, chunk...)
		switch err {
		case nil:
			if len(frame) == 0 || bytes.IndexByte(frame, '\r') >= 0 {
				return nil, errors.New("frame must be a non-empty single line")
			}
			return frame, nil
		case bufio.ErrBufferFull:
			continue
		case io.EOF:
			if len(frame) != 0 {
				return nil, io.ErrUnexpectedEOF
			}
		}
		return nil, err
	}
}

func writeAll(w io.Writer, b []byte) error {
	for len(b) > 0 {
		n, err := w.Write(b)
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
		b = b[n:]
	}
	return nil
}
