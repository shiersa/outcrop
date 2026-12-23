package main

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
)

func readPlanState(t *testing.T) string {
	t.Helper()
	b, err := os.ReadFile(planStatePath())
	if err != nil {
		return ""
	}
	var st struct{ State string }
	if err := json.Unmarshal(b, &st); err != nil {
		t.Fatal(err)
	}
	return st.State
}

func TestPlanState(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	old := *port
	*port = 18398
	defer func() { *port = old; planStateOn = false; planStateLast = "" }()

	// 没开（单元测试、非 chatgpt 模式）就不写
	explainUpstream(429, "subscription_sharing_usage_limit_exceeded", "x")
	if s := readPlanState(t); s != "" {
		t.Fatalf("未开启时不该写状态文件，读到 %q", s)
	}

	planStateOn = true
	notePlanState("ok", "")
	if s := readPlanState(t); s != "ok" {
		t.Fatalf("want ok, got %q", s)
	}
	// 流里撞限额：走 pumpResponses → explainUpstream
	pumpResponses(strings.NewReader(`data: {"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded","message":"x"}}}`+"\n\n"), &collectSink{})
	if s := readPlanState(t); s != "limit" {
		t.Fatalf("want limit, got %q", s)
	}
	// 下一次成功改回 ok
	notePlanState("ok", "")
	if s := readPlanState(t); s != "ok" {
		t.Fatalf("want ok after recovery, got %q", s)
	}
	explainUpstream(401, "subscription_sharing_invalid_user", "x")
	if s := readPlanState(t); s != "auth" {
		t.Fatalf("want auth, got %q", s)
	}
}
