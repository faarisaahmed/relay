package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"slices"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/types"
	"google.golang.org/protobuf/proto"
)

// SendReq describes an outgoing message. The phone chooses the message id,
// so a retry after a lost reply can never send the same thing twice.
type SendReq struct {
	Chat     string       `json:"chat"`
	ID       string       `json:"id"`
	Text     string       `json:"text"`
	Mentions []string     `json:"mentions"`
	Quote    *Ref         `json:"quote"`
	Forward  *Ref         `json:"forward"`
	Plain    bool         `json:"plain"` // resend without the "forwarded" label, for stickers
	Link     string       `json:"link"`  // attach the preview fetched for this address
	Poll     *Poll        `json:"poll"`
	Location *Location    `json:"location"`
	Contact  *ContactCard `json:"contact"`

	Kind  string `json:"kind"` // for uploads: image, video, gif, voice, audio, document, sticker
	Name  string `json:"name"`
	Mime  string `json:"mime"`
	Color uint32 `json:"color"` // background of a text status, ARGB

	Everyone bool   `json:"everyone"` // mention the whole group
	Once     bool   `json:"once"`     // can only be opened one time
	Event    *Event `json:"event"`
	At       int64  `json:"at"` // send later, ms

	file   string
	handle string // how WhatsApp refers to a channel upload
}

type Ref struct {
	Chat string `json:"chat"`
	ID   string `json:"id"`
}

var errOffline = errors.New("the Mac isn't connected to WhatsApp right now")

// online waits briefly for the connection, to ride out a reconnect.
func (a *App) online(ctx context.Context) (*whatsmeow.Client, error) {
	for range 40 {
		if cli := a.client(); cli != nil && cli.IsLoggedIn() {
			return cli, nil
		} else if a.State().WA == "unlinked" {
			return nil, errors.New("WhatsApp isn't linked to the Mac yet")
		}
		sleep(ctx, 500*time.Millisecond)
		if ctx.Err() != nil {
			break
		}
	}
	return nil, errOffline
}

func parseChat(s string) (types.JID, error) {
	s, _, _ = strings.Cut(s, "/") // a thread is sent to its group
	jid, err := types.ParseJID(s)
	if err != nil || jid.User == "" {
		return jid, fmt.Errorf("bad chat id %q", s)
	}
	return jid, nil
}

func (a *App) Send(ctx context.Context, q *SendReq) (*Message, error) {
	to, err := parseChat(q.Chat)
	if err != nil {
		return nil, err
	}
	if len(q.ID) < 8 || len(q.ID) > 64 {
		return nil, errors.New("message id missing")
	}
	if _, busy := a.inflight.LoadOrStore(q.ID, true); busy {
		return nil, errors.New("already sending")
	}
	defer a.inflight.Delete(q.ID)

	var msg *waE2E.Message
	if old, err := a.store.Get(q.Chat, q.ID); err == nil {
		if old.Msg.Status > StatusPending {
			return old.Msg, nil // the first attempt got through after all
		}
		if len(old.Raw) > 0 {
			msg = &waE2E.Message{}
			if err = proto.Unmarshal(old.Raw, msg); err != nil {
				return nil, err
			}
		}
	}
	if q.Chat == statusChat && (q.Quote != nil || q.Poll != nil || q.Location != nil || q.Contact != nil || !slices.Contains([]string{"", "image", "video", "gif", "voice"}, q.Kind)) {
		return nil, errors.New("a status can be text, a photo, a video or a voice message")
	}
	if c := a.store.Chat(q.Chat); isChannel(q.Chat) && (c == nil || c.ReadOnly) {
		return nil, errors.New("only this channel's admins can post")
	}
	if c := a.store.Chat(q.Chat); c != nil && c.Community {
		return nil, errors.New("a community has no chat of its own; use one of its groups")
	}
	if isThread(q.Chat) && (q.Kind != "" || q.Poll != nil || q.Event != nil || q.Location != nil || q.Contact != nil || q.Forward != nil) {
		return nil, errors.New("replies to an announcement can only be text")
	}
	if q.Once && !slices.Contains([]string{"image", "video", "voice"}, q.Kind) {
		return nil, errors.New("only photos, videos and voice messages can be view-once")
	}
	if a.demo {
		return a.demoSend(q)
	}
	cli, err := a.online(ctx)
	if err != nil {
		return nil, err
	}
	if msg == nil {
		if msg, err = a.build(ctx, cli, q); err != nil {
			return nil, err
		}
	}
	out := &Message{ID: q.ID, Chat: q.Chat, Sender: a.me(), FromMe: true, TS: nowMS(), Status: StatusPending}
	if !a.fill(out, msg) {
		return nil, errors.New("nothing to send")
	}
	if exp := int64(contextOf(unwrap(msg)).GetExpiration()); exp > 0 {
		out.Expires = out.TS + exp*1000
	}
	raw, _ := proto.Marshal(msg)
	a.update(false, func(t *Tx) {
		row := &Row{Msg: out, SenderRaw: a.me(), ChatRaw: to.String(), Raw: raw}
		if old := t.Get(q.Chat, q.ID); old != nil {
			if q.Chat != statusChat { // a status counts from when it's really out
				out.TS = old.Msg.TS
			}
			t.Save(row)
			return
		}
		t.Insert(row)
		if isThread(q.Chat) {
			countReplies(t, q.Chat)
		} else if q.Chat != statusChat && !isChannel(q.Chat) {
			c := t.Chat(q.Chat)
			c.Unread, c.MarkedUnread, c.Mentioned, c.ReadTS = 0, false, false, max(c.ReadTS, out.TS)
		}
	})
	extra := whatsmeow.SendRequestExtra{ID: q.ID, MediaHandle: q.handle}
	if out.ViewOnce {
		extra.AdditionalNodes = &[]waBinary.Node{{Tag: "meta", Attrs: waBinary.Attrs{"view_once": "true"}}}
	}
	if isThread(q.Chat) {
		msg, err = a.asReply(ctx, cli, q.Chat, msg)
	}
	if err == nil {
		err = a.post(ctx, cli, to, msg, extra)
	}
	a.update(false, func(t *Tx) {
		if r := t.Get(q.Chat, q.ID); r != nil {
			if err != nil {
				r.Msg.Status = StatusFailed
			} else {
				r.Msg.Status = max(r.Msg.Status, StatusSent) // a receipt may have beaten us here
				if r.Msg.ViewOnce {
					a.forgetOnce(r)
				}
			}
			t.Save(r)
			out = r.Msg
		}
	})
	return out, err
}

// build turns a request into the protobuf WhatsApp expects.
func (a *App) build(ctx context.Context, cli *whatsmeow.Client, q *SendReq) (*waE2E.Message, error) {
	ci := &waE2E.ContextInfo{}
	chat := a.store.Chat(q.Chat)
	if chat != nil && chat.Ephemeral > 0 {
		ci.Expiration = proto.Uint32(chat.Ephemeral)
	}
	if q.Forward != nil {
		m, err := a.buildForward(ctx, cli, q, ci)
		if err == nil && isChannel(q.Chat) {
			m = openMedia(m)
		}
		return m, err
	}
	if q.Quote != nil {
		r, err := a.store.Get(q.Quote.Chat, q.Quote.ID)
		if err != nil {
			return nil, errors.New("the message you're replying to is gone")
		}
		quoted := &waE2E.Message{}
		if len(r.Raw) > 0 {
			_ = proto.Unmarshal(r.Raw, quoted)
		}
		if c := contextOf(quoted); c != nil {
			proto.Reset(c) // quotes don't nest
		}
		ci.StanzaID, ci.Participant, ci.QuotedMessage = proto.String(r.Msg.ID), proto.String(r.SenderRaw), quoted
		if q.Quote.Chat != q.Chat {
			ci.RemoteJID = proto.String(q.Quote.Chat)
		}
	}
	text := q.Text
	if len(q.Mentions) > 0 {
		g := a.store.Group(q.Chat)
		for _, m := range q.Mentions {
			jid, err := types.ParseJID(m)
			if err != nil {
				continue
			}
			if g != nil && g.LID && jid.Server == types.DefaultUserServer {
				if lid, err := cli.Store.LIDs.GetLIDForPN(ctx, jid); err == nil && !lid.IsEmpty() {
					text = strings.ReplaceAll(text, "@"+jid.User, "@"+lid.User)
					jid = lid.ToNonAD()
				}
			}
			ci.MentionedJID = append(ci.MentionedJID, jid.String())
		}
	}
	if q.Everyone {
		ci.NonJIDMentions = proto.Uint32(1)
	}
	switch {
	case q.file != "":
		m, err := a.buildMedia(ctx, cli, q, text, ci)
		if err == nil && q.Once {
			m = onceOnly(m)
		}
		if err == nil && isChannel(q.Chat) {
			m = openMedia(m)
		}
		return m, err
	case q.Poll != nil:
		var names []string
		for _, o := range q.Poll.Options {
			names = append(names, o.Name)
		}
		if len(names) < 2 {
			return nil, errors.New("a poll needs at least two options")
		}
		m := cli.BuildPollCreation(q.Poll.Name, names, pick(q.Poll.Multi, 0, 1))
		if p := pollOf(m); p != nil {
			p.ContextInfo = ci
			if q.Poll.End > nowMS() {
				p.EndTime = proto.Int64(q.Poll.End / 1000)
			}
			if q.Poll.Open {
				p.AllowAddOption = proto.Bool(true)
			}
			if q.Poll.Hide {
				p.HideParticipantName = proto.Bool(true)
			}
		}
		return m, nil
	case q.Event != nil:
		return buildEvent(q.Event, ci)
	case q.Location != nil:
		return &waE2E.Message{LocationMessage: &waE2E.LocationMessage{DegreesLatitude: &q.Location.Lat, DegreesLongitude: &q.Location.Lng,
			Name: opt(q.Location.Name), Address: opt(q.Location.Addr), ContextInfo: ci}}, nil
	case q.Contact != nil:
		return &waE2E.Message{ContactMessage: &waE2E.ContactMessage{DisplayName: &q.Contact.Name, Vcard: &q.Contact.VCard, ContextInfo: ci}}, nil
	}
	if strings.TrimSpace(text) == "" {
		return nil, errors.New("empty message")
	}
	x := &waE2E.ExtendedTextMessage{Text: &text, ContextInfo: ci}
	if q.Chat == statusChat {
		back := q.Color
		if back == 0 {
			back = 0xFF1F6F5C
		}
		x.BackgroundArgb, x.TextArgb = proto.Uint32(back|0xFF000000), proto.Uint32(0xFFFFFFFF)
		return &waE2E.Message{ExtendedTextMessage: x}, nil
	}
	if l, ok := a.previews.Load(q.Link); ok && q.Link != "" {
		l := l.(*Link)
		x.MatchedText, x.Title, x.Description, x.JPEGThumbnail = &l.URL, opt(l.Title), opt(l.Desc), l.Thumb
	}
	if x.MatchedText == nil && proto.Size(ci) == 0 {
		return &waE2E.Message{Conversation: &text}, nil
	}
	return &waE2E.Message{ExtendedTextMessage: x}, nil
}

func opt(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

// buildForward reuses the original attachment, so nothing is re-uploaded.
func (a *App) buildForward(ctx context.Context, cli *whatsmeow.Client, q *SendReq, ci *waE2E.ContextInfo) (*waE2E.Message, error) {
	r, err := a.store.Get(q.Forward.Chat, q.Forward.ID)
	if err != nil || len(r.Raw) == 0 || r.Msg.ViewOnce {
		return nil, errors.New("this message can't be forwarded")
	}
	m := &waE2E.Message{}
	if err = proto.Unmarshal(r.Raw, m); err != nil {
		return nil, err
	}
	m = unwrap(m)
	m.MessageContextInfo = nil
	if t := m.GetConversation(); t != "" {
		m = &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: &t}}
	}
	if !q.Plain {
		score := contextOf(m).GetForwardingScore() + 1
		ci.IsForwarded, ci.ForwardingScore = proto.Bool(true), &score
	}
	// Attachments aren't encrypted in channels but are everywhere else, so
	// crossing over needs a fresh upload.
	if x := r.Msg.Media; x != nil && isChannel(q.Chat) != isChannel(q.Forward.Chat) {
		path, mime, err := a.Media(ctx, q.Forward.Chat, q.Forward.ID, false)
		if err != nil {
			return nil, err
		}
		q.file, q.Mime, q.Name, q.Kind = path, mime, x.File, r.Msg.Kind
		if q.Kind == "ptv" || x.Gif {
			q.Kind = pick(x.Gif, "gif", "video")
		}
		return a.buildMedia(ctx, cli, q, r.Msg.Text, ci)
	}
	setContext(m, ci)
	return m, nil
}

func setContext(m *waE2E.Message, ci *waE2E.ContextInfo) {
	switch {
	case m.ExtendedTextMessage != nil:
		m.ExtendedTextMessage.ContextInfo = ci
	case m.ImageMessage != nil:
		m.ImageMessage.ContextInfo = ci
	case m.VideoMessage != nil:
		m.VideoMessage.ContextInfo = ci
	case m.PtvMessage != nil:
		m.PtvMessage.ContextInfo = ci
	case m.AudioMessage != nil:
		m.AudioMessage.ContextInfo = ci
	case m.DocumentMessage != nil:
		m.DocumentMessage.ContextInfo = ci
	case m.StickerMessage != nil:
		m.StickerMessage.ContextInfo = ci
	case m.LocationMessage != nil:
		m.LocationMessage.ContextInfo = ci
	case m.ContactMessage != nil:
		m.ContactMessage.ContextInfo = ci
	case m.ContactsArrayMessage != nil:
		m.ContactsArrayMessage.ContextInfo = ci
	}
}

func (a *App) buildMedia(ctx context.Context, cli *whatsmeow.Client, q *SendReq, caption string, ci *waE2E.ContextInfo) (*waE2E.Message, error) {
	f, err := prepare(ctx, q)
	if err != nil {
		return nil, err
	}
	defer f.cleanup()
	in, err := os.Open(f.path)
	if err != nil {
		return nil, err
	}
	defer in.Close()
	tmp, err := os.CreateTemp(a.path("tmp"), "enc-")
	if err != nil {
		return nil, err
	}
	defer func() { tmp.Close(); os.Remove(tmp.Name()) }()
	kind := map[string]whatsmeow.MediaType{"image": whatsmeow.MediaImage, "sticker": whatsmeow.MediaImage, "video": whatsmeow.MediaVideo, "gif": whatsmeow.MediaVideo,
		"voice": whatsmeow.MediaAudio, "audio": whatsmeow.MediaAudio}[q.Kind]
	if kind == "" {
		kind = whatsmeow.MediaDocument
	}
	var up whatsmeow.UploadResponse
	if isChannel(q.Chat) {
		up, err = cli.UploadNewsletterReader(ctx, in, kind)
		q.handle = up.Handle
	} else {
		up, err = cli.UploadReader(ctx, in, tmp, kind)
	}
	if err != nil {
		return nil, fmt.Errorf("upload: %w", err)
	}
	a.keepCopy(q.Chat, q.ID, f.path, f.mime) // so it opens instantly later
	now := time.Now().Unix()
	w, h, secs := uint32(f.w), uint32(f.h), uint32(f.secs)
	switch q.Kind {
	case "image":
		return &waE2E.Message{ImageMessage: &waE2E.ImageMessage{URL: &up.URL, DirectPath: &up.DirectPath, MediaKey: up.MediaKey, FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: &up.FileLength, MediaKeyTimestamp: &now,
			Mimetype: &f.mime, Caption: opt(caption), Width: &w, Height: &h, JPEGThumbnail: f.thumb, ContextInfo: ci}}, nil
	case "sticker":
		return &waE2E.Message{StickerMessage: &waE2E.StickerMessage{URL: &up.URL, DirectPath: &up.DirectPath, MediaKey: up.MediaKey, FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: &up.FileLength, MediaKeyTimestamp: &now,
			Mimetype: &f.mime, Width: &w, Height: &h, ContextInfo: ci}}, nil
	case "video", "gif":
		return &waE2E.Message{VideoMessage: &waE2E.VideoMessage{URL: &up.URL, DirectPath: &up.DirectPath, MediaKey: up.MediaKey, FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: &up.FileLength, MediaKeyTimestamp: &now,
			Mimetype: &f.mime, Caption: opt(caption), Width: &w, Height: &h, Seconds: &secs, GifPlayback: proto.Bool(q.Kind == "gif"), JPEGThumbnail: f.thumb, StreamingSidecar: up.StreamingSidecar, ContextInfo: ci}}, nil
	case "voice", "audio":
		return &waE2E.Message{AudioMessage: &waE2E.AudioMessage{URL: &up.URL, DirectPath: &up.DirectPath, MediaKey: up.MediaKey, FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: &up.FileLength, MediaKeyTimestamp: &now,
			Mimetype: &f.mime, Seconds: &secs, PTT: proto.Bool(q.Kind == "voice"), Waveform: f.wave, StreamingSidecar: up.StreamingSidecar, ContextInfo: ci}}, nil
	}
	doc := &waE2E.DocumentMessage{URL: &up.URL, DirectPath: &up.DirectPath, MediaKey: up.MediaKey, FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: &up.FileLength, MediaKeyTimestamp: &now,
		Mimetype: &f.mime, FileName: &q.Name, Title: &q.Name, Caption: opt(caption), JPEGThumbnail: f.thumb, ContextInfo: ci}
	if caption == "" {
		return &waE2E.Message{DocumentMessage: doc}, nil
	}
	return &waE2E.Message{DocumentWithCaptionMessage: &waE2E.FutureProofMessage{Message: &waE2E.Message{DocumentMessage: doc}}}, nil
}

// ---- acting on existing messages ----

func (a *App) row(chat, id string) (*Row, types.JID, error) {
	jid, err := parseChat(chat)
	if err != nil {
		return nil, jid, err
	}
	r, err := a.store.Get(chat, id)
	if err != nil {
		return nil, jid, errors.New("that message is no longer here")
	}
	return r, jid, nil
}

func (r *Row) sender() types.JID {
	j, _ := types.ParseJID(r.SenderRaw)
	return j
}

func (a *App) React(ctx context.Context, chat, id, emoji string) error {
	r, jid, err := a.row(chat, id)
	if err != nil {
		return err
	}
	if isChannel(chat) {
		return a.reactToPost(ctx, r, emoji)
	}
	if !a.demo {
		cli, err := a.online(ctx)
		if err != nil {
			return err
		}
		if _, err = cli.SendMessage(ctx, jid, a.buildReaction(ctx, cli, r, jid, emoji)); err != nil {
			return err
		}
	}
	a.update(false, func(t *Tx) { a.react(t, chat, a.me(), id, emoji, nowMS()) })
	return nil
}

func (a *App) Edit(ctx context.Context, chat, id, text string, mentions []string) error {
	r, jid, err := a.row(chat, id)
	if err != nil {
		return err
	}
	if r.Msg.Poll != nil || r.Msg.Event != nil || isThread(r.Msg.Chat) {
		return errors.New("this kind of message can't be edited")
	}
	if !r.Msg.FromMe || r.Msg.Revoked {
		return errors.New("you can only edit your own messages")
	}
	if time.Since(time.UnixMilli(r.Msg.TS)) > whatsmeow.EditWindow {
		return errors.New("WhatsApp only allows edits for a short time after sending")
	}
	content := &waE2E.Message{}
	if r.Msg.Kind != "text" && len(r.Raw) > 0 { // caption edit: resend the attachment details
		_ = proto.Unmarshal(r.Raw, content)
		switch {
		case content.ImageMessage != nil:
			content.ImageMessage.Caption = &text
		case content.VideoMessage != nil:
			content.VideoMessage.Caption = &text
		case content.DocumentMessage != nil:
			content.DocumentMessage.Caption = &text
		default:
			return errors.New("this kind of message can't be edited")
		}
	} else {
		content.ExtendedTextMessage = &waE2E.ExtendedTextMessage{Text: &text, ContextInfo: &waE2E.ContextInfo{MentionedJID: mentions}}
	}
	if !a.demo {
		cli, err := a.online(ctx)
		if err != nil {
			return err
		}
		if _, err = cli.SendMessage(ctx, jid, cli.BuildEdit(jid, id, content)); err != nil {
			return err
		}
	}
	a.update(false, func(t *Tx) { a.edit(t, chat, a.me(), id, content) })
	return nil
}

// Delete removes a message for everyone, or only on your own devices.
func (a *App) Delete(ctx context.Context, chat, id string, everyone bool) error {
	r, jid, err := a.row(chat, id)
	if err != nil {
		return err
	}
	if !a.demo && r.Msg.Kind != "system" && r.Msg.Status != StatusFailed {
		cli, err := a.online(ctx)
		if err != nil {
			return err
		}
		if everyone {
			sender := types.EmptyJID
			if !r.Msg.FromMe {
				sender = r.sender()
			}
			err = a.post(ctx, cli, jid, cli.BuildRevoke(jid, sender, id), whatsmeow.SendRequestExtra{})
		} else {
			who := "0"
			if jid.Server == types.GroupServer && !r.Msg.FromMe {
				who = r.SenderRaw
			}
			err = cli.SendAppState(ctx, appstate.PatchInfo{Type: appstate.WAPatchRegularHigh, Mutations: []appstate.MutationInfo{{
				Index: []string{appstate.IndexDeleteMessageForMe, r.ChatRaw, id, pick(r.Msg.FromMe, "1", "0"), who}, Version: 3,
				Value: &waSyncAction.SyncActionValue{DeleteMessageForMeAction: &waSyncAction.DeleteMessageForMeAction{DeleteMedia: proto.Bool(true), MessageTimestamp: proto.Int64(r.Msg.TS / 1000)}},
			}}})
		}
		if err != nil {
			return err
		}
	}
	a.update(false, func(t *Tx) {
		if everyone && r.Msg.Status != StatusFailed {
			a.revoke(t, chat, r.Msg.Sender, id)
		} else {
			t.Remove(chat, id)
		}
		t.leaked = true // you wanted it gone, so backups forget it too
	})
	return nil
}

func (a *App) Star(ctx context.Context, chat, id string, on bool) error {
	r, _, err := a.row(chat, id)
	if err != nil {
		return err
	}
	if !a.demo {
		cli, err := a.online(ctx)
		if err != nil {
			return err
		}
		target, _ := types.ParseJID(r.ChatRaw)
		if err = cli.SendAppState(ctx, appstate.BuildStar(target, r.sender(), id, r.Msg.FromMe, on)); err != nil {
			return err
		}
	}
	a.update(false, func(t *Tx) {
		if r := t.Get(chat, id); r != nil {
			r.Msg.Starred = on
			t.Save(r)
		}
	})
	return nil
}

func (a *App) Vote(ctx context.Context, chat, id string, options []string) error {
	r, jid, err := a.row(chat, id)
	if err != nil {
		return err
	}
	if !a.demo {
		cli, err := a.online(ctx)
		if err != nil {
			return err
		}
		m, err := cli.BuildPollVote(ctx, r.info(), options)
		if err != nil {
			return err
		}
		if _, err = cli.SendMessage(ctx, jid, m); err != nil {
			return err
		}
	}
	a.update(false, func(t *Tx) { a.vote(t, chat, a.me(), id, whatsmeow.HashPollOptions(options)) })
	return nil
}

// ---- chats ----

// lastRef identifies a chat's newest message the way WhatsApp's own settings
// sync wants it, along with the address form that chat currently uses.
func (a *App) lastRef(chat string) (types.JID, time.Time, *waCommon.MessageKey) {
	target, _ := types.ParseJID(chat)
	page, err := a.store.Page(chat, 0, 1)
	if err != nil || len(page) == 0 {
		return target, time.Now(), nil
	}
	r, err := a.store.Get(chat, page[0].ID)
	if err != nil || r.Msg.Kind == "system" {
		return target, time.UnixMilli(page[0].TS), nil
	}
	if raw, err := types.ParseJID(r.ChatRaw); err == nil && !raw.IsEmpty() {
		target = raw
	}
	key := &waCommon.MessageKey{RemoteJID: proto.String(target.String()), FromMe: &r.Msg.FromMe, ID: &r.Msg.ID}
	if target.Server == types.GroupServer && !r.Msg.FromMe {
		key.Participant = &r.SenderRaw
	}
	return target, time.UnixMilli(r.Msg.TS), key
}

// MarkRead sends read receipts for everything unread in a chat. A quiet one
// only reaches your own devices.
func (a *App) MarkRead(ctx context.Context, chat string, quiet bool) error {
	c := a.store.Chat(chat)
	if c == nil || c.Community || (c.Unread == 0 && !c.MarkedUnread) {
		return nil
	}
	rows, err := a.store.UnreadRows(chat, c.ReadTS)
	if err != nil {
		return err
	}
	wasMarked := c.MarkedUnread
	last := c.TS
	if len(rows) > 0 {
		last = max(last, rows[0].Msg.TS)
	}
	a.update(false, func(t *Tx) {
		c := t.Chat(chat)
		c.ReadTS, c.MarkedUnread = max(c.ReadTS, last), false
		t.CountUnread(c) // anything that arrived meanwhile stays unread
	})
	if a.demo {
		return nil
	}
	cli, err := a.online(ctx)
	if err != nil {
		return err
	}
	if isChannel(chat) {
		if !quiet {
			a.viewPosts(cli, chat, rows)
		}
		return nil
	}
	type key struct{ chat, sender string }
	groups := map[key][]string{}
	for _, r := range rows {
		if r.SenderRaw != "" {
			k := key{r.ChatRaw, r.SenderRaw}
			groups[k] = append(groups[k], r.Msg.ID)
		}
	}
	for k, ids := range groups {
		cj, _ := types.ParseJID(k.chat)
		sj, _ := types.ParseJID(k.sender)
		if err = cli.MarkRead(ctx, ids, time.Now(), cj, sj, pick(quiet, types.ReceiptTypeReadSelf, types.ReceiptTypeRead)); err != nil {
			return err
		}
	}
	if wasMarked {
		target, ts, key := a.lastRef(chat)
		return cli.SendAppState(ctx, appstate.BuildMarkChatAsRead(target, true, ts, key))
	}
	return nil
}

// Played tells the sender a voice message was listened to.
func (a *App) Played(ctx context.Context, chat, id string) error {
	r, _, err := a.row(chat, id)
	if err != nil || r.Msg.FromMe || a.demo {
		return err
	}
	cli, err := a.online(ctx)
	if err != nil {
		return err
	}
	cj, _ := types.ParseJID(r.ChatRaw)
	return cli.MarkRead(ctx, []string{id}, time.Now(), cj, r.sender(), types.ReceiptTypePlayed)
}

func (a *App) SeenStatus(ctx context.Context, id string) error {
	r, _, err := a.row(statusChat, id)
	if err != nil || r.Msg.FromMe || a.demo {
		return err
	}
	cli, err := a.online(ctx)
	if err != nil {
		return err
	}
	return cli.MarkRead(ctx, []string{id}, time.Now(), types.StatusBroadcastJID, r.sender())
}

// ChatAction changes a chat setting here and on your other devices.
func (a *App) ChatAction(ctx context.Context, chat, action string, value int64) error {
	if isChannel(chat) {
		return a.channelAction(ctx, chat, action, value != 0)
	}
	jid, err := parseChat(chat)
	if err != nil {
		return err
	}
	if action == "lock" { // only Relay knows about this one
		a.update(false, func(t *Tx) { t.Chat(chat).Private = value != 0 })
		return nil
	}
	if action == "highlights" { // so is this
		a.update(false, func(t *Tx) { t.Chat(chat).Highlights = value != 0 })
		return nil
	}
	target, ts, key := a.lastRef(chat)
	var patch *appstate.PatchInfo
	set := func(p appstate.PatchInfo) { patch = &p }
	var local func(*Tx)
	edit := func(f func(*Chat)) { local = func(t *Tx) { f(t.Chat(chat)) } }
	on := value != 0
	switch action {
	case "pin":
		set(appstate.BuildPin(target, on))
		edit(func(c *Chat) { c.Pinned = pick(on, nowMS(), 0) })
	case "archive":
		set(appstate.BuildArchive(target, on, ts, key))
		edit(func(c *Chat) {
			if c.Archived = on; on {
				c.Pinned = 0
			}
		})
	case "mute": // value: 0 off, -1 forever, otherwise the end time in ms
		var end *int64
		if value > 0 {
			end = &value
		}
		set(appstate.BuildMuteAbs(target, on, end))
		edit(func(c *Chat) { c.MutedUntil = value })
	case "unread":
		set(appstate.BuildMarkChatAsRead(target, false, ts, key))
		edit(func(c *Chat) { c.MarkedUnread = true })
	case "delete":
		set(appstate.BuildDeleteChat(target, ts, key, true))
		local = func(t *Tx) { t.Clear(chat, false); t.leaked = true }
	case "ephemeral":
		edit(func(c *Chat) { c.Ephemeral = uint32(value) })
	default:
		return fmt.Errorf("unknown action %q", action)
	}
	if !a.demo {
		cli, err := a.online(ctx)
		if err != nil {
			return err
		}
		if patch != nil {
			err = cli.SendAppState(ctx, *patch)
		} else {
			err = cli.SetDisappearingTimer(ctx, jid, time.Duration(value)*time.Second, time.Now())
		}
		if err != nil {
			return err
		}
	}
	a.update(false, local)
	return nil
}

// LoadOlder asks the phone for messages from before this Mac was linked, and
// waits for them to arrive.
func (a *App) LoadOlder(ctx context.Context, chat string) error {
	if a.demo {
		return nil
	}
	cli, err := a.online(ctx)
	if err != nil {
		return err
	}
	if isChannel(chat) {
		return a.olderPosts(ctx, cli, chat)
	}
	var oldest *Message
	list, err := queryMessages(a.store.db, `SELECT doc FROM messages WHERE chat=? AND kind<>'system' ORDER BY ts LIMIT 1`, chat)
	if err != nil {
		return err
	}
	if len(list) == 0 {
		return errors.New("no messages to go back from")
	}
	oldest = list[0]
	r, err := a.store.Get(chat, oldest.ID)
	if err != nil {
		return err
	}
	raw, _ := types.ParseJID(r.ChatRaw)
	info := &types.MessageInfo{ID: oldest.ID, Timestamp: time.UnixMilli(oldest.TS), MessageSource: types.MessageSource{Chat: raw, IsFromMe: oldest.FromMe}}
	done, busy := a.older.LoadOrStore(chat, make(chan struct{}))
	if !busy {
		if _, err = cli.SendPeerMessage(ctx, cli.BuildHistorySyncRequest(info, 50)); err != nil {
			a.olderDone(chat)
			return err
		}
	}
	select {
	case <-done.(chan struct{}):
		return nil
	case <-ctx.Done():
	case <-time.After(20 * time.Second):
		a.older.Delete(chat)
	}
	return errors.New("your phone didn't answer; open WhatsApp on it and try again")
}

func (a *App) olderDone(chat string) {
	if ch, ok := a.older.LoadAndDelete(chat); ok {
		close(ch.(chan struct{}))
	}
}

// ---- groups and people ----

type GroupReq struct {
	JID     string   `json:"jid"`
	Parent  string   `json:"parent"` // the community to act in
	Action  string   `json:"action"`
	Name    string   `json:"name"`
	Members []string `json:"members"`
	On      bool     `json:"on"`
}

func (a *App) GroupAction(ctx context.Context, q *GroupReq) (any, error) {
	if a.demo {
		return a.demoGroup(q)
	}
	cli, err := a.online(ctx)
	if err != nil {
		return nil, err
	}
	var members []types.JID
	for _, m := range q.Members {
		j, err := parseChat(m)
		if err != nil {
			return nil, err
		}
		members = append(members, j)
	}
	if done, v, err := a.communityAction(ctx, cli, q, members); done {
		return v, err
	}
	if q.Action == "create" {
		req := whatsmeow.ReqCreateGroup{Name: q.Name, Participants: members}
		if q.Parent != "" {
			if req.LinkedParentJID, err = parseChat(q.Parent); err != nil {
				return nil, err
			}
		}
		g, err := cli.CreateGroup(ctx, req)
		if err != nil {
			return nil, err
		}
		a.setGroup(g)
		return a.store.Chat(g.JID.String()), nil
	}
	if q.Action == "join" {
		jid, err := cli.JoinGroupWithLink(ctx, q.Name)
		return map[string]string{"jid": jid.String()}, err
	}
	jid, err := parseChat(q.JID)
	if err != nil {
		return nil, err
	}
	switch q.Action {
	case "name":
		err = cli.SetGroupName(ctx, jid, q.Name)
	case "topic":
		err = cli.SetGroupTopic(ctx, jid, "", "", q.Name)
	case "announce":
		err = cli.SetGroupAnnounce(ctx, jid, q.On)
	case "locked":
		err = cli.SetGroupLocked(ctx, jid, q.On)
	case "approval":
		err = cli.SetGroupJoinApprovalMode(ctx, jid, q.On)
	case "addall":
		err = cli.SetGroupMemberAddMode(ctx, jid, pick(q.On, types.GroupMemberAddModeAllMember, types.GroupMemberAddModeAdmin))
	case "requests":
		return a.joinRequests(ctx, cli, jid)
	case "approve", "reject":
		if _, err = cli.UpdateGroupRequestParticipants(ctx, jid, members, whatsmeow.ParticipantRequestChange(q.Action)); err != nil {
			return nil, err
		}
		return a.joinRequests(ctx, cli, jid)
	case "tag":
		return a.setMyTag(ctx, cli, jid, q.Name)
	case "add", "remove", "promote", "demote":
		var res []types.GroupParticipant
		res, err = cli.UpdateGroupParticipants(ctx, jid, members, whatsmeow.ParticipantChange(q.Action))
		if err == nil {
			for _, p := range res {
				if p.Error == 403 {
					err = errors.New("their privacy settings don't allow being added; send them the invite link instead")
				} else if p.Error != 0 && p.Error != 200 && p.Error != 409 {
					err = fmt.Errorf("WhatsApp refused the change (code %d)", p.Error)
				}
			}
		}
	case "invite":
		link, err := cli.GetGroupInviteLink(ctx, jid, q.On)
		return map[string]string{"link": link}, err
	case "leave":
		if err = cli.LeaveGroup(ctx, jid); err == nil {
			a.update(false, func(t *Tx) { t.Chat(q.JID).ReadOnly = true })
		}
		return nil, err
	default:
		return nil, fmt.Errorf("unknown action %q", q.Action)
	}
	if err != nil {
		return nil, err
	}
	if g, err := cli.GetGroupInfo(ctx, jid); err == nil {
		a.setGroup(g)
	}
	return a.store.Group(q.JID), nil
}

type Person struct {
	JID     string   `json:"jid"`
	About   string   `json:"about,omitempty"`
	Blocked bool     `json:"blocked,omitempty"`
	Groups  []string `json:"groups,omitempty"`
}

func (a *App) Person(ctx context.Context, jid string) (*Person, error) {
	p := &Person{JID: jid}
	a.store.mu.RLock()
	for _, g := range a.store.groups {
		if slices.ContainsFunc(g.Members, func(m Member) bool { return m.JID == jid }) {
			p.Groups = append(p.Groups, g.JID)
		}
	}
	a.store.mu.RUnlock()
	if a.demo {
		p.About = "Hey there! I am using WhatsApp."
		return p, nil
	}
	j, err := parseChat(jid)
	if err != nil {
		return nil, err
	}
	cli, err := a.online(ctx)
	if err != nil {
		return nil, err
	}
	if info, err := cli.GetUserInfo(ctx, []types.JID{j}); err == nil {
		for _, u := range info {
			p.About = u.Status
		}
	}
	if bl, err := cli.GetBlocklist(ctx, ""); err == nil {
		p.Blocked = slices.ContainsFunc(bl.LIDs(), func(b types.JID) bool { return a.canonJID(b) == jid })
	}
	return p, nil
}

// Lookup checks whether a phone number is on WhatsApp.
func (a *App) Lookup(ctx context.Context, phone string) (string, error) {
	digits := strings.Map(func(r rune) rune {
		if r >= '0' && r <= '9' {
			return r
		}
		return -1
	}, phone)
	if len(digits) < 7 {
		return "", errors.New("enter the full number, including the country code")
	}
	if a.demo {
		return digits + "@s.whatsapp.net", nil
	}
	cli, err := a.online(ctx)
	if err != nil {
		return "", err
	}
	res, err := cli.IsOnWhatsApp(ctx, []string{"+" + digits})
	if err != nil {
		return "", err
	}
	if len(res) == 0 || !res[0].IsIn {
		return "", errors.New("that number isn't on WhatsApp")
	}
	a.learn(res[0].JID, res[0].PhoneNumber)
	return a.canonJID(res[0].JID), nil
}
