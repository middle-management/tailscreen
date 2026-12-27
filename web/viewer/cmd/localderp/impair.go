package main

import (
	"bufio"
	"encoding/binary"
	"math/rand/v2"
	"net"
	"net/http"
	"sync"
	"time"

	"tailscale.com/derp"
)

// impairment is a bad network, applied to the packets the relay hands out.
// Clients must be kept off the direct path (TS_DEBUG_ALWAYS_USE_DERP=1) to
// feel it. Only relayed packets are lost: the relay's own frames arrive late
// but always arrive, as they would over TCP.
type impairment struct {
	lossPercent float64
	delay       time.Duration
}

func (i impairment) active() bool { return i.lossPercent > 0 || i.delay > 0 }

// wrap makes every relay connection h accepts suffer i.
func (i impairment) wrap(h http.Handler) http.Handler {
	if !i.active() {
		return h
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// Without this header the server answers in HTTP before the frames.
		fastStart := r.Header.Get(derp.FastStartHeader) == "1"
		h.ServeHTTP(&impairedWriter{w, i, !fastStart}, r)
	})
}

type impairedWriter struct {
	http.ResponseWriter
	impairment impairment
	httpFirst  bool
}

func (w *impairedWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	nc, brw, err := w.ResponseWriter.(http.Hijacker).Hijack()
	if err != nil {
		return nil, nil, err
	}
	c := newImpairedConn(nc, w.impairment, w.httpFirst)
	return c, bufio.NewReadWriter(brw.Reader, bufio.NewWriter(c)), nil
}

type lateFrame struct {
	due   time.Time
	bytes []byte
}

// impairedConn cuts what is written into DERP frames ([type:1][len:4 BE]) and
// sends each one late, or not at all.
type impairedConn struct {
	net.Conn
	impairment impairment
	lose       func() bool
	queue      chan lateFrame
	closed     chan struct{}
	closeOnce  sync.Once

	mu        sync.Mutex
	httpFirst bool
	partial   []byte
}

func newImpairedConn(nc net.Conn, i impairment, httpFirst bool) *impairedConn {
	c := &impairedConn{
		Conn: nc, impairment: i, httpFirst: httpFirst,
		lose:   func() bool { return rand.Float64()*100 < i.lossPercent },
		queue:  make(chan lateFrame, 1<<14),
		closed: make(chan struct{}),
	}
	go c.deliver()
	return c
}

func (c *impairedConn) Write(p []byte) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.httpFirst {
		c.httpFirst = false
		return c.Conn.Write(p)
	}
	c.partial = append(c.partial, p...)
	for len(c.partial) >= 5 {
		end := 5 + int(binary.BigEndian.Uint32(c.partial[1:5]))
		if len(c.partial) < end {
			break
		}
		frame := append([]byte(nil), c.partial[:end]...)
		c.partial = c.partial[end:]
		if derp.FrameType(frame[0]) == derp.FrameRecvPacket && c.lose() {
			continue
		}
		select {
		case c.queue <- lateFrame{time.Now().Add(c.impairment.delay), frame}:
		case <-c.closed:
			return 0, net.ErrClosed
		}
	}
	return len(p), nil
}

func (c *impairedConn) deliver() {
	for {
		select {
		case f := <-c.queue:
			time.Sleep(time.Until(f.due))
			if _, err := c.Conn.Write(f.bytes); err != nil {
				c.Close()
				return
			}
		case <-c.closed:
			return
		}
	}
}

func (c *impairedConn) Close() error {
	c.closeOnce.Do(func() { close(c.closed) })
	return c.Conn.Close()
}
