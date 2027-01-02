#pragma once
#include <stdint.h>
typedef int (*RouteEngineWriteCB)(const uint8_t *, int, int);
typedef void (*RouteEngineJSONCB)(const uint8_t *, int);
typedef int (*RouteEngineReadStateCB)(const char *, uint8_t **, int *);
typedef int (*RouteEngineWriteStateCB)(const char *, const uint8_t *, int);
typedef void (*RouteEngineMemoryCB)(uint64_t *, uint64_t *);
typedef int (*RouteEngineNotifyCB)(const uint8_t *, int, uint8_t **, int *);
static inline int deliverPacket(RouteEngineWriteCB fn, const uint8_t *data, int len, int family) {
    return fn(data, len, family);
}
static inline void deliverJSON(RouteEngineJSONCB fn, const uint8_t *data, int len) {
    fn(data, len);
}
static inline int readState(RouteEngineReadStateCB fn, const char *key, uint8_t **outBuf, int *outLen) {
    return fn(key, outBuf, outLen);
}
static inline int writeState(RouteEngineWriteStateCB fn, const char *key, const uint8_t *data, int len) {
    return fn(key, data, len);
}
static inline void readMemory(RouteEngineMemoryCB fn, uint64_t *footprint, uint64_t *peak) {
    fn(footprint, peak);
}
static inline int deliverNotify(RouteEngineNotifyCB fn, const uint8_t *data, int len, uint8_t **errBuf, int *errLen) {
    return fn(data, len, errBuf, errLen);
}
int RouteEngineStart(char *, RouteEngineWriteCB, RouteEngineJSONCB, RouteEngineJSONCB, RouteEngineReadStateCB, RouteEngineWriteStateCB, char *, RouteEngineJSONCB);
int RouteEnginePushPacket(uint8_t *, int, int);
int RouteEnginePushLocalPacket(uint8_t *, int);
int RouteEngineStartLogin(void);
int RouteEngineLogout(void);
void RouteEngineLinkChange(void);
void RouteEngineStop(char *);
int RouteEngineConfigureProxy(uint8_t *, int, uint16_t *, int, RouteEngineMemoryCB);
int RouteEngineSetMacControlPaused(int);
int RouteEngineStopMacControl(char *);
int RouteEngineBackendState(uint8_t **, int *);
int RouteEngineAuthorizeMacPeer(char *, int64_t *);
int RouteEngineRevokeMacPeer(char *);
int RouteEngineIssueLocalAttach(uint8_t **, int *);
int RouteEngineOpenProxyInner(uint16_t *, int);
void RouteEngineSetProxyInnerEligible(int);
int RouteEngineProxyStatus(uint8_t **, int *);
void RouteEngineSetProxyNotifyHandler(RouteEngineNotifyCB, RouteEngineMemoryCB);
void RouteEngineSetProxyGoalHandler(RouteEngineNotifyCB);
int RouteEngineSetCallActive(int);
int RouteEngineSetActivityPushTokens(uint8_t *, int);
void RouteEngineClearProxy(void);
int RouteEngineTaildropStatus(uint8_t **, int *);
int RouteEngineSetTaildropEnabled(int);
int RouteEngineClearReceivedFile(char *);
