package main

import (
	"net"
	"net/netip"
	_ "unsafe"

	"tailscale.com/net/netns"
)

//go:linkname peerAPIListenConfig tailscale.com/ipn/ipnlocal.initListenConfig
var peerAPIListenConfig func(*net.ListenConfig, netip.Addr, int) error

func init() {
	peerAPIListenConfig = reservePeerAPIPort
}

func reservePeerAPIPort(config *net.ListenConfig, _ netip.Addr, _ int) error {
	loopback, err := net.InterfaceByName("lo0")
	if err != nil {
		return err
	}
	return netns.SetListenConfigInterfaceIndex(config, loopback.Index)
}
