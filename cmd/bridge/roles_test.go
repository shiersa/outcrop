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

func TestClientNotesBeforeLastHumanMessage(t *testing.T) {
	// 工具循环中：最后一条 user 只有 tool_result，说明要插在它前面那条人说的话前
	raw := `{"model":"m","system":[{"type":"text","text":"You are an agent."}],"messages":[
	{"role":"user","content":"first"},
	{"role":"assistant","content":[{"type":"tool_use","id":"a","name":"Read","input":{}}]},
	{"role":"user","content":[{"type":"tool_result","tool_use_id":"a","content":"x"},{"type":"text","text":"<system-reminder>r</system-reminder>"}]},
	{"role":"assistant","content":"ok"},
	{"role":"user","content":"second"},
	{"role":"assistant","content":[{"type":"tool_use","id":"b","name":"Read","input":{}}]},
	{"role":"user","content":[{"type":"tool_result","tool_use_id":"b","content":"y"}]}]}`
	var ar aReq
	if err := json.Unmarshal([]byte(raw), &ar); err != nil {
		t.Fatal(err)
	}
	out := convertToResponses(&ar)
	if ins, _ := out["instructions"].(string); ins != "You are an agent." {
		t.Fatalf("instructions 不该带说明：%q", ins)
	}
	var kinds []string
	for _, it := range out["input"].([]interface{}) {
		m := it.(map[string]interface{})
		k, _ := m["role"].(string)
		if k == "" {
			k, _ = m["type"].(string)
		}
		if k == "developer" {
			c := m["content"].([]map[string]interface{})
			if c[0]["text"] != clientNotes {
				t.Fatalf("developer 内容不对")
			}
		}
		kinds = append(kinds, k)
	}
	want := "user function_call function_call_output user assistant developer user function_call function_call_output"
	if got := strings.Join(kinds, " "); got != want {
		t.Fatalf("顺序\n got %s\nwant %s", got, want)
	}

	chatgptClientNotes = false
	defer func() { chatgptClientNotes = true }()
	if strings.Contains(fmtJSON(convertToResponses(&ar)), "developer") {
		t.Fatal("--no-client-notes 时不该插说明")
	}

	// 说明只讲 Claude Code 的通用机制（哪些写法在终端里点得开），不能混进具体
	// 规则的答案（比如「交付时给完整路径」）。"absolute" 不在这里：「链接目标是
	// 绝对路径才点得开」是 Claude Code 界面本身的规律（2026-12 在 2.1.358 实测）
	for _, w := range []string{"full path", "deliver", "绝对路径", "完整路径"} {
		if strings.Contains(clientNotes, w) {
			t.Fatalf("clientNotes 不该提 %q", w)
		}
	}
}

func fmtJSON(v interface{}) string { b, _ := json.Marshal(v); return string(b) }

func TestCompactNotesOnlyOnCompactRequests(t *testing.T) {
	kinds := func(raw string) ([]string, []string) {
		var ar aReq
		if err := json.Unmarshal([]byte(raw), &ar); err != nil {
			t.Fatal(err)
		}
		var ks, devs []string
		for _, it := range convertToResponses(&ar)["input"].([]interface{}) {
			m := it.(map[string]interface{})
			k, _ := m["role"].(string)
			if k == "" {
				k, _ = m["type"].(string)
			}
			if k == "developer" {
				devs = append(devs, m["content"].([]map[string]interface{})[0]["text"].(string))
			}
			ks = append(ks, k)
		}
		return ks, devs
	}
	compact := `{"model":"m","messages":[
	{"role":"user","content":"fix it"},
	{"role":"assistant","content":"done"},
	{"role":"user","content":"CRITICAL: Respond with TEXT ONLY.\n\nYour task is to create a detailed summary of the conversation so far, paying close attention to the user's explicit requests."}]}`

	// 压缩请求：客户端说明照旧插在压缩提示前，压缩说明追加在最后
	ks, devs := kinds(compact)
	if got := strings.Join(ks, " "); got != "user assistant developer user developer" {
		t.Fatalf("顺序 %s", got)
	}
	if devs[0] != clientNotes || devs[1] != compactNotes {
		t.Fatal("developer 内容不对")
	}

	// 普通请求（提示词出现在更早的消息里也不算）不加
	normal := `{"model":"m","messages":[
	{"role":"user","content":"Your task is to create a detailed summary of the conversation so far"},
	{"role":"assistant","content":"ok"},
	{"role":"user","content":"thanks"}]}`
	if _, devs := kinds(normal); len(devs) != 1 || devs[0] != clientNotes {
		t.Fatalf("普通请求不该加压缩说明：%d 条 developer", len(devs))
	}

	chatgptCompactNotes = false
	defer func() { chatgptCompactNotes = true }()
	if _, devs := kinds(compact); len(devs) != 1 || devs[0] != clientNotes {
		t.Fatal("--no-compact-notes 时不该加压缩说明")
	}
}
