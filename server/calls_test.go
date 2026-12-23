package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/purpshell/meowcaller"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
)

type fakeLine struct {
	id   string
	mu   sync.Mutex
	did  []string
	pics [][]byte
	fail error
	on   func(string) // the library reports endings from inside these calls
}

func (l *fakeLine) do(s string) error {
	l.mu.Lock()
	l.did = append(l.did, s)
	l.mu.Unlock()
	if l.on != nil {
		l.on(s)
	}
	return l.fail
}
func (l *fakeLine) ID() string    { return l.id }
func (l *fakeLine) Answer() error { return l.do("answer") }
func (l *fakeLine) Reject() error { return l.do("reject") }
func (l *fakeLine) Hangup() error { return l.do("hangup") }
func (l *fakeLine) SetMuted(on bool) error {
	return l.do(pick(on, "mute", "unmute"))
}
func (l *fakeLine) Camera(on bool) error { return l.do(pick(on, "camera", "nocamera")) }
func (l *fakeLine) SendVideo(b []byte) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.pics = append(l.pics, b)
	return nil
}
func (l *fakeLine) log() string { l.mu.Lock(); defer l.mu.Unlock(); return strings.Join(l.did, " ") }

func eventually(t *testing.T, what string, f func() bool) {
	t.Helper()
	for end := time.Now().Add(5 * time.Second); time.Now().Before(end); time.Sleep(5 * time.Millisecond) {
		if f() {
			return
		}
	}
	t.Fatal("never happened: " + what)
}

func act(a *App, action, id string, on bool) error {
	_, err := a.phone.Act(context.Background(), &target{Action: action, ID: id, On: on})
	return err
}

func callNote(a *App, chat, id string) string {
	if r, err := a.store.Get(chat, "call-"+id); err == nil {
		return r.Msg.Text
	}
	return ""
}

// Calls reach into the WhatsApp library, so an update of it that breaks them
// has to fail here instead of on the phone.
func TestCallsFitTheWhatsAppLibrary(t *testing.T) {
	t.Parallel()
	a, cli := newTestApp(t)
	if err := meowcaller.NewClient(cli).HookError(); err != nil {
		t.Fatal(err)
	}
	a.phone.Listen(whatsmeow.NewClient(cli.Store, nil))
	if a.phone.mc.Load() == nil {
		t.Fatal("calls are off")
	}
	if _, err := a.phone.Act(t.Context(), &target{Action: "start", Chat: ann}); err == nil {
		t.Fatal("placed a call while offline")
	}
	if a.phone.starting || a.phone.Current().ID != "" {
		t.Fatal("a failed call was left behind")
	}
}

func TestCallEndings(t *testing.T) {
	t.Parallel()
	a, _ := newTestApp(t)
	for i, x := range []struct {
		incoming, answer bool
		raw, reason, log string
	}{
		{true, false, "timeout", "missed", "📞 Missed voice call"},
		{true, false, "", "missed", "📞 Missed voice call"},
		{true, false, "accepted_elsewhere", "elsewhere", "📞 Voice call answered on another device"},
		{true, false, "rejected", "declined", "📞 Declined voice call"},
		{false, false, "rejected", "declined", "📞 Voice call declined"},
		{false, false, "timeout", "unanswered", "📞 Voice call, no answer"},
		{false, false, "server:404", "failed", "📞 Voice call, no answer"},
		{false, true, "hangup", "hangup", "📞 Voice call · 0:00"},
		{true, true, "media_lost", "lost", "📞 Voice call · 0:00"},
	} {
		id := string(rune('A' + i))
		if !a.phone.begin(PhoneCall{ID: id, Chat: ann, Incoming: x.incoming, Phase: "ringing"}, &fakeLine{id: id}) {
			t.Fatal("busy")
		}
		if a.phone.begin(PhoneCall{ID: "second", Chat: bob}, &fakeLine{}) {
			t.Fatal("two calls at once")
		}
		if x.answer {
			a.phone.answered(id)
			if c := a.phone.Current(); c.Phase != "connecting" || c.Since == 0 {
				t.Fatalf("%+v", c)
			}
		}
		if got := callReason(a.phone.Current(), x.raw, x.answer); got != x.reason {
			t.Errorf("%s: %s, want %s", id, got, x.reason)
		}
		a.phone.end(id, x.raw)
		a.phone.end(id, "again")
		if got := callNote(a, ann, id); got != x.log {
			t.Errorf("%s: %q, want %q", id, got, x.log)
		}
		if a.phone.Current().ID != "" {
			t.Fatal("still on a call")
		}
	}
}

func TestCallActions(t *testing.T) {
	t.Parallel()
	a, _ := newTestApp(t)
	l := &fakeLine{id: "X"}
	l.on = func(s string) { // must not deadlock
		if s == "hangup" {
			a.phone.end("X", "hangup")
		}
	}
	a.phone.begin(PhoneCall{ID: "X", Chat: ann, Incoming: true, Phase: "ringing"}, l)
	l.fail = errors.New("no")
	if act(a, "answer", "X", false) == nil || a.phone.Current().Phase != "ringing" {
		t.Fatal("a failed answer counted")
	}
	l.fail = nil
	for _, s := range []string{"answer", "answer", "mute", "camera"} {
		if err := act(a, s, "X", true); err != nil {
			t.Fatal(s, err)
		}
	}
	if c := a.phone.Current(); !c.Muted || !c.Camera || c.Phase != "connecting" {
		t.Fatalf("%+v", c)
	}
	a.phone.hear("X")
	if a.phone.Current().Phase != "active" {
		t.Fatal("not active once heard")
	}
	if act(a, "mute", "other", true) == nil {
		t.Fatal("acted on a call that isn't there")
	}
	if err := act(a, "hangup", "X", false); err != nil || a.phone.Current().ID != "" {
		t.Fatal(err)
	}
	if err := act(a, "hangup", "X", false); err != nil {
		t.Fatal("hanging up twice is fine", err)
	}
	if l.log() != "answer answer mute camera hangup" {
		t.Fatal(l.log())
	}
}

// Whether the phone rings decides between ringing and an ordinary alert.
func TestWhoRings(t *testing.T) {
	t.Parallel()
	a, cli := newTestApp(t)
	offer := func(id string) {
		a.onCall(types.BasicCallMeta{CallCreator: jid(ann), From: jid(ann), CallID: id, Timestamp: time.Now()}, false)
	}
	waiting := func(id string) bool {
		a.phone.mu.Lock()
		defer a.phone.mu.Unlock()
		_, ok := a.phone.expected[id]
		return ok
	}
	a.phone.Listen(cli)
	offer("NOBODY")
	if waiting("NOBODY") || callNote(a, ann, "NOBODY") != "📞 Incoming voice call" {
		t.Fatal("rang with no phone around")
	}
	a.hub.add(&peer{out: make(chan []byte, 64), cancel: func() {}})
	offer("RING")
	if !waiting("RING") {
		t.Fatal("didn't ring")
	}
	a.phone.begin(PhoneCall{ID: "BUSY", Chat: bob}, &fakeLine{})
	offer("WAITS")
	if waiting("WAITS") {
		t.Fatal("rang during another call")
	}
}

func TestCallMedia(t *testing.T) {
	t.Parallel()
	a, _ := newTestApp(t)
	srv := httptest.NewServer(a.Routes())
	defer srv.Close()
	dial := func(id string) (*websocket.Conn, error) {
		c, _, err := websocket.Dial(t.Context(), "ws"+srv.URL[4:]+"/v1/call/media?id="+id, &websocket.DialOptions{HTTPHeader: http.Header{"Authorization": {"Bearer " + a.cfg.Token}}})
		return c, err
	}
	if _, err := dial("X"); err == nil {
		t.Fatal("connected to no call")
	}
	l := &fakeLine{id: "X"}
	a.phone.begin(PhoneCall{ID: "X", Chat: ann, Incoming: true, Video: true, Phase: "ringing"}, l)
	mic := a.phone.mic
	key, delta := []byte{0, 0, 0, 1, 0x65, 9}, []byte{0, 0, 0, 1, 0x41, 7}
	a.phone.show(0, delta, 0) // useless before the first full picture
	a.phone.show(0, key, 1)
	a.phone.show(0, delta, 1)
	c, err := dial("X")
	if err != nil {
		t.Fatal(err)
	}
	read := func(c *websocket.Conn) []byte {
		ctx, done := context.WithTimeout(t.Context(), 5*time.Second)
		defer done()
		_, b, err := c.Read(ctx)
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	if b := read(c); string(b) != string(append([]byte{1, 1}, key...)) {
		t.Fatal("video has to start with a full picture", b)
	}
	if b := read(c); b[6] != 0x41 {
		t.Fatal(b)
	}
	sound := make([]byte, 1+2*3*meowcaller.FrameSamples)
	for i := 1; i < len(sound); i += 2 {
		binary.LittleEndian.PutUint16(sound[i:], uint16(16384))
	}
	send := func(c *websocket.Conn, b []byte) {
		if err := c.Write(t.Context(), websocket.MessageBinary, b); err != nil {
			t.Fatal(err)
		}
	}
	send(c, sound)
	time.Sleep(80 * time.Millisecond)
	if f, _ := mic.ReadFrame(); f != nil {
		t.Fatal("the microphone was live before answering")
	}
	if err := act(a, "answer", "X", false); err != nil {
		t.Fatal(err)
	}
	send(c, sound)
	var f []float32
	eventually(t, "sound reaches the call", func() bool { f, _ = mic.ReadFrame(); return f != nil })
	if len(f) != meowcaller.FrameSamples || f[0] != 0.5 {
		t.Fatal(len(f), f[0])
	}
	send(c, append([]byte{1, 0}, key...))
	eventually(t, "video reaches the call", func() bool { l.mu.Lock(); defer l.mu.Unlock(); return len(l.pics) == 1 && l.pics[0][4] == 0x65 })
	a.phone.play([]float32{0.5, -2, 2})
	if b := read(c); b[0] != 0 || len(b) != 7 || int16(binary.LittleEndian.Uint16(b[3:])) != -32767 {
		t.Fatal(b)
	}
	// Back on a new connection: the old one goes, the call stays.
	c2, err := dial("X")
	if err != nil {
		t.Fatal(err)
	}
	read(c2)
	if _, _, err = c.Read(t.Context()); err == nil {
		t.Fatal("the old connection lived on")
	}
	a.phone.end("X", "hangup")
	ctx, done := context.WithTimeout(t.Context(), 5*time.Second)
	defer done()
	for err = nil; err == nil; {
		_, _, err = c2.Read(ctx)
	}
	if ctx.Err() != nil {
		t.Fatal("the connection outlived the call")
	}
}

func TestMicKeepsDelayShort(t *testing.T) {
	t.Parallel()
	m, n := &mic{}, meowcaller.FrameSamples
	m.push(make([]byte, 2*n))
	if f, _ := m.ReadFrame(); f != nil {
		t.Fatal("started without a reserve")
	}
	m.push(make([]byte, 2*n))
	for range 2 {
		if f, _ := m.ReadFrame(); len(f) != n {
			t.Fatal("no sound")
		}
	}
	if f, _ := m.ReadFrame(); f != nil {
		t.Fatal("made up sound")
	}
	m.push(make([]byte, 2*50*n))
	if len(m.buf) != micReserve {
		t.Fatal("kept a backlog of", len(m.buf))
	}
}

// What goes to Apple for a call differs from a message in every header.
func TestCallPush(t *testing.T) {
	t.Parallel()
	a, _ := newTestApp(t)
	writeTestKey(t, a)
	p, err := NewPusher(a)
	if err != nil {
		t.Fatal(err)
	}
	a.push = p
	var mu sync.Mutex
	got := map[string]*http.Request{}
	bodies := map[string]map[string]any{}
	p.http = &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
		mu.Lock()
		defer mu.Unlock()
		k := r.Header.Get("apns-push-type")
		got[k] = r
		var v map[string]any
		_ = json.NewDecoder(r.Body).Decode(&v)
		bodies[k] = v
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(""))}, nil
	})}
	_ = a.store.AddDevice(Device{Token: "alerts"})
	_ = a.store.AddDevice(Device{Token: "calls", Calls: true})
	a.phone.begin(PhoneCall{ID: "X", Chat: ann, Incoming: true, Phase: "ringing"}, &fakeLine{id: "X"})
	seen := func(k string) bool { mu.Lock(); defer mu.Unlock(); return got[k] != nil }
	eventually(t, "the phone is woken", func() bool { return seen("voip") })
	r := got["voip"]
	if !strings.HasSuffix(r.URL.Path, "/calls") || r.Header.Get("apns-topic") != "com.example.relay.voip" || r.Header.Get("apns-expiration") != "0" {
		t.Fatal(r.URL, r.Header)
	}
	if c := bodies["voip"]["call"].(map[string]any); c["id"] != "X" || c["chat"] != ann {
		t.Fatal(c)
	}
	if seen("alert") {
		t.Fatal("a ringing call also sent an alert")
	}
	a.phone.end("X", "timeout")
	eventually(t, "a missed call is announced", func() bool { return seen("alert") })
	if !strings.HasSuffix(got["alert"].URL.Path, "/alerts") || got["alert"].Header.Get("apns-topic") != "com.example.relay" {
		t.Fatal(got["alert"].URL, got["alert"].Header)
	}
}

type roundTrip func(*http.Request) (*http.Response, error)

func (f roundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestDemoCall(t *testing.T) {
	t.Parallel()
	a, _ := newTestApp(t)
	a.demo = true
	v, err := a.phone.Act(t.Context(), &target{Action: "start", Chat: ann})
	if err != nil || v.(PhoneCall).Phase != "calling" {
		t.Fatal(v, err)
	}
	again, err := a.phone.Act(t.Context(), &target{Action: "start", Chat: ann})
	if err != nil || again.(PhoneCall).ID != v.(PhoneCall).ID {
		t.Fatal("a repeated request started another call")
	}
	if _, err = a.phone.Act(t.Context(), &target{Action: "start", Chat: bob}); err == nil {
		t.Fatal("two calls at once")
	}
	eventually(t, "answered", func() bool { return a.phone.Current().Phase == "connecting" })
	if err := act(a, "hangup", v.(PhoneCall).ID, false); err != nil {
		t.Fatal(err)
	}
}
