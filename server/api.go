package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"
)

const maxUpload = 2 << 30 // WhatsApp's own document limit

type handler func(ctx context.Context, r *http.Request) (any, error)

func body[T any](r *http.Request) (*T, error) {
	v := new(T)
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(v); err != nil {
		return nil, errors.New("bad request")
	}
	return v, nil
}

func reply(w http.ResponseWriter, r *http.Request, code int, v any) {
	b, err := json.Marshal(v)
	if err != nil {
		code, b = 500, []byte(`{"error":"encoding failed"}`)
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	if len(b) > 1400 && strings.Contains(r.Header.Get("Accept-Encoding"), "gzip") {
		w.Header().Set("Content-Encoding", "gzip")
		var z bytes.Buffer
		g, _ := gzip.NewWriterLevel(&z, gzip.BestSpeed)
		_, _ = g.Write(b)
		_ = g.Close()
		b = z.Bytes()
	}
	w.WriteHeader(code)
	_, _ = w.Write(b)
}

func num(r *http.Request, k string) int64 {
	n, _ := strconv.ParseInt(r.URL.Query().Get(k), 10, 64)
	return n
}

type target struct {
	Chat     string   `json:"chat"`
	ID       string   `json:"id"`
	Emoji    string   `json:"emoji"`
	Text     string   `json:"text"`
	Mentions []string `json:"mentions"`
	Everyone bool     `json:"everyone"`
	On       bool     `json:"on"`
	Quiet    bool     `json:"quiet"` // read without telling the sender
	Options  []string `json:"options"`
	Action   string   `json:"action"`
	Value    int64    `json:"value"`
	Phone    string   `json:"phone"`
	Token    string   `json:"token"`
	Sandbox  bool     `json:"sandbox"`
	Calls    bool     `json:"calls"`
}

// Routes is the API the phone uses. Everything needs the pairing token.
func (a *App) Routes() http.Handler {
	mux := http.NewServeMux()
	on := func(pattern string, limit time.Duration, h handler) {
		mux.HandleFunc(pattern, func(w http.ResponseWriter, r *http.Request) {
			ctx, cancel := withTimeout(r.Context(), limit)
			defer cancel()
			v, err := h(ctx, r)
			if err != nil {
				reply(w, r, http.StatusUnprocessableEntity, map[string]string{"error": err.Error()})
				return
			}
			if v == nil {
				v = map[string]bool{"ok": true}
			}
			reply(w, r, 200, v)
		})
	}
	// act registers a POST that takes a target. Work continues even if the
	// phone drops off halfway, so an action is never left half done.
	act := func(path string, h func(ctx context.Context, t *target) (any, error)) {
		on("POST "+path, 90*time.Second, func(ctx context.Context, r *http.Request) (any, error) {
			t, err := body[target](r)
			if err != nil {
				return nil, err
			}
			ctx, cancel := withTimeout(context.WithoutCancel(ctx), 90*time.Second)
			defer cancel()
			return h(ctx, t)
		})
	}
	quick := 15 * time.Second

	on("GET /v1/ping", quick, func(_ context.Context, r *http.Request) (any, error) {
		return map[string]any{"ok": true, "version": version}, nil
	})
	on("GET /v1/sync", 60*time.Second, func(_ context.Context, r *http.Request) (any, error) {
		return a.store.Since(num(r, "since"), num(r, "epoch"))
	})
	on("GET /v1/messages", quick, func(_ context.Context, r *http.Request) (any, error) {
		q := r.URL.Query()
		n := int(num(r, "n"))
		if n <= 0 || n > 200 {
			n = 60
		}
		if id := q.Get("from"); id != "" { // enough to jump back to an old message
			m, err := a.store.Get(q.Get("chat"), id)
			if err != nil {
				return nil, errors.New("that message is no longer here")
			}
			newer, err := a.store.From(q.Get("chat"), m.Msg.TS, 5000)
			if err != nil {
				return nil, err
			}
			older, err := a.store.Page(q.Get("chat"), m.Msg.TS, 30)
			return append(newer, older...), err
		}
		return a.store.Page(q.Get("chat"), num(r, "before"), n)
	})
	act("/v1/older", func(ctx context.Context, t *target) (any, error) { return nil, a.LoadOlder(ctx, t.Chat) })
	on("GET /v1/search", quick, func(_ context.Context, r *http.Request) (any, error) {
		q := r.URL.Query()
		return a.store.Search(q.Get("q"), q.Get("chat"), q.Get("kind"))
	})
	on("GET /v1/starred", quick, func(context.Context, *http.Request) (any, error) { return a.store.Starred() })
	on("GET /v1/gallery", quick, func(_ context.Context, r *http.Request) (any, error) {
		return a.store.Gallery(r.URL.Query().Get("chat"), r.URL.Query().Get("tab"), num(r, "before"))
	})
	on("GET /v1/status", quick, func(context.Context, *http.Request) (any, error) {
		return a.store.Statuses(nowMS() - 24*3600*1000)
	})
	on("GET /v1/channel", 30*time.Second, func(ctx context.Context, r *http.Request) (any, error) {
		return a.Channel(ctx, r.URL.Query().Get("q"))
	})
	act("/v1/channel/open", func(ctx context.Context, t *target) (any, error) { return nil, a.OpenChannel(ctx, t.Chat) })
	act("/v1/channel/follow", func(ctx context.Context, t *target) (any, error) { return a.Follow(ctx, t.Chat, t.On) })
	on("GET /v1/stickers", quick, func(context.Context, *http.Request) (any, error) { return a.store.RecentStickers() })
	on("GET /v1/receipts", quick, func(_ context.Context, r *http.Request) (any, error) {
		return a.store.Receipts(r.URL.Query().Get("chat"), r.URL.Query().Get("id"))
	})
	on("GET /v1/pins", quick, func(_ context.Context, r *http.Request) (any, error) {
		return a.store.Pins(r.URL.Query().Get("chat"), nowMS())
	})
	act("/v1/pin", func(ctx context.Context, t *target) (any, error) { return nil, a.Pin(ctx, t.Chat, t.ID, t.Value) })
	act("/v1/rsvp", func(ctx context.Context, t *target) (any, error) {
		return nil, a.RSVP(ctx, t.Chat, t.ID, t.Action, int(t.Value))
	})
	act("/v1/event/cancel", func(ctx context.Context, t *target) (any, error) { return nil, a.CancelEvent(ctx, t.Chat, t.ID) })
	act("/v1/opened", func(ctx context.Context, t *target) (any, error) { return nil, a.OpenedOnce(ctx, t.Chat, t.ID) })
	on("GET /v1/community", 30*time.Second, func(ctx context.Context, r *http.Request) (any, error) {
		return a.Community(ctx, r.URL.Query().Get("jid"))
	})
	on("GET /v1/invite", 30*time.Second, func(ctx context.Context, r *http.Request) (any, error) {
		q := r.URL.Query()
		return a.Invitation(ctx, q.Get("code"), q.Get("chat"), q.Get("id"))
	})
	act("/v1/join", func(ctx context.Context, t *target) (any, error) { return a.Join(ctx, t.Text, t.Chat, t.ID) })
	on("GET /v1/catchup", quick, func(context.Context, *http.Request) (any, error) { return a.CatchUp() })
	on("GET /v1/later", quick, func(_ context.Context, r *http.Request) (any, error) { return a.store.Later(r.URL.Query().Get("chat")) })
	act("/v1/later", func(ctx context.Context, t *target) (any, error) {
		return nil, a.ChangeLater(ctx, t.ID, t.Action, t.Value)
	})
	on("GET /v1/secrets", 30*time.Second, func(context.Context, *http.Request) (any, error) { return a.Secrets() })
	act("/v1/secret", func(_ context.Context, t *target) (any, error) { return nil, a.NotSecret(t.Chat, t.ID, !t.On) })
	act("/v1/alerts", func(ctx context.Context, t *target) (any, error) { return nil, a.ShowInAlerts(ctx, t.On) })
	on("GET /v1/health", quick, func(ctx context.Context, _ *http.Request) (any, error) { return a.Health(ctx), nil })
	on("GET /v1/privacy", 30*time.Second, func(ctx context.Context, _ *http.Request) (any, error) { return a.Privacy(ctx) })
	act("/v1/privacy", func(ctx context.Context, t *target) (any, error) {
		return nil, a.SetPrivacy(ctx, t.Action, t.Text, t.Value)
	})
	on("GET /v1/contactlink", 30*time.Second, func(ctx context.Context, r *http.Request) (any, error) {
		return a.ContactLink(ctx, r.URL.Query().Get("new") != "")
	})
	on("GET /v1/contactlink/open", 30*time.Second, func(ctx context.Context, r *http.Request) (any, error) {
		return a.OpenContactLink(ctx, r.URL.Query().Get("link"))
	})
	act("/v1/poll/add", func(ctx context.Context, t *target) (any, error) {
		return nil, a.AddPollOption(ctx, t.Chat, t.ID, t.Text)
	})
	act("/v1/profile", func(ctx context.Context, t *target) (any, error) { return nil, a.SetProfile(ctx, t.Action, t.Text) })
	on("POST /v1/photo", 60*time.Second, func(ctx context.Context, r *http.Request) (any, error) {
		b, err := io.ReadAll(io.LimitReader(r.Body, 8<<20))
		if err != nil {
			return nil, errors.New("the upload was interrupted")
		}
		return nil, a.SetPhoto(ctx, r.URL.Query().Get("jid"), b)
	})
	mux.HandleFunc("GET /v1/group/recent", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		if err := a.Recent(w, r.URL.Query().Get("chat")); err != nil {
			a.log("recent messages: %v", err)
			w.WriteHeader(http.StatusUnprocessableEntity)
		}
	})
	mux.HandleFunc("GET /v1/export", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		if err := a.Export(w, r.URL.Query().Get("chat")); err != nil {
			a.log("export: %v", err)
		}
	})
	on("GET /v1/group", quick, func(_ context.Context, r *http.Request) (any, error) {
		if g := a.store.Group(r.URL.Query().Get("jid")); g != nil {
			return g, nil
		}
		return nil, errors.New("no details for this group")
	})
	on("GET /v1/person", 30*time.Second, func(ctx context.Context, r *http.Request) (any, error) {
		return a.Person(ctx, r.URL.Query().Get("jid"))
	})
	on("GET /v1/lookup", 30*time.Second, func(ctx context.Context, r *http.Request) (any, error) {
		jid, err := a.Lookup(ctx, r.URL.Query().Get("phone"))
		return map[string]string{"jid": jid}, err
	})
	on("GET /v1/preview", quick, func(ctx context.Context, r *http.Request) (any, error) {
		return a.Preview(ctx, r.URL.Query().Get("url"))
	})

	on("POST /v1/send", 3*time.Minute, func(ctx context.Context, r *http.Request) (any, error) {
		q, err := body[SendReq](r)
		if err != nil {
			return nil, err
		}
		if q.At > 0 {
			return a.Schedule(q)
		}
		ctx, cancel := withTimeout(context.WithoutCancel(ctx), 2*time.Minute)
		defer cancel()
		return a.Send(ctx, q)
	})
	// Uploads carry the file as the body and the same request, base64 JSON, in ?m=.
	on("POST /v1/upload", 30*time.Minute, func(ctx context.Context, r *http.Request) (any, error) {
		q := &SendReq{}
		b, err := base64.RawURLEncoding.DecodeString(r.URL.Query().Get("m"))
		if err != nil || json.Unmarshal(b, q) != nil {
			return nil, errors.New("bad request")
		}
		f, err := os.CreateTemp(a.path("tmp"), "up-")
		if err != nil {
			return nil, err
		}
		defer os.Remove(f.Name())
		_, err = io.Copy(f, io.LimitReader(r.Body, maxUpload))
		if cerr := f.Close(); err == nil {
			err = cerr
		}
		if err != nil {
			return nil, errors.New("the upload was interrupted")
		}
		q.file = f.Name()
		if q.At > 0 {
			return a.Schedule(q)
		}
		ctx, cancel := withTimeout(context.WithoutCancel(ctx), 20*time.Minute)
		defer cancel()
		return a.Send(ctx, q)
	})

	act("/v1/read", func(ctx context.Context, t *target) (any, error) { return nil, a.MarkRead(ctx, t.Chat, t.Quiet) })
	act("/v1/played", func(ctx context.Context, t *target) (any, error) { return nil, a.Played(ctx, t.Chat, t.ID) })
	act("/v1/seen", func(ctx context.Context, t *target) (any, error) { return nil, a.SeenStatus(ctx, t.ID) })
	act("/v1/react", func(ctx context.Context, t *target) (any, error) { return nil, a.React(ctx, t.Chat, t.ID, t.Emoji) })
	act("/v1/edit", func(ctx context.Context, t *target) (any, error) {
		return nil, a.Edit(ctx, t.Chat, t.ID, t.Text, t.Mentions)
	})
	act("/v1/delete", func(ctx context.Context, t *target) (any, error) { return nil, a.Delete(ctx, t.Chat, t.ID, t.Everyone) })
	act("/v1/star", func(ctx context.Context, t *target) (any, error) { return nil, a.Star(ctx, t.Chat, t.ID, t.On) })
	act("/v1/vote", func(ctx context.Context, t *target) (any, error) { return nil, a.Vote(ctx, t.Chat, t.ID, t.Options) })
	act("/v1/chat", func(ctx context.Context, t *target) (any, error) {
		return nil, a.ChatAction(ctx, t.Chat, t.Action, t.Value)
	})
	act("/v1/block", func(ctx context.Context, t *target) (any, error) { return nil, a.Block(ctx, t.Chat, t.On) })
	act("/v1/device", func(_ context.Context, t *target) (any, error) {
		if len(t.Token) < 32 || strings.Trim(t.Token, "0123456789abcdef") != "" {
			return nil, errors.New("bad device token")
		}
		return nil, a.store.AddDevice(Device{t.Token, t.Sandbox, t.Calls})
	})
	act("/v1/link", func(ctx context.Context, t *target) (any, error) {
		code, err := a.PairCode(ctx, t.Phone)
		return map[string]string{"code": code}, err
	})
	on("GET /v1/call", quick, func(context.Context, *http.Request) (any, error) { return a.phone.Current(), nil })
	on("GET /v1/calls", quick, func(context.Context, *http.Request) (any, error) { return a.store.Calls() })
	act("/v1/call/link", func(ctx context.Context, t *target) (any, error) {
		u, err := a.phone.CallLink(ctx, t.On)
		return map[string]string{"link": u}, err
	})
	on("GET /v1/username", 30*time.Second, func(ctx context.Context, r *http.Request) (any, error) { return a.MyUsername(ctx) })
	act("/v1/username", func(ctx context.Context, t *target) (any, error) { return a.SetUsername(ctx, t.Text) })
	on("GET /v1/username/find", 30*time.Second, func(ctx context.Context, r *http.Request) (any, error) {
		return a.FindUsername(ctx, r.URL.Query().Get("q"), r.URL.Query().Get("key"))
	})
	on("GET /v1/channels", 30*time.Second, func(ctx context.Context, r *http.Request) (any, error) {
		return a.FindChannels(ctx, r.URL.Query().Get("q"))
	})
	on("GET /v1/gifs", 30*time.Second, func(ctx context.Context, r *http.Request) (any, error) { return a.Gifs(ctx, r.URL.Query().Get("q")) })
	act("/v1/gifs/key", func(ctx context.Context, t *target) (any, error) { return nil, a.SetGifKey(ctx, t.Text) })
	mux.HandleFunc("GET /v1/gifs/file", a.GifFile)
	act("/v1/call", func(ctx context.Context, t *target) (any, error) { return a.phone.Act(ctx, t) })
	act("/v1/unlink", func(ctx context.Context, _ *target) (any, error) { return nil, a.Unlink(ctx) })
	on("POST /v1/group", 90*time.Second, func(ctx context.Context, r *http.Request) (any, error) {
		q, err := body[GroupReq](r)
		if err != nil {
			return nil, err
		}
		return a.GroupAction(ctx, q)
	})

	mux.HandleFunc("GET /v1/media", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		ctx, cancel := withTimeout(context.WithoutCancel(r.Context()), 10*time.Minute)
		defer cancel()
		path, mime, err := a.Media(ctx, q.Get("chat"), q.Get("id"), q.Get("m4a") != "")
		serve(w, r, path, mime, err)
	})
	mux.HandleFunc("GET /v1/avatar", func(w http.ResponseWriter, r *http.Request) {
		ctx, cancel := withTimeout(context.WithoutCancel(r.Context()), 60*time.Second)
		defer cancel()
		path, err := a.avatars.Get(ctx, r.URL.Query().Get("jid"), r.URL.Query().Get("full") != "")
		if err == nil && path == "" {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		serve(w, r, path, "image/jpeg", err)
	})
	mux.HandleFunc("GET /v1/socket", a.hub.Serve)
	mux.HandleFunc("GET /v1/call/media", a.phone.Serve)

	want := []byte("Bearer " + a.cfg.Token)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), want) != 1 {
			reply(w, r, http.StatusUnauthorized, map[string]string{"error": "This phone isn't paired with the Mac. Scan the pairing code again."})
			return
		}
		mux.ServeHTTP(w, r)
	})
}

func serve(w http.ResponseWriter, r *http.Request, path, mime string, err error) {
	if err != nil {
		reply(w, r, http.StatusUnprocessableEntity, map[string]string{"error": err.Error()})
		return
	}
	f, err := os.Open(path)
	if err != nil {
		reply(w, r, http.StatusNotFound, map[string]string{"error": "file missing"})
		return
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		reply(w, r, 500, map[string]string{"error": "file unreadable"})
		return
	}
	w.Header().Set("Content-Type", mime)
	w.Header().Set("Cache-Control", "private, max-age=31536000")
	http.ServeContent(w, r, "", st.ModTime(), f)
}
