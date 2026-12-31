package mux

import (
	"bytes"
	"io"
	"net/netip"
	"slices"
	"syscall"
	"testing"

	"example.org/mobile-desk/route/vectors"
	"github.com/tailscale/wireguard-go/tun"
)

func TestFlow(t *testing.T) {
	var received [][]byte
	d := New(func(p []byte, family int) bool {
		if familyOf(p) != family {
			t.Fatal("wrong family")
		}
		received = append(received, bytes.Clone(p))
		return true
	})
	var frames [][]byte
	for _, v := range []byte{4, 6} {
		family := syscall.AF_INET
		if v == 6 {
			family = syscall.AF_INET6
		}
		for _, proto := range []byte{6, 17, 1, 58, 44, 99} {
			p := make([]byte, 1280)
			p[0] = v<<4 | 5
			p[6], p[9] = proto, proto
			p[16], p[19] = 100, 2
			frames = append(frames, bytes.Clone(p))
			if !d.Push(p, family) {
				t.Fatal("enqueue")
			}
			clear(p)
		}
	}
	slab := make([]byte, 1280+2*tun.ReadPacketSpacing)
	meta := make([]tun.ReadPacket, 1)
	var out [][]byte
	for _, want := range frames {
		n, err := d.Read(slab, meta)
		if n != 1 || err != nil || !bytes.Equal(want, slab[meta[0].Offset:][:meta[0].Size]) {
			t.Fatal("changed packet")
		}
		out = append(out, append([]byte{0, 0, 0}, want...))
	}
	if count, err := d.Write(out, 3); count != len(frames) || err != nil || !slices.EqualFunc(frames, received, bytes.Equal) {
		t.Fatal("return path")
	}
	for _, proto := range []byte{6, 17, 1, 99} {
		p := make([]byte, 40)
		p[0], p[9], p[6] = 0x45, proto, 0x20
		copy(p[16:], []byte{10, 7, 0, 1})
		if d.Push(p, syscall.AF_INET) {
			t.Fatal("local escaped")
		}
	}
	d.Close()
	d.Close()
	if _, err := d.Read(slab, meta); err != io.EOF || d.Push(frames[0], syscall.AF_INET) {
		t.Fatal("closed device")
	}
}

func TestPacketBoundary(t *testing.T) {
	d := New(nil)
	defer d.Close()
	local := netip.MustParseAddr("10.7.0.2")
	destination := netip.MustParseAddr("10.7.0.1")
	for _, p := range [][]byte{
		vectors.TCP(local, destination, 53411, 49152, 2, 0, nil),
		vectors.TCP(local, vectors.Peer4, 53411, 443, 2, 0, nil),
		vectors.UDP(vectors.Self4, destination, 53411, 53, nil),
		vectors.TCP(vectors.Self6, vectors.Peer6, 53411, 443, 2, 0, nil),
		{0x45},
	} {
		if d.Push(p, syscall.AF_INET) {
			t.Fatal("invalid packet entered remote queue")
		}
	}
	if len(d.inbound) != 0 || !d.Push(vectors.TCP(vectors.Self4, vectors.Peer4, 53411, 443, 2, 0, nil), syscall.AF_INET) {
		t.Fatal("remote TCP")
	}
}

func TestQueueBackpressure(t *testing.T) {
	d := New(nil)
	p := vectors.UDP(vectors.Self6, vectors.Peer6, 53411, 443, nil)
	for range cap(d.inbound) {
		if !d.Push(p, syscall.AF_INET6) {
			t.Fatal("queue")
		}
	}
	done := make(chan bool)
	go func() { done <- d.Push(p, syscall.AF_INET6) }()
	<-d.inbound
	if !<-done || len(d.inbound) != cap(d.inbound) {
		t.Fatal("dropped packet")
	}
	go func() { done <- d.Push(p, syscall.AF_INET6) }()
	d.Close()
	if <-done {
		t.Fatal("enqueue after close")
	}
}
