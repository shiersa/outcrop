// ChatGPT 订阅模式的登录与凭据管理（OpenAI 官方 Sign in with ChatGPT）。
//
// 协议依据：developers.openai.com/siwc（token-sharing-open-source 一组页面）
// 和 openai/sign-in-with-chatgpt-devkit 的 packages/local/src/oauth.ts。
// 要点：
//   - 授权码 + PKCE(S256)，回调只认 http://127.0.0.1:<port>/auth/callback
//   - 首次用 client_id=dynamic_agent_client，OpenAI 在回调里发一个正式
//     client_id（oaiapp_…），之后刷新、重新授权都用它
//   - access token 1 小时，refresh token 30 天且每次刷新都轮换 —— 新的
//     refresh token 必须落盘，丢了就得重新登录
//   - 拿到的 scope 里必须有 chatgpt.tokens.use.direct，否则只是身份登录、
//     用不了订阅额度
//
// 这里和 opencode 模式「密钥只过手不落盘」不同：订阅模式没有可以从入站
// 请求拿的密钥，token 只能存在本机。存 ~/.config/claude-statusline/
// chatgpt-auth.json，权限 0600，写入走临时文件 + rename，不留半截文件。
//
// 没做的：ID token 的 JWKS 签名校验。bridge 不信任也不使用 ID token 里的
// 任何身份声明（只拿 email 给人看），鉴权完全靠 PKCE 换来的 access token。
package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
)

const (
	siwcIssuer   = "https://auth.openai.com"
	siwcResource = "https://api.openai.com/v1"
	siwcScopes   = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
	siwcUseScope = "chatgpt.tokens.use.direct"
	siwcAppName  = "outcrop claude-bridge"
)

type chatgptCreds struct {
	ClientID     string    `json:"client_id"`
	HostID       string    `json:"host_id"` // ext_agent_host_id，每台机器一个，跨登录保持
	Email        string    `json:"email,omitempty"`
	AccessToken  string    `json:"access_token"`
	RefreshToken string    `json:"refresh_token"`
	Scope        string    `json:"scope"`
	Expiry       time.Time `json:"expiry"`
}

func credsPath() string {
	if p := os.Getenv("OUTCROP_CHATGPT_AUTH"); p != "" {
		return p
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".config", "claude-statusline", "chatgpt-auth.json")
}

func loadCreds() (*chatgptCreds, error) {
	b, err := os.ReadFile(credsPath())
	if err != nil {
		return nil, err
	}
	var c chatgptCreds
	if err := json.Unmarshal(b, &c); err != nil {
		return nil, fmt.Errorf("凭据文件损坏: %w", err)
	}
	return &c, nil
}

func saveCreds(c *chatgptCreds) error {
	p := credsPath()
	if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
		return err
	}
	b, _ := json.MarshalIndent(c, "", "  ")
	tmp, err := os.CreateTemp(filepath.Dir(p), ".chatgpt-auth-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name()) // rename 成功后这里是空操作
	if err := tmp.Chmod(0o600); err != nil {
		tmp.Close()
		return err
	}
	if _, err := tmp.Write(b); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), p)
}

func hasScope(scope, want string) bool {
	return strings.Contains(" "+scope+" ", " "+want+" ")
}

func randB64(n int) string {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return base64.RawURLEncoding.EncodeToString(b)
}

func newHostID() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	return fmt.Sprintf("urn:uuid:%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:])
}

type oidcConfig struct {
	Issuer     string `json:"issuer"`
	Authorize  string `json:"authorization_endpoint"`
	Token      string `json:"token_endpoint"`
	Revocation string `json:"revocation_endpoint"`
}

var authHTTP = &http.Client{Timeout: 30 * time.Second}

// discoverOIDC 按 devkit 的要求校验：issuer 必须是 auth.openai.com，
// 各端点必须同源 —— 防的是 discovery 被劫持后把 token 发到别处。
func discoverOIDC() (*oidcConfig, error) {
	resp, err := authHTTP.Get(siwcIssuer + "/.well-known/openid-configuration")
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("discovery HTTP %d", resp.StatusCode)
	}
	var c oidcConfig
	if err := json.NewDecoder(resp.Body).Decode(&c); err != nil {
		return nil, err
	}
	if c.Issuer != siwcIssuer {
		return nil, fmt.Errorf("discovery issuer 不对: %q", c.Issuer)
	}
	for _, u := range []string{c.Authorize, c.Token, c.Revocation} {
		if u != "" && !strings.HasPrefix(u, siwcIssuer+"/") {
			return nil, fmt.Errorf("discovery 端点不在 %s 下: %s", siwcIssuer, u)
		}
	}
	if c.Authorize == "" || c.Token == "" {
		return nil, errors.New("discovery 缺 authorize/token 端点")
	}
	return &c, nil
}

// tokenError 区分「凭据作废得重登」和「暂时失败可以重试」
type tokenError struct {
	Status int
	Code   string
	Msg    string
}

func (e *tokenError) Error() string {
	return fmt.Sprintf("token 端点 HTTP %d %s %s", e.Status, e.Code, e.Msg)
}

// dead 对应 errors-and-recovery 页列的那组 refresh 错误码：token 已不可用
func (e *tokenError) dead() bool {
	switch e.Code {
	case "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
		"refresh_token_invalidated", "refresh_token_reused", "invalid_client":
		return true
	}
	return false
}

func postToken(endpoint string, form url.Values, c *chatgptCreds) error {
	req, _ := http.NewRequest("POST", endpoint, strings.NewReader(form.Encode()))
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	resp, err := authHTTP.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != 200 {
		var e struct {
			Error string `json:"error"`
			Desc  string `json:"error_description"`
		}
		_ = json.Unmarshal(body, &e)
		if e.Error == "" {
			e.Desc = truncStr(string(body), 200)
		}
		return &tokenError{Status: resp.StatusCode, Code: e.Error, Msg: e.Desc}
	}
	var t struct {
		Access  string `json:"access_token"`
		Refresh string `json:"refresh_token"`
		IDToken string `json:"id_token"`
		Type    string `json:"token_type"`
		Scope   string `json:"scope"`
		Expires int    `json:"expires_in"`
	}
	if err := json.Unmarshal(body, &t); err != nil {
		return fmt.Errorf("token 响应解析失败: %w", err)
	}
	if t.Access == "" || !strings.EqualFold(t.Type, "bearer") {
		return fmt.Errorf("token 响应不完整（token_type=%q）", t.Type)
	}
	c.AccessToken = t.Access
	if t.Refresh != "" {
		c.RefreshToken = t.Refresh // 轮换：每次都换新的
	}
	if t.Scope != "" {
		c.Scope = t.Scope // 刷新响应不带 scope 时沿用上次授予的
	}
	if t.Expires <= 0 {
		t.Expires = 3600
	}
	c.Expiry = time.Now().Add(time.Duration(t.Expires) * time.Second)
	if em := emailFromIDToken(t.IDToken); em != "" {
		c.Email = em
	}
	return nil
}

// emailFromIDToken 只读 payload 给人看，不验签 —— 见文件头注释
func emailFromIDToken(tok string) string {
	parts := strings.Split(tok, ".")
	if len(parts) != 3 {
		return ""
	}
	b, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return ""
	}
	var cl struct {
		Email string `json:"email"`
	}
	_ = json.Unmarshal(b, &cl)
	return cl.Email
}

func openBrowser(u string) {
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "darwin":
		cmd = exec.Command("open", u)
	case "windows":
		cmd = exec.Command("rundll32", "url.dll,FileProtocolHandler", u)
	default:
		cmd = exec.Command("xdg-open", u)
	}
	_ = cmd.Start()
}

// runLogin：claude-bridge login
func runLogin(args []string) error {
	noBrowser := len(args) > 0 && args[0] == "--no-browser"
	oc, err := discoverOIDC()
	if err != nil {
		return err
	}
	c, _ := loadCreds()
	if c == nil {
		c = &chatgptCreds{}
	}
	if c.HostID == "" {
		c.HostID = newHostID()
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return err
	}
	port := ln.Addr().(*net.TCPAddr).Port
	redirect := fmt.Sprintf("http://127.0.0.1:%d/auth/callback", port)
	verifier, state, nonce := randB64(32), randB64(32), randB64(32)
	sum := sha256.Sum256([]byte(verifier))

	q := url.Values{
		"response_type":         {"code"},
		"redirect_uri":          {redirect},
		"scope":                 {siwcScopes},
		"resource":              {siwcResource},
		"state":                 {state},
		"nonce":                 {nonce},
		"code_challenge_method": {"S256"},
		"code_challenge":        {base64.RawURLEncoding.EncodeToString(sum[:])},
		"ext_agent_host_id":     {c.HostID},
	}
	if c.ClientID != "" {
		q.Set("client_id", c.ClientID) // 重新授权沿用已发的 client_id
		if c.Email != "" {
			q.Set("login_hint", c.Email)
		}
	} else {
		q.Set("client_id", "dynamic_agent_client")
		q.Set("agent_name_hint", siwcAppName)
	}
	authURL := oc.Authorize + "?" + q.Encode()

	type cb struct{ code, clientID, err string }
	ch := make(chan cb, 1)
	var once sync.Once
	srv := &http.Server{
		ReadHeaderTimeout: 10 * time.Second,
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodGet || r.URL.Path != "/auth/callback" ||
				r.Host != fmt.Sprintf("127.0.0.1:%d", port) {
				http.NotFound(w, r)
				return
			}
			v := r.URL.Query()
			// state 不对的请求不消费这次登录，继续等真正的回调
			if v.Get("state") != state {
				http.Error(w, "state mismatch", 400)
				return
			}
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			if e := v.Get("error"); e != "" {
				fmt.Fprintf(w, "授权失败：%s %s\n可以关掉这个页面了。", e, v.Get("error_description"))
				once.Do(func() { ch <- cb{err: e + " " + v.Get("error_description")} })
				return
			}
			if len(v["code"]) != 1 {
				http.Error(w, "missing code", 400)
				return
			}
			fmt.Fprint(w, "登录成功，可以关掉这个页面回终端了。")
			once.Do(func() { ch <- cb{code: v.Get("code"), clientID: v.Get("client_id")} })
		}),
	}
	go func() { _ = srv.Serve(ln) }()
	defer srv.Close()

	fmt.Printf("在浏览器里用 ChatGPT 账号登录并授权：\n\n%s\n\n", authURL)
	if !noBrowser {
		openBrowser(authURL)
	}
	fmt.Println("等待回调（10 分钟超时）…")

	var res cb
	select {
	case res = <-ch:
	case <-time.After(10 * time.Minute):
		return errors.New("等待授权超时")
	}
	if res.err != "" {
		return fmt.Errorf("授权被拒绝或失败: %s", strings.TrimSpace(res.err))
	}

	cid := res.clientID
	if cid == "" {
		cid = c.ClientID
	}
	if cid == "" || cid == "dynamic_agent_client" || !validClientID(cid) {
		return fmt.Errorf("回调里的 client_id 不可用: %q", cid)
	}
	if c.ClientID != "" && cid != c.ClientID {
		return fmt.Errorf("回调 client_id %s 和已保存的 %s 不一致", cid, c.ClientID)
	}
	c.ClientID = cid

	err = postToken(oc.Token, url.Values{
		"grant_type":    {"authorization_code"},
		"client_id":     {cid},
		"code":          {res.code},
		"code_verifier": {verifier},
		"redirect_uri":  {redirect},
		"resource":      {siwcResource},
	}, c)
	if err != nil {
		return err
	}
	if err := saveCreds(c); err != nil {
		return fmt.Errorf("保存凭据失败: %w", err)
	}
	fmt.Printf("✓ 已登录 %s（client_id %s）\n  凭据：%s\n", orDash(c.Email), c.ClientID, credsPath())
	if !hasScope(c.Scope, siwcUseScope) {
		fmt.Printf("✗ 没拿到 %s：身份登录成功，但这个账号的订阅额度不能给第三方客户端用\n", siwcUseScope)
		return errors.New("缺少订阅额度授权")
	}
	return nil
}

func validClientID(s string) bool {
	if len(s) == 0 || len(s) > 200 {
		return false
	}
	for _, r := range s {
		if !(r == '_' || r == '-' || r >= '0' && r <= '9' || r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z') {
			return false
		}
	}
	return true
}

func orDash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}

// runLogout：撤销 refresh token 并删掉本地凭据。撤销失败也删本地 ——
// 用户要的是「这台机器上不再有能用的凭据」。
func runLogout() error {
	c, err := loadCreds()
	if err != nil {
		fmt.Println("本来就没登录")
		return nil
	}
	if c.RefreshToken != "" {
		if oc, err := discoverOIDC(); err == nil && oc.Revocation != "" {
			form := url.Values{"token": {c.RefreshToken}, "token_type_hint": {"refresh_token"}, "client_id": {c.ClientID}}
			resp, err := authHTTP.PostForm(oc.Revocation, form)
			if err != nil {
				fmt.Printf("⚠️  撤销请求失败（%v），本地凭据照删\n", err)
			} else {
				resp.Body.Close()
				if resp.StatusCode != 200 {
					fmt.Printf("⚠️  撤销返回 HTTP %d，本地凭据照删\n", resp.StatusCode)
				}
			}
		}
	}
	if err := os.Remove(credsPath()); err != nil {
		return err
	}
	fmt.Println("✓ 已登出，本地凭据已删除")
	return nil
}

func runStatus() error {
	c, err := loadCreds()
	if err != nil {
		fmt.Println("未登录 —— 跑 claude-bridge login")
		return nil
	}
	fmt.Printf("账号      %s\nclient_id %s\n订阅额度  %v\naccess    %s 后过期\n凭据      %s\n",
		orDash(c.Email), c.ClientID, hasScope(c.Scope, siwcUseScope),
		time.Until(c.Expiry).Round(time.Second), credsPath())
	return nil
}

// ---------------------------------------------------------------------------
// 运行期 token 供给
// ---------------------------------------------------------------------------

// tokenSource 给代理提供有效的 access token。刷新串行化（refresh token
// 会轮换，两个刷新并发就会有一个拿着作废的 token 去刷，触发
// refresh_token_reused 把整条凭据废掉）。
//
// 跨进程：每次都重读文件 —— 如果另一个进程（比如重新 login）已经换了
// 更新的 token，直接用它，不再拿旧 refresh token 去刷。两个进程恰好同时
// 刷新的窗口没堵上，实际只有一个 bridge 进程在用这份凭据。
type tokenSource struct {
	mu sync.Mutex
}

var errNotLoggedIn = errors.New("ChatGPT 未登录：先跑 claude-bridge login")

func (ts *tokenSource) token(force bool) (string, error) {
	ts.mu.Lock()
	defer ts.mu.Unlock()

	// 文件是唯一事实来源：每次刷新都先落盘，所以重读拿到的永远不比内存旧；
	// 文件没了（logout）就当没登录，不拿内存里的残留继续用
	c, err := loadCreds()
	if err != nil {
		if os.IsNotExist(err) {
			return "", errNotLoggedIn
		}
		return "", err
	}
	if !hasScope(c.Scope, siwcUseScope) {
		return "", fmt.Errorf("凭据里没有 %s 授权，重新 claude-bridge login", siwcUseScope)
	}
	if !force && time.Until(c.Expiry) > 5*time.Minute {
		return c.AccessToken, nil
	}
	if c.RefreshToken == "" {
		return "", errors.New("没有 refresh token，重新 claude-bridge login")
	}
	oc, err := discoverOIDC()
	if err != nil {
		return "", fmt.Errorf("刷新 token 失败（discovery）: %w", err)
	}
	next := *c
	err = postToken(oc.Token, url.Values{
		"grant_type":    {"refresh_token"},
		"client_id":     {c.ClientID},
		"refresh_token": {c.RefreshToken},
		"resource":      {siwcResource},
	}, &next)
	if err != nil {
		var te *tokenError
		if errors.As(err, &te) && te.dead() {
			return "", fmt.Errorf("ChatGPT 凭据已失效（%s），重新 claude-bridge login", te.Code)
		}
		// 暂时性失败：旧 access token 还没真过期就先用着
		if !force && time.Now().Before(c.Expiry) {
			return c.AccessToken, nil
		}
		return "", fmt.Errorf("刷新 token 失败: %w", err)
	}
	if err := saveCreds(&next); err != nil {
		// 新 refresh token 没存下来，旧的已经作废 —— 必须大声说
		return "", fmt.Errorf("刷新成功但凭据写盘失败，重启后要重新登录: %w", err)
	}
	return next.AccessToken, nil
}
