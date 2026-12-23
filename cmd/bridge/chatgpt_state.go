package main

// 订阅状态，给状态栏看。
//
// OpenAI 不给第三方客户端任何剩余额度的信息：响应头、响应体、单独的接口都没有
// （实测过 /v1/models 和 /v1/responses，文档也只说用完时回
// subscription_sharing_usage_limit_exceeded）。能知道的只有「最近一次请求是成功了
// 还是撞了限额 / 被拒」，就把这个记下来，状态栏据此显示「ChatGPT 订阅」或红字。
//
// 文件按端口分（~/.config/claude-statusline/cache/chatgpt-state-<port>.json）：
// 个人和公司工作区两份凭据各占一个端口，状态不能串。

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"time"
)

var (
	planStateOn   bool // 只有真正在服务的 chatgpt bridge 才写；单元测试不碰用户目录
	planStateMu   sync.Mutex
	planStateLast string
)

func planStatePath() string {
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".config", "claude-statusline", "cache", fmt.Sprintf("chatgpt-state-%d.json", *port))
}

// notePlanState 记一次结果。state: ok / limit / ineligible / auth / unavailable。
// ok 只在状态变化时写（每个请求都写没意义）；其余每次都写，时间戳要新。
func notePlanState(state, msg string) {
	if !planStateOn {
		return
	}
	planStateMu.Lock()
	defer planStateMu.Unlock()
	if state == "ok" && planStateLast == "ok" {
		return
	}
	planStateLast = state
	b, _ := json.Marshal(struct {
		State string `json:"state"`
		At    int64  `json:"at"`
		Msg   string `json:"msg,omitempty"`
	}{state, time.Now().Unix(), truncStr(msg, 200)})
	p := planStatePath()
	_ = os.MkdirAll(filepath.Dir(p), 0o755)
	tmp := p + ".tmp"
	if os.WriteFile(tmp, b, 0o644) == nil {
		_ = os.Rename(tmp, p)
	}
}
