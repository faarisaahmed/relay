package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"slices"
	"sync"
	"time"
)

type APNsConfig struct {
	KeyFile  string `json:"keyFile"` // the .p8 key from the Apple developer site
	KeyID    string `json:"keyID"`
	TeamID   string `json:"teamID"`
	BundleID string `json:"bundleID"`
	Hide     bool   `json:"hideContent"` // send only "New message"
}

// Pusher delivers notifications straight from this Mac to Apple.
type Pusher struct {
	app  *App
	cfg  APNsConfig
	key  *ecdsa.PrivateKey
	http *http.Client
	mu   sync.Mutex
	jwt  string
	at   time.Time
}

func NewPusher(a *App) (*Pusher, error) {
	c := a.cfg.APNs
	if c == nil {
		return nil, errors.New("not set up")
	}
	b, err := os.ReadFile(c.KeyFile)
	if err != nil {
		return nil, err
	}
	blk, _ := pem.Decode(b)
	if blk == nil {
		return nil, errors.New("the key file isn't a .p8 key")
	}
	k, err := x509.ParsePKCS8PrivateKey(blk.Bytes)
	if err != nil {
		return nil, err
	}
	ec, ok := k.(*ecdsa.PrivateKey)
	if !ok {
		return nil, errors.New("the key file isn't an Apple push key")
	}
	return &Pusher{app: a, cfg: *c, key: ec, http: &http.Client{Timeout: 20 * time.Second}}, nil
}

func (p *Pusher) token() (string, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if time.Since(p.at) < 45*time.Minute {
		return p.jwt, nil
	}
	b64 := base64.RawURLEncoding.EncodeToString
	head, _ := json.Marshal(map[string]string{"alg": "ES256", "kid": p.cfg.KeyID})
	body, _ := json.Marshal(map[string]any{"iss": p.cfg.TeamID, "iat": time.Now().Unix()})
	msg := b64(head) + "." + b64(body)
	h := sha256.Sum256([]byte(msg))
	r, s, err := ecdsa.Sign(rand.Reader, p.key, h[:])
	if err != nil {
		return "", err
	}
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	p.jwt, p.at = msg+"."+b64(sig), time.Now()
	return p.jwt, nil
}

func (p *Pusher) send(d Device, payload []byte, collapse string) (reason string, err error) {
	jwt, err := p.token()
	if err != nil {
		return "", err
	}
	host := pick(d.Sandbox, "https://api.sandbox.push.apple.com", "https://api.push.apple.com")
	req, err := http.NewRequest(http.MethodPost, host+"/3/device/"+d.Token, bytes.NewReader(payload))
	if err != nil {
		return "", err
	}
	req.Header.Set("authorization", "bearer "+jwt)
	req.Header.Set("apns-topic", p.cfg.BundleID)
	req.Header.Set("apns-push-type", "alert")
	req.Header.Set("apns-priority", "10")
	req.Header.Set("apns-collapse-id", clip(collapse, 64))
	res, err := p.http.Do(req)
	if err != nil {
		return "", err
	}
	defer res.Body.Close()
	if res.StatusCode == 200 {
		return "", nil
	}
	var e struct{ Reason string }
	b, _ := io.ReadAll(io.LimitReader(res.Body, 4096))
	_ = json.Unmarshal(b, &e)
	return e.Reason, fmt.Errorf("apple said %d %s", res.StatusCode, e.Reason)
}

// notify alerts the phone, unless the app is open or the chat is muted.
func (a *App) notify(m *Message) {
	if a.push == nil || a.hub.Count() > 0 {
		return
	}
	c := a.store.Chat(m.Chat)
	if c == nil || c.Archived {
		return
	}
	forMe := slices.Contains(m.Mentions, a.me()) || m.Quote != nil && m.Quote.Sender == a.me()
	if c.muted(nowMS()) && !forMe {
		return
	}
	go a.push.alert(m, c)
}

func (p *Pusher) alert(m *Message, c *Chat) {
	a := p.app
	text := preview(m)
	for _, j := range append(slices.Clone(m.Mentions), m.Sender) {
		text = replaceMention(text, j, a.store.NameOf(j))
	}
	alert := map[string]string{"title": a.store.NameOf(m.Chat), "body": clip(text, 900)}
	if c.Group && m.Kind != "system" {
		alert["body"] = a.store.NameOf(m.Sender) + ": " + alert["body"]
	}
	if p.cfg.Hide {
		alert = map[string]string{"title": "Relay", "body": "New message"}
	}
	payload, _ := json.Marshal(map[string]any{
		"aps":  map[string]any{"alert": alert, "badge": a.store.TotalUnread(), "sound": "default", "thread-id": m.Chat, "category": "MESSAGE"},
		"chat": m.Chat, "id": m.ID,
	})
	for _, d := range a.store.Devices() {
		reason, err := p.send(d, payload, m.ID)
		if reason == "BadDeviceToken" { // development and TestFlight builds use different servers
			d.Sandbox = !d.Sandbox
			if reason, err = p.send(d, payload, m.ID); err == nil {
				_ = a.store.AddDevice(d.Token, d.Sandbox)
			}
		}
		if reason == "Unregistered" || reason == "BadDeviceToken" {
			a.store.DropDevice(d.Token)
		}
		if err != nil {
			a.log("push: %v", err)
		}
	}
}
