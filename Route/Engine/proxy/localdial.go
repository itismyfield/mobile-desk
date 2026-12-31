package proxy

import (
	"bytes"
	"context"
	"errors"
	"net"
	"sync"
	"syscall"

	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
)

const localNICID tcpip.NICID = 1

var (
	localVirtualPeerIP = [4]byte{10, 7, 0, 1}
	localDeviceIP      = [4]byte{10, 7, 0, 2}
)

type LocalDialer struct {
	st     *stack.Stack
	ep     *channel.Endpoint
	write  func([]byte, int) bool
	closed chan struct{}
	once   sync.Once
}

func NewLocalDialer(writePacket func([]byte, int) bool) (*LocalDialer, error) {
	if writePacket == nil {
		return nil, errors.New("missing packet writer")
	}
	st := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol},
	})
	ep := channel.New(256, 1280, "")
	if tcpErr := st.CreateNIC(localNICID, ep); tcpErr != nil {
		ep.Close()
		st.Close()
		return nil, errors.New(tcpErr.String())
	}
	addr := tcpip.ProtocolAddress{
		Protocol: ipv4.ProtocolNumber,
		AddressWithPrefix: tcpip.AddressWithPrefix{
			Address:   tcpip.AddrFrom4(localVirtualPeerIP),
			PrefixLen: 32,
		},
	}
	if tcpErr := st.AddProtocolAddress(localNICID, addr, stack.AddressProperties{}); tcpErr != nil {
		ep.Close()
		st.Close()
		return nil, errors.New(tcpErr.String())
	}
	st.SetRouteTable([]tcpip.Route{
		{
			Destination: header.IPv4EmptySubnet,
			NIC:         localNICID,
		},
	})
	d := &LocalDialer{
		st:     st,
		ep:     ep,
		write:  writePacket,
		closed: make(chan struct{}),
	}
	go d.drainOutbound()
	return d, nil
}

func (d *LocalDialer) drainOutbound() {
	for {
		pkt := d.ep.ReadContext(context.Background())
		if pkt == nil {
			return
		}
		view := pkt.ToView()
		raw := view.AsSlice()
		if len(raw) >= 20 && raw[0]>>4 == 4 {
			d.write(bytes.Clone(raw), syscall.AF_INET)
		}
		view.Release()
		pkt.DecRef()
	}
}

func (d *LocalDialer) Inject(raw []byte) bool {
	if d == nil || len(raw) < 40 || raw[0]>>4 != 4 || raw[9] != 6 {
		return false
	}
	if !bytes.Equal(raw[12:16], localDeviceIP[:]) || !bytes.Equal(raw[16:20], localVirtualPeerIP[:]) {
		return false
	}
	select {
	case <-d.closed:
		return false
	default:
	}
	pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{
		Payload: buffer.MakeWithData(bytes.Clone(raw)),
	})
	d.ep.InjectInbound(ipv4.ProtocolNumber, pkt)
	pkt.DecRef()
	return true
}

func (d *LocalDialer) DialContext(ctx context.Context, port uint16) (net.Conn, error) {
	if d == nil || !PortAllowed(port) {
		return nil, ErrProtocol
	}
	select {
	case <-d.closed:
		return nil, net.ErrClosed
	default:
	}
	remote := tcpip.FullAddress{
		NIC:  localNICID,
		Addr: tcpip.AddrFrom4(localDeviceIP),
		Port: port,
	}
	return gonet.DialContextTCP(ctx, d.st, remote, ipv4.ProtocolNumber)
}

func (d *LocalDialer) Close() {
	if d == nil {
		return
	}
	d.once.Do(func() {
		close(d.closed)
		d.ep.Close()
		d.st.Close()
	})
}
