package main

import (
	"slices"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/types"
)

func TestPrivacy(t *testing.T) {
	a := demoApp(t)
	p, err := a.Privacy(t.Context())
	if err != nil || len(p.Settings) != len(privacyChoices) || p.Settings["last"] != "all" {
		t.Fatal(p, err)
	}
	if err = a.SetPrivacy(t.Context(), "last", "contacts", 0); err != nil {
		t.Fatal(err)
	}
	if p, _ = a.Privacy(t.Context()); p.Settings["last"] != "contacts" {
		t.Error("not kept")
	}
	for _, x := range [][2]string{{"last", "known"}, {"online", "none"}, {"nonsense", "all"}} {
		if a.SetPrivacy(t.Context(), x[0], x[1], 0) == nil {
			t.Errorf("%v was accepted", x)
		}
	}
	if a.SetPrivacy(t.Context(), "timer", "", 60) == nil || a.SetPrivacy(t.Context(), "timer", "", 86400) != nil {
		t.Error("timers")
	}
}

func TestStrangersDontRing(t *testing.T) {
	a := demoApp(t)
	ring := func(id, who string) bool {
		j, _ := types.ParseJID(who)
		a.onCall(types.BasicCallMeta{CallID: id, CallCreator: j, Timestamp: time.Now()}, false)
		_, err := a.store.Get(who, "call-"+id)
		if err != nil {
			t.Error("the call isn't in the chat")
		}
		return !a.hushed(who)
	}
	odd := "15550177777@s.whatsapp.net"
	if !ring("c1", odd) {
		t.Error("silenced without being asked")
	}
	_ = a.SetPrivacy(t.Context(), "calladd", "known", 0)
	if ring("c2", odd) || !ring("c3", priyaJID) {
		t.Error("only strangers should be silenced")
	}
	if _, err := a.Send(t.Context(), &SendReq{ID: "HELLOSTRANGER", Chat: odd, Text: "who is this?"}); err != nil {
		t.Fatal(err)
	}
	if !ring("c4", odd) {
		t.Error("someone you wrote to is no stranger")
	}
}

func TestHighlights(t *testing.T) {
	a := demoApp(t)
	if err := a.ChatAction(t.Context(), yardJID, "highlights", 1); err != nil || !a.store.Chat(yardJID).Highlights {
		t.Fatal(err)
	}
	kit := "15550199999@s.whatsapp.net" // not saved
	for want, m := range map[bool][]*Message{
		true:  {{Sender: kit, Mentions: []string{a.me()}}, {Sender: kit, Everyone: true}, {Sender: kit, Quote: &Quote{Sender: a.me()}}, {Sender: priyaJID}},
		false: {{Sender: kit, Text: "hi"}, {Sender: kit, Mentions: []string{priyaJID}}},
	} {
		for _, x := range m {
			if a.highlight(x) != want {
				t.Errorf("%+v should be %v", x, want)
			}
		}
	}
}

func TestGuests(t *testing.T) {
	a := demoApp(t)
	for i, open := range []bool{true, false} {
		id := []string{"PARTYOPEN001", "PARTYSHUT001"}[i]
		if _, err := a.Send(t.Context(), &SendReq{ID: id, Chat: yardJID, Event: &Event{Name: "Party", Start: nowMS() + 86400000, Guests: open}}); err != nil {
			t.Fatal(err)
		}
		if err := a.RSVP(t.Context(), yardJID, id, "going", 2); err != nil {
			t.Fatal(err)
		}
		r, _ := a.store.Get(yardJID, id)
		if got := r.Msg.Event.Extra[a.me()]; got != pick(open, 2, 0) {
			t.Errorf("guests allowed %v: %d", open, got)
		}
		_ = a.RSVP(t.Context(), yardJID, id, "no", 2)
		if r, _ = a.store.Get(yardJID, id); len(r.Msg.Event.Extra) != 0 {
			t.Error("guests of someone who isn't coming")
		}
	}
}

func TestSearchKinds(t *testing.T) {
	a := demoApp(t)
	for kind, ok := range map[string]func(*Message) bool{
		"photos": func(m *Message) bool { return m.Kind == "image" }, "docs": func(m *Message) bool { return m.Kind == "document" },
		"links": func(m *Message) bool { return strings.Contains(m.Text, "://") }, "polls": func(m *Message) bool { return m.Poll != nil || m.Event != nil },
	} {
		l, err := a.store.Search("", "", kind)
		if err != nil || len(l) == 0 || slices.ContainsFunc(l, func(m *Message) bool { return !ok(m) || m.Chat == statusChat }) {
			t.Errorf("%s: %d %v", kind, len(l), err)
		}
	}
	if l, _ := a.store.Search("ridge", "", "photos"); len(l) != 0 {
		t.Error("words and kind should both count")
	}
	if l, _ := a.store.Search("view", "", "photos"); len(l) != 1 {
		t.Errorf("captions: %d", len(l))
	}
	if l, _ := a.store.Search("", "", "'; DROP TABLE messages"); len(l) != 0 {
		t.Error("unknown kind")
	}
}

func TestPollOptions(t *testing.T) {
	a := demoApp(t)
	for _, open := range []bool{true, false} {
		id := pick(open, "POLLOPEN0001", "POLLSHUT0001")
		if _, err := a.Send(t.Context(), &SendReq{ID: id, Chat: yardJID, Poll: &Poll{Name: "Cake?", Open: open, Options: []PollOption{{Name: "Lemon"}, {Name: "Plum"}}}}); err != nil {
			t.Fatal(err)
		}
		if err := a.AddPollOption(t.Context(), yardJID, id, " Fig "); (err == nil) != open {
			t.Errorf("open %v: %v", open, err)
		}
		if a.AddPollOption(t.Context(), yardJID, id, "Lemon") == nil {
			t.Error("added twice")
		}
		r, _ := a.store.Get(yardJID, id)
		if n := len(r.Msg.Poll.Options); n != pick(open, 3, 2) {
			t.Errorf("open %v: %d options", open, n)
		}
	}
	if err := a.Vote(t.Context(), yardJID, "POLLOPEN0001", []string{"Fig"}); err != nil {
		t.Fatal(err)
	}
	if r, _ := a.store.Get(yardJID, "POLLOPEN0001"); len(r.Msg.Poll.Options[2].Voters) != 1 {
		t.Error("no vote for the new option")
	}
}

func TestRecentForNewMembers(t *testing.T) {
	a := demoApp(t)
	kit := "15550199999@s.whatsapp.net"
	for id, q := range map[string]*SendReq{"RECENT000001": {Text: "see you there"}} {
		q.ID, q.Chat = id, yardJID
		if _, err := a.Send(t.Context(), q); err != nil {
			t.Fatal(err)
		}
	}
	a.update(false, func(x *Tx) {
		x.Insert(&Row{Msg: &Message{ID: "OLD1", Chat: yardJID, Sender: kit, TS: nowMS() - 20*86400000, Kind: "text", Text: "ancient"}})
		x.Insert(&Row{Msg: &Message{ID: "ONCE1", Chat: yardJID, Sender: kit, TS: nowMS(), Kind: "image", Text: "secret photo", ViewOnce: true}})
		x.Insert(&Row{Msg: &Message{ID: "KIT1", Chat: yardJID, Sender: priyaJID, TS: nowMS(), Kind: "text", Text: "from a contact"}})
	})
	var b strings.Builder
	if err := a.Recent(&b, yardJID); err != nil {
		t.Fatal(err)
	}
	s := b.String()
	if !strings.Contains(s, "Sam Rivers: see you there") || strings.Contains(s, "ancient") || strings.Contains(s, "secret") {
		t.Error(s)
	}
	if strings.Contains(s, a.store.NameOf(priyaJID)+":") { // the user's own names for people stay private
		t.Error("gives away a contact's saved name")
	}
	if a.Recent(&b, priyaJID) == nil {
		t.Error("a private chat was handed out")
	}
}
