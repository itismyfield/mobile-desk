package proxy

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"net/netip"
)

const (
	cdTunnelMagic  = "CDTunnel"
	cdTunnelMTU    = 16000
	MinIPv6Size    = 40
	MaxFrameSize   = 65575
	ipv6ProtoICMP6 = 58
	icmp6EchoReq   = 128
	icmp6EchoReply = 129
)

type TunnelInfo struct {
	ClientAddress string `json:"client_address"`
	ServerAddress string `json:"server_address"`
	MTU           uint16 `json:"mtu"`
	ServerRSDPort uint16 `json:"server_rsd_port"`
}

type cdTunnelResponse struct {
	ClientParameters struct {
		Address string `json:"address"`
		MTU     uint16 `json:"mtu"`
	} `json:"clientParameters"`
	ServerAddress string `json:"serverAddress"`
	ServerRSDPort uint16 `json:"serverRSDPort"`
}

func validTunnelIPv6(raw string) (netip.Addr, bool) {
	addr, err := netip.ParseAddr(raw)
	if err != nil || !addr.Is6() || addr.Is4In6() || addr.IsUnspecified() || addr.IsLoopback() || addr.IsMulticast() {
		return netip.Addr{}, false
	}
	return addr, true
}

func HandshakeCDTunnel(tlsConn *TLSPSKConn) (*TunnelInfo, error) {
	reqBody := []byte(`{"type":"clientHandshakeRequest","mtu":16000}`)
	frame := make([]byte, len(cdTunnelMagic)+2+len(reqBody))
	copy(frame, cdTunnelMagic)
	binary.BigEndian.PutUint16(frame[len(cdTunnelMagic):], uint16(len(reqBody)))
	copy(frame[len(cdTunnelMagic)+2:], reqBody)
	if err := tlsConn.WriteAppData(frame); err != nil {
		return nil, err
	}
	respFrame, err := tlsConn.ReadAppData()
	if err != nil {
		return nil, err
	}
	if len(respFrame) < len(cdTunnelMagic)+2 || string(respFrame[:len(cdTunnelMagic)]) != cdTunnelMagic {
		return nil, ErrProtocol
	}
	bodyLen := int(binary.BigEndian.Uint16(respFrame[len(cdTunnelMagic) : len(cdTunnelMagic)+2]))
	body := respFrame[len(cdTunnelMagic)+2:]
	if len(body) != bodyLen {
		return nil, ErrProtocol
	}
	var parsed cdTunnelResponse
	if err := json.Unmarshal(body, &parsed); err != nil {
		return nil, ErrProtocol
	}
	clientIP, ok := validTunnelIPv6(parsed.ClientParameters.Address)
	if !ok {
		return nil, ErrProtocol
	}
	serverIP, ok := validTunnelIPv6(parsed.ServerAddress)
	if !ok || clientIP == serverIP {
		return nil, ErrProtocol
	}
	if parsed.ServerRSDPort == 0 || parsed.ClientParameters.MTU < 1280 || parsed.ClientParameters.MTU > cdTunnelMTU {
		return nil, ErrProtocol
	}
	return &TunnelInfo{
		ClientAddress: clientIP.String(),
		ServerAddress: serverIP.String(),
		MTU:           parsed.ClientParameters.MTU,
		ServerRSDPort: parsed.ServerRSDPort,
	}, nil
}

func BuildICMPv6EchoReply(pkt []byte) ([]byte, bool) {
	if !ValidIPv6Packet(pkt) || len(pkt) < 48 {
		return nil, false
	}
	if pkt[6] != ipv6ProtoICMP6 || pkt[40] != icmp6EchoReq {
		return nil, false
	}
	reply := bytes.Clone(pkt)
	copy(reply[8:24], pkt[24:40])
	copy(reply[24:40], pkt[8:24])
	reply[7] = 64
	reply[40] = icmp6EchoReply
	reply[41] = 0
	reply[42] = 0
	reply[43] = 0
	csum := icmpv6Checksum(reply[8:24], reply[24:40], reply[40:])
	binary.BigEndian.PutUint16(reply[42:44], csum)
	return reply, true
}

func icmpv6Checksum(src, dst, icmp []byte) uint16 {
	var sum uint32
	addWords := func(b []byte) {
		for i := 0; i+1 < len(b); i += 2 {
			sum += uint32(binary.BigEndian.Uint16(b[i : i+2]))
		}
		if len(b)%2 == 1 {
			sum += uint32(b[len(b)-1]) << 8
		}
	}
	addWords(src)
	addWords(dst)
	var upper [4]byte
	binary.BigEndian.PutUint32(upper[:], uint32(len(icmp)))
	addWords(upper[:])
	sum += ipv6ProtoICMP6
	addWords(icmp)
	for sum > 0xffff {
		sum = (sum & 0xffff) + (sum >> 16)
	}
	return ^uint16(sum)
}
