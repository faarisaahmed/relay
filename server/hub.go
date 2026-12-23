package main

import (
	"context"
	"encoding/json"
	"net/http"
	"sync"
	"time"

	"github.com/coder/websocket"
	"go.mau.fi/whatsmeow/types"
)

// Hub fans changes out to connected phones. A phone that cannot keep up is
// dropped; it reconnects and catches up from its last sequence number.
type Hub struct {
	app *App
	mu  sync.Mutex
	all map[*peer]struct{}
}

type peer struct {
	out    chan []byte
	cancel context.CancelFunc
}

func NewHub(a *App) *Hub { return &Hub{app: a, all: map[*peer]struct{}{}} }

func (h *Hub) Count() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return len(h.all)
}

func (h *Hub) Send(v any) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if len(h.all) == 0 {
		return
	}
	b, err := json.Marshal(v)
	if err != nil {
		return
	}
	for p := range h.all {
		select {
		case p.out <- b:
		default:
			p.cancel()
		}
	}
}

func (h *Hub) add(p *peer) {
	h.mu.Lock()
	h.all[p] = struct{}{}
	first := len(h.all) == 1
	h.mu.Unlock()
	if first {
		go h.app.presence()
	}
}

func (h *Hub) remove(p *peer) {
	h.mu.Lock()
	delete(h.all, p)
	last := len(h.all) == 0
	h.mu.Unlock()
	if last {
		go h.app.presence()
	}
}

func (h *Hub) Serve(w http.ResponseWriter, r *http.Request) {
	c, err := websocket.Accept(w, r, &websocket.AcceptOptions{CompressionMode: websocket.CompressionContextTakeover, CompressionThreshold: 512})
	if err != nil {
		return
	}
	defer c.CloseNow()
	c.SetReadLimit(1 << 16)
	ctx, cancel := context.WithCancel(h.app.ctx)
	defer cancel()
	p := &peer{out: make(chan []byte, 512), cancel: cancel}
	h.app.hidden.Store(r.URL.Query().Get("hidden") != "")
	st, _ := json.Marshal(h.app.State())
	seq, ep := h.app.store.Seq()
	hello, _ := json.Marshal(map[string]any{"t": "hello", "seq": seq, "epoch": ep, "urls": h.app.URLs()})
	p.out <- st
	p.out <- hello
	call, _ := json.Marshal(h.app.phone.Current()) // so a phone woken by a call knows if it's over
	p.out <- call
	h.add(p)
	defer h.remove(p)

	go func() { // reader
		defer cancel()
		for {
			_, b, err := c.Read(ctx)
			if err != nil {
				return
			}
			var m struct {
				T     string `json:"t"`
				Chat  string `json:"chat"`
				On    bool   `json:"on"`
				Audio bool   `json:"audio"`
			}
			if json.Unmarshal(b, &m) == nil {
				h.app.onPeer(m.T, m.Chat, m.On, m.Audio)
			}
		}
	}()
	ping := time.NewTicker(20 * time.Second)
	defer ping.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case b := <-p.out:
			wctx, done := withTimeout(ctx, 15*time.Second)
			err = c.Write(wctx, websocket.MessageText, b)
			done()
		case <-ping.C:
			pctx, done := withTimeout(ctx, 10*time.Second)
			err = c.Ping(pctx)
			done()
		}
		if err != nil {
			return
		}
	}
}

// onPeer handles the small fire-and-forget signals from the phone.
func (a *App) onPeer(kind, chat string, on, audio bool) {
	if kind == "online" {
		if a.hidden.Swap(!on) == on {
			a.presence()
		}
		return
	}
	cli := a.client()
	if cli == nil || !cli.IsLoggedIn() {
		return
	}
	jid, err := types.ParseJID(chat)
	if err != nil || jid.User == "" {
		return
	}
	switch kind {
	case "typing":
		media := types.ChatPresenceMediaText
		if audio {
			media = types.ChatPresenceMediaAudio
		}
		_ = cli.SendChatPresence(a.ctx, jid, pick(on, types.ChatPresenceComposing, types.ChatPresencePaused), media)
	case "watch":
		if jid.Server == types.DefaultUserServer || jid.Server == types.HiddenUserServer {
			_ = cli.SubscribePresence(a.ctx, jid)
		}
	}
}
