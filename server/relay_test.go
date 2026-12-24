package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"image/jpeg"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waAdv"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

const ann, bob = "15551110001@s.whatsapp.net", "15551110002@s.whatsapp.net"

// newTestApp has a real, never-connected client, so the genuine event
// handling runs without any network.
func newTestApp(t *testing.T) (*App, *whatsmeow.Client) {
	t.Helper()
	a, err := NewApp(t.Context(), t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	c, err := sqlstore.New(t.Context(), "sqlite3", "file:"+a.path("wa.db")+"?_foreign_keys=on&_busy_timeout=10000", nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { a.store.Close(); c.Close() })
	dev := c.NewDevice()
	me := types.NewJID("15550000001", types.DefaultUserServer)
	dev.ID, dev.LID = &me, types.NewJID("900", types.HiddenUserServer)
	sig := make([]byte, 64)
	dev.Account = &waAdv.ADVSignedDeviceIdentity{Details: sig, AccountSignature: sig, AccountSignatureKey: sig[:32], DeviceSignature: sig}
	if err = dev.Save(t.Context()); err != nil {
		t.Fatal(err)
	}
	cli := whatsmeow.NewClient(dev, nil)
	a.setClient(cli)
	return a, cli
}

func jid(s string) types.JID { j, _ := types.ParseJID(s); return j }

func incoming(chat, from, id string, at time.Time, m *waE2E.Message) *events.Message {
	return &events.Message{Message: m, RawMessage: m, Info: types.MessageInfo{ID: id, Timestamp: at,
		MessageSource: types.MessageSource{Chat: jid(chat), Sender: jid(from), IsFromMe: strings.HasPrefix(from, "15550000001"), IsGroup: strings.HasSuffix(chat, "g.us")}}}
}

func text(s string) *waE2E.Message { return &waE2E.Message{Conversation: &s} }

func must[T any](v T, err error) func(*testing.T) T {
	return func(t *testing.T) T {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
		return v
	}
}

func TestMessagesUnreadAndOrder(t *testing.T) {
	t.Parallel()
	a, cli := newTestApp(t)
	at := time.Now().Truncate(time.Second)
	for i := range 5 { // all within one second
		a.onEvent(cli, incoming(ann, ann, fmt.Sprintf("MSG%05d", i), at, text(fmt.Sprint("hi ", i))))
	}
	a.onEvent(cli, incoming(ann, ann, "MSG00002", at, text("hi 2"))) // redelivery
	c := a.store.Chat(ann)
	if c.Unread != 5 || c.Last.Text != "hi 4" {
		t.Fatalf("unread %d last %+v", c.Unread, c.Last)
	}
	var got []string
	before := int64(0)
	for { // paging two at a time must neither skip nor repeat
		p := must(a.store.Page(ann, before, 2))(t)
		if len(p) == 0 {
			break
		}
		for _, m := range p {
			got = append(got, m.Text)
		}
		before = p[len(p)-1].TS
	}
	if s := strings.Join(got, ","); s != "hi 4,hi 3,hi 2,hi 1,hi 0" {
		t.Fatal(s)
	}
	// Reading on another device up to message 2 leaves two unread.
	a.onEvent(cli, &events.Receipt{MessageSource: types.MessageSource{Chat: jid(ann), Sender: jid("15550000001@s.whatsapp.net"), IsFromMe: true}, MessageIDs: []string{"MSG00002"}, Type: types.ReceiptTypeRead, Timestamp: at})
	if c = a.store.Chat(ann); c.Unread != 2 {
		t.Fatalf("after partial read: %d", c.Unread)
	}
	a.onEvent(cli, incoming(ann, "15550000001@s.whatsapp.net", "MINE0001", at.Add(time.Second), text("yo")))
	if c = a.store.Chat(ann); c.Unread != 0 {
		t.Fatalf("after replying: %d", c.Unread)
	}
}

func TestEditRevokeReact(t *testing.T) {
	t.Parallel()
	a, cli := newTestApp(t)
	at := time.Now().Truncate(time.Second)
	key := func(id string) *waCommon.MessageKey { return &waCommon.MessageKey{ID: &id} }
	edit := func(id, s string) *waE2E.Message {
		return &waE2E.Message{ProtocolMessage: &waE2E.ProtocolMessage{Type: waE2E.ProtocolMessage_MESSAGE_EDIT.Enum(), Key: key(id), EditedMessage: text(s)}}
	}
	get := func(id string) *Message { return must(a.store.Get(ann, id))(t).Msg }
	a.onEvent(cli, incoming(ann, ann, "MSG00001", at, text("secret plan")))
	a.onEvent(cli, incoming(ann, ann, "EDIT0001", at, edit("MSG00001", "public plan")))
	if m := get("MSG00001"); m.Text != "public plan" || !m.Edited {
		t.Fatalf("%+v", m)
	}
	a.onEvent(cli, incoming(ann, "15550000001@s.whatsapp.net", "EDIT0002", at, edit("MSG00001", "forged"))) // not the author
	if m := get("MSG00001"); m.Text != "public plan" {
		t.Fatalf("someone else edited it: %+v", m)
	}
	react := func(id, e string) {
		a.onEvent(cli, incoming(ann, ann, id, at, &waE2E.Message{ReactionMessage: &waE2E.ReactionMessage{Key: key("MSG00001"), Text: &e}}))
	}
	react("R1", "👍")
	react("R2", "❤️")
	if m := get("MSG00001"); len(m.Reactions) != 1 || m.Reactions[0].Emoji != "❤️" {
		t.Fatalf("%+v", m.Reactions)
	}
	react("R3", "")
	if m := get("MSG00001"); len(m.Reactions) != 0 {
		t.Fatalf("%+v", m.Reactions)
	}
	search := func(q string) int { return len(must(a.store.Search(q, "", ""))(t)) }
	if search("secret") != 0 || search("publ") != 1 {
		t.Fatal("search doesn't follow edits")
	}
	a.onEvent(cli, incoming(ann, ann, "DEL00001", at, &waE2E.Message{ProtocolMessage: &waE2E.ProtocolMessage{Type: waE2E.ProtocolMessage_REVOKE.Enum(), Key: key("MSG00001")}}))
	if m := get("MSG00001"); !m.Revoked || m.Text != "" || search("publ") != 0 {
		t.Fatalf("%+v", m)
	}
	if c := a.store.Chat(ann); c.Unread != 1 || !c.Last.Revoked {
		t.Fatalf("%+v", c)
	}
}

func TestGroupTicksNeedEveryone(t *testing.T) {
	t.Parallel()
	a, cli := newTestApp(t)
	const g, me = "120363000000000009@g.us", "15550000001@s.whatsapp.net"
	a.update(false, func(tx *Tx) { tx.SetGroup(&Group{JID: g, Members: []Member{{JID: me}, {JID: ann}, {JID: bob}}}) })
	a.onEvent(cli, incoming(g, me, "MINE0001", time.Now(), text("hello all")))
	got := func(who string, k types.ReceiptType) int {
		a.onEvent(cli, &events.Receipt{MessageSource: types.MessageSource{Chat: jid(g), Sender: jid(who), IsGroup: true}, MessageIDs: []string{"MINE0001"}, Type: k, Timestamp: time.Now()})
		return must(a.store.Get(g, "MINE0001"))(t).Msg.Status
	}
	if s := got(ann, types.ReceiptTypeRead); s != StatusSent {
		t.Fatal("one reader:", s)
	}
	if s := got(bob, types.ReceiptTypeDelivered); s != StatusDelivered {
		t.Fatal("delivered to all:", s)
	}
	if s := got(bob, types.ReceiptTypeRead); s != StatusRead {
		t.Fatal("read by all:", s)
	}
}

func TestSyncDeltaAndReset(t *testing.T) {
	t.Parallel()
	a, cli := newTestApp(t)
	at := time.Now()
	a.onEvent(cli, incoming(ann, ann, "MSG00001", at, text("one")))
	seq, ep := a.store.Seq()
	a.onEvent(cli, incoming(ann, ann, "MSG00002", at, text("two")))
	a.update(false, func(tx *Tx) { tx.Remove(ann, "MSG00001") })
	d := must(a.store.Since(seq, ep))(t)
	if d.Reset || len(d.Messages) != 1 || d.Messages[0].Text != "two" || len(d.Removed) != 1 || len(d.Chats) != 1 {
		t.Fatalf("%+v", d)
	}
	if d = must(a.store.Since(d.Seq, ep))(t); len(d.Messages)+len(d.Chats)+len(d.Removed) != 0 {
		t.Fatalf("not empty: %+v", d)
	}
	if d = must(a.store.Since(seq, ep-1))(t); !d.Reset || len(d.Chats) != 1 || len(d.Messages) != 0 {
		t.Fatalf("other epoch: %+v", d)
	}
	a.update(false, func(tx *Tx) {
		for i := range syncLimit + 5 {
			tx.Insert(&Row{Msg: &Message{ID: fmt.Sprintf("BULK%06d", i), Chat: ann, Sender: ann, Kind: "text", Text: "x", TS: at.UnixMilli() + int64(i)*1000}})
		}
	})
	if d = must(a.store.Since(seq, ep))(t); !d.Reset {
		t.Fatal("a huge gap should reset")
	}
}

func TestHiddenIDsMerge(t *testing.T) {
	t.Parallel()
	a, cli := newTestApp(t)
	const hidden = "777000111@lid"
	now := time.Now().Truncate(time.Second) // WhatsApp's resolution, so all three collide
	a.onEvent(cli, incoming(hidden, hidden, "MSG00001", now, text("who am I")))
	a.onEvent(cli, incoming(hidden, hidden, "MSG00003", now, text("guess")))
	if a.store.Chat(hidden) == nil {
		t.Fatal("stored under the hidden id until the number is known")
	}
	e := incoming(hidden, hidden, "MSG00002", now, text("now you know"))
	e.Info.SenderAlt = jid(ann)
	a.onEvent(cli, e)
	a.mergeHidden()
	if a.store.Chat(hidden) != nil {
		t.Fatal("hidden chat still there")
	}
	p := must(a.store.Page(ann, 0, 10))(t)
	if len(p) != 3 || p[2].Sender != ann || p[2].ID != "MSG00001" || p[1].ID != "MSG00003" || a.store.Chat(ann).Last.Text != "now you know" {
		t.Fatalf("%+v", p)
	}
	if r := must(a.store.Get(ann, "MSG00001"))(t); r.SenderRaw != hidden || r.ChatRaw != hidden {
		t.Fatal("the original address must survive for receipts")
	}
}

func TestHistoryImport(t *testing.T) {
	t.Parallel()
	a, cli := newTestApp(t)
	base := time.Now().Add(-time.Hour).Unix()
	var msgs []*waHistorySync.HistorySyncMsg
	for i := 9; i >= 0; i-- { // newest first, as WhatsApp sends them
		msgs = append(msgs, &waHistorySync.HistorySyncMsg{Message: &waWeb.WebMessageInfo{Key: &waCommon.MessageKey{RemoteJID: proto.String(ann), FromMe: proto.Bool(i%5 == 0), ID: proto.String(fmt.Sprintf("OLD%05d", i))},
			Message: text(fmt.Sprint("old ", i)), MessageTimestamp: proto.Uint64(uint64(base + int64(i/3))), Status: waWeb.WebMessageInfo_READ.Enum(),
			Reactions: []*waWeb.Reaction{{Key: &waCommon.MessageKey{FromMe: proto.Bool(true)}, Text: proto.String("🔥")}}}})
	}
	_, ep := a.store.Seq()
	kind := waHistorySync.HistorySync_INITIAL_BOOTSTRAP
	a.onEvent(cli, &events.HistorySync{Data: &waHistorySync.HistorySync{SyncType: &kind, Conversations: []*waHistorySync.Conversation{{ID: proto.String(ann), Messages: msgs, UnreadCount: proto.Uint32(2), Pinned: proto.Uint32(5), MuteEndTime: proto.Uint64(1 << 63)}}}})
	c := a.store.Chat(ann)
	if c.Unread != 2 || c.Pinned == 0 || c.MutedUntil != -1 || c.Last.Text != "old 9" {
		t.Fatalf("%+v %+v", c, c.Last)
	}
	if rows := must(a.store.UnreadRows(ann, c.ReadTS))(t); len(rows) != 2 {
		t.Fatalf("the read marker is off: %d", len(rows))
	}
	p := must(a.store.Page(ann, 0, 50))(t)
	if len(p) != 10 || p[9].Text != "old 0" || p[4].Status != StatusRead || p[0].Reactions[0].Sender != a.me() {
		t.Fatalf("%d %+v", len(p), p[0])
	}
	if _, now := a.store.Seq(); now == ep {
		t.Fatal("phones must be told to refetch")
	}
}

func TestPollVotes(t *testing.T) {
	t.Parallel()
	p := &Poll{Options: []PollOption{{Name: "tea"}, {Name: "coffee"}}}
	setVote(p, ann, whatsmeow.HashPollOptions([]string{"tea"}))
	setVote(p, bob, whatsmeow.HashPollOptions([]string{"tea"}))
	setVote(p, ann, whatsmeow.HashPollOptions([]string{"coffee"}))
	if fmt.Sprint(p.Options[0].Voters, p.Options[1].Voters) != fmt.Sprintf("[%s] [%s]", bob, ann) {
		t.Fatalf("%+v", p)
	}
}

func TestMentionsAndQuotes(t *testing.T) {
	t.Parallel()
	a, cli := newTestApp(t)
	a.learn(jid("777@lid"), jid(bob))
	e := incoming(ann, ann, "MSG00001", time.Now(), &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: proto.String("ask @777"), ContextInfo: &waE2E.ContextInfo{
		MentionedJID: []string{"777@lid"}, StanzaID: proto.String("Q1"), Participant: proto.String("777@lid"), QuotedMessage: &waE2E.Message{ImageMessage: &waE2E.ImageMessage{Caption: proto.String("a view")}}}}})
	a.onEvent(cli, e)
	m := must(a.store.Get(ann, "MSG00001"))(t).Msg
	if m.Text != "ask @15551110002" || m.Mentions[0] != bob || m.Quote.Sender != bob || m.Quote.Text != "📷 a view" {
		t.Fatalf("%+v %+v", m, m.Quote)
	}
}

// ---- the whole API, over TLS, against the demo chats ----

type phone struct {
	t    *testing.T
	base string
	http *http.Client
	auth string
}

func startAPI(t *testing.T) (*App, *phone) {
	t.Helper()
	a, err := NewApp(t.Context(), t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	a.startDemo()
	s := httptest.NewTLSServer(a.Routes())
	t.Cleanup(func() { s.CloseClientConnections(); s.Close(); time.Sleep(50 * time.Millisecond); a.store.Close() })
	return a, &phone{t, s.URL, s.Client(), "Bearer " + a.cfg.Token}
}

func (p *phone) do(method, path string, body io.Reader) (int, []byte) {
	p.t.Helper()
	r, _ := http.NewRequest(method, p.base+path, body)
	r.Header.Set("Authorization", p.auth)
	res, err := p.http.Do(r)
	if err != nil {
		p.t.Fatal(err)
	}
	defer res.Body.Close()
	b, _ := io.ReadAll(res.Body)
	return res.StatusCode, b
}

func call[T any](p *phone, method, path string, in any) T {
	p.t.Helper()
	b, _ := json.Marshal(in)
	code, out := p.do(method, path, bytes.NewReader(b))
	var v T
	if code != 200 {
		p.t.Fatalf("%s %s: %d %s", method, path, code, out)
	}
	if err := json.Unmarshal(out, &v); err != nil {
		p.t.Fatal(err)
	}
	return v
}

func TestAPINeedsToken(t *testing.T) {
	t.Parallel()
	_, p := startAPI(t)
	for _, auth := range []string{"", "Bearer ", "Bearer wrong"} {
		p.auth = auth
		for _, path := range []string{"/v1/sync", "/v1/socket", "/v1/media?chat=x&id=y", "/nope"} {
			if code, _ := p.do("GET", path, nil); code != 401 {
				t.Fatalf("%q %s: %d", auth, path, code)
			}
		}
	}
}

func TestAPISendIsLiveAndIdempotent(t *testing.T) {
	t.Parallel()
	a, p := startAPI(t)
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(ctx, p.base+"/v1/socket", &websocket.DialOptions{HTTPClient: p.http, HTTPHeader: http.Header{"Authorization": {p.auth}}})
	if err != nil {
		t.Fatal(err)
	}
	defer ws.CloseNow()
	ws.SetReadLimit(1 << 20)
	chat := "15550100000@s.whatsapp.net"
	req := SendReq{Chat: chat, ID: "3EB0TESTTESTTEST01", Text: "hello from the test"}
	m := call[Message](p, "POST", "/v1/send", req)
	if m.Status != StatusSent || !m.FromMe {
		t.Fatalf("%+v", m)
	}
	call[Message](p, "POST", "/v1/send", req) // the reply got lost, so the phone tries again
	if got := must(a.store.Search("hello from the test", chat, ""))(t); len(got) != 1 {
		t.Fatalf("sent %d times", len(got))
	}
	seen, typing, echo := 0, false, false
	for !echo {
		_, b, err := ws.Read(ctx)
		if err != nil {
			t.Fatalf("socket: %v (status %d typing %v)", err, seen, typing)
		}
		var d struct {
			Delta
			On bool `json:"on"`
		}
		_ = json.Unmarshal(b, &d)
		typing = typing || d.T == "typing" && d.On
		for _, x := range d.Messages {
			if x.ID == req.ID {
				seen = max(seen, x.Status)
			}
			echo = echo || x.ID == "ECHO"+req.ID
		}
	}
	if seen != StatusRead || !typing {
		t.Fatalf("status %d typing %v", seen, typing)
	}
}

func TestAPIActions(t *testing.T) {
	t.Parallel()
	a, p := startAPI(t)
	d := call[Delta](p, "GET", "/v1/sync?since=0&epoch=0", nil)
	if !d.Reset || len(d.Chats) < 12 || len(d.Contacts) < 12 {
		t.Fatalf("%d chats %d contacts", len(d.Chats), len(d.Contacts))
	}
	chat := "15550100000@s.whatsapp.net"
	page := call[[]*Message](p, "GET", "/v1/messages?n=60&chat="+chat, nil)
	next := call[[]*Message](p, "GET", fmt.Sprintf("/v1/messages?n=60&chat=%s&before=%d", chat, page[59].TS), nil)
	if len(page) != 60 || len(next) != 60 || next[0].TS >= page[59].TS {
		t.Fatal("paging")
	}
	if old := call[[]*Message](p, "GET", "/v1/messages?chat="+chat+"&from="+next[30].ID, nil); len(old) < 91+20 {
		t.Fatalf("jump returned %d", len(old))
	}
	id := page[0].ID
	ok := func(path string, body target) {
		t.Helper()
		call[map[string]any](p, "POST", path, body)
	}
	ok("/v1/react", target{Chat: chat, ID: id, Emoji: "🎯"})
	ok("/v1/star", target{Chat: chat, ID: id, On: true})
	if s := call[[]*Message](p, "GET", "/v1/starred", nil); len(s) != 1 || s[0].Reactions[len(s[0].Reactions)-1].Emoji != "🎯" {
		t.Fatalf("%+v", s)
	}
	ok("/v1/read", target{Chat: chat})
	ok("/v1/chat", target{Chat: chat, Action: "mute", Value: -1})
	ok("/v1/chat", target{Chat: chat, Action: "archive", Value: 1})
	if c := a.store.Chat(chat); c.Unread != 0 || !c.Archived || c.MutedUntil != -1 {
		t.Fatalf("%+v", c)
	}
	call[Message](p, "POST", "/v1/send", SendReq{Chat: chat, ID: "3EB0EDITEDITEDIT", Text: "typo"})
	ok("/v1/edit", target{Chat: chat, ID: "3EB0EDITEDITEDIT", Text: "fixed"})
	if m := must(a.store.Get(chat, "3EB0EDITEDITEDIT"))(t).Msg; m.Text != "fixed" || !m.Edited {
		t.Fatalf("%+v", m)
	}
	ok("/v1/delete", target{Chat: chat, ID: id})
	if _, err := a.store.Get(chat, id); err == nil {
		t.Fatal("still there")
	}
	ok("/v1/chat", target{Chat: chat, Action: "delete", Value: 1})
	if d = call[Delta](p, "GET", fmt.Sprintf("/v1/sync?since=%d&epoch=%d", d.Seq, d.Epoch), nil); len(d.Removed) == 0 || a.store.Chat(chat) != nil {
		t.Fatalf("%+v", d.Removed)
	}
	if code, b := p.do("POST", "/v1/react", strings.NewReader(`{"chat":"`+chat+`","id":"gone"}`)); code != 422 || !strings.Contains(string(b), "no longer") {
		t.Fatal(code, string(b))
	}
}

func upload(t *testing.T, p *phone, q SendReq, file []byte) Message {
	t.Helper()
	b, _ := json.Marshal(q)
	code, out := p.do("POST", "/v1/upload?m="+url.QueryEscape(base64.RawURLEncoding.EncodeToString(b)), bytes.NewReader(file))
	if code != 200 {
		t.Fatalf("%d %s", code, out)
	}
	var m Message
	_ = json.Unmarshal(out, &m)
	return m
}

func TestAPIMedia(t *testing.T) {
	t.Parallel()
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("ffmpeg not installed")
	}
	_, p := startAPI(t)
	chat := "15550100000@s.whatsapp.net"
	gen := func(ext string, args ...string) []byte {
		out := t.TempDir() + "/x." + ext
		if _, err := ffmpeg(t.Context(), append(args, out)...); err != nil {
			t.Fatal(err)
		}
		b, _ := os.ReadFile(out)
		return b
	}
	m := upload(t, p, SendReq{Chat: chat, ID: "3EB0PHOTOPHOTO01", Kind: "image", Text: "look"}, demoPhoto(2, 800, 600))
	if m.Media.W != 800 || len(m.Media.Thumb) == 0 || len(m.Media.Thumb) > 6000 || m.Text != "look" {
		t.Fatalf("%+v", m.Media)
	}
	if _, b := p.do("GET", "/v1/media?id=3EB0PHOTOPHOTO01&chat="+chat, nil); len(b) < 1000 {
		t.Fatal("photo didn't come back")
	} else if _, err := jpeg.Decode(bytes.NewReader(b)); err != nil {
		t.Fatal(err)
	}
	m = upload(t, p, SendReq{Chat: chat, ID: "3EB0VOICEVOICE01", Kind: "voice"}, gen("m4a", "-f", "lavfi", "-i", "sine=440:duration=3"))
	if m.Media.Duration != 3 || len(m.Media.Wave) != 64 || !strings.HasPrefix(m.Media.Mime, "audio/ogg") {
		t.Fatalf("%+v", m.Media)
	}
	if _, b := p.do("GET", "/v1/media?m4a=1&id=3EB0VOICEVOICE01&chat="+chat, nil); len(b) < 1000 || string(b[4:8]) != "ftyp" {
		t.Fatal("voice wasn't converted for iOS")
	}
	// An iPhone .mov in HEVC has to become H.264.
	m = upload(t, p, SendReq{Chat: chat, ID: "3EB0VIDEOVIDEO01", Kind: "video"}, gen("mov", "-f", "lavfi", "-i", "testsrc=size=640x360:duration=2:rate=30", "-c:v", "hevc_videotoolbox", "-tag:v", "hvc1", "-b:v", "1M"))
	if m.Media.W != 640 || m.Media.H != 360 || m.Media.Duration != 2 || m.Media.Mime != "video/mp4" || len(m.Media.Thumb) == 0 {
		t.Fatalf("%+v", m.Media)
	}
	m = upload(t, p, SendReq{Chat: chat, ID: "3EB0DOCDOCDOC001", Kind: "document", Name: "notes.pdf"}, []byte("%PDF-1.4"))
	if m.Media.Mime != "application/pdf" || m.Media.File != "notes.pdf" {
		t.Fatalf("%+v", m.Media)
	}
	if code, _ := p.do("POST", "/v1/upload?m=%21%21", strings.NewReader("x")); code != 422 {
		t.Fatal("a broken upload was accepted")
	}
}

func TestSetupPageIsLocalOnly(t *testing.T) {
	t.Parallel()
	a, err := NewApp(t.Context(), t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer a.store.Close()
	h := a.adminRoutes()
	try := func(host, path string) int {
		r := httptest.NewRequest("GET", path, nil)
		r.Host = host
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w.Code
	}
	good := fmt.Sprintf("127.0.0.1:%d", a.cfg.AdminPort)
	s := a.openSetup()
	if try(good, "/pair.png?k="+s) != 200 || try(good, "/pair.png") != 403 || try("evil.example", "/pair.png?k="+s) != 403 || try(good, "/pair.png?k="+a.cfg.AdminKey) != 403 {
		t.Fatal("setup page checks")
	}
	k := a.setupKey(time.Now())
	if try(good, "/pair.png?k="+k) != 403 || try(good, "/?k="+k+"x") != 403 || try(good, "/?k="+k) != 200 || try(good, "/?k="+k) != 403 || try(good, "/?k="+a.setupKey(time.Now().Add(-time.Hour))) != 403 {
		t.Fatal("setup links work more than once, or too long")
	}
	st, _ := os.Stat(a.path("config.json"))
	if st.Mode().Perm() != 0o600 {
		t.Fatal(st.Mode())
	}
}

func TestPrivacyChoices(t *testing.T) {
	t.Parallel()
	a, p := startAPI(t)
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(ctx, p.base+"/v1/socket?hidden=1", &websocket.DialOptions{HTTPClient: p.http, HTTPHeader: http.Header{"Authorization": {p.auth}}})
	if err != nil {
		t.Fatal(err)
	}
	defer ws.CloseNow()
	if _, _, err = ws.Read(ctx); err != nil || !a.hidden.Load() {
		t.Fatal("must be hidden from the first moment", err)
	}
	if err = ws.Write(ctx, websocket.MessageText, []byte(`{"t":"online","on":true}`)); err != nil {
		t.Fatal(err)
	}
	for a.hidden.Load() {
		if ctx.Err() != nil {
			t.Fatal("still hidden")
		}
		time.Sleep(5 * time.Millisecond)
	}
	chat := "15550100000@s.whatsapp.net"
	a.update(false, func(tx *Tx) {
		tx.Insert(&Row{Msg: &Message{ID: "NEW1", Chat: chat, Sender: chat, TS: nowMS() + 1000, Kind: "text", Text: "psst"}})
		tx.CountUnread(tx.Chat(chat))
	})
	if a.store.Chat(chat).Unread == 0 {
		t.Fatal("should be unread first")
	}
	call[any](p, "POST", "/v1/read", map[string]any{"chat": chat, "quiet": true})
	if c := a.store.Chat(chat); c.Unread != 0 {
		t.Fatalf("still %d unread", c.Unread)
	}
}
