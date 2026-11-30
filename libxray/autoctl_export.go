package main

// SkyRay's Auto, the core side on iOS (compiled into libXray's C bridge as package main by scripts/build-libxray.sh,
// like echfetch_export.go). The extension's Xray holds every line of the subscription behind one balancer; the
// extension measures the lines itself, through a loopback inbound per line, and holds the balancer to the line it
// chooses with this call — Xray's own `api bo` over the configuration's API inbound, since libXray keeps its managed
// instance to itself. A JSON request in, a JSON result out; the result is freed with CGoFree, like CGoInvoke's.
//
//	{"api": "127.0.0.1:41285", "balancer": "auto", "target": "line-<id>"}   → {"ok": true}
//	an empty target gives the balancer back to its strategy                  → {"ok": false, "error": "…"} on failure
//	{"api": "…", "balancer": "auto"} with "query": true                      → {"ok": true, "target": "<the line held to>"}
//
// And the stall detector's counters (3.1.1, CGoLineCounters), read from the same core through the same API inbound, its
// StatsService:
//
//	{"api": "127.0.0.1:41285", "inbound": "socks", "direct": "direct", "line": "line-<id>"}
//	                                                                         → {"ok": true, "counters": "in,direct,up,back"}
//
// four counters as they stand: in, what the phone's apps sent into the tunnel (the inbound's uplink); direct, what of it
// went to direct destinations (that outbound's uplink); up and back, what the line in use wrote to its server and read
// from it. back is the only "bytes back" a stall may be judged by — the tunnel's packet counters, read until 3.1.0, count
// the tunnel's own TCP answers. An outbound's counters are of its dialled connection alone: a connection that never gets
// through its handshake writes nothing, which is why in is read beside up. On this platform the core counts as the bytes
// pass (it has no splice here; on Linux and Android an answered connection is counted when it ends, and the Android app
// reads its tunnel instead). Nothing is reset. A counter the core does not hold reads 0.

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sync"
	"time"

	"github.com/xtls/xray-core/app/router/command"
	statscommand "github.com/xtls/xray-core/app/stats/command"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
)

type balancerRequest struct {
	API      string `json:"api"`
	Balancer string `json:"balancer"`
	Target   string `json:"target"`
	Query    bool   `json:"query"`
}

type balancerResult struct {
	OK     bool   `json:"ok"`
	Target string `json:"target,omitempty"`
	Error  string `json:"error,omitempty"`
}

//export CGoBalancerOverride
func CGoBalancerOverride(requestJSON *C.char) *C.char {
	return C.CString(BalancerOverride(C.GoString(requestJSON)))
}

// BalancerOverride is CGoBalancerOverride without the C strings (tests, and any Go caller).
func BalancerOverride(requestJSON string) string {
	var req balancerRequest
	if err := json.Unmarshal([]byte(requestJSON), &req); err != nil {
		return balancerFailed("request: " + err.Error())
	}
	target, err := balancerCall(req)
	if err != nil {
		return balancerFailed(err.Error())
	}
	out, _ := json.Marshal(balancerResult{OK: true, Target: target})
	return string(out)
}

func balancerFailed(msg string) string {
	out, _ := json.Marshal(balancerResult{OK: false, Error: msg})
	return string(out)
}

func balancerCall(req balancerRequest) (string, error) {
	if req.API == "" || req.Balancer == "" {
		return "", errors.New("api and balancer are required")
	}
	conn, err := grpc.NewClient(req.API, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		return "", err
	}
	defer conn.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	client := command.NewRoutingServiceClient(conn)
	if req.Query {
		info, err := client.GetBalancerInfo(ctx, &command.GetBalancerInfoRequest{Tag: req.Balancer})
		if err != nil {
			return "", err
		}
		if b := info.GetBalancer(); b != nil && b.GetOverride() != nil {
			return b.GetOverride().GetTarget(), nil
		}
		return "", nil
	}
	if _, err := client.OverrideBalancerTarget(ctx, &command.OverrideBalancerTargetRequest{BalancerTag: req.Balancer, Target: req.Target}); err != nil {
		return "", err
	}
	return req.Target, nil
}

type countersRequest struct {
	API     string `json:"api"`
	Inbound string `json:"inbound"`
	Direct  string `json:"direct"`
	Line    string `json:"line"`
}

type countersResult struct {
	OK       bool   `json:"ok"`
	Counters string `json:"counters,omitempty"`
	Error    string `json:"error,omitempty"`
}

//export CGoLineCounters
func CGoLineCounters(requestJSON *C.char) *C.char {
	return C.CString(LineCounters(C.GoString(requestJSON)))
}

// LineCounters is CGoLineCounters without the C strings (tests, and any Go caller).
func LineCounters(requestJSON string) string {
	var req countersRequest
	if err := json.Unmarshal([]byte(requestJSON), &req); err != nil {
		return countersFailed("request: " + err.Error())
	}
	if req.API == "" || req.Inbound == "" || req.Line == "" {
		return countersFailed("api, inbound and line are required")
	}
	stats, err := queryTraffic(req.API)
	if err != nil {
		return countersFailed(err.Error())
	}
	out, _ := json.Marshal(countersResult{OK: true, Counters: fmt.Sprintf("%d,%d,%d,%d",
		stats["inbound>>>"+req.Inbound+">>>traffic>>>uplink"],
		stats["outbound>>>"+req.Direct+">>>traffic>>>uplink"],
		stats["outbound>>>"+req.Line+">>>traffic>>>uplink"],
		stats["outbound>>>"+req.Line+">>>traffic>>>downlink"])})
	return string(out)
}

func countersFailed(msg string) string {
	out, _ := json.Marshal(countersResult{OK: false, Error: msg})
	return string(out)
}

// The detector asks once a second while traffic moves: one connection to the API inbound is kept for it. A call that
// fails — the core was restarted, the port is another one — drops the connection, and the next call dials afresh.
var (
	trafficMu   sync.Mutex
	trafficConn *grpc.ClientConn
	trafficAPI  string
)

const trafficTimeout = 300 * time.Millisecond

func queryTraffic(api string) (map[string]int64, error) {
	trafficMu.Lock()
	defer trafficMu.Unlock()
	if trafficConn != nil && trafficAPI != api {
		_ = trafficConn.Close()
		trafficConn = nil
	}
	if trafficConn == nil {
		conn, err := grpc.NewClient(api, grpc.WithTransportCredentials(insecure.NewCredentials()))
		if err != nil {
			return nil, err
		}
		trafficConn, trafficAPI = conn, api
	}
	ctx, cancel := context.WithTimeout(context.Background(), trafficTimeout)
	defer cancel()
	resp, err := statscommand.NewStatsServiceClient(trafficConn).QueryStats(ctx, &statscommand.QueryStatsRequest{Pattern: ">>>traffic>>>"})
	if err != nil {
		_ = trafficConn.Close()
		trafficConn = nil
		return nil, err
	}
	out := make(map[string]int64, len(resp.GetStat()))
	for _, st := range resp.GetStat() {
		out[st.GetName()] = st.GetValue()
	}
	return out, nil
}
