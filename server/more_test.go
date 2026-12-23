package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"testing"
	"time"

	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/proto/waAICommonDeprecated"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

func TestGroupCall(t *testing.T) {
	a := demoApp(t)
	p := a.phone
	if _, err := p.Act(t.Context(), &target{Action: "start", Chat: yardJID, On: true}); err != nil {
		t.Fatal(err)
	}
	eventually(t, "everyone answers", func() bool {
		c := p.Current()
		return c.Since > 0 && len(c.People) == 3 && !slices.ContainsFunc(c.People, func(x Talker) bool { return !x.On })
	})
	c := p.Current()
	if !c.Group || !c.Video {
		t.Fatalf("not a group video call: %+v", c)
	}
	// Pictures say whose they are, and a late viewer gets each person's last full one.
	full := []byte{0, 0, 0, 1, 0x65, 1, 2, 3}
	_ = p.line.SendVideo(full)
	c = p.Current()
	if c.People[0].Stream == 0 || c.People[1].Stream == 0 || c.People[0].Stream == c.People[1].Stream || c.People[2].Stream != 0 {
		t.Fatalf("streams: %+v", c.People)
	}
	g := p.gop[c.People[1].Stream]
	if len(g) != 1 || g[0][0] != frameOne || int(g[0][1]) != c.People[1].Stream || string(g[0][3:]) != string(full) {
		t.Fatalf("frame: %v", g)
	}
	do := func(x target) {
		t.Helper()
		x.ID = c.ID
		if _, err := p.Act(t.Context(), &x); err != nil {
			t.Fatalf("%s: %v", x.Action, err)
		}
	}
	do(target{Action: "hand", On: true})
	do(target{Action: "react", Emoji: "🎉"})
	do(target{Action: "add", Text: "15550100005@s.whatsapp.net"})
	if c = p.Current(); !c.Hand || !c.People[1].Hand || len(c.People) != 4 {
		t.Fatalf("%+v", c)
	}
	if _, err := p.Act(t.Context(), &target{Action: "nonsense", ID: c.ID}); err == nil {
		t.Error("an unknown action worked")
	}
	do(target{Action: "hangup"})
	if l, _ := a.store.Calls(); len(l) == 0 || l[0].ID != "call-"+c.ID || !strings.Contains(l[0].Text, "Video call") {
		t.Errorf("the list of calls: %+v", l)
	}
}

func TestCallLink(t *testing.T) {
	a := demoApp(t)
	link, err := a.phone.CallLink(t.Context(), true)
	if err != nil || !strings.HasPrefix(link, "https://call.whatsapp.com/video/") {
		t.Fatal(link, err)
	}
	before, _ := a.store.Calls()
	if _, err = a.phone.Act(t.Context(), &target{Action: "start", Text: link, On: true}); err != nil {
		t.Fatal(err)
	}
	c := a.phone.Current()
	if !c.Group || c.Chat != "" || c.Link != link || c.Title == "" {
		t.Fatalf("%+v", c)
	}
	_ = act(a, "hangup", c.ID, false)
	if after, _ := a.store.Calls(); len(after) != len(before) {
		t.Error("a call without a chat was filed somewhere")
	}
	if _, err = a.phone.Act(t.Context(), &target{Action: "start", Options: make([]string, 40)}); err == nil {
		t.Error("called 40 people")
	}
}

func TestAnOrdinaryCallGrows(t *testing.T) {
	a := demoApp(t)
	_, _ = a.phone.Act(t.Context(), &target{Action: "start", Chat: priyaJID})
	eventually(t, "answer", func() bool { return a.phone.Current().Since > 0 })
	id := a.phone.Current().ID
	if _, err := a.phone.Act(t.Context(), &target{Action: "add", ID: id, Text: "15550100005@s.whatsapp.net"}); err != nil {
		t.Fatal(err)
	}
	if c := a.phone.Current(); !c.Group || len(c.People) != 2 || c.People[0].JID != priyaJID {
		t.Errorf("%+v", c)
	}
	_ = act(a, "hangup", id, false)
}

func TestUsernames(t *testing.T) {
	for s, ok := range map[string]bool{"@jane.doe": true, "ab": false, "123": false, ".jane": false, "ja..ne": false, "www.jane": false, "jane doe": false, "Jane_1": true} {
		if _, err := cleanUsername(s); (err == nil) != ok {
			t.Errorf("%q: %v", s, err)
		}
	}
	answer := func(user ...waBinary.Node) *waBinary.Node {
		return &waBinary.Node{Tag: "iq", Content: []waBinary.Node{{Tag: "usync", Content: []waBinary.Node{{Tag: "list", Content: user}}}}}
	}
	contact := func(at waBinary.Attrs, in ...waBinary.Node) []waBinary.Node {
		return []waBinary.Node{{Tag: "contact", Attrs: at, Content: in}}
	}
	lid := types.NewJID("123456", types.HiddenUserServer)
	if _, jid, err := readUsername(answer(waBinary.Node{Tag: "user", Attrs: waBinary.Attrs{"jid": lid}, Content: contact(waBinary.Attrs{"type": "in"})})); err != nil || jid != lid {
		t.Error(jid, err)
	}
	if f, _, err := readUsername(answer(waBinary.Node{Tag: "user", Content: contact(waBinary.Attrs{"type": "in"})})); err != nil || !f.Key {
		t.Error("a key should be asked for", err)
	}
	for _, n := range []*waBinary.Node{answer(), answer(waBinary.Node{Tag: "user", Content: contact(waBinary.Attrs{"type": "out"})}),
		answer(waBinary.Node{Tag: "user", Content: contact(nil, waBinary.Node{Tag: "error", Attrs: waBinary.Attrs{"code": "42901"}})})} {
		if _, _, err := readUsername(n); err == nil {
			t.Error("found someone in", n)
		}
	}
}

func TestGifs(t *testing.T) {
	a := demoApp(t)
	if r, _ := a.Gifs(t.Context(), "hi"); r["ready"] != false {
		t.Error("ready without a key")
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("api_key") != "good" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		_, _ = w.Write([]byte(`{"data":[{"id":"1","title":"Hi","images":{"fixed_width":{"url":"https://media1.giphy.com/a.gif","mp4":"https://media1.giphy.com/s.mp4","width":"200","height":"150"},"original":{"mp4":"https://media1.giphy.com/a.mp4"}}},{"id":"2","images":{"fixed_width":{"width":""}}}]}`))
	}))
	defer srv.Close()
	old := giphyAPI
	giphyAPI = srv.URL
	defer func() { giphyAPI = old }()
	l, err := findGifs(t.Context(), "good", "hi")
	if err != nil || len(l) != 1 || l[0].W != 200 || !strings.HasSuffix(l[0].Video, "a.mp4") {
		t.Errorf("%+v %v", l, err)
	}
	if _, err = findGifs(t.Context(), "bad", ""); err == nil || strings.Contains(err.Error(), "bad") {
		t.Error(err)
	}
	// Only GIPHY's own files are passed on.
	for _, u := range []string{"http://media1.giphy.com/a.gif", "https://127.0.0.1/", "https://media1.giphy.com.evil.example/a", "https://evil.example/media1.giphy.com", "https://media1.giphy.com:8443/a", "https://x@media1.giphy.com/a", ""} {
		w := httptest.NewRecorder()
		a.GifFile(w, httptest.NewRequest(http.MethodGet, "/v1/gifs/file?u="+url.QueryEscape(u), nil))
		if w.Code != http.StatusBadRequest {
			t.Errorf("%q got %d", u, w.Code)
		}
	}
}

// Meta AI sends the start of an answer, then longer and longer versions of it.
func TestMetaAIAnswers(t *testing.T) {
	a := demoApp(t)
	bot := types.NewMetaAIJID
	chat := a.canonJID(bot)
	if chat != types.MetaAIJID.String() || !isBot(chat) || isBot(priyaJID) {
		t.Fatal(chat)
	}
	say := func(id, target, text string) {
		e := &events.Message{Info: types.MessageInfo{ID: id, Timestamp: time.Now(), MessageSource: types.MessageSource{Chat: bot, Sender: bot}},
			Message: &waE2E.Message{RichResponseMessage: &waE2E.AIRichResponseMessage{Submessages: []*waAICommonDeprecated.AIRichResponseSubMessage{{MessageText: proto.String(text)}}}}}
		e.Info.MsgBotInfo.EditTargetID = target
		a.update(false, func(x *Tx) { a.apply(x, nil, e, nil) })
	}
	say("A1", "", "The tide")
	say("A2", "A1", "The tide turns at")
	say("A3", "A1", "The tide turns at noon.")
	l, _ := a.store.Page(chat, nowMS()+1000, 10)
	if len(l) != 1 || l[0].Text != "The tide turns at noon." || l[0].Edited {
		t.Errorf("%d messages, %+v", len(l), l)
	}
}

func TestFindChannels(t *testing.T) {
	a := demoApp(t)
	if l, err := a.FindChannels(context.Background(), "night"); err != nil || len(l) != 1 {
		t.Error(l, err)
	}
}
