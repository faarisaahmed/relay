package main

import (
	"context"
	"errors"
	"maps"
	"slices"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

// A channel is stored as a chat whose messages are its posts, so paging,
// search and attachments work the same way. Posts aren't encrypted, reactions
// are only counts, and WhatsApp numbers each post.

func isChannel(jid string) bool { return strings.HasSuffix(jid, "@"+types.NewsletterServer) }

// ChannelInfo describes a channel, followed or not.
type ChannelInfo struct {
	JID       string `json:"jid"`
	Name      string `json:"name"`
	About     string `json:"about,omitempty"`
	Followers int    `json:"followers,omitempty"`
	Verified  bool   `json:"verified,omitempty"`
	Admin     bool   `json:"admin,omitempty"`
	Following bool   `json:"following"`
	Link      string `json:"link,omitempty"`
}

func channelInfo(m *types.NewsletterMetadata) *ChannelInfo {
	x := &m.ThreadMeta
	out := &ChannelInfo{JID: m.ID.String(), Name: x.Name.Text, About: x.Description.Text, Followers: x.SubscriberCount,
		Verified: x.VerificationState == types.NewsletterVerificationStateVerified}
	if x.InviteCode != "" {
		out.Link = "https://whatsapp.com/channel/" + x.InviteCode
	}
	if v := m.ViewerMeta; v != nil {
		out.Admin = v.Role == types.NewsletterRoleAdmin || v.Role == types.NewsletterRoleOwner
		out.Following = out.Admin || v.Role == types.NewsletterRoleSubscriber
	}
	return out
}

func (a *App) setChannel(t *Tx, m *types.NewsletterMetadata) {
	i := channelInfo(m)
	c := t.Chat(i.JID)
	c.Channel, c.Name, c.Followers, c.ReadOnly = true, i.Name, i.Followers, !i.Admin
	c.TS = max(c.TS, m.ThreadMeta.CreationTime.UnixMilli())
	if v := m.ViewerMeta; v != nil {
		c.MutedUntil = pick[int64](v.Mute == types.NewsletterMuteOn, -1, 0)
	}
	pic := &m.ThreadMeta.Preview
	if pic.DirectPath == "" && pic.URL == "" && m.ThreadMeta.Picture != nil {
		pic = m.ThreadMeta.Picture
	}
	a.channelPics.Store(i.JID, pic)
	if pic.ID != "" && c.Avatar != pic.ID {
		c.Avatar = pic.ID
		a.avatars.Forget(i.JID)
	}
}

// syncChannels brings the list of followed channels and their latest posts up to date.
func (a *App) syncChannels(cli *whatsmeow.Client) {
	list, err := cli.GetSubscribedNewsletters(a.ctx)
	if err != nil {
		a.log("list channels: %v", err)
		return
	}
	keep := map[string]bool{}
	a.update(false, func(t *Tx) {
		for _, m := range list {
			keep[m.ID.String()] = true
			a.setChannel(t, m)
		}
	})
	for _, jid := range a.store.JIDs(func(c *Chat) bool { return c.Channel && !keep[c.JID] }) {
		a.update(false, func(t *Tx) { t.Clear(jid, false) })
	}
	for _, m := range list {
		if err = a.fetchPosts(a.ctx, cli, m.ID, 10, 0, false); err != nil {
			a.log("channel posts: %v", err)
		}
		sleep(a.ctx, 300*time.Millisecond) // no hurry, and kinder to WhatsApp
	}
}

func (a *App) fetchPosts(ctx context.Context, cli *whatsmeow.Client, jid types.JID, n, before int, older bool) error {
	posts, err := cli.GetNewsletterMessages(ctx, jid, &whatsmeow.GetNewsletterMessagesParams{Count: n, Before: before})
	if err == nil {
		c := a.store.Chat(jid.String())
		// What was there when you joined isn't news.
		a.savePosts(jid.String(), posts, older || c != nil && c.Last == nil && c.ReadTS == 0)
	}
	return err
}

// savePosts stores new posts and refreshes the counts of known ones.
func (a *App) savePosts(chat string, posts []*types.NewsletterMessage, old bool) (fresh []*Message) {
	posts = slices.Clone(posts)
	slices.SortStableFunc(posts, func(x, y *types.NewsletterMessage) int { return x.MessageServerID - y.MessageServerID })
	a.update(false, func(t *Tx) {
		if !t.HasChat(chat) {
			return // a late update for a channel that was just unfollowed
		}
		for _, p := range posts {
			r := t.Get(chat, p.MessageID)
			if r == nil {
				r = t.Post(chat, p.MessageServerID)
			}
			if r == nil {
				if m := a.addPost(t, chat, p, old); m != nil {
					fresh = append(fresh, m)
				}
				continue
			}
			views := max(r.Msg.Views, p.ViewsCount) // live updates may leave it out
			if r.Msg.Views == views && r.Msg.Post == p.MessageServerID && (p.ReactionCounts == nil || maps.Equal(r.Msg.Counts, p.ReactionCounts)) {
				continue
			}
			r.Msg.Views, r.Msg.Post = views, p.MessageServerID
			if p.ReactionCounts != nil {
				r.Msg.Counts = p.ReactionCounts
			}
			t.Save(r)
		}
	})
	return
}

func (a *App) addPost(t *Tx, chat string, p *types.NewsletterMessage, old bool) *Message {
	m := unwrap(p.Message)
	if m == nil || p.MessageID == "" {
		return nil
	}
	out := &Message{ID: p.MessageID, Chat: chat, Sender: chat, TS: p.Timestamp.UnixMilli(), Status: StatusSent, Post: p.MessageServerID, Views: p.ViewsCount, Counts: p.ReactionCounts}
	if !a.fill(out, m) {
		return nil
	}
	raw, _ := proto.Marshal(m)
	if !t.Insert(&Row{Msg: out, SenderRaw: chat, ChatRaw: chat, Raw: raw}) {
		return nil
	}
	c := t.Chat(chat)
	if old {
		c.ReadTS = max(c.ReadTS, out.TS)
		return nil
	}
	if out.TS > c.ReadTS {
		c.Unread++
		return out
	}
	return nil
}

// Channel looks one up by its id or its whatsapp.com/channel link.
func (a *App) Channel(ctx context.Context, q string) (*ChannelInfo, error) {
	q = strings.TrimSpace(q)
	if a.demo {
		if c := a.store.Chat(q); c != nil && c.Channel {
			return &ChannelInfo{JID: q, Name: c.Name, About: "Made-up news for trying the app.", Followers: c.Followers, Verified: true, Following: true, Admin: !c.ReadOnly, Link: "https://whatsapp.com/channel/demo"}, nil
		}
		return nil, errors.New("only the made-up channels exist in the demo")
	}
	cli, err := a.online(ctx)
	if err != nil {
		return nil, err
	}
	m, err := findChannel(ctx, cli, q)
	if err != nil {
		return nil, err
	}
	return channelInfo(m), nil
}

func findChannel(ctx context.Context, cli *whatsmeow.Client, q string) (m *types.NewsletterMetadata, err error) {
	if isChannel(q) {
		jid, perr := parseChat(q)
		if perr != nil {
			return nil, perr
		}
		m, err = cli.GetNewsletterInfo(ctx, jid)
	} else {
		code := channelCode(q)
		if code == "" {
			return nil, errors.New("paste a channel link, like whatsapp.com/channel/…")
		}
		m, err = cli.GetNewsletterInfoWithInvite(ctx, code)
	}
	if err == nil && m == nil {
		err = errors.New("no channel found there")
	}
	return
}

func channelCode(link string) string {
	_, code, ok := strings.Cut(link, "whatsapp.com/channel/")
	if !ok {
		return ""
	}
	if i := strings.IndexAny(code, "/?# \n"); i >= 0 {
		code = code[:i]
	}
	return code
}

// Follow starts or stops following a channel.
func (a *App) Follow(ctx context.Context, q string, on bool) (*ChannelInfo, error) {
	if a.demo {
		if !on {
			a.update(false, func(t *Tx) { t.Clear(q, false) })
		}
		return &ChannelInfo{JID: q, Following: on}, nil
	}
	cli, err := a.online(ctx)
	if err != nil {
		return nil, err
	}
	m, err := findChannel(ctx, cli, q)
	if err != nil {
		return nil, err
	}
	out := channelInfo(m)
	if !on {
		if err = cli.UnfollowNewsletter(ctx, m.ID); err == nil {
			a.update(false, func(t *Tx) { t.Clear(out.JID, false) })
		}
		out.Following = false
		return out, err
	}
	if !out.Following {
		if err = cli.FollowNewsletter(ctx, m.ID); err != nil {
			return nil, err
		}
	}
	out.Following = true
	a.update(false, func(t *Tx) { a.setChannel(t, m) })
	return out, a.fetchPosts(ctx, cli, m.ID, 30, 0, false)
}

// OpenChannel refreshes a channel and asks for live counts while it's on screen.
func (a *App) OpenChannel(ctx context.Context, chat string) error {
	jid, err := parseChat(chat)
	if err != nil || a.demo {
		return err
	}
	cli, err := a.online(ctx)
	if err != nil {
		return err
	}
	if _, err := cli.NewsletterSubscribeLiveUpdates(ctx, jid); err != nil {
		a.log("live channel updates: %v", err)
	}
	return a.fetchPosts(ctx, cli, jid, 30, 0, false)
}

func (a *App) olderPosts(ctx context.Context, cli *whatsmeow.Client, chat string) error {
	jid, err := parseChat(chat)
	if err != nil {
		return err
	}
	first := a.store.FirstPost(chat)
	if first == 0 {
		return errors.New("no posts to go back from")
	}
	return a.fetchPosts(ctx, cli, jid, 50, first, true)
}

func (a *App) reactToPost(ctx context.Context, r *Row, emoji string) error {
	if r.Msg.Post == 0 {
		return errors.New("this post can't be reacted to yet")
	}
	if !a.demo {
		cli, err := a.online(ctx)
		if err != nil {
			return err
		}
		jid, err := parseChat(r.Msg.Chat)
		if err != nil {
			return err
		}
		if err = cli.NewsletterSendReaction(ctx, jid, r.Msg.Post, emoji, ""); err != nil {
			return err
		}
	}
	me := a.me()
	a.update(false, func(t *Tx) {
		r := t.Get(r.Msg.Chat, r.Msg.ID)
		if r == nil {
			return
		}
		counts := maps.Clone(r.Msg.Counts)
		if counts == nil {
			counts = map[string]int{}
		}
		for _, x := range r.Msg.Reactions {
			if x.Sender == me {
				if counts[x.Emoji]--; counts[x.Emoji] <= 0 {
					delete(counts, x.Emoji)
				}
			}
		}
		r.Msg.Reactions = nil // only your own is known; the rest are counts
		if emoji != "" {
			counts[emoji]++
			r.Msg.Reactions = []Reaction{{Emoji: emoji, Sender: me, TS: nowMS()}}
		}
		r.Msg.Counts = counts
		t.Save(r)
	})
	return nil
}

// viewPosts adds you to the view counts, as opening the channel in WhatsApp does.
func (a *App) viewPosts(cli *whatsmeow.Client, chat string, rows []*Row) {
	var ids []types.MessageServerID
	for _, r := range rows {
		if r.Msg.Post != 0 {
			ids = append(ids, r.Msg.Post)
		}
	}
	jid, err := parseChat(chat)
	if err != nil || len(ids) == 0 {
		return
	}
	go func() { // waits for an answer that may never come
		if err := cli.NewsletterMarkViewed(a.ctx, jid, ids); err != nil {
			a.log("channel views: %v", err)
		}
	}()
}

func (a *App) channelAction(ctx context.Context, chat, action string, on bool) error {
	jid, err := parseChat(chat)
	if err != nil {
		return err
	}
	switch action {
	case "delete":
		_, err = a.Follow(ctx, chat, false)
		return err
	case "mute":
		if !a.demo {
			cli, err := a.online(ctx)
			if err != nil {
				return err
			}
			if err = cli.NewsletterToggleMute(ctx, jid, on); err != nil {
				return err
			}
		}
		a.update(false, func(t *Tx) { t.Chat(chat).MutedUntil = pick[int64](on, -1, 0) })
		return nil
	}
	return errors.New("channels don't have that setting")
}

// openMedia turns an uploaded attachment into the unencrypted form channels use.
func openMedia(m *waE2E.Message) *waE2E.Message {
	switch {
	case m.ImageMessage != nil:
		m.ImageMessage.MediaKey, m.ImageMessage.FileEncSHA256, m.ImageMessage.MediaKeyTimestamp = nil, nil, nil
	case m.VideoMessage != nil:
		m.VideoMessage.MediaKey, m.VideoMessage.FileEncSHA256, m.VideoMessage.MediaKeyTimestamp = nil, nil, nil
	case m.AudioMessage != nil:
		m.AudioMessage.MediaKey, m.AudioMessage.FileEncSHA256, m.AudioMessage.MediaKeyTimestamp = nil, nil, nil
	case m.StickerMessage != nil:
		m.StickerMessage.MediaKey, m.StickerMessage.FileEncSHA256, m.StickerMessage.MediaKeyTimestamp = nil, nil, nil
	case m.DocumentMessage != nil:
		m.DocumentMessage.MediaKey, m.DocumentMessage.FileEncSHA256, m.DocumentMessage.MediaKeyTimestamp = nil, nil, nil
	}
	return m
}

// onPost handles a post arriving live.
func (a *App) onPost(e *events.Message) {
	chat := e.Info.Chat.String()
	p := &types.NewsletterMessage{MessageServerID: e.Info.ServerID, MessageID: e.Info.ID, Timestamp: e.Info.Timestamp, Message: e.Message}
	if x := e.Message.GetProtocolMessage(); x != nil || e.Info.Edit != "" {
		a.changePost(chat, e.Info.ID, e)
		return
	}
	for _, m := range a.savePosts(chat, []*types.NewsletterMessage{p}, false) {
		if time.Since(e.Info.Timestamp) < 6*time.Hour {
			a.notify(m)
		}
	}
}

// changePost applies an admin's edit or removal.
func (a *App) changePost(chat, id string, e *events.Message) {
	x := e.Message.GetProtocolMessage()
	if k := x.GetKey().GetID(); k != "" {
		id = k
	}
	a.update(false, func(t *Tx) {
		r := t.Get(chat, id)
		if r == nil {
			return
		}
		if e.Info.Edit == types.EditAttributeAdminRevoke || x.GetType() == waE2E.ProtocolMessage_REVOKE && x != nil {
			r.Msg = &Message{ID: r.Msg.ID, Chat: chat, Sender: r.Msg.Sender, FromMe: r.Msg.FromMe, TS: r.Msg.TS, Kind: "text", Revoked: true, Status: r.Msg.Status, Post: r.Msg.Post}
			r.Raw = nil
			t.Save(r)
			return
		}
		m := unwrap(e.Message)
		if x.GetEditedMessage() != nil {
			m = unwrap(x.GetEditedMessage())
		}
		next := *r.Msg
		if !a.fill(&next, m) {
			return
		}
		next.Edited = true
		r.Msg = &next
		r.Raw, _ = proto.Marshal(m)
		t.Save(r)
	})
}
