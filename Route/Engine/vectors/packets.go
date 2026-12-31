package vectors

import (
	"encoding/binary"
	"net/netip"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/checksum"
	"gvisor.dev/gvisor/pkg/tcpip/header"
)

var Self4 = netip.MustParseAddr("100.101.0.2")
var Self6 = netip.MustParseAddr("fd7a:115c:a1e0::2")
var Range4 = netip.MustParsePrefix("100.64.0.0/10")
var Range6 = netip.MustParsePrefix("fd7a:115c:a1e0::/48")
var Peer4 = netip.MustParseAddr("100.70.5.9")
var Peer6 = netip.MustParseAddr("fd7a:115c:a1e0::9")
var DNS4 = netip.MustParseAddr("100.100.100.100")
var DNS6 = netip.MustParseAddr("fd7a:115c:a1e0::53")
var Query = []byte{0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 4, 'n', 'o', 'd', 'e', 3, 'l', 'a', 'b', 4, 't', 'e', 's', 't', 0, 0, 1, 0, 1}

func TCP(a, b netip.Addr, from, to uint16, flags byte, seq uint32, payload []byte) []byte {
	seg := make([]byte, 20+len(payload))
	binary.BigEndian.PutUint16(seg, from)
	binary.BigEndian.PutUint16(seg[2:], to)
	binary.BigEndian.PutUint32(seg[4:], seq)
	seg[12], seg[13], seg[14] = 0x50, flags, 32
	copy(seg[20:], payload)
	return packet(a, b, 6, seg, 16)
}

func UDP(a, b netip.Addr, from, to uint16, payload []byte) []byte {
	seg := make([]byte, 8+len(payload))
	binary.BigEndian.PutUint16(seg, from)
	binary.BigEndian.PutUint16(seg[2:], to)
	binary.BigEndian.PutUint16(seg[4:], uint16(len(seg)))
	copy(seg[8:], payload)
	return packet(a, b, 17, seg, 6)
}

func packet(a, b netip.Addr, proto byte, seg []byte, offset int) []byte {
	src, dst := tcpip.AddrFromSlice(a.AsSlice()), tcpip.AddrFromSlice(b.AsSlice())
	v := header.PseudoHeaderChecksum(tcpip.TransportProtocolNumber(proto), src, dst, uint16(len(seg)))
	binary.BigEndian.PutUint16(seg[offset:], ^checksum.Checksum(seg, v))
	if a.Is4() {
		ip := make(header.IPv4, 20)
		ip.Encode(&header.IPv4Fields{SrcAddr: src, DstAddr: dst, TTL: 64, Protocol: proto, TotalLength: uint16(20 + len(seg))})
		ip.SetChecksum(^ip.CalculateChecksum())
		return append(ip, seg...)
	}
	ip := make(header.IPv6, 40)
	ip.Encode(&header.IPv6Fields{SrcAddr: src, DstAddr: dst, HopLimit: 64, TransportProtocol: tcpip.TransportProtocolNumber(proto), PayloadLength: uint16(len(seg))})
	return append(ip, seg...)
}
