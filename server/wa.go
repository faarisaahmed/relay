package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync"
	"time"

	"go.mau.fi/libsignal/logger"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCompanionReg"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	"google.golang.org/protobuf/proto"
)

func protoSize(m proto.Message) int { return proto.Size(m) }

// StartWA opens the linked-device session and keeps it connected.
func (a *App) StartWA(ctx context.Context) error {
	container, err := sqlstore.New(ctx, "sqlite3", "file:"+a.path("whatsapp.db")+"?_foreign_keys=on&_journal_mode=WAL&_busy_timeout=10000&_secure_delete=on", waLog.Stdout("db", "WARN", false))
	if err != nil {
		return fmt.Errorf("open session: %w", err)
	}
	a.container = container
	store.DeviceProps.Os = proto.String("Relay (Mac)")
	store.DeviceProps.PlatformType = waCompanionReg.DeviceProps_DESKTOP.Enum()
	store.DeviceProps.RequireFullSync = proto.Bool(true)
	if c := store.DeviceProps.HistorySyncConfig; c != nil {
		c.FullSyncDaysLimit, c.FullSyncSizeMbLimit, c.StorageQuotaMb = proto.Uint32(3650), proto.Uint32(10240), proto.Uint32(10240)
	}
	vctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	if v, err := whatsmeow.GetLatestVersion(vctx, nil); err == nil && store.GetWAVersion().LessThan(*v) {
		store.SetWAVersion(*v)
	}
	cancel()
	return a.newClient(ctx)
}

func (a *App) newClient(ctx context.Context) error {
	dev, err := a.container.GetFirstDevice(ctx)
	if err != nil {
		return fmt.Errorf("load session: %w", err)
	}
	cli := whatsmeow.NewClient(dev, waLog.Stdout("wa", "WARN", false))
	cli.EnableAutoReconnect = true
	cli.AutoTrustIdentity = true
	cli.InitialAutoReconnect = true
	cli.AddEventHandler(func(e any) { a.onEvent(cli, e) })
	a.phone.Listen(cli) // has to come before connecting
	a.setClient(cli)
	if dev.ID == nil {
		go a.linkLoop(ctx, cli)
		return nil
	}
	a.setState(func(s *State) { s.WA = "connecting" })
	return cli.Connect()
}

// linkLoop keeps a fresh QR code available until the Mac is linked.
func (a *App) linkLoop(ctx context.Context, cli *whatsmeow.Client) {
	for ctx.Err() == nil && a.client() == cli && cli.Store.ID == nil {
		qr, err := cli.GetQRChannel(ctx)
		if err == nil {
			err = cli.Connect()
		}
		if err != nil {
			a.setState(func(s *State) { s.WA, s.Detail = "unlinked", "Can't reach WhatsApp: "+err.Error() })
			cli.Disconnect()
			sleep(ctx, 5*time.Second)
			continue
		}
		for item := range qr {
			switch item.Event {
			case whatsmeow.QRChannelEventCode:
				a.setState(func(s *State) { s.WA, s.QR = "unlinked", item.Code })
			case whatsmeow.QRChannelEventPasskeyRequest:
				a.setState(func(s *State) {
					s.WA, s.QR = "unlinked", ""
					s.Detail = "WhatsApp asked for your passkey, which only an official app can provide. On your phone, turn off Settings › Account › Passkeys, then link again."
				})
			case whatsmeow.QRChannelEventError:
				a.setState(func(s *State) { s.WA, s.QR, s.Detail = "unlinked", "", "Linking failed: "+item.Error.Error() })
			case "success":
				a.setState(func(s *State) { s.WA, s.QR, s.Detail = "connecting", "", "" })
			}
		}
		if cli.Store.ID != nil {
			return
		}
		cli.Disconnect()
		sleep(ctx, 2*time.Second)
	}
}

func sleep(ctx context.Context, d time.Duration) {
	select {
	case <-ctx.Done():
	case <-time.After(d):
	}
}

// ---- identities ----

// canon maps any address to the one chats are filed under: the phone-number
// form if known, the hidden id otherwise. WhatsApp mixes both freely.
func (a *App) canon(raw string) string {
	if raw == "" {
		return ""
	}
	jid, err := types.ParseJID(raw)
	if err != nil {
		return raw
	}
	return a.canonJID(jid)
}

func (a *App) canonJID(jid types.JID) string {
	jid = jid.ToNonAD()
	if pn, ok := types.BotJIDMap[jid]; ok {
		return pn.String() // Meta AI has two addresses as well
	}
	switch jid.Server {
	case types.LegacyUserServer, types.HostedServer:
		jid.Server = types.DefaultUserServer
	case types.HostedLIDServer:
		jid.Server = types.HiddenUserServer
	}
	if jid.Server != types.HiddenUserServer {
		return jid.String()
	}
	if pn, ok := a.lids.Load(jid.User); ok {
		return pn.(string)
	}
	if cli := a.client(); cli != nil && cli.Store.LIDs != nil { // nil until linked
		if pn, err := cli.Store.LIDs.GetPNForLID(a.ctx, jid); err == nil && !pn.IsEmpty() {
			s := pn.ToNonAD().String()
			a.lids.Store(jid.User, s)
			return s
		}
	}
	return jid.String()
}

func (a *App) learn(x, y types.JID) {
	if x.Server == types.DefaultUserServer {
		x, y = y, x
	}
	if x.Server == types.HiddenUserServer && y.Server == types.DefaultUserServer {
		a.lids.Store(x.User, y.ToNonAD().String())
	}
}

// mergeHidden refiles chats that were stored before their number was known.
func (a *App) mergeHidden() {
	for _, jid := range a.store.JIDs(func(c *Chat) bool { return strings.HasSuffix(c.JID, "@lid") }) {
		if to := a.canon(jid); to != jid {
			a.update(false, func(t *Tx) { t.Rename(jid, to) })
		}
	}
}

func (a *App) me() string {
	if a.demo {
		return demoMe
	}
	if cli := a.client(); cli != nil && cli.Store.ID != nil {
		return cli.Store.ID.ToNonAD().String()
	}
	return ""
}

// The encryption library creates its logger on first use without a lock, so
// make sure that happens before anything runs in parallel.
func init() { logger.Debug("ready") }

// ---- events ----

func (a *App) onEvent(cli *whatsmeow.Client, e any) {
	if a.client() != cli {
		return
	}
	switch e := e.(type) {
	case *events.Connected:
		a.setState(func(s *State) { s.WA, s.QR, s.Detail, s.Me, s.Name = "connected", "", "", a.me(), cli.Store.PushName })
		go a.afterConnect(cli)
	case *events.Disconnected:
		a.setState(func(s *State) {
			if s.WA == "connected" {
				s.WA = "connecting"
			}
		})
	case *events.LoggedOut:
		a.onLoggedOut(cli, "WhatsApp unlinked this Mac ("+e.Reason.String()+"). Link it again to carry on; your messages here are kept.")
	case *events.TemporaryBan:
		a.setState(func(s *State) { s.WA, s.Detail = "banned", e.String() })
	case *events.ClientOutdated:
		a.setState(func(s *State) {
			s.WA, s.Detail = "outdated", "WhatsApp needs a newer version of the bridge. Run ./relay.sh update on the Mac."
		})
	case *events.StreamReplaced:
		a.setState(func(s *State) { s.WA, s.Detail = "connecting", "Another copy of the bridge took over." })
	case *events.PushNameSetting:
		a.setState(func(s *State) { s.Name = e.Action.GetName() })
	case *events.AppStateSyncComplete:
		a.loadContacts(cli)
		if e.Name == appstate.WAPatchCriticalBlock {
			a.setState(func(s *State) { s.Name = cli.Store.PushName })
			a.presence()
		}
	case *events.Message:
		a.onMessage(cli, e)
	case *events.UndecryptableMessage:
		a.onUndecryptable(e)
	case *events.Receipt:
		a.onReceipt(e)
	case *events.HistorySync:
		a.onHistory(cli, e.Data)
	case *events.ChatPresence:
		a.learn(e.Sender, e.SenderAlt)
		a.hub.Send(map[string]any{"t": "typing", "chat": a.canonJID(e.Chat), "sender": a.canonJID(e.Sender), "on": e.State == types.ChatPresenceComposing, "audio": e.Media == types.ChatPresenceMediaAudio})
	case *events.Presence:
		p := map[string]any{"t": "presence", "jid": a.canonJID(e.From), "online": !e.Unavailable}
		if !e.LastSeen.IsZero() {
			p["lastSeen"] = e.LastSeen.UnixMilli()
		}
		a.hub.Send(p)
	case *events.Contact:
		if !e.FromFullSync {
			a.update(false, func(t *Tx) { t.SetContact(a.canonJID(e.JID), e.Action.GetFullName(), "") })
		}
	case *events.PushName:
		a.learn(e.JID, e.JIDAlt)
		a.update(false, func(t *Tx) { t.SetContact(a.canonJID(e.JID), "", e.NewPushName) })
	case *events.BusinessName:
		a.update(false, func(t *Tx) { t.SetContact(a.canonJID(e.JID), "", e.NewBusinessName) })
	case *events.Pin:
		a.editChat(e.JID, func(c *Chat) { c.Pinned = pick(e.Action.GetPinned(), e.Timestamp.UnixMilli(), 0) })
	case *events.Mute:
		a.editChat(e.JID, func(c *Chat) {
			c.MutedUntil = 0
			if e.Action.GetMuted() {
				if c.MutedUntil = e.Action.GetMuteEndTimestamp(); c.MutedUntil <= 0 {
					c.MutedUntil = -1
				}
			}
		})
	case *events.Archive:
		a.editChat(e.JID, func(c *Chat) { c.Archived = e.Action.GetArchived() })
	case *events.MarkChatAsRead:
		a.editChat(e.JID, func(c *Chat) {
			if c.MarkedUnread = !e.Action.GetRead(); !c.MarkedUnread && !e.FromFullSync {
				c.Unread, c.Mentioned, c.ReadTS = 0, false, max(c.ReadTS, c.TS)
			}
		})
	case *events.Star:
		chat := a.canonJID(e.ChatJID)
		a.update(false, func(t *Tx) {
			if r := t.Get(chat, e.MessageID); r != nil {
				r.Msg.Starred = e.Action.GetStarred()
				t.Save(r)
			}
		})
	case *events.DeleteForMe:
		a.update(false, func(t *Tx) { t.Remove(a.canonJID(e.ChatJID), e.MessageID) })
	case *events.DeleteChat:
		if jid := a.canonJID(e.JID); !e.FromFullSync {
			a.update(false, func(t *Tx) { t.Clear(jid, false) })
		}
	case *events.ClearChat:
		if jid := a.canonJID(e.JID); !e.FromFullSync {
			a.update(false, func(t *Tx) { t.Clear(jid, true) })
		}
	case *events.JoinedGroup:
		a.setGroup(&e.GroupInfo)
	case *events.GroupInfo:
		a.onGroupChange(cli, e)
	case *events.Picture:
		jid := a.canonJID(e.JID)
		a.avatars.Forget(jid)
		a.update(false, func(t *Tx) {
			if t.HasChat(jid) {
				t.Chat(jid).Avatar = fmt.Sprint(e.Timestamp.UnixMilli())
			}
		})
	case *events.NewsletterLiveUpdate:
		a.savePosts(e.JID.String(), e.Messages, false)
	case *events.NewsletterJoin:
		a.update(false, func(t *Tx) { a.setChannel(t, &e.NewsletterMetadata) })
	case *events.NewsletterLeave:
		a.update(false, func(t *Tx) { t.Clear(e.ID.String(), false) })
	case *events.NewsletterMuteChange:
		a.update(false, func(t *Tx) {
			if t.HasChat(e.ID.String()) {
				t.Chat(e.ID.String()).MutedUntil = pick[int64](e.Mute == types.NewsletterMuteOn, -1, 0)
			}
		})
	case *events.CallOffer:
		a.onCall(e.BasicCallMeta, e.Data != nil && len(e.Data.GetChildrenByTag("video")) > 0)
	case *events.CallOfferNotice:
		a.onCall(e.BasicCallMeta, e.Media == "video")
	case *events.MediaRetry:
		if ch, ok := a.retries.LoadAndDelete(e.MessageID); ok {
			ch.(chan *events.MediaRetry) <- e
		}
	}
}

func pick[T any](c bool, x, y T) T {
	if c {
		return x
	}
	return y
}

func (a *App) editChat(jid types.JID, f func(*Chat)) {
	key := a.canonJID(jid)
	a.update(false, func(t *Tx) { f(t.Chat(key)) })
}

func (a *App) onLoggedOut(cli *whatsmeow.Client, why string) {
	a.setState(func(s *State) { s.WA, s.QR, s.Detail = "unlinked", "", why })
	go func() {
		cli.Disconnect()
		if a.client() == cli {
			if err := a.newClient(a.ctx); err != nil {
				a.log("restart after logout: %v", err)
			}
		}
	}()
}

func (a *App) afterConnect(cli *whatsmeow.Client) {
	a.presence()
	a.loadContacts(cli)
	groups, err := cli.GetJoinedGroups(a.ctx)
	if err != nil {
		a.log("list groups: %v", err)
	}
	a.setGroups(groups)
	if err == nil {
		a.dropLeft(groups)
	}
	a.mergeHidden()
	a.syncChannels(cli)
}

func (a *App) loadContacts(cli *whatsmeow.Client) {
	all, err := cli.Store.Contacts.GetAllContacts(a.ctx)
	if err != nil {
		a.log("load contacts: %v", err)
		return
	}
	a.update(false, func(t *Tx) {
		for jid, c := range all {
			name := c.FullName
			if name == "" {
				name = c.FirstName
			}
			push := c.BusinessName
			if push == "" {
				push = c.PushName
			}
			if push == "" && name == "" {
				push = c.RedactedPhone
			}
			t.SetContact(a.canonJID(jid), name, push)
		}
	})
}

// ---- groups ----

func (a *App) toGroup(g *types.GroupInfo) *Group {
	out := &Group{JID: g.JID.String(), Name: g.Name, Topic: g.Topic, Owner: a.canonJID(g.OwnerJID), Created: g.GroupCreated.UnixMilli(),
		Announce: g.IsAnnounce, Locked: g.IsLocked, Ephemeral: g.DisappearingTimer, LID: g.AddressingMode == types.AddressingModeLID,
		Community: g.IsParent, News: g.IsDefaultSubGroup, Approval: g.IsJoinApprovalRequired, AddAll: g.MemberAddMode == types.GroupMemberAddModeAllMember}
	if !g.LinkedParentJID.IsEmpty() {
		out.Parent = g.LinkedParentJID.String()
	}
	for _, p := range g.Participants {
		a.learn(p.LID, p.PhoneNumber)
		out.Members = append(out.Members, Member{JID: a.canonJID(p.JID), Admin: p.IsAdmin || p.IsSuperAdmin, Owner: p.IsSuperAdmin})
	}
	return out
}

func (a *App) setGroup(g *types.GroupInfo) { a.setGroups([]*types.GroupInfo{g}) }

func (a *App) setGroups(list []*types.GroupInfo) {
	var gs []*Group
	for _, g := range list {
		gs = append(gs, a.toGroup(g))
	}
	a.update(false, func(t *Tx) {
		for _, g := range gs {
			keepTags(t.Group(g.JID), g) // WhatsApp sends those separately
			t.SetGroup(g)
			a.syncGroupChat(t, g)
		}
	})
}

// syncGroupChat copies what the chat list needs from the group, only
// touching the chat when something differs.
func (a *App) syncGroupChat(t *Tx, g *Group) {
	readOnly := g.Announce && !slices.ContainsFunc(g.Members, func(m Member) bool { return m.JID == a.me() && m.Admin })
	if old := a.store.chats[g.JID]; old != nil && old.Name == g.Name && old.Ephemeral == g.Ephemeral && old.ReadOnly == readOnly && old.Parent == g.Parent && old.News == g.News && old.Community == g.Community {
		return
	}
	c := t.Chat(g.JID)
	c.Name, c.Ephemeral, c.ReadOnly = g.Name, g.Ephemeral, readOnly
	c.Parent, c.News, c.Community = g.Parent, g.News, g.Community
	if c.TS == 0 {
		c.TS = g.Created
	}
}

func (a *App) onGroupChange(cli *whatsmeow.Client, e *events.GroupInfo) {
	jid := e.JID.String()
	actor := "Someone"
	who := ""
	if e.Sender != nil {
		if e.SenderPN != nil {
			a.learn(*e.Sender, *e.SenderPN)
		}
		who = a.canonJID(*e.Sender)
		actor = "@" + userPart(who)
	}
	names := func(js []types.JID) string {
		var out []string
		for _, j := range js {
			out = append(out, "@"+userPart(a.canonJID(j)))
		}
		return strings.Join(out, ", ")
	}
	selfOnly := func(js []types.JID) bool { return len(js) == 1 && (who == "" || a.canonJID(js[0]) == who) }
	var lines []string
	add := func(f string, v ...any) { lines = append(lines, fmt.Sprintf(f, v...)) }
	if e.Name != nil {
		add("%s changed the group name to “%s”", actor, e.Name.Name)
	}
	if e.Topic != nil {
		add("%s changed the group description", actor)
	}
	if e.Announce != nil {
		add("%s", pick(e.Announce.IsAnnounce, "Only admins can send messages now", "Everyone can send messages now"))
	}
	if e.Ephemeral != nil {
		add("%s %s", actor, pick(e.Ephemeral.IsEphemeral, "turned on disappearing messages", "turned off disappearing messages"))
	}
	if len(e.Join) > 0 {
		if selfOnly(e.Join) || e.JoinReason == "invite" {
			add("%s joined", names(e.Join))
		} else {
			add("%s added %s", actor, names(e.Join))
		}
	}
	if len(e.Leave) > 0 {
		if selfOnly(e.Leave) {
			add("%s left", names(e.Leave))
		} else {
			add("%s removed %s", actor, names(e.Leave))
		}
	}
	if len(e.Promote) > 0 {
		add("%s is now an admin", names(e.Promote))
	}
	if len(e.Demote) > 0 {
		add("%s is no longer an admin", names(e.Demote))
	}
	if x := e.MembershipApprovalMode; x != nil {
		add("%s", pick(x.IsJoinApprovalRequired, "New members need an admin's approval now", "New members no longer need approval"))
	}
	if x := e.Link; x != nil && x.Type == types.GroupLinkChangeTypeParent {
		add("This group is now part of the community “%s”", x.Group.Name)
	}
	if x := e.Unlink; x != nil && x.Type == types.GroupLinkChangeTypeParent {
		add("This group is no longer part of a community")
	}
	for _, x := range e.UnknownChanges {
		if x.Tag == "created_membership_requests" {
			add("%s asked to join", actor)
			a.hub.Send(map[string]any{"t": "group", "jid": jid})
		}
	}
	if c := a.store.Chat(jid); c != nil && c.Community {
		lines = nil // there is no conversation to put them in
	}
	a.update(false, func(t *Tx) {
		for i, line := range lines {
			t.Insert(&Row{Msg: &Message{ID: fmt.Sprintf("sys-%d-%d", e.Timestamp.UnixNano(), i), Chat: jid, Sender: who, TS: e.Timestamp.UnixMilli(), Kind: "system", Text: line}, ChatRaw: jid})
		}
	})
	go func() { // the event is a partial change, so refetch the whole group
		if g, err := cli.GetGroupInfo(a.ctx, e.JID); err == nil {
			a.setGroup(g)
			a.hub.Send(map[string]any{"t": "group", "jid": jid})
		} else if errors.Is(err, whatsmeow.ErrNotInGroup) || errors.Is(err, whatsmeow.ErrGroupNotFound) {
			a.update(false, func(t *Tx) {
				if c := t.Chat(jid); c.Community {
					t.Clear(jid, false)
				} else {
					c.ReadOnly = true
				}
			})
		}
	}()
}

func (a *App) onCall(c types.BasicCallMeta, video bool) {
	from := a.canonJID(pick(c.CallCreatorAlt.IsEmpty(), c.CallCreator, c.CallCreatorAlt))
	chat := from
	if !c.GroupJID.IsEmpty() {
		chat = c.GroupJID.String()
	}
	if from == a.me() || time.Since(c.Timestamp) > 24*time.Hour {
		return
	}
	text := callText(video, "Incoming %s call")
	isNew := false
	m := &Message{ID: "call-" + c.CallID, Chat: chat, Sender: from, TS: c.Timestamp.UnixMilli(), Kind: "system", Text: text}
	a.update(false, func(t *Tx) { isNew = t.Insert(&Row{Msg: m, SenderRaw: from, ChatRaw: chat}) })
	if isNew && a.hushed(from) { // it stays in the chat and the list of calls
		return
	}
	if isNew && time.Since(c.Timestamp) < time.Minute && !a.phone.expect(c.CallID, m, video) {
		a.notify(m)
	}
}

// ---- messages ----

func (a *App) onMessage(cli *whatsmeow.Client, e *events.Message) {
	a.learn(e.Info.Sender, e.Info.SenderAlt)
	a.learn(e.Info.Chat, e.Info.RecipientAlt)
	if !e.Info.IsGroup && !e.Info.IsFromMe {
		a.learn(e.Info.Chat, e.Info.SenderAlt)
	}
	if e.Info.Chat.Server == types.NewsletterServer {
		a.onPost(e)
		return
	}
	var fresh *Message
	a.update(false, func(t *Tx) { fresh = a.apply(t, cli, e, nil) })
	if fresh == nil || fresh.FromMe || fresh.Chat == statusChat {
		return
	}
	a.hub.Send(map[string]any{"t": "typing", "chat": fresh.Chat, "sender": fresh.Sender, "on": false})
	if time.Since(e.Info.Timestamp) < 6*time.Hour {
		a.notify(fresh)
	}
}

func (a *App) chatOf(i *types.MessageInfo) string {
	if i.IsIncomingBroadcast() {
		return a.canonJID(i.Sender)
	}
	return a.canonJID(i.Chat)
}

// apply handles one message, live or historical. It returns the message if
// it is a new one that belongs in the chat.
func (a *App) apply(t *Tx, cli *whatsmeow.Client, e *events.Message, web *waWeb.WebMessageInfo) *Message {
	chat, sender := a.chatOf(&e.Info), a.canonJID(e.Info.Sender)
	if e.Info.IsFromMe {
		sender = a.me()
	}
	m := unwrap(e.Message)
	if e.Info.PushName != "" && !e.Info.IsFromMe {
		t.SetContact(sender, "", e.Info.PushName)
	}
	id := e.Info.ID
	if b := e.Info.MsgBotInfo; b.EditTargetID != "" { // Meta AI writes its answer bit by bit
		id = b.EditTargetID
		if inner := m.GetProtocolMessage().GetEditedMessage(); inner != nil {
			m = unwrap(inner)
		}
		if t.Get(chat, id) != nil {
			a.edit(t, chat, sender, id, m)
			r := t.Get(chat, id)
			r.Msg.Edited = false
			t.Save(r)
			return nil
		}
	}
	if m.GetSecretEncryptedMessage() != nil {
		target := m.GetSecretEncryptedMessage().GetTargetMessageKey().GetID()
		if dec, err := cli.DecryptSecretEncryptedMessage(a.ctx, e); err == nil {
			if p := unwrap(dec).GetPollAddOptionMessage(); p != nil {
				addOption(t, chat, target, strings.TrimSpace(p.GetAddOption().GetOptionName()))
				return nil
			}
			if inner := unwrap(dec).GetProtocolMessage().GetEditedMessage(); inner != nil {
				dec = inner
			}
			a.edit(t, chat, sender, target, dec)
		} else {
			a.log("encrypted edit: %v", err)
		}
		return nil
	}
	if k := m.GetKeepInChatMessage(); k != nil {
		if r := t.Get(chat, k.GetKey().GetID()); r != nil && k.GetKeepType() == waE2E.KeepType_KEEP_FOR_ALL && r.Msg.Expires > 0 {
			r.Msg.Expires = 0
			t.Save(r)
		}
		return nil
	}
	if p := m.GetProtocolMessage(); p != nil {
		switch p.GetType() {
		case waE2E.ProtocolMessage_REVOKE:
			a.revoke(t, chat, sender, p.GetKey().GetID())
		case waE2E.ProtocolMessage_MESSAGE_EDIT:
			a.edit(t, chat, sender, p.GetKey().GetID(), p.GetEditedMessage())
		case waE2E.ProtocolMessage_EPHEMERAL_SETTING:
			t.Chat(chat).Ephemeral = p.GetEphemeralExpiration()
		case waE2E.ProtocolMessage_GROUP_MEMBER_LABEL_CHANGE:
			setTag(t, chat, sender, p.GetMemberLabel().GetLabel())
		}
		return nil
	}
	if m.GetEncReactionMessage() != nil {
		dec, err := cli.DecryptReaction(a.ctx, e)
		if err != nil {
			a.log("encrypted reaction: %v", err)
			return nil
		}
		dec.Key = m.GetEncReactionMessage().GetTargetMessageKey()
		m = &waE2E.Message{ReactionMessage: dec}
	}
	if r := m.GetReactionMessage(); r != nil {
		a.react(t, chat, sender, r.GetKey().GetID(), r.GetText(), r.GetSenderTimestampMS())
		return nil
	}
	if p := m.GetPollUpdateMessage(); p != nil {
		if vote, err := cli.DecryptPollVote(a.ctx, e); err == nil {
			a.vote(t, chat, sender, p.GetPollCreationMessageKey().GetID(), vote.GetSelectedOptions())
		} else {
			a.log("poll vote: %v", err)
		}
		return nil
	}

	if p := m.GetPinInChatMessage(); p != nil {
		until := int64(0)
		if p.GetType() == waE2E.PinInChatMessage_PIN_FOR_ALL {
			until = e.Info.Timestamp.UnixMilli() + int64(max(addOnSeconds(e), 24*3600))*1000
		}
		a.pin(t, chat, sender, p.GetKey().GetID(), until, e.Info.Timestamp.UnixMilli())
		return nil
	}
	if p := m.GetEncEventResponseMessage(); p != nil {
		a.onRSVP(t, cli, e, chat, sender, p)
		return nil
	}
	if p := m.GetEncCommentMessage(); p != nil {
		dec, err := cli.DecryptComment(a.ctx, e)
		if err != nil {
			a.log("reply to an announcement: %v", err)
			return nil
		}
		a.addReply(t, e, chat, sender, p.GetTargetMessageKey().GetID(), dec)
		return nil
	}
	if l := contextOf(m).GetMemberLabel(); l.GetLabel() != "" {
		setTag(t, chat, sender, l.GetLabel())
	}

	out := &Message{ID: id, Chat: chat, Sender: sender, FromMe: e.Info.IsFromMe, TS: e.Info.Timestamp.UnixMilli(), Status: StatusSent, ViewOnce: e.IsViewOnce}
	if web != nil && web.GetMessageStubType() != waWeb.WebMessageInfo_UNKNOWN {
		if web.GetMessageStubType() == waWeb.WebMessageInfo_REVOKE {
			out.Kind, out.Revoked = "text", true
		} else if out.Text = a.stubText(web); out.Text != "" {
			out.Kind = "system"
		} else {
			return nil
		}
	} else if !a.fill(out, m) {
		return nil
	}
	if e.IsEdit {
		out.Edited = true
	}
	if chat != statusChat && out.Kind != "system" {
		exp := int64(contextOf(m).GetExpiration())
		if exp == 0 {
			exp = int64(web.GetEphemeralDuration())
		}
		if exp > 0 && web.GetKeepInChat().GetKeepType() != waE2E.KeepType_KEEP_FOR_ALL {
			out.Expires = out.TS + exp*1000
		}
	}
	raw, _ := proto.Marshal(m)
	row := &Row{Msg: out, SenderRaw: e.Info.Sender.ToNonAD().String(), ChatRaw: e.Info.Chat.ToNonAD().String(), Raw: raw}
	if web != nil {
		a.fillFromWeb(t, row, web)
	}
	if !t.Insert(row) || t.history {
		return nil
	}
	if chat == statusChat {
		return nil
	}
	c := t.Chat(chat)
	if out.FromMe {
		// Replying from any device means everything before it was read.
		c.Unread, c.MarkedUnread, c.Mentioned, c.ReadTS = 0, false, false, max(c.ReadTS, out.TS)
	} else if out.Kind != "system" && out.TS > c.ReadTS {
		c.Unread++
		if a.forMe(out) {
			c.Mentioned = c.Group
		}
		if c.Archived && !a.keepArchived {
			c.Archived = false
		}
	}
	if exp := contextOf(m).GetExpiration(); exp != 0 && !c.Group {
		c.Ephemeral = exp
	}
	return out
}

func (a *App) fillFromWeb(t *Tx, r *Row, w *waWeb.WebMessageInfo) {
	m := r.Msg
	m.Starred = w.GetStarred()
	if m.FromMe {
		m.Status = int(w.GetStatus()) - 1
		if w.Status == nil {
			m.Status = StatusSent
		}
	}
	by := func(k interface {
		GetFromMe() bool
		GetParticipant() string
		GetRemoteJID() string
	}) string {
		switch {
		case k.GetFromMe():
			return a.me()
		case k.GetParticipant() != "":
			return a.canon(k.GetParticipant())
		}
		return a.canon(k.GetRemoteJID())
	}
	for _, x := range w.GetReactions() {
		if x.GetText() != "" {
			m.Reactions = append(m.Reactions, Reaction{Emoji: x.GetText(), Sender: by(x.GetKey()), TS: x.GetSenderTimestampMS()})
		}
	}
	for _, x := range w.GetPollUpdates() {
		setVote(m.Poll, by(x.GetPollUpdateMessageKey()), x.GetVote().GetSelectedOptions())
	}
	if p := w.GetPinInChat(); p.GetType() == waWeb.PinInChat_PIN_FOR_ALL {
		m.Pinned = p.GetSenderTimestampMS() + int64(max(p.GetMessageAddOnContextInfo().GetMessageAddOnDurationInSecs(), 24*3600))*1000
	}
	for _, x := range w.GetUserReceipt() {
		user := a.canon(x.GetUserJID())
		if ts := x.GetReceiptTimestamp(); ts > 0 {
			t.Receipt(m.Chat, m.ID, user, ts*1000, false)
		}
		if ts := x.GetReadTimestamp(); ts > 0 {
			t.Receipt(m.Chat, m.ID, user, ts*1000, true)
		}
	}
}

func (a *App) revoke(t *Tx, chat, by, id string) {
	r := t.Get(chat, id)
	if r == nil || r.Msg.Revoked {
		return
	}
	if by != r.Msg.Sender && chat != statusChat {
		// Only the author can delete for everyone, or a group's admins.
		g := t.Group(chat)
		if !strings.HasSuffix(chat, "@g.us") || g != nil && len(g.Members) > 0 && !g.admin(by) {
			return
		}
	}
	if chat == statusChat {
		t.Remove(chat, id)
		return
	}
	m := r.Msg
	wasUnread := !m.FromMe && m.TS > t.Chat(chat).ReadTS
	t.leaked = t.leaked || m.Secret != ""
	t.gone = append(t.gone, Removed{Chat: chat, ID: id})
	r.Msg = &Message{ID: m.ID, Chat: m.Chat, Sender: m.Sender, FromMe: m.FromMe, TS: m.TS, Kind: "text", Revoked: true, Status: m.Status}
	r.Raw = nil
	t.Save(r)
	if wasUnread {
		t.CountUnread(t.Chat(chat))
	}
}

func (a *App) edit(t *Tx, chat, by, id string, content *waE2E.Message) {
	r := t.Get(chat, id)
	if r == nil || content == nil || r.Msg.Revoked || r.Msg.Sender != by {
		return
	}
	n := &Message{Chat: chat}
	if !a.fill(n, content) {
		return
	}
	// An edit only carries the new text, so keep the original attachment.
	r.Msg.Text, r.Msg.Mentions, r.Msg.Edited = n.Text, n.Mentions, true
	if x, old := n.Event, r.Msg.Event; x != nil && old != nil {
		x.Going, x.Maybe, x.No, x.Extra = old.Going, old.Maybe, old.No, old.Extra
		r.Msg.Event = x
	}
	if r.Msg.Kind == "text" {
		r.Msg.Link = n.Link
		r.Raw, _ = proto.Marshal(unwrap(content))
	}
	t.Save(r)
}

func (a *App) react(t *Tx, chat, by, id, emoji string, ts int64) {
	r := t.Get(chat, id)
	if r == nil {
		return
	}
	rs := slices.DeleteFunc(slices.Clone(r.Msg.Reactions), func(x Reaction) bool { return x.Sender == by })
	if emoji != "" {
		rs = append(rs, Reaction{Emoji: emoji, Sender: by, TS: ts})
	}
	r.Msg.Reactions = rs
	t.Save(r)
}

func (a *App) vote(t *Tx, chat, by, id string, picked [][]byte) {
	if r := t.Get(chat, id); r != nil && r.Msg.Poll != nil {
		setVote(r.Msg.Poll, by, picked)
		t.Save(r)
	}
}

func setVote(p *Poll, by string, picked [][]byte) {
	if p == nil {
		return
	}
	for i := range p.Options {
		o := &p.Options[i]
		o.Voters = slices.DeleteFunc(o.Voters, func(v string) bool { return v == by })
		h := whatsmeow.HashPollOptions([]string{o.Name})[0]
		if slices.ContainsFunc(picked, func(b []byte) bool { return bytes.Equal(b, h) }) {
			o.Voters = append(o.Voters, by)
		}
	}
}

func (a *App) onUndecryptable(e *events.UndecryptableMessage) {
	if e.DecryptFailMode == events.DecryptFailHide || e.Info.Chat.Server == types.NewsletterServer || e.Info.Chat == types.StatusBroadcastJID {
		return
	}
	text := "Waiting for this message. It may take a moment."
	if e.UnavailableType == events.UnavailableTypeViewOnce {
		text = "View-once message. Open it on your phone."
	}
	m := &Message{ID: e.Info.ID, Chat: a.chatOf(&e.Info), Sender: a.canonJID(e.Info.Sender), FromMe: e.Info.IsFromMe, TS: e.Info.Timestamp.UnixMilli(), Kind: "unsupported", Text: text, Status: StatusSent, ViewOnce: e.UnavailableType == events.UnavailableTypeViewOnce}
	a.update(false, func(t *Tx) {
		if t.Get(m.Chat, m.ID) == nil && t.Insert(&Row{Msg: m, SenderRaw: e.Info.Sender.ToNonAD().String(), ChatRaw: e.Info.Chat.String()}) && !m.FromMe {
			t.Chat(m.Chat).Unread++
		}
	})
}

func (a *App) onReceipt(e *events.Receipt) {
	a.learn(e.Sender, e.SenderAlt)
	chat, user := a.canonJID(e.Chat), a.canonJID(e.Sender)
	read := e.Type == types.ReceiptTypeRead || e.Type == types.ReceiptTypePlayed
	switch {
	case e.IsFromMe && (read || e.Type == types.ReceiptTypeReadSelf || e.Type == types.ReceiptTypePlayedSelf):
		a.update(false, func(t *Tx) { // read on another of your devices
			if chat == statusChat || !t.HasChat(chat) {
				return
			}
			var last int64
			for _, id := range e.MessageIDs {
				if r := t.Get(chat, id); r != nil {
					last = max(last, r.Msg.TS)
				}
			}
			if c := t.Chat(chat); last > c.ReadTS {
				c.ReadTS = last
				t.CountUnread(c)
			}
		})
	case !e.IsFromMe && (read || e.Type == types.ReceiptTypeDelivered):
		a.update(false, func(t *Tx) {
			for _, id := range e.MessageIDs {
				a.receipt(t, chat, id, user, e.Timestamp.UnixMilli(), e.Type)
			}
		})
	}
}

func (a *App) receipt(t *Tx, chat, id, user string, ts int64, kind types.ReceiptType) {
	r := t.Get(chat, id)
	if r == nil || !r.Msg.FromMe {
		return
	}
	t.Receipt(chat, id, user, ts, kind != types.ReceiptTypeDelivered)
	st := map[types.ReceiptType]int{types.ReceiptTypeDelivered: StatusDelivered, types.ReceiptTypeRead: StatusRead, types.ReceiptTypePlayed: StatusPlayed}[kind]
	if g := t.Group(chat); g != nil && len(g.Members) > 1 {
		// A group message only counts as read once everyone has read it.
		d, rd := t.ReceiptCounts(chat, id)
		switch others := len(g.Members) - 1; {
		case rd >= others:
			st = StatusRead
		case d >= others:
			st = StatusDelivered
		default:
			st = StatusSent
		}
	}
	if st > r.Msg.Status {
		r.Msg.Status = st
		t.Save(r)
	}
}

// ---- history ----

var historyMu sync.Mutex

func (a *App) onHistory(cli *whatsmeow.Client, h *waHistorySync.HistorySync) {
	historyMu.Lock()
	defer historyMu.Unlock()
	kind := h.GetSyncType()
	for _, p := range h.GetPhoneNumberToLidMappings() {
		lid, e1 := types.ParseJID(p.GetLidJID())
		pn, e2 := types.ParseJID(p.GetPnJID())
		if e1 == nil && e2 == nil {
			a.learn(lid, pn)
		}
	}
	for _, c := range h.GetConversations() {
		if c.GetPnJID() != "" || c.GetLidJID() != "" {
			x, _ := types.ParseJID(c.GetID())
			for _, alt := range []string{c.GetPnJID(), c.GetLidJID()} {
				if y, err := types.ParseJID(alt); err == nil {
					a.learn(x, y)
				}
			}
		}
	}
	if names := h.GetPushnames(); len(names) > 0 {
		a.update(false, func(t *Tx) {
			for _, p := range names {
				t.SetContact(a.canon(p.GetID()), "", p.GetPushname())
			}
		})
	}
	onDemand := kind == waHistorySync.HistorySync_ON_DEMAND
	// Small batches keep the database free for live messages meanwhile.
	convs := h.GetConversations()
	for len(convs) > 0 {
		n, size := 0, 0
		for n < len(convs) && (n == 0 || size < 1500) {
			size += len(convs[n].GetMessages())
			n++
		}
		batch := convs[:n]
		convs = convs[n:]
		a.update(true, func(t *Tx) {
			t.older = onDemand
			for _, c := range batch {
				a.importChat(t, cli, c, onDemand)
			}
		})
	}
	if list := h.GetStatusV3Messages(); len(list) > 0 {
		a.update(true, func(t *Tx) {
			t.older = true
			for _, w := range list {
				if e, err := cli.ParseWebMessage(types.StatusBroadcastJID, w); err == nil {
					a.apply(t, cli, e, w)
				}
			}
		})
	}
	if onDemand {
		for _, c := range h.GetConversations() {
			a.hub.Send(map[string]any{"t": "history", "chat": a.canon(c.GetID()), "count": len(c.GetMessages())})
			a.olderDone(a.canon(c.GetID()))
		}
		return
	}
	a.imported.Store(nowMS())
	if p := int(h.GetProgress()); kind == waHistorySync.HistorySync_RECENT || kind == waHistorySync.HistorySync_FULL {
		a.setState(func(s *State) { s.Syncing = pick(p >= 100, 0, p) })
	}
}

func (a *App) importChat(t *Tx, cli *whatsmeow.Client, h *waHistorySync.Conversation, onDemand bool) {
	jid, err := types.ParseJID(h.GetID())
	if err != nil || jid.Server == types.NewsletterServer || jid.Server == types.BroadcastServer {
		return
	}
	key := a.canonJID(jid)
	known := t.HasChat(key)
	msgs := h.GetMessages()
	if !known && len(msgs) == 0 && h.GetConversationTimestamp() == 0 {
		return
	}
	c := t.Chat(key)
	if !onDemand {
		if n := h.GetName(); n != "" && c.Name == "" {
			c.Name = n
		}
		c.TS = max(c.TS, int64(h.GetConversationTimestamp())*1000)
		if c.Ephemeral == 0 {
			c.Ephemeral = h.GetEphemeralExpiration()
		}
		if !known {
			c.Archived, c.MarkedUnread = h.GetArchived(), h.GetMarkedAsUnread()
			c.Pinned = int64(h.GetPinned()) * 1000
			if end := h.GetMuteEndTime(); end > 0 {
				c.MutedUntil = pick(end > 1<<53, int64(-1), int64(end))
			}
			c.ReadOnly = h.GetReadOnly()
		}
	}
	for _, p := range h.GetParticipant() {
		if l := p.GetMemberLabel().GetLabel(); l != "" {
			setTag(t, key, a.canon(p.GetUserJID()), l)
		}
	}
	for _, w := range slices.Backward(msgs) { // they come newest first
		e, err := cli.ParseWebMessage(jid, w.GetMessage())
		if err != nil {
			continue
		}
		a.apply(t, cli, e, w.GetMessage())
	}
	if !known {
		c.Unread = int(h.GetUnreadCount())
		c.ReadTS = t.readMarker(key, c.Unread, c.TS)
	}
}

// readMarker finds the time after which exactly n incoming messages exist.
func (t *Tx) readMarker(chat string, n int, latest int64) int64 {
	if n == 0 {
		return latest
	}
	var ts int64
	if t.err == nil && t.tx.QueryRow(`SELECT ts FROM messages WHERE chat=? AND from_me=0 AND kind<>'system' ORDER BY ts DESC LIMIT 1 OFFSET ?`, chat, n).Scan(&ts) != nil {
		return 0
	}
	return ts
}
