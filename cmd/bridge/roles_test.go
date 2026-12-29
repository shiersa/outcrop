package main

import (
	"encoding/json"
	"strings"
	"testing"
)

// Claude Code 2.1.35x 的真实请求形状：顶层 system 第一块是计费元数据，
// 第一条 user 消息之后跟一条 system 消息（环境信息、agent / skill 列表）。
const roleReq = `{
  "model": "m", "max_tokens": 100,
  "system": [
    {"type":"text","text":"x-anthropic-billing-header: cc_version=2.1.358; cc_entrypoint=cli;"},
    {"type":"text","text":"You are an agent."}
  ],
  "messages": [
    {"role":"user","content":[{"type":"text","text":"<system-reminder>\nCLAUDE.md rules\n</system-reminder>"},{"type":"text","text":"task"}]},
    {"role":"system","content":"# Environment\ncwd: /p"},
    {"role":"assistant","content":[{"type":"text","text":"ok"}]},
    {"role":"user","content":"next"}
  ]
}`

func TestResponsesSystemMessageBecomesDeveloper(t *testing.T) {
	defer func(v bool) { chatgptClientNotes = v }(chatgptClientNotes)
	chatgptClientNotes = false
	var ar aReq
	if err := json.Unmarshal([]byte(roleReq), &ar); err != nil {
		t.Fatal(err)
	}
	b, _ := json.Marshal(convertToResponses(&ar))
	var out struct {
		Instructions string `json:"instructions"`
		Input        []struct {
			Role    string          `json:"role"`
			Content json.RawMessage `json:"content"`
		} `json:"input"`
	}
	if err := json.Unmarshal(b, &out); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(out.Instructions, "billing-header") || out.Instructions != "You are an agent." {
		t.Fatalf("instructions = %q", out.Instructions)
	}
	var roles []string
	for _, it := range out.Input {
		roles = append(roles, it.Role)
	}
	if got := strings.Join(roles, ","); got != "user,developer,assistant,user" {
		t.Fatalf("roles = %s", got)
	}
	// 项目规则仍留在 user 消息里，不被提权
	text := func(i int) string {
		var parts []struct {
			Text string `json:"text"`
		}
		_ = json.Unmarshal(out.Input[i].Content, &parts)
		var ts []string
		for _, p := range parts {
			ts = append(ts, p.Text)
		}
		return strings.Join(ts, "|")
	}
	if !strings.Contains(text(0), "CLAUDE.md rules") {
		t.Fatalf("user content changed: %+v", out.Input[0])
	}
	if text(1) != "# Environment\ncwd: /p" {
		t.Fatalf("developer content = %+v", out.Input[1])
	}
}

func TestChatSystemMessageMergedIntoLeadingSystem(t *testing.T) {
	var ar aReq
	if err := json.Unmarshal([]byte(roleReq), &ar); err != nil {
		t.Fatal(err)
	}
	b, _ := json.Marshal(convertRequest(&ar))
	var out struct {
		Messages []struct {
			Role    string      `json:"role"`
			Content interface{} `json:"content"`
		} `json:"messages"`
	}
	if err := json.Unmarshal(b, &out); err != nil {
		t.Fatal(err)
	}
	var roles []string
	for _, m := range out.Messages {
		roles = append(roles, m.Role)
	}
	if got := strings.Join(roles, ","); got != "system,user,assistant,user" {
		t.Fatalf("roles = %s", got)
	}
	if out.Messages[0].Content != "You are an agent.\n# Environment\ncwd: /p" {
		t.Fatalf("system = %q", out.Messages[0].Content)
	}

	// 没有顶层 system、只有中途 system 消息：补一条开头的 system
	ar2 := aReq{}
	_ = json.Unmarshal([]byte(`{"model":"m","messages":[{"role":"user","content":"a"},{"role":"system","content":"env"}]}`), &ar2)
	b, _ = json.Marshal(convertRequest(&ar2))
	out.Messages = nil
	_ = json.Unmarshal(b, &out)
	if len(out.Messages) != 2 || out.Messages[0].Role != "system" || out.Messages[0].Content != "env" {
		t.Fatalf("got %s", b)
	}

	// 只有计费元数据：不留空 system
	ar3 := aReq{}
	_ = json.Unmarshal([]byte(`{"model":"m","system":[{"type":"text","text":"x-anthropic-billing-header: v"}],"messages":[{"role":"user","content":"a"}]}`), &ar3)
	b, _ = json.Marshal(convertRequest(&ar3))
	out.Messages = nil
	_ = json.Unmarshal(b, &out)
	if len(out.Messages) != 1 || out.Messages[0].Role != "user" {
		t.Fatalf("got %s", b)
	}
}

func TestClientNotesAppended(t *testing.T) {
	var ar aReq
	if err := json.Unmarshal([]byte(roleReq), &ar); err != nil {
		t.Fatal(err)
	}
	ins, _ := convertToResponses(&ar)["instructions"].(string)
	if !strings.HasPrefix(ins, "You are an agent.\n\n") || !strings.HasSuffix(ins, clientNotes) {
		t.Fatalf("instructions = %q", ins)
	}
	// 说明只讲 Claude Code 的通用机制，不能混进具体规则的答案
	for _, w := range []string{"absolute", "full path", "绝对路径", "完整路径"} {
		if strings.Contains(clientNotes, w) {
			t.Fatalf("clientNotes 不该提 %q", w)
		}
	}
}
