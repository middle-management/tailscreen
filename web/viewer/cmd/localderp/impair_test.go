package main

import (
	"bytes"
	"encoding/binary"
	"io"
	"net"
	"testing"
	"time"

	"tailscale.com/derp"
)

func frame(kind derp.FrameType, body string) []byte {
	b := binary.BigEndian.AppendUint32([]byte{byte(kind)}, uint32(len(body)))
	return append(b, body...)
}

func TestLosesOnlyPacketsAndKeepsOrder(t *testing.T) {
	near, far := net.Pipe()
	defer far.Close()
	c := newImpairedConn(near, impairment{lossPercent: 50}, false)
	defer c.Close()
	n := 0
	c.lose = func() bool { n++; return n%2 == 1 }

	stream := bytes.Join([][]byte{
		frame(derp.FrameRecvPacket, "lost"),
		frame(derp.FrameKeepAlive, ""),
		frame(derp.FrameRecvPacket, "kept"),
		frame(derp.FramePong, "12345678"),
	}, nil)
	// One byte at a time: the server's buffer cuts frames anywhere.
	for i := range stream {
		if _, err := c.Write(stream[i : i+1]); err != nil {
			t.Fatal(err)
		}
	}

	want := stream[len(frame(derp.FrameRecvPacket, "lost")):]
	got := make([]byte, len(want))
	far.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.ReadFull(far, got); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, want) {
		t.Fatalf("got %q, want %q", got, want)
	}
}

func TestDelaysWithoutSlowingTheSender(t *testing.T) {
	near, far := net.Pipe()
	defer far.Close()
	const delay = 100 * time.Millisecond
	c := newImpairedConn(near, impairment{delay: delay}, false)
	defer c.Close()

	start := time.Now()
	packet := frame(derp.FrameRecvPacket, "x")
	for range 20 {
		c.Write(packet)
	}
	if sent := time.Since(start); sent > delay/2 {
		t.Fatalf("sending took %v", sent)
	}
	far.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.ReadFull(far, make([]byte, 20*len(packet))); err != nil {
		t.Fatal(err)
	}
	// All 20 were in flight together, so they do not add up.
	if took := time.Since(start); took < delay || took > 5*delay {
		t.Fatalf("arrived after %v", took)
	}
}

func TestLeavesTheHTTPAnswerAlone(t *testing.T) {
	near, far := net.Pipe()
	defer far.Close()
	c := newImpairedConn(near, impairment{lossPercent: 100}, true)
	defer c.Close()
	const answer = "HTTP/1.1 101 Switching Protocols\r\n\r\n"
	go c.Write([]byte(answer))
	got := make([]byte, len(answer))
	far.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.ReadFull(far, got); err != nil || string(got) != answer {
		t.Fatalf("got %q, %v", got, err)
	}
}
