package main

// #include <stdlib.h>
// #include "bridge.h"
import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"runtime/debug"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"example.org/mobile-desk/route/mux"
	"example.org/mobile-desk/route/proxy"
	"example.org/mobile-desk/route/taildrop"
	"tailscale.com/ipn"
)

var lifecycle sync.Mutex
var live atomic.Pointer[node]
var errStateStore = errors.New("state store error")

func deliver(cb C.RouteEngineJSONCB, value any) {
	data, err := json.Marshal(value)
	if err == nil {
		C.deliverJSON(cb, (*C.uint8_t)(&data[0]), C.int(len(data)))
	}
}

func newCallbackStore(readCB C.RouteEngineReadStateCB, writeCB C.RouteEngineWriteStateCB) *callbackStore {
	return &callbackStore{
		read: func(key string) ([]byte, error) {
			cKey := C.CString(key)
			defer C.free(unsafe.Pointer(cKey))
			var buf *C.uint8_t
			var length C.int
			rc := C.readState(readCB, cKey, &buf, &length)
			if buf != nil {
				defer C.free(unsafe.Pointer(buf))
			}
			if rc < 0 {
				return nil, ipn.ErrStateNotExist
			}
			if rc > 0 {
				return nil, errStateStore
			}
			if length <= 0 || buf == nil {
				return []byte{}, nil
			}
			return C.GoBytes(unsafe.Pointer(buf), length), nil
		},
		write: func(key string, data []byte) error {
			cKey := C.CString(key)
			defer C.free(unsafe.Pointer(cKey))
			var rc C.int
			if data == nil {
				rc = C.writeState(writeCB, cKey, nil, -1)
			} else if len(data) == 0 {
				rc = C.writeState(writeCB, cKey, nil, 0)
			} else {
				rc = C.writeState(writeCB, cKey, (*C.uint8_t)(&data[0]), C.int(len(data)))
			}
			if rc != 0 {
				return errStateStore
			}
			return nil
		},
	}
}

//export RouteEngineStart
func RouteEngineStart(
	hostname *C.char,
	writeCB C.RouteEngineWriteCB,
	netCfgCB, stateCB C.RouteEngineJSONCB,
	readStateCB C.RouteEngineReadStateCB,
	writeStateCB C.RouteEngineWriteStateCB,
	taildropDir *C.char,
	fileCB C.RouteEngineJSONCB,
) C.int {
	lifecycle.Lock()
	defer lifecycle.Unlock()
	if live.Load() != nil || hostname == nil || writeCB == nil || netCfgCB == nil || stateCB == nil || readStateCB == nil || writeStateCB == nil {
		return 1
	}
	debug.SetMemoryLimit(35 << 20)
	debug.SetGCPercent(25)
	d := mux.New(func(p []byte, family int) bool {
		return C.deliverPacket(writeCB, (*C.uint8_t)(&p[0]), C.int(len(p)), C.int(family)) != 0
	})
	store := newCallbackStore(readStateCB, writeStateCB)
	n, err := newNode(d, store, func(c networkConfig) { deliver(netCfgCB, c) })
	if err != nil {
		return 2
	}
	if taildropDir != nil && fileCB != nil {
		_ = n.enableTaildrop(C.GoString(taildropDir), func(f taildrop.File) { deliver(fileCB, f) })
	}
	if err = n.start(C.GoString(hostname), func(s backendState) { deliver(stateCB, s) }); err != nil {
		n.shutdown()
		return 3
	}
	live.Store(n)
	return 0
}

//export RouteEnginePushPacket
func RouteEnginePushPacket(data *C.uint8_t, size, family C.int) C.int {
	n := live.Load()
	if n == nil || data == nil || size <= 0 || size > 65575 {
		return 0
	}
	if n.dev.Push(unsafe.Slice((*byte)(unsafe.Pointer(data)), int(size)), int(family)) {
		return 1
	}
	return 0
}

//export RouteEngineStartLogin
func RouteEngineStartLogin() C.int {
	lifecycle.Lock()
	n := live.Load()
	lifecycle.Unlock()
	if n == nil {
		return 1
	}
	if err := n.startLogin(); err != nil {
		return 2
	}
	return 0
}

//export RouteEngineLogout
func RouteEngineLogout() C.int {
	n := live.Load()
	if n == nil {
		return C.int(logoutFailed)
	}
	return C.int(n.logout())
}

//export RouteEngineLinkChange
func RouteEngineLinkChange() {
	lifecycle.Lock()
	defer lifecycle.Unlock()
	if n := live.Load(); n != nil {
		n.mon.InjectEvent()
		conn := n.backend.MagicConn()
		conn.SetNetworkUp(true)
		conn.Rebind()
		conn.ReSTUN("path-restored")
	}
}

//export RouteEnginePushLocalPacket
func RouteEnginePushLocalPacket(data *C.uint8_t, size C.int) C.int {
	n := live.Load()
	if n == nil || n.localDialer == nil || data == nil || size <= 0 || size > 65575 {
		return 0
	}
	if n.localDialer.Inject(unsafe.Slice((*byte)(unsafe.Pointer(data)), int(size))) {
		return 1
	}
	return 0
}

//export RouteEngineConfigureProxy
func RouteEngineConfigureProxy(
	trustData *C.uint8_t,
	trustLen C.int,
	ports *C.uint16_t,
	portCount C.int,
	memCB C.RouteEngineMemoryCB,
) C.int {
	n := live.Load()
	if n == nil || n.relay == nil || trustData == nil || trustLen <= 0 || trustLen > 65535 {
		return 1
	}
	trustBytes := C.GoBytes(unsafe.Pointer(trustData), trustLen)
	defer clear(trustBytes)
	var portList []uint16
	if ports != nil && portCount > 0 && portCount <= 32 {
		rawPorts := unsafe.Slice((*uint16)(unsafe.Pointer(ports)), int(portCount))
		portList = append(portList, rawPorts...)
	}
	var memFn proxy.MemoryStatsFunc
	if memCB != nil {
		cb := memCB
		memFn = func() (uint64, uint64) {
			var fp, peak C.uint64_t
			C.readMemory(cb, &fp, &peak)
			return uint64(fp), uint64(peak)
		}
	}
	if err := n.relay.Configure(trustBytes, portList, memFn); err != nil {
		return 2
	}
	return 0
}

//export RouteEngineBackendState
func RouteEngineBackendState(outBuf **C.uint8_t, outLen *C.int) C.int {
	if outBuf == nil || outLen == nil {
		return 1
	}
	n := live.Load()
	if n == nil {
		return 1
	}
	data, err := json.Marshal(n.snapshot())
	if err != nil {
		return 2
	}
	ptr := C.CBytes(data)
	*outBuf = (*C.uint8_t)(ptr)
	*outLen = C.int(len(data))
	return 0
}

//export RouteEngineAuthorizeMacPeer
func RouteEngineAuthorizeMacPeer(peerIP *C.char, expiresAtOut *C.int64_t) C.int {
	if peerIP == nil || expiresAtOut == nil {
		return 1
	}
	n := live.Load()
	if n == nil || n.relay == nil {
		return 1
	}
	expiresAt, err := n.relay.AuthorizeMacPeer(C.GoString(peerIP), proxy.DefaultClaimTTL)
	if err != nil {
		return 2
	}
	*expiresAtOut = C.int64_t(expiresAt)
	return 0
}

//export RouteEngineRevokeMacPeer
func RouteEngineRevokeMacPeer(peerIP *C.char) C.int {
	if peerIP == nil {
		return 1
	}
	n := live.Load()
	if n == nil || n.relay == nil {
		return 1
	}
	if err := n.relay.RevokeMacPeer(C.GoString(peerIP)); err != nil {
		return 2
	}
	return 0
}

//export RouteEngineIssueLocalAttach
func RouteEngineIssueLocalAttach(outBuf **C.uint8_t, outLen *C.int) C.int {
	if outBuf == nil || outLen == nil {
		return 1
	}
	n := live.Load()
	if n == nil {
		return 1
	}
	credential, err := n.issueLocalAttach()
	if err != nil {
		return 2
	}
	data, err := json.Marshal(credential)
	if err != nil {
		return 2
	}
	defer clear(data)
	*outBuf = (*C.uint8_t)(C.CBytes(data))
	*outLen = C.int(len(data))
	return 0
}

//export RouteEngineSetMacControlPaused
func RouteEngineSetMacControlPaused(paused C.int) C.int {
	n := live.Load()
	if n == nil || n.relay == nil {
		return 1
	}
	if n.relay.SetControlPaused(paused != 0) != nil {
		return 2
	}
	return 0
}

//export RouteEngineStopMacControl
func RouteEngineStopMacControl(turn *C.char) C.int {
	n := live.Load()
	if n == nil || n.relay == nil || turn == nil {
		return 1
	}
	stopped, err := n.relay.StopControl(C.GoString(turn))
	if err != nil {
		return 2
	}
	if !stopped {
		return 3
	}
	return 0
}

//export RouteEngineOpenProxyInner
func RouteEngineOpenProxyInner(ports *C.uint16_t, portCount C.int) C.int {
	n := live.Load()
	if n == nil || n.relay == nil {
		return 1
	}
	var portList []uint16
	if ports != nil && portCount > 0 && portCount <= 32 {
		rawPorts := unsafe.Slice((*uint16)(unsafe.Pointer(ports)), int(portCount))
		portList = append(portList, rawPorts...)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := n.relay.EnsureInner(ctx, portList); err != nil {
		return 2
	}
	return 0
}

//export RouteEngineSetProxyInnerEligible
func RouteEngineSetProxyInnerEligible(eligible C.int) {
	if n := live.Load(); n != nil && n.relay != nil {
		n.relay.SetInnerEligible(eligible != 0)
	}
}

//export RouteEngineProxyStatus
func RouteEngineProxyStatus(outBuf **C.uint8_t, outLen *C.int) C.int {
	if outBuf == nil || outLen == nil {
		return 1
	}
	n := live.Load()
	if n == nil || n.relay == nil {
		return 1
	}
	data, err := json.Marshal(n.relay.Status())
	if err != nil {
		return 2
	}
	ptr := C.CBytes(data)
	*outBuf = (*C.uint8_t)(ptr)
	*outLen = C.int(len(data))
	return 0
}

//export RouteEngineSetProxyNotifyHandler
func RouteEngineSetProxyNotifyHandler(cb C.RouteEngineNotifyCB, memCB C.RouteEngineMemoryCB) {
	n := live.Load()
	if n == nil || n.relay == nil {
		return
	}
	if memCB != nil {
		mcb := memCB
		n.relay.SetMemoryStats(func() (uint64, uint64) {
			var fp, peak C.uint64_t
			C.readMemory(mcb, &fp, &peak)
			return uint64(fp), uint64(peak)
		})
	}
	if cb == nil {
		n.relay.SetNotifyHandler(nil)
		return
	}
	ncb := cb
	n.relay.SetNotifyHandler(func(req proxy.NotifyRequest) error {
		data, err := json.Marshal(req)
		if err != nil {
			return err
		}
		var errBuf *C.uint8_t
		var errLen C.int
		rc := C.deliverNotify(ncb, (*C.uint8_t)(&data[0]), C.int(len(data)), &errBuf, &errLen)
		var errMsg string
		if errBuf != nil {
			if errLen > 0 {
				errMsg = string(C.GoBytes(unsafe.Pointer(errBuf), errLen))
			}
			C.free(unsafe.Pointer(errBuf))
		}
		if rc != 0 {
			if errMsg != "" {
				return errors.New(errMsg)
			}
			return errors.New("notification_delivery_failed")
		}
		return nil
	})
}

//export RouteEngineSetProxyGoalHandler
func RouteEngineSetProxyGoalHandler(cb C.RouteEngineNotifyCB) {
	n := live.Load()
	if n == nil || n.relay == nil {
		return
	}
	if cb == nil {
		n.relay.SetGoalHandler(nil)
		return
	}
	gcb := cb
	n.relay.SetGoalHandler(func(ev proxy.GoalEvent) error {
		data, err := json.Marshal(ev)
		if err != nil {
			return err
		}
		var errBuf *C.uint8_t
		var errLen C.int
		rc := C.deliverNotify(gcb, (*C.uint8_t)(&data[0]), C.int(len(data)), &errBuf, &errLen)
		var errMsg string
		if errBuf != nil {
			if errLen > 0 {
				errMsg = string(C.GoBytes(unsafe.Pointer(errBuf), errLen))
			}
			C.free(unsafe.Pointer(errBuf))
		}
		if rc != 0 {
			if errMsg != "" {
				return errors.New(errMsg)
			}
			return errors.New("goal_delivery_failed")
		}
		return nil
	})
}

//export RouteEngineSetCallActive
func RouteEngineSetCallActive(active C.int) C.int {
	n := live.Load()
	if n == nil || n.relay == nil {
		return 1
	}
	n.relay.SetCallActive(active != 0)
	return 0
}

//export RouteEngineSetActivityPushTokens
func RouteEngineSetActivityPushTokens(data *C.uint8_t, size C.int) C.int {
	n := live.Load()
	if n == nil || n.relay == nil || data == nil || size <= 0 || size > 4096 {
		return 1
	}
	raw := C.GoBytes(unsafe.Pointer(data), size)
	defer clear(raw)
	var tokens proxy.ActivityPushTokens
	if err := json.Unmarshal(raw, &tokens); err != nil {
		return 2
	}
	if err := n.relay.SetActivityPushTokens(tokens); err != nil {
		return 3
	}
	return 0
}

//export RouteEngineClearProxy
func RouteEngineClearProxy() {
	if n := live.Load(); n != nil && n.relay != nil {
		n.relay.Clear()
	}
}

//export RouteEngineTaildropStatus
func RouteEngineTaildropStatus(outBuf **C.uint8_t, outLen *C.int) C.int {
	if outBuf == nil || outLen == nil {
		return 1
	}
	n := live.Load()
	if n == nil || n.files == nil {
		return 1
	}
	status, err := n.files.Status()
	if err != nil {
		return 2
	}
	data, err := json.Marshal(status)
	if err != nil {
		return 2
	}
	*outBuf = (*C.uint8_t)(C.CBytes(data))
	*outLen = C.int(len(data))
	return 0
}

//export RouteEngineSetTaildropEnabled
func RouteEngineSetTaildropEnabled(enabled C.int) C.int {
	n := live.Load()
	if n == nil || n.files == nil {
		return 1
	}
	if err := n.setTaildropEnabled(enabled != 0); err != nil {
		return 2
	}
	return 0
}

//export RouteEngineClearReceivedFile
func RouteEngineClearReceivedFile(id *C.char) C.int {
	n := live.Load()
	if n == nil || n.files == nil || id == nil {
		return 1
	}
	if err := n.files.Clear(C.GoString(id)); err != nil {
		return 2
	}
	return 0
}

//export RouteEngineStop
func RouteEngineStop(reason *C.char) {
	lifecycle.Lock()
	defer lifecycle.Unlock()
	if n := live.Swap(nil); n != nil {
		var detail string
		if reason != nil {
			detail = C.GoString(reason)
		}
		n.shutdownWithReason(detail)
	}
}

func main() {}
