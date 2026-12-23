package main

import (
	"bytes"
	"context"
	"errors"
	"image"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

const (
	townJID  = "120363000000000010@g.us"
	newsJID  = "120363000000000011@g.us"
	yardJID  = "120363000000000012@g.us"
	priyaJID = "15550100003@s.whatsapp.net"
)

func demoApp(t *testing.T) *App {
	t.Helper()
	a, err := NewApp(t.Context(), t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { a.store.Close() })
	a.startDemo()
	return a
}

func arrives(chat, from, id string, m *waE2E.Message) *events.Message {
	c, _ := types.ParseJID(chat)
	s, _ := types.ParseJID(from)
	return &events.Message{Info: types.MessageInfo{ID: id, Timestamp: time.Now(), MessageSource: types.MessageSource{Chat: c, Sender: s, IsGroup: true}}, Message: m, RawMessage: m}
}

func last(t *testing.T, a *App, chat string) *Message {
	t.Helper()
	l, err := a.store.Page(chat, 0, 1)
	if err != nil || len(l) == 0 {
		t.Fatalf("no messages in %s: %v", chat, err)
	}
	return l[0]
}

func TestCommunityComesFromWhatsApp(t *testing.T) {
	a, _ := newTestApp(t)
	jid := func(s string) types.JID { j, _ := types.ParseJID(s); return j }
	me := jid(a.me())
	mk := func(id, name string, f func(*types.GroupInfo)) *types.GroupInfo {
		g := &types.GroupInfo{JID: jid(id), GroupName: types.GroupName{Name: name}, Participants: []types.GroupParticipant{{JID: me}, {JID: jid(priyaJID), IsAdmin: true}}}
		f(g)
		return g
	}
	list := []*types.GroupInfo{
		mk(townJID, "Town", func(g *types.GroupInfo) { g.IsParent = true }),
		mk(newsJID, "Town", func(g *types.GroupInfo) {
			g.LinkedParentJID, g.IsDefaultSubGroup, g.IsAnnounce = jid(townJID), true, true
		}),
		mk(yardJID, "Garden", func(g *types.GroupInfo) { g.LinkedParentJID = jid(townJID) }),
	}
	a.setGroups(list)
	if c := a.store.Chat(townJID); c == nil || !c.Community || c.Name != "Town" {
		t.Fatalf("community: %+v", c)
	}
	if c := a.store.Chat(newsJID); !c.News || c.Parent != townJID || !c.ReadOnly {
		t.Errorf("announcements: %+v", c)
	}
	if c := a.store.Chat(yardJID); c.News || c.Parent != townJID || c.ReadOnly {
		t.Errorf("group: %+v", c)
	}
	if _, err := a.Send(t.Context(), &SendReq{Chat: townJID, ID: "ABCDEFGH1", Text: "hi"}); err == nil {
		t.Error("a community itself can't be written to")
	}
	// Tags arrive apart from the member list and must survive the next refresh.
	a.update(false, func(tx *Tx) { setTag(tx, yardJID, priyaJID, "Treasurer") })
	a.setGroups(list)
	if g := a.store.Group(yardJID); g.Members[1].Tag != "Treasurer" {
		t.Errorf("tag lost: %+v", g.Members)
	}
	a.dropLeft(list[1:2]) // left everything but the announcements while away
	if a.store.Chat(townJID) != nil || !a.store.Chat(yardJID).ReadOnly || a.store.Chat(newsJID) == nil {
		t.Error("groups left elsewhere are still shown as joined")
	}
	a.dropLeft(nil) // a failed listing must not look like leaving everything
	if a.store.Chat(newsJID) == nil {
		t.Error("lost a group to an empty list")
	}
}

func TestGroupMessages(t *testing.T) {
	a := demoApp(t)
	in := func(id string, m *waE2E.Message) (out *Message) {
		a.update(false, func(tx *Tx) { out = a.apply(tx, nil, arrives(yardJID, priyaJID, id, m), nil) })
		return
	}
	// @all counts as a mention.
	a.update(false, func(tx *Tx) { c := tx.Chat(yardJID); c.Mentioned, c.Unread, c.ReadTS = false, 0, nowMS()-1 })
	if m := in("ALL00001", &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: proto.String("@all hello"), ContextInfo: &waE2E.ContextInfo{NonJIDMentions: proto.Uint32(1), MemberLabel: &waE2E.MemberLabel{Label: proto.String("Money")}}}}); m == nil || !m.Everyone || !a.forMe(m) || !a.store.Chat(yardJID).Mentioned {
		t.Errorf("@all: %+v", m)
	}
	if g := a.store.Group(yardJID); !slices.ContainsFunc(g.Members, func(m Member) bool { return m.JID == priyaJID && m.Tag == "Money" }) {
		t.Error("tag on a message was missed")
	}
	// Pinning, for as long as it says.
	key := &waCommon.MessageKey{ID: proto.String("ALL00001")}
	in("PIN00001", &waE2E.Message{PinInChatMessage: &waE2E.PinInChatMessage{Key: key, Type: waE2E.PinInChatMessage_PIN_FOR_ALL.Enum()}, MessageContextInfo: &waE2E.MessageContextInfo{MessageAddOnDurationInSecs: proto.Uint32(86400)}})
	pins, _ := a.store.Pins(yardJID, nowMS())
	if len(pins) != 2 || pins[0].ID != "ALL00001" || pins[0].Pinned > nowMS()+86401_000 {
		t.Fatalf("pins: %+v", pins)
	}
	if l := last(t, a, yardJID); l.Kind != "system" || !strings.HasSuffix(l.Text, "pinned a message") {
		t.Errorf("no note about the pin: %+v", l)
	}
	if later, _ := a.store.Pins(yardJID, nowMS()+2*86400_000); len(later) != 1 {
		t.Error("the pin didn't run out")
	}
	in("PIN00002", &waE2E.Message{PinInChatMessage: &waE2E.PinInChatMessage{Key: key, Type: waE2E.PinInChatMessage_UNPIN_FOR_ALL.Enum()}})
	if pins, _ = a.store.Pins(yardJID, nowMS()); len(pins) != 1 {
		t.Errorf("still pinned: %d", len(pins))
	}
	// An invitation, a poll that closes, and an event.
	if m := in("INV00001", &waE2E.Message{GroupInviteMessage: &waE2E.GroupInviteMessage{GroupJID: proto.String(townJID), GroupName: proto.String("Town"), InviteCode: proto.String("abc"), InviteExpiration: proto.Int64(time.Now().Unix() - 5)}}); m.Kind != "invite" || m.Invite.JID != townJID {
		t.Errorf("invite: %+v", m)
	}
	if _, err := a.inviteRow(yardJID, "INV00001"); err == nil {
		t.Error("an expired invitation was accepted")
	}
	if m := in("POLL0001", &waE2E.Message{PollCreationMessageV6: &waE2E.PollCreationMessage{Name: proto.String("When?"), HideParticipantName: proto.Bool(true), EndTime: proto.Int64(1900000000), Options: []*waE2E.PollCreationMessage_Option{{OptionName: proto.String("Now")}}}}); m.Poll == nil || !m.Poll.Hide || m.Poll.End != 1900000000_000 {
		t.Errorf("poll: %+v", m.Poll)
	}
	start := time.Now().Add(time.Hour).Unix()
	ev := &waE2E.EventMessage{Name: proto.String("Tea"), StartTime: &start, Location: &waE2E.LocationMessage{Name: proto.String("Shed")}}
	if m := in("EVENT001", &waE2E.Message{EventMessage: ev}); m.Kind != "event" || m.Event.Start != start*1000 || m.Event.Place != "Shed" {
		t.Fatalf("event: %+v", m)
	}
	a.update(false, func(tx *Tx) {
		rsvp(tx, yardJID, "EVENT001", a.me(), "going", 0)
		rsvp(tx, yardJID, "EVENT001", a.me(), "maybe", 0)
		ev.IsCanceled = proto.Bool(true)
		a.edit(tx, yardJID, priyaJID, "EVENT001", &waE2E.Message{EventMessage: ev})
	})
	r, _ := a.store.Get(yardJID, "EVENT001")
	if x := r.Msg.Event; !x.Canceled || len(x.Going) != 0 || !slices.Equal(x.Maybe, []string{a.me()}) {
		t.Errorf("event after replies and canceling: %+v", x)
	}
	if err := a.RSVP(t.Context(), yardJID, "EVENT001", "going", 0); err == nil {
		t.Error("said yes to a canceled event")
	}
}

func TestAnnouncementReplies(t *testing.T) {
	a := demoApp(t)
	before := a.store.Chat(newsJID)
	page, _ := a.store.Page(newsJID, 0, 50)
	root := page[slices.IndexFunc(page, func(m *Message) bool { return m.Replies > 0 })]
	thread := threadOf(newsJID, root.ID)
	a.update(false, func(tx *Tx) {
		a.addReply(tx, arrives(newsJID, priyaJID, "REPLY001", nil), newsJID, priyaJID, root.ID, &waE2E.Message{Conversation: proto.String("zanzibar")})
	})
	if r, _ := a.store.Get(newsJID, root.ID); r.Msg.Replies != root.Replies+1 {
		t.Errorf("replies: %d", r.Msg.Replies)
	}
	if c := a.store.Chat(newsJID); c.Unread != before.Unread || c.Last.ID != before.Last.ID || a.store.Chat(thread) != nil {
		t.Error("a reply showed up as a message in the group")
	}
	if l := last(t, a, thread); l.Text != "zanzibar" {
		t.Errorf("thread: %+v", l)
	}
	if hits, _ := a.store.Search("zanzibar", "", ""); len(hits) != 0 {
		t.Error("search leads to a chat that doesn't exist")
	}
	// Deleting for everyone names only the group and the message.
	a.update(false, func(tx *Tx) { a.revoke(tx, newsJID, priyaJID, "REPLY001") })
	if l := last(t, a, thread); !l.Revoked || l.Chat != thread {
		t.Errorf("not deleted: %+v", l)
	}
	if _, err := a.Send(t.Context(), &SendReq{Chat: thread, ID: "ABCDEFGH2", Poll: &Poll{Name: "?"}}); err == nil {
		t.Error("only text can be a reply")
	}
	if j, err := parseChat(thread); err != nil || j.String() != newsJID {
		t.Errorf("thread address: %v %v", j, err)
	}
	a.update(false, func(tx *Tx) { tx.Clear(newsJID, false) })
	if l, _ := a.store.Page(thread, 0, 5); len(l) != 0 {
		t.Error("replies outlived their group")
	}
}

func TestViewOnce(t *testing.T) {
	a := demoApp(t)
	who := "15550100008@s.whatsapp.net"
	m := last(t, a, who)
	if !m.ViewOnce || m.Media.Thumb != nil {
		t.Fatalf("no view-once message: %+v", m)
	}
	path, _, err := a.Media(t.Context(), who, m.ID, false)
	if err != nil {
		t.Fatal(err)
	}
	if err = a.OpenedOnce(t.Context(), who, m.ID); err != nil {
		t.Fatal(err)
	}
	r, _ := a.store.Get(who, m.ID)
	if _, _, err = a.Media(t.Context(), who, m.ID, false); err == nil || fileExists(path) || len(r.Raw) > 0 || !r.Msg.Opened {
		t.Error("it can be opened again")
	}
	a.update(true, func(tx *Tx) {
		tx.Insert(&Row{Msg: &Message{ID: m.ID, Chat: who, Kind: "image", ViewOnce: true}, Raw: []byte("again")})
	})
	if r, _ = a.store.Get(who, m.ID); len(r.Raw) > 0 || !r.Msg.Opened {
		t.Error("a history import brought it back")
	}
	w := onceOnly(&waE2E.Message{ImageMessage: &waE2E.ImageMessage{JPEGThumbnail: []byte("x")}})
	if x := w.GetViewOnceMessage().GetMessage().GetImageMessage(); !x.GetViewOnce() || x.JPEGThumbnail != nil {
		t.Error("sent without the view-once mark, or with a preview")
	}
	out := &Message{}
	if !a.fill(out, w) || !out.ViewOnce {
		t.Error("our own copy isn't marked")
	}
	if _, err = a.Send(t.Context(), &SendReq{Chat: who, ID: "ABCDEFGH3", Text: "x", Once: true}); err == nil {
		t.Error("text can't be view-once")
	}
}

func TestSendingLater(t *testing.T) {
	a := demoApp(t)
	ctx, chat := t.Context(), "15550100004@s.whatsapp.net"
	mk := func(id string, at time.Duration) *SendReq {
		return &SendReq{Chat: chat, ID: id, Text: "text " + id, At: nowMS() + at.Milliseconds()}
	}
	for _, q := range []*SendReq{mk("LATER0001", time.Hour), mk("LATER0002", 2*time.Hour)} {
		if _, err := a.Schedule(q); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := a.Schedule(mk("LATER0003", -time.Minute)); err == nil {
		t.Error("scheduled in the past")
	}
	f := a.path("tmp", "up")
	os.WriteFile(f, demoPhoto(1, 300, 200), 0o600)
	pic := &SendReq{Chat: chat, ID: "LATER0004", Kind: "image", Mime: "image/jpeg", At: nowMS() + 3600_000, file: f}
	if _, err := a.Schedule(pic); err != nil || fileExists(f) {
		t.Fatalf("photo: %v", err)
	}
	if err := a.ChangeLater(ctx, "LATER0002", "cancel", 0); err != nil {
		t.Fatal(err)
	}
	if err := a.ChangeLater(ctx, "LATER0004", "now", 0); err != nil {
		t.Fatal(err)
	}
	if r, err := a.store.Get(chat, "LATER0004"); err != nil || r.Msg.Kind != "image" {
		t.Errorf("photo not sent: %v", err)
	}
	if left, _ := os.ReadDir(a.path("later")); len(left) != 0 {
		t.Error("the photo's file was left behind")
	}
	at := func(id string, ago time.Duration) {
		a.store.db.Exec(`UPDATE later SET at=? WHERE id=?`, nowMS()-ago.Milliseconds(), id)
		due, err := a.store.laterRows("error='' AND at<=?", nowMS())
		if err != nil || len(due) != 1 {
			t.Fatalf("due: %d %v", len(due), err)
		}
		a.sendDue(ctx, due[0])
	}
	at("LATER0001", time.Minute)
	if r, err := a.store.Get(chat, "LATER0001"); err != nil || !r.Msg.FromMe || nowMS()-r.Msg.TS > 60_000 {
		t.Errorf("not sent: %v", err)
	}
	if l, _ := a.store.Later(""); len(l) != 0 {
		t.Errorf("still waiting: %+v", l)
	}
	// A Mac that was off for a day must not wish anyone good morning at night.
	a.Schedule(mk("LATER0005", time.Hour))
	at("LATER0005", 24*time.Hour)
	if _, err := a.store.Get(chat, "LATER0005"); err == nil {
		t.Error("sent a day late")
	}
	if l, _ := a.store.Later(chat); len(l) != 1 || l[0].Error == "" {
		t.Errorf("the problem isn't shown: %+v", l)
	}
	if m := last(t, a, chat); m.Kind != "system" || !strings.Contains(m.Text, "wasn't sent") {
		t.Errorf("no note in the chat: %+v", m)
	}
}

func TestCatchUp(t *testing.T) {
	a := demoApp(t)
	c, err := a.CatchUp()
	if err != nil {
		t.Fatal(err)
	}
	if len(c.ForYou) != 2 || len(c.News) != 1 || len(c.Events) != 1 || len(c.Polls) != 1 || len(c.Waiting) == 0 {
		t.Errorf("for you %d, newsJID %d, events %d, polls %d, waiting %d", len(c.ForYou), len(c.News), len(c.Events), len(c.Polls), len(c.Waiting))
	}
	a.RSVP(t.Context(), yardJID, c.Events[0].ID, "no", 0)
	a.Vote(t.Context(), c.Polls[0].Chat, c.Polls[0].ID, []string{"Tuesday"})
	a.MarkRead(t.Context(), yardJID, false)
	if c, _ = a.CatchUp(); len(c.ForYou) != 1 || len(c.Events) != 0 || len(c.Polls) != 0 {
		t.Errorf("done things are still listed: %d %d %d", len(c.ForYou), len(c.Events), len(c.Polls))
	}
}

func TestBackupAndExport(t *testing.T) {
	a := demoApp(t)
	for _, d := range []string{"2026-01-01", "2026-01-02", "2026-01-03"} {
		os.WriteFile(a.path("backups", "relay-"+d+".db"), []byte("old"), 0o600)
	}
	if err := a.backup(); err != nil {
		t.Fatal(err)
	}
	l := a.backups()
	if len(l) != 3 || strings.HasSuffix(l[2], "01.db") {
		t.Errorf("kept %v", l)
	}
	s, err := OpenStore(l[0])
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if hits, err := s.Search("quay path", newsJID, ""); err != nil || len(hits) != 1 {
		t.Errorf("the backup can't be searched: %d %v", len(hits), err)
	}
	var b bytes.Buffer
	if err = a.Export(&b, yardJID); err != nil || !strings.Contains(b.String(), "Priya Raman: Watering rota") || !strings.Contains(b.String(), "📅 Spring planting") {
		t.Errorf("export: %v\n%s", err, b.String())
	}
	if h := a.Health(context.Background()); h.Backup == 0 || h.Free == 0 {
		t.Errorf("health: %+v", h)
	}
	if n := parseBattery("Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t24%; discharging;", nil); n != 24 {
		t.Errorf("battery: %d", n)
	}
	if parseBattery("Now drawing from 'AC Power'\n -InternalBattery-0\t24%; charging;", nil) != -1 || parseBattery("", errors.New("x")) != -1 {
		t.Error("plugged in counts as battery")
	}
}

func TestLockedChats(t *testing.T) {
	a := demoApp(t)
	if hits, _ := a.store.Search("shed key", "", ""); len(hits) != 1 {
		t.Fatalf("found %d", len(hits))
	}
	if err := a.ChatAction(t.Context(), yardJID, "lock", 1); err != nil {
		t.Fatal(err)
	}
	if hits, _ := a.store.Search("shed key", "", ""); len(hits) != 0 {
		t.Error("a locked chat turns up in the search")
	}
	if hits, _ := a.store.Search("shed key", yardJID, ""); len(hits) != 1 {
		t.Error("searching inside it should still work")
	}
	if c, _ := a.CatchUp(); !a.isPrivate(yardJID) || slices.ContainsFunc(c.ForYou, func(m *Message) bool { return m.Chat == yardJID }) || len(c.Events) != 0 {
		t.Error("a locked chat shows in the catch-up")
	}
}

func TestGroupBits(t *testing.T) {
	for in, want := range map[string]string{"https://chat.whatsapp.com/AbC123": "AbC123", "chat.whatsapp.com/invite/AbC123?mode=x": "AbC123", " AbC123 ": "AbC123"} {
		if got := inviteCode(in); got != want {
			t.Errorf("%q: %q", in, got)
		}
	}
	reply := &waBinary.Node{Tag: "iq", Content: []waBinary.Node{{Tag: "x", Content: []waBinary.Node{{Tag: "membership_approval_request"}}}}}
	if _, ok := findTag(reply, "membership_approval_request"); !ok {
		t.Error("missed that approval is needed")
	}
	if _, ok := findTag(nil, "x"); ok {
		t.Error("found something in nothing")
	}
	if b, err := squarePhoto(demoPhoto(1, 1500, 900)); err != nil {
		t.Error(err)
	} else if p, _, _ := decode(b); p != [2]int{640, 640} {
		t.Errorf("photo size: %v", p)
	}
	if _, err := buildEvent(&Event{Name: " "}, nil); err == nil {
		t.Error("an event without a name")
	}
}

func decode(b []byte) ([2]int, string, error) {
	c, f, err := image.DecodeConfig(bytes.NewReader(b))
	return [2]int{c.Width, c.Height}, f, err
}
