package main

import (
	"testing"
	"time"

	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

const news = "120363111111111111@newsletter"

func follow(a *App, role types.NewsletterRole) {
	m := &types.NewsletterMetadata{ID: jid(news), ViewerMeta: &types.NewsletterViewerMetadata{Role: role, Mute: types.NewsletterMuteOff}}
	m.ThreadMeta.Name.Text, m.ThreadMeta.SubscriberCount = "Town News", 1200
	a.update(false, func(t *Tx) { a.setChannel(t, m) })
}

func post(n int, at time.Time, s string) *types.NewsletterMessage {
	return &types.NewsletterMessage{MessageServerID: n, MessageID: "POST" + string(rune('A'+n)), Timestamp: at, Message: text(s), ViewsCount: 10 * n, ReactionCounts: map[string]int{"👍": n}}
}

func TestChannelPosts(t *testing.T) {
	t.Parallel()
	a, cli := newTestApp(t)
	now := time.Now().Truncate(time.Second)
	a.savePosts(news, []*types.NewsletterMessage{post(1, now, "early")}, false)
	if a.store.Chat(news) != nil {
		t.Fatal("a post brought back a channel that isn't followed")
	}
	follow(a, types.NewsletterRoleSubscriber)
	a.savePosts(news, []*types.NewsletterMessage{post(3, now.Add(-time.Hour), "three"), post(2, now.Add(-2*time.Hour), "two")}, true)
	c := a.store.Chat(news)
	if !c.Channel || !c.ReadOnly || c.Name != "Town News" || c.Unread != 0 || c.Last.Text != "three" {
		t.Fatalf("%+v %+v", c, c.Last)
	}
	e := incoming(news, news, "POSTE", now, text("four"))
	e.Info.ServerID = 4
	a.onEvent(cli, e)
	a.onEvent(cli, e) // delivered twice
	if c = a.store.Chat(news); c.Unread != 1 || a.store.TotalUnread() != 0 {
		t.Fatalf("unread %d, badge %d", c.Unread, a.store.TotalUnread())
	}
	// Live updates carry new counts by number, without the text or the id.
	a.onEvent(cli, &events.NewsletterLiveUpdate{JID: jid(news), Messages: []*types.NewsletterMessage{{MessageServerID: 4, ReactionCounts: map[string]int{"🎉": 9}}, {MessageServerID: 77}}})
	r := must(a.store.Get(news, "POSTE"))(t)
	if r.Msg.Counts["🎉"] != 9 || r.Msg.Text != "four" || len(must(a.store.Page(news, 0, 50))(t)) != 3 {
		t.Fatalf("%+v", r.Msg)
	}
	a.savePosts(news, []*types.NewsletterMessage{post(1, now.Add(-3*time.Hour), "one")}, true)
	if c = a.store.Chat(news); c.Unread != 1 || c.Last.Text != "four" || a.store.FirstPost(news) != 1 {
		t.Fatalf("older posts changed the chat: %+v first %d", c, a.store.FirstPost(news))
	}

	edit := incoming(news, news, "X1", now, &waE2E.Message{ProtocolMessage: &waE2E.ProtocolMessage{Type: waE2E.ProtocolMessage_MESSAGE_EDIT.Enum(), Key: keyOf("POSTE"), EditedMessage: text("four, fixed")}})
	a.onEvent(cli, edit)
	if r = must(a.store.Get(news, "POSTE"))(t); r.Msg.Text != "four, fixed" || !r.Msg.Edited || r.Msg.Post != 4 || r.Msg.Counts["🎉"] != 9 {
		t.Fatalf("edit: %+v", r.Msg)
	}
	gone := incoming(news, news, "POSTE", now, nil)
	gone.Info.Edit = types.EditAttributeAdminRevoke
	a.onEvent(cli, gone)
	if r = must(a.store.Get(news, "POSTE"))(t); !r.Msg.Revoked || r.Msg.Text != "" {
		t.Fatalf("removal: %+v", r.Msg)
	}
	a.onEvent(cli, &events.NewsletterMuteChange{ID: jid(news), Mute: types.NewsletterMuteOn})
	if a.store.Chat(news).MutedUntil != -1 {
		t.Fatal("mute ignored")
	}
	a.onEvent(cli, &events.NewsletterLeave{ID: jid(news)})
	if a.store.Chat(news) != nil {
		t.Fatal("still followed")
	}
}

func TestChannelRules(t *testing.T) {
	t.Parallel()
	a, _ := newTestApp(t)
	follow(a, types.NewsletterRoleSubscriber)
	if _, err := a.Send(t.Context(), &SendReq{Chat: news, ID: "3EB0CHANNEL01", Text: "hi"}); err == nil || err.Error() != "only this channel's admins can post" {
		t.Fatalf("follower could post: %v", err)
	}
	follow(a, types.NewsletterRoleOwner)
	if a.store.Chat(news).ReadOnly {
		t.Fatal("the owner can't post")
	}
	for in, want := range map[string]string{"https://whatsapp.com/channel/0029Va?x=1": "0029Va", "look: https://www.whatsapp.com/channel/AbC/12 nice": "AbC", "https://example.com/channel/x": "", "": ""} {
		if got := channelCode(in); got != want {
			t.Errorf("%q gave %q", in, got)
		}
	}
	m := openMedia(&waE2E.Message{ImageMessage: &waE2E.ImageMessage{MediaKey: []byte{1}, FileEncSHA256: []byte{2}, FileSHA256: []byte{3}, DirectPath: proto.String("/x")}})
	if x := m.ImageMessage; x.MediaKey != nil || x.FileEncSHA256 != nil || len(x.FileSHA256) != 1 || x.GetDirectPath() != "/x" {
		t.Fatalf("%+v", x)
	}
}

func TestStatusPosts(t *testing.T) {
	t.Parallel()
	a, cli := newTestApp(t)
	m := must(a.build(t.Context(), cli, &SendReq{Chat: statusChat, Text: "hello all", Color: 0x7A4B9A}))(t)
	if x := m.ExtendedTextMessage; x.GetText() != "hello all" || x.GetBackgroundArgb() != 0xFF7A4B9A || x.GetTextArgb() == 0 {
		t.Fatalf("%+v", m)
	}
	out := &Message{}
	if !a.fill(out, m) || out.Color != 0xFF7A4B9A {
		t.Fatalf("%+v", out)
	}
	for _, q := range []*SendReq{{Poll: &Poll{Name: "x"}}, {Kind: "document"}, {Location: &Location{}}} {
		q.Chat, q.ID = statusChat, "3EB0STATUS0001"
		if _, err := a.Send(t.Context(), q); err == nil || err.Error() != "a status can be text, a photo, a video or a voice message" {
			t.Fatalf("%+v was allowed: %v", q, err)
		}
	}
	a.update(false, func(t *Tx) {
		t.Insert(&Row{Msg: &Message{ID: "MINE", Chat: statusChat, Sender: a.me(), FromMe: true, TS: nowMS(), Kind: "text", Text: "hello all"}, SenderRaw: a.me(), ChatRaw: statusChat})
	})
	a.onEvent(cli, &events.Receipt{MessageSource: types.MessageSource{Chat: jid(statusChat), Sender: jid(ann)}, MessageIDs: []string{"MINE"}, Timestamp: time.Now(), Type: types.ReceiptTypeRead})
	if v := must(a.store.Receipts(statusChat, "MINE"))(t); len(v) != 1 || v[0].User != ann || v[0].Read == 0 {
		t.Fatalf("viewers: %+v", v)
	}
	if a.store.Chat(statusChat) != nil {
		t.Fatal("statuses turned into a chat")
	}
}

func TestAPIChannels(t *testing.T) {
	t.Parallel()
	a, p := startAPI(t)
	ch := "120363300000000001@newsletter"
	list := call[[]Message](p, "GET", "/v1/messages?chat="+ch, nil)
	if len(list) != 3 || list[0].Post != 102 {
		t.Fatalf("%+v", list)
	}
	react := func(e string) map[string]int {
		call[any](p, "POST", "/v1/react", map[string]any{"chat": ch, "id": list[0].ID, "emoji": e})
		return must(a.store.Get(ch, list[0].ID))(t).Msg.Counts
	}
	if n := react("😮")["😮"]; n != 8 {
		t.Fatalf("reaction: %d", n)
	}
	if c := react("👍"); c["😮"] != 7 || c["👍"] != 131 {
		t.Fatalf("changed reaction: %v", c)
	}
	if c := react(""); c["👍"] != 130 {
		t.Fatalf("removed reaction: %v", c)
	}
	call[any](p, "POST", "/v1/read", map[string]any{"chat": ch})
	call[any](p, "POST", "/v1/chat", map[string]any{"chat": ch, "action": "mute", "value": -1})
	if c := a.store.Chat(ch); c.Unread != 0 || c.MutedUntil != -1 {
		t.Fatalf("%+v", c)
	}
	call[any](p, "POST", "/v1/channel/open", map[string]any{"chat": ch})
	call[ChannelInfo](p, "POST", "/v1/channel/follow", map[string]any{"chat": ch, "on": false})
	if a.store.Chat(ch) != nil {
		t.Fatal("still followed")
	}
	s := call[Message](p, "POST", "/v1/send", SendReq{Chat: statusChat, ID: "3EB0STATUSSTATUS", Text: "out and about", Color: 0xFF112233})
	if all := call[[]Message](p, "GET", "/v1/status", nil); s.Color != 0xFF112233 || all[len(all)-1].ID != s.ID {
		t.Fatalf("%+v", s)
	}
}

func keyOf(id string) *waCommon.MessageKey { return &waCommon.MessageKey{ID: &id} }
