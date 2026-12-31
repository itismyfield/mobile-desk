package mux

import (
	"bytes"
	"io"
	"os"
	"sync"
	"syscall"

	"github.com/tailscale/wireguard-go/tun"
)

type Device struct {
	inbound chan []byte
	events  chan tun.Event
	closed  chan struct{}
	once    sync.Once
	write   func([]byte, int) bool
}

var _ tun.Device = (*Device)(nil)

func New(write func([]byte, int) bool) *Device {
	return &Device{
		inbound: make(chan []byte, 64), events: make(chan tun.Event),
		closed: make(chan struct{}), write: write,
	}
}

func familyOf(p []byte) int {
	switch {
	case len(p) >= 20 && p[0]>>4 == 4:
		return syscall.AF_INET
	case len(p) >= 40 && p[0]>>4 == 6:
		return syscall.AF_INET6
	}
	return 0
}

func (d *Device) Push(p []byte, family int) bool {
	if family == 0 || familyOf(p) != family {
		return false
	}
	if family == syscall.AF_INET && (bytes.Equal(p[16:20], []byte{10, 7, 0, 1}) || bytes.Equal(p[12:16], []byte{10, 7, 0, 2})) {
		return false
	}
	select {
	case <-d.closed:
		return false
	default:
	}
	select {
	case d.inbound <- bytes.Clone(p):
		return true
	case <-d.closed:
		return false
	}
}

func (d *Device) Read(slab []byte, packets []tun.ReadPacket) (int, error) {
	select {
	case <-d.closed:
		return 0, io.EOF
	case p := <-d.inbound:
		const off = tun.ReadPacketSpacing
		if len(packets) == 0 || len(slab) < len(p)+2*off {
			return 0, io.ErrShortBuffer
		}
		copy(slab[off:], p)
		packets[0] = tun.ReadPacket{Offset: off, Size: len(p)}
		return 1, nil
	}
}

func (d *Device) Write(bufs [][]byte, off int) (int, error) {
	for i, b := range bufs {
		select {
		case <-d.closed:
			return i, os.ErrClosed
		default:
		}
		p := b[off:]
		family := familyOf(p)
		if family == 0 || !d.write(p, family) {
			return i, io.ErrShortWrite
		}
	}
	return len(bufs), nil
}

func (d *Device) WriteLocal(p []byte, family int) bool {
	if family == 0 || familyOf(p) != family {
		return false
	}
	select {
	case <-d.closed:
		return false
	default:
	}
	return d.write(p, family)
}

func (d *Device) File() *os.File           { return nil }
func (d *Device) Name() (string, error)    { return "mobile-desk", nil }
func (d *Device) MTU() (int, error)        { return 1280, nil }
func (d *Device) BatchSize() int           { return 1 }
func (d *Device) Events() <-chan tun.Event { return d.events }
func (d *Device) Close() error {
	d.once.Do(func() { close(d.closed); close(d.events) })
	return nil
}
