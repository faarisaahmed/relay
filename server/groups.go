package main

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"os"
	"slices"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

// Communities, and what groups have beyond plain messages: threads under
// announcements, pins, events, tags, invitations and requests to join.

// ---- communities ----

type SubGroup struct {
	JID    string `json:"jid"`
	Name   string `json:"name"`
	Joined bool   `json:"joined,omitempty"`
	News   bool   `json:"news,omitempty"`
}

type CommunityInfo struct {
	*Group
	Admin  bool       `json:"admin,omitempty"`
	People int        `json:"people,omitempty"` // in any of its groups, 0 if unknown
	Groups []SubGroup `json:"groups"`
}

// Community lists a community's groups, including ones you haven't joined.
func (a *App) Community(ctx context.Context, jid string) (*CommunityInfo, error) {
	g := a.store.Group(jid)
	if g == nil || !g.Community {
		return nil, errors.New("you're not in this community")
	}
	out := &CommunityInfo{Group: g, Admin: g.admin(a.me())}
	a.store.mu.RLock()
	for _, x := range a.store.groups {
		if c := a.store.chats[x.JID]; x.Parent == jid && c != nil {
			out.Groups = append(out.Groups, SubGroup{x.JID, x.Name, !c.ReadOnly || x.News || slices.ContainsFunc(x.Members, func(m Member) bool { return m.JID == a.me() }), x.News})
		}
	}
	a.store.mu.RUnlock()
	if a.demo {
		out.Groups = append(out.Groups, demoSubGroups(out)...)
		out.People = 48
	} else if cli, err := a.online(ctx); err == nil { // what's already known is shown either way
		j, err := parseChat(jid)
		if err != nil {
			return nil, err
		}
		all, err := cli.GetSubGroups(ctx, j)
		if err != nil {
			a.log("community groups: %v", err)
		}
		for _, s := range all {
			if id := s.JID.String(); !slices.ContainsFunc(out.Groups, func(x SubGroup) bool { return x.JID == id }) {
				out.Groups = append(out.Groups, SubGroup{JID: id, Name: s.Name, News: s.IsDefaultSubGroup})
			}
		}
		if people, err := cli.GetLinkedGroupsParticipants(ctx, j); err == nil {
			out.People = len(people)
		}
	}
	slices.SortFunc(out.Groups, func(x, y SubGroup) int {
		rank := func(s SubGroup) int { return pick(s.News, 0, pick(s.Joined, 1, 2)) }
		if d := rank(x) - rank(y); d != 0 {
			return d
		}
		return strings.Compare(strings.ToLower(x.Name), strings.ToLower(y.Name))
	})
	return out, nil
}

func (g *Group) admin(who string) bool {
	return slices.ContainsFunc(g.Members, func(m Member) bool { return m.JID == who && m.Admin })
}

// communityAction handles what differs from an ordinary group.
func (a *App) communityAction(ctx context.Context, cli *whatsmeow.Client, q *GroupReq, members []types.JID) (bool, any, error) {
	if q.Action == "createcommunity" {
		req := whatsmeow.ReqCreateGroup{Name: q.Name}
		req.IsParent, req.DefaultMembershipApprovalMode = true, "request_required"
		g, err := cli.CreateGroup(ctx, req)
		if err != nil {
			return true, nil, err
		}
		if g.IsParent = true; g.Name == "" { // the reply can leave these out
			g.Name = q.Name
		}
		a.setGroup(g)
		go a.refreshGroups(cli) // its announcement group was made along with it
		return true, a.store.Chat(g.JID.String()), nil
	}
	if q.Parent != "" && slices.Contains([]string{"link", "unlink", "enter"}, q.Action) {
		parent, err := parseChat(q.Parent)
		if err != nil {
			return true, nil, err
		}
		child, err := parseChat(q.JID)
		if err != nil {
			return true, nil, err
		}
		switch q.Action {
		case "link":
			err = cli.LinkGroup(ctx, parent, child)
		case "unlink":
			err = cli.UnlinkGroup(ctx, parent, child)
		case "enter":
			var res *waBinary.Node
			res, err = cli.DangerousInternals().SendGroupIQ(ctx, "set", parent, waBinary.Node{Tag: "join_linked_group", Attrs: waBinary.Attrs{"jid": child, "type": "sub_group"}})
			if _, waiting := findTag(res, "membership_approval_request"); err == nil && waiting {
				return true, map[string]bool{"waiting": true}, nil
			}
		}
		if err != nil {
			return true, nil, err
		}
		a.refreshGroups(cli)
		return true, nil, nil
	}
	g := a.store.Group(q.JID)
	if g == nil || !g.Community {
		return false, nil, nil
	}
	jid, err := parseChat(q.JID)
	if err != nil {
		return true, nil, err
	}
	switch q.Action {
	case "leave": // leaves its groups as well
		if _, err = cli.DangerousInternals().SendGroupIQ(ctx, "set", types.GroupServerJID, waBinary.Node{Tag: "leave", Content: []waBinary.Node{{Tag: "linked_groups", Attrs: waBinary.Attrs{"parent_group_jid": jid}}}}); err != nil {
			return true, nil, err
		}
		a.update(false, func(t *Tx) {
			for _, c := range a.store.chats {
				if c.Parent == q.JID {
					t.Chat(c.JID).ReadOnly = true
				}
			}
			t.Clear(q.JID, false)
		})
		return true, nil, nil
	case "remove": // from the community and all of its groups
		var who []waBinary.Node
		for _, m := range members {
			who = append(who, waBinary.Node{Tag: "participant", Attrs: waBinary.Attrs{"jid": m}})
		}
		if _, err = cli.DangerousInternals().SendGroupIQ(ctx, "set", jid, waBinary.Node{Tag: "remove", Attrs: waBinary.Attrs{"linked_groups": "true"}, Content: who}); err != nil {
			return true, nil, err
		}
		if g, err := cli.GetGroupInfo(ctx, jid); err == nil {
			a.setGroup(g)
		}
		return true, a.store.Group(q.JID), nil
	}
	return false, nil, nil
}

func findTag(n *waBinary.Node, tag string) (*waBinary.Node, bool) {
	if n == nil {
		return nil, false
	}
	for _, c := range n.GetChildren() {
		if c.Tag == tag {
			return &c, true
		}
		if x, ok := findTag(&c, tag); ok {
			return x, true
		}
	}
	return nil, false
}

func (a *App) refreshGroups(cli *whatsmeow.Client) {
	list, err := cli.GetJoinedGroups(a.ctx)
	if err != nil {
		a.log("list groups: %v", err)
		return
	}
	a.setGroups(list)
	a.hub.Send(map[string]any{"t": "group"})
}

// dropLeft notices groups and communities left while this Mac was away.
func (a *App) dropLeft(joined []*types.GroupInfo) {
	if len(joined) == 0 {
		return
	}
	in := map[string]bool{}
	for _, g := range joined {
		in[g.JID.String()] = true
	}
	a.store.mu.RLock()
	var gone []*Chat
	for _, c := range a.store.chats {
		if c.Group && !in[c.JID] && (c.Community || !c.ReadOnly) && a.store.groups[c.JID] != nil {
			gone = append(gone, c)
		}
	}
	a.store.mu.RUnlock()
	if len(gone) == 0 {
		return
	}
	a.update(false, func(t *Tx) {
		for _, c := range gone {
			if c.Community {
				t.Clear(c.JID, false)
			} else {
				t.Chat(c.JID).ReadOnly = true
			}
		}
	})
}

// ---- tags ----

func keepTags(old, g *Group) {
	if old == nil {
		return
	}
	tags := map[string]string{}
	for _, m := range old.Members {
		if m.Tag != "" {
			tags[m.JID] = m.Tag
		}
	}
	for i := range g.Members {
		if g.Members[i].Tag == "" {
			g.Members[i].Tag = tags[g.Members[i].JID]
		}
	}
}

func setTag(t *Tx, chat, who, tag string) {
	g := t.Group(chat)
	if g == nil {
		return
	}
	if i := slices.IndexFunc(g.Members, func(m Member) bool { return m.JID == who }); i >= 0 && g.Members[i].Tag != tag {
		g.Members[i].Tag = tag
		t.SetGroup(g)
	}
}

func (a *App) setMyTag(ctx context.Context, cli *whatsmeow.Client, jid types.JID, tag string) (*Group, error) {
	tag = strings.TrimSpace(tag)
	if r := []rune(tag); len(r) > 30 {
		tag = string(r[:30])
	}
	m := &waE2E.Message{ProtocolMessage: &waE2E.ProtocolMessage{Type: waE2E.ProtocolMessage_GROUP_MEMBER_LABEL_CHANGE.Enum(),
		MemberLabel: &waE2E.MemberLabel{Label: &tag, LabelTimestamp: proto.Int64(time.Now().Unix())}}}
	meta := []waBinary.Node{{Tag: "meta", Attrs: waBinary.Attrs{"tag_reason": pick(tag == "", "user_delete", "user_update"), "appdata": "member_tag"}}}
	if _, err := cli.SendMessage(ctx, jid, m, whatsmeow.SendRequestExtra{AdditionalNodes: &meta}); err != nil {
		return nil, err
	}
	a.update(false, func(t *Tx) { setTag(t, jid.String(), a.me(), tag) })
	return a.store.Group(jid.String()), nil
}

// forMe says whether a message is meant for you in particular.
func (a *App) forMe(m *Message) bool {
	return m.Everyone || slices.Contains(m.Mentions, a.me()) || m.Quote != nil && m.Quote.Sender == a.me()
}

// ---- requests to join, and invitations ----

type JoinRequest struct {
	JID string `json:"jid"`
	At  int64  `json:"at,omitempty"`
}

func (a *App) joinRequests(ctx context.Context, cli *whatsmeow.Client, jid types.JID) ([]JoinRequest, error) {
	list, err := cli.GetGroupRequestParticipants(ctx, jid)
	if err != nil {
		return nil, err
	}
	out := []JoinRequest{}
	for _, p := range list {
		out = append(out, JoinRequest{a.canonJID(p.JID), p.RequestedAt.UnixMilli()})
	}
	return out, nil
}

type Invitation struct {
	JID       string `json:"jid"`
	Name      string `json:"name"`
	About     string `json:"about,omitempty"`
	People    int    `json:"people,omitempty"`
	Community bool   `json:"community,omitempty"`
	Approval  bool   `json:"approval,omitempty"`
	Joined    bool   `json:"joined,omitempty"`
}

func inviteCode(s string) string {
	s = strings.TrimSpace(s)
	for _, p := range []string{"https://", "http://", "chat.whatsapp.com/", "invite/"} {
		s = strings.TrimPrefix(s, p)
	}
	s, _, _ = strings.Cut(s, "?")
	return strings.TrimRight(s, "/")
}

func (a *App) inviteRow(chat, id string) (*Row, error) {
	r, _, err := a.row(chat, id)
	if err == nil && r.Msg.Invite == nil {
		err = errors.New("that isn't an invitation")
	}
	if err == nil && r.Msg.Invite.Expires > 0 && r.Msg.Invite.Expires < nowMS() {
		err = errors.New("this invitation has expired; ask for a new one")
	}
	return r, err
}

// Invitation shows what a link or an invite message leads to, before joining.
func (a *App) Invitation(ctx context.Context, code, chat, id string) (*Invitation, error) {
	if a.demo {
		return &Invitation{JID: "120363000000000099@g.us", Name: "Sunday swimmers", About: "Every week at nine, all speeds welcome", People: 23, Approval: true}, nil
	}
	cli, err := a.online(ctx)
	if err != nil {
		return nil, err
	}
	var g *types.GroupInfo
	if code != "" {
		g, err = cli.GetGroupInfoFromLink(ctx, inviteCode(code))
	} else {
		var r *Row
		if r, err = a.inviteRow(chat, id); err != nil {
			return nil, err
		}
		jid, _ := types.ParseJID(r.Msg.Invite.JID)
		g, err = cli.GetGroupInfoFromInvite(ctx, jid, r.sender(), r.Msg.Invite.Code, r.Msg.Invite.Expires/1000)
	}
	if err != nil {
		return nil, fmt.Errorf("this invitation doesn't work any more (%w)", err)
	}
	c := a.store.Chat(g.JID.String())
	return &Invitation{JID: g.JID.String(), Name: g.Name, About: g.Topic, People: max(g.ParticipantCount, len(g.Participants)), Community: g.IsParent, Approval: g.IsJoinApprovalRequired, Joined: c != nil && !c.ReadOnly}, nil
}

func (a *App) Join(ctx context.Context, code, chat, id string) (any, error) {
	if a.demo {
		return map[string]string{"jid": ""}, nil
	}
	cli, err := a.online(ctx)
	if err != nil {
		return nil, err
	}
	var jid types.JID
	if code != "" {
		jid, err = cli.JoinGroupWithLink(ctx, inviteCode(code))
	} else {
		var r *Row
		if r, err = a.inviteRow(chat, id); err != nil {
			return nil, err
		}
		jid, _ = types.ParseJID(r.Msg.Invite.JID)
		err = cli.JoinGroupWithInvite(ctx, jid, r.sender(), r.Msg.Invite.Code, r.Msg.Invite.Expires/1000)
	}
	if err != nil {
		return nil, err
	}
	a.refreshGroups(cli)
	if a.store.Chat(jid.String()) == nil {
		return map[string]string{"waiting": "1"}, nil // an admin has to approve first
	}
	return map[string]string{"jid": jid.String()}, nil
}

// ---- replies to announcements ----

func (r *Row) info() *types.MessageInfo {
	chat, _ := types.ParseJID(r.ChatRaw)
	return &types.MessageInfo{ID: r.Msg.ID, Timestamp: time.UnixMilli(r.Msg.TS), MessageSource: types.MessageSource{Chat: chat, Sender: r.sender(), IsFromMe: r.Msg.FromMe, IsGroup: chat.Server == types.GroupServer}}
}

func (a *App) asReply(ctx context.Context, cli *whatsmeow.Client, thread string, m *waE2E.Message) (*waE2E.Message, error) {
	chat, root, _ := strings.Cut(thread, "/")
	r, err := a.store.Get(chat, root)
	if err != nil {
		return nil, errors.New("the announcement is gone")
	}
	return cli.EncryptComment(ctx, r.info(), m)
}

func (a *App) addReply(t *Tx, e *events.Message, chat, sender, root string, m *waE2E.Message) {
	out := &Message{ID: e.Info.ID, Chat: threadOf(chat, root), Sender: sender, FromMe: e.Info.IsFromMe, TS: e.Info.Timestamp.UnixMilli(), Status: StatusSent}
	if !a.fill(out, m) {
		return
	}
	raw, _ := proto.Marshal(unwrap(m))
	if t.Insert(&Row{Msg: out, SenderRaw: e.Info.Sender.ToNonAD().String(), ChatRaw: e.Info.Chat.ToNonAD().String(), Raw: raw}) {
		countReplies(t, out.Chat)
	}
}

func countReplies(t *Tx, thread string) {
	chat, root, _ := strings.Cut(thread, "/")
	r := t.Get(chat, root)
	if r == nil {
		return
	}
	if t.err = t.tx.QueryRow(`SELECT COUNT(*) FROM messages WHERE chat=?`, thread).Scan(&r.Msg.Replies); t.err == nil {
		t.Save(r)
	}
}

// buildReaction hides who reacted from other members where WhatsApp does,
// which is in a community's announcements.
func (a *App) buildReaction(ctx context.Context, cli *whatsmeow.Client, r *Row, jid types.JID, emoji string) *waE2E.Message {
	m := cli.BuildReaction(jid, r.sender(), r.Msg.ID, emoji)
	if g := a.store.Group(jid.String()); g != nil && g.News {
		key := m.ReactionMessage.Key
		enc, err := cli.EncryptReaction(ctx, r.info(), m.ReactionMessage)
		if err == nil {
			return &waE2E.Message{EncReactionMessage: enc}
		}
		a.log("encrypted reaction: %v", err)
		m.ReactionMessage.Key = key
	}
	return m
}

// ---- pins ----

func addOnSeconds(e *events.Message) uint32 {
	for _, m := range []*waE2E.Message{e.Message, e.RawMessage} {
		if s := m.GetMessageContextInfo().GetMessageAddOnDurationInSecs(); s > 0 {
			return s
		}
	}
	return 7 * 24 * 3600
}

func (a *App) pin(t *Tx, chat, by, id string, until, at int64) {
	r := t.Get(chat, id)
	if r == nil || r.Msg.Pinned == until {
		return
	}
	r.Msg.Pinned = until
	t.Save(r)
	if until > 0 && !t.history {
		t.Insert(&Row{Msg: &Message{ID: fmt.Sprintf("sys-pin-%s-%d", id, at), Chat: r.Msg.Chat, Sender: by, TS: at, Kind: "system", Text: "@" + userPart(by) + " pinned a message"}, ChatRaw: chat})
	}
}

// Pin keeps a message at the top for everyone, for a number of seconds.
// Zero unpins it.
func (a *App) Pin(ctx context.Context, chat, id string, seconds int64) error {
	r, jid, err := a.row(chat, id)
	if err != nil {
		return err
	}
	if seconds != 0 && !slices.Contains([]int64{24 * 3600, 7 * 24 * 3600, 30 * 24 * 3600}, seconds) {
		return errors.New("messages can be pinned for a day, a week or a month")
	}
	if g := a.store.Group(chat); g != nil && g.Locked && !g.admin(a.me()) {
		return errors.New("only admins can pin messages in this group")
	}
	if !a.demo {
		cli, err := a.online(ctx)
		if err != nil {
			return err
		}
		m := &waE2E.Message{PinInChatMessage: &waE2E.PinInChatMessage{Key: cli.BuildMessageKey(jid, r.sender(), id), Type: pick(seconds > 0, waE2E.PinInChatMessage_PIN_FOR_ALL, waE2E.PinInChatMessage_UNPIN_FOR_ALL).Enum(), SenderTimestampMS: proto.Int64(nowMS())},
			MessageContextInfo: &waE2E.MessageContextInfo{MessageAddOnDurationInSecs: proto.Uint32(uint32(seconds))}}
		if _, err = cli.SendMessage(ctx, jid, m); err != nil {
			return err
		}
	}
	a.update(false, func(t *Tx) { a.pin(t, chat, a.me(), id, pick(seconds > 0, nowMS()+seconds*1000, 0), nowMS()) })
	return nil
}

func (s *Store) Pins(chat string, now int64) ([]*Message, error) {
	return queryMessages(s.db, `SELECT m.doc FROM pins p JOIN messages m ON m.chat=p.chat AND m.id=p.id WHERE p.chat=? AND p.until>? ORDER BY m.ts DESC LIMIT 10`, chat, now)
}

// ---- events ----

func buildEvent(x *Event, ci *waE2E.ContextInfo) (*waE2E.Message, error) {
	if strings.TrimSpace(x.Name) == "" || x.Start <= 0 {
		return nil, errors.New("an event needs a name and a time")
	}
	e := &waE2E.EventMessage{Name: &x.Name, Description: opt(x.Desc), StartTime: proto.Int64(x.Start / 1000), IsCanceled: &x.Canceled, ExtraGuestsAllowed: &x.Guests, JoinLink: opt(x.Link), ContextInfo: ci}
	if x.End > x.Start {
		e.EndTime = proto.Int64(x.End / 1000)
	}
	if x.Place != "" {
		e.Location = &waE2E.LocationMessage{Name: &x.Place}
	}
	return &waE2E.Message{EventMessage: e, MessageContextInfo: &waE2E.MessageContextInfo{MessageSecret: randomBytes(32)}}, nil
}

func (a *App) onRSVP(t *Tx, cli *whatsmeow.Client, e *events.Message, chat, sender string, p *waE2E.EncEventResponseMessage) {
	b, err := cli.DangerousInternals().DecryptMsgSecret(a.ctx, e, whatsmeow.EncSecretEventResponse, p, p.GetEventCreationMessageKey())
	res := &waE2E.EventResponseMessage{}
	if err == nil {
		err = proto.Unmarshal(b, res)
	}
	if err != nil {
		a.log("event reply: %v", err)
		return
	}
	rsvp(t, chat, p.GetEventCreationMessageKey().GetID(), sender, map[waE2E.EventResponseMessage_EventResponseType]string{1: "going", 2: "no", 3: "maybe"}[res.GetResponse()], int(res.GetExtraGuestCount()))
}

func rsvp(t *Tx, chat, id, who, answer string, guests int) {
	r := t.Get(chat, id)
	if r == nil || r.Msg.Event == nil {
		return
	}
	for k, l := range map[string]*[]string{"going": &r.Msg.Event.Going, "maybe": &r.Msg.Event.Maybe, "no": &r.Msg.Event.No} {
		*l = slices.DeleteFunc(slices.Clone(*l), func(x string) bool { return x == who })
		if k == answer {
			*l = append(*l, who)
		}
	}
	extra := maps.Clone(r.Msg.Event.Extra)
	delete(extra, who)
	if r.Msg.Event.Guests && answer != "no" && guests > 0 {
		if extra == nil {
			extra = map[string]int{}
		}
		extra[who] = min(guests, 10)
	}
	r.Msg.Event.Extra = extra
	t.Save(r)
}

// ownFor is your address in the same form as the message being answered.
func ownFor(cli *whatsmeow.Client, r *Row) types.JID {
	if r.sender().Server == types.HiddenUserServer {
		if l := cli.DangerousInternals().GetOwnLID(); !l.IsEmpty() {
			return l.ToNonAD()
		}
	}
	return cli.DangerousInternals().GetOwnID().ToNonAD()
}

func (r *Row) key(jid types.JID) *waCommon.MessageKey {
	k := &waCommon.MessageKey{RemoteJID: proto.String(jid.String()), FromMe: &r.Msg.FromMe, ID: &r.Msg.ID}
	if jid.Server == types.GroupServer {
		k.Participant = &r.SenderRaw
	}
	return k
}

func (a *App) RSVP(ctx context.Context, chat, id, answer string, guests int) error {
	r, jid, err := a.row(chat, id)
	if err != nil {
		return err
	}
	kind, ok := map[string]waE2E.EventResponseMessage_EventResponseType{"going": 1, "no": 2, "maybe": 3}[answer]
	if r.Msg.Event == nil || !ok {
		return errors.New("that isn't an event")
	}
	if r.Msg.Event.Canceled {
		return errors.New("this event was canceled")
	}
	if !r.Msg.Event.Guests || answer == "no" || guests < 0 || guests > 10 {
		guests = 0
	}
	if !a.demo {
		cli, err := a.online(ctx)
		if err != nil {
			return err
		}
		b, _ := proto.Marshal(&waE2E.EventResponseMessage{Response: &kind, TimestampMS: proto.Int64(nowMS()), ExtraGuestCount: proto.Int32(int32(guests))})
		enc, iv, err := cli.DangerousInternals().EncryptMsgSecret(ctx, ownFor(cli, r), r.info().Chat, r.sender(), id, whatsmeow.EncSecretEventResponse, b)
		if err != nil {
			return err
		}
		if _, err = cli.SendMessage(ctx, jid, &waE2E.Message{EncEventResponseMessage: &waE2E.EncEventResponseMessage{EventCreationMessageKey: r.key(jid), EncPayload: enc, EncIV: iv}},
			whatsmeow.SendRequestExtra{AdditionalNodes: &[]waBinary.Node{{Tag: "meta", Attrs: waBinary.Attrs{"event_type": "response"}}}}); err != nil {
			return err
		}
	}
	a.update(false, func(t *Tx) { rsvp(t, chat, id, a.me(), answer, guests) })
	return nil
}

func (a *App) CancelEvent(ctx context.Context, chat, id string) error {
	r, jid, err := a.row(chat, id)
	if err != nil {
		return err
	}
	if r.Msg.Event == nil || !r.Msg.FromMe {
		return errors.New("only the person who made an event can cancel it")
	}
	if !a.demo {
		cli, err := a.online(ctx)
		if err != nil {
			return err
		}
		m := &waE2E.Message{}
		if err = proto.Unmarshal(r.Raw, m); err != nil || m.EventMessage == nil {
			return errors.New("this event can't be changed")
		}
		m.EventMessage.IsCanceled = proto.Bool(true)
		b, _ := proto.Marshal(&waE2E.Message{EventMessage: m.EventMessage})
		enc, iv, err := cli.DangerousInternals().EncryptMsgSecret(ctx, ownFor(cli, r), r.info().Chat, r.sender(), id, whatsmeow.EncSecretEventEdit, b)
		if err != nil {
			return err
		}
		if _, err = cli.SendMessage(ctx, jid, &waE2E.Message{SecretEncryptedMessage: &waE2E.SecretEncryptedMessage{TargetMessageKey: r.key(jid), EncPayload: enc, EncIV: iv, SecretEncType: waE2E.SecretEncryptedMessage_EVENT_EDIT.Enum()}},
			whatsmeow.SendRequestExtra{AdditionalNodes: &[]waBinary.Node{{Tag: "meta", Attrs: waBinary.Attrs{"event_type": "edit"}}}}); err != nil {
			return err
		}
	}
	a.update(false, func(t *Tx) {
		if r := t.Get(chat, id); r != nil && r.Msg.Event != nil {
			r.Msg.Event.Canceled = true
			t.Save(r)
		}
	})
	return nil
}

// ---- view-once ----

// onceOnly marks media so it can only be opened one time.
func onceOnly(m *waE2E.Message) *waE2E.Message {
	switch {
	case m.ImageMessage != nil:
		m.ImageMessage.ViewOnce = proto.Bool(true)
		m.ImageMessage.JPEGThumbnail = nil // the preview would give it away
	case m.VideoMessage != nil:
		m.VideoMessage.ViewOnce = proto.Bool(true)
		m.VideoMessage.JPEGThumbnail = nil
	case m.AudioMessage != nil:
		m.AudioMessage.ViewOnce = proto.Bool(true)
	}
	return &waE2E.Message{ViewOnceMessage: &waE2E.FutureProofMessage{Message: m}}
}

// forgetOnce drops the only copies this Mac has.
func (a *App) forgetOnce(r *Row) {
	base := a.mediaBase(r.Msg.Chat, r.Msg.ID)
	_ = os.Remove(base)
	_ = os.Remove(base + ".m4a")
	r.Raw = nil
	if r.Msg.Media != nil {
		r.Msg.Media = &Media{Mime: r.Msg.Media.Mime, Duration: r.Msg.Media.Duration}
	}
}

// OpenedOnce is called when a view-once message was looked at. The sender is
// told, as WhatsApp would, and the content is gone for good.
func (a *App) OpenedOnce(ctx context.Context, chat, id string) error {
	r, _, err := a.row(chat, id)
	if err != nil {
		return err
	}
	if !r.Msg.ViewOnce || r.Msg.FromMe || r.Msg.Opened {
		return nil
	}
	a.update(false, func(t *Tx) {
		if r := t.Get(chat, id); r != nil {
			a.forgetOnce(r)
			r.Msg.Opened, r.Msg.Text = true, ""
			t.Save(r)
		}
	})
	if err = a.Played(ctx, chat, id); err != nil {
		a.log("view-once receipt: %v", err) // it is gone either way
	}
	return nil
}
