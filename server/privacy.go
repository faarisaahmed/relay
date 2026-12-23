package main

import (
	"context"
	"errors"
	"slices"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"google.golang.org/protobuf/proto"
)

// WhatsApp's own privacy settings, which count on every device.

// Each setting by WhatsApp's name for it, with the values it takes.
var privacyChoices = map[string][]string{
	"last": {"all", "contacts", "contact_blacklist", "none"}, "profile": {"all", "contacts", "contact_blacklist", "none"},
	"status": {"all", "contacts", "contact_blacklist", "none"}, "groupadd": {"all", "contacts", "contact_blacklist", "none"},
	"online": {"all", "match_last_seen"}, "readreceipts": {"all", "none"}, "calladd": {"all", "known"}, "messages": {"all", "contacts"},
}

type Privacy struct {
	Settings map[string]string `json:"settings"`
	Blocked  []string          `json:"blocked"`
}

func (a *App) privacy(ctx context.Context) map[string]string {
	if a.demo {
		a.gifMu.Lock()
		defer a.gifMu.Unlock()
		out := map[string]string{}
		for k, v := range privacyChoices {
			if out[k] = v[0]; a.demoPriv[k] != "" {
				out[k] = a.demoPriv[k]
			}
		}
		return out
	}
	cli := a.client()
	if cli == nil {
		return nil
	}
	p := cli.GetPrivacySettings(ctx) // remembered by the library between changes
	return map[string]string{"last": string(p.LastSeen), "profile": string(p.Profile), "status": string(p.Status), "groupadd": string(p.GroupAdd),
		"online": string(p.Online), "readreceipts": string(p.ReadReceipts), "calladd": string(p.CallAdd), "messages": string(p.Messages)}
}

func (a *App) Privacy(ctx context.Context) (*Privacy, error) {
	out := &Privacy{Blocked: []string{}}
	if !a.demo {
		cli, err := a.online(ctx)
		if err != nil {
			return nil, err
		}
		l, err := cli.GetBlocklist(ctx, "")
		if err != nil {
			return nil, err
		}
		for _, x := range l.Items {
			out.Blocked = append(out.Blocked, a.canonJID(pick(x.PN.IsEmpty(), x.LID, x.PN)))
		}
	}
	out.Settings = a.privacy(ctx)
	return out, nil
}

func (a *App) SetPrivacy(ctx context.Context, name, value string, seconds int64) error {
	if name != "timer" && !slices.Contains(privacyChoices[name], value) {
		return errors.New("unknown setting")
	}
	if name == "timer" && !slices.Contains([]int64{0, 86400, 604800, 7776000}, seconds) {
		return errors.New("WhatsApp doesn't have that timer")
	}
	if a.demo {
		a.gifMu.Lock()
		defer a.gifMu.Unlock()
		if a.demoPriv == nil {
			a.demoPriv = map[string]string{}
		}
		a.demoPriv[name] = value
		return nil
	}
	cli, err := a.online(ctx)
	if err != nil {
		return err
	}
	if name == "timer" {
		return cli.SetDefaultDisappearingTimer(ctx, time.Duration(seconds)*time.Second)
	}
	_, err = cli.SetPrivacySetting(ctx, types.PrivacySettingType(name), types.PrivacySetting(value))
	return err
}

// known says whether you saved this person or have written to them.
func (a *App) known(jid string) bool { return a.store.Saved(jid) || a.store.Wrote(jid) }

// hushed: calls from strangers don't ring when WhatsApp is set that way.
func (a *App) hushed(from string) bool {
	return !a.known(from) && a.privacy(a.ctx)["calladd"] == "known"
}

// highlight says whether a message matters in a chat set to highlights only.
func (a *App) highlight(m *Message) bool { return a.forMe(m) || a.store.Saved(m.Sender) }

func (s *Store) Saved(jid string) bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	c := s.contacts[jid]
	return c != nil && c.Name != ""
}

// Wrote says whether you ever sent something to a chat.
func (s *Store) Wrote(chat string) bool {
	var n int
	_ = s.db.QueryRow(`SELECT 1 FROM messages WHERE chat=? AND json_extract(doc,'$.fromMe') AND kind<>'system' LIMIT 1`, chat).Scan(&n)
	return n == 1
}

// ---- your contact link ----

func (a *App) ContactLink(ctx context.Context, fresh bool) (map[string]string, error) {
	if a.demo {
		return map[string]string{"link": "https://wa.me/qr/" + pick(fresh, "DEMO2", "DEMO1")}, nil
	}
	cli, err := a.online(ctx)
	if err != nil {
		return nil, err
	}
	l, err := cli.GetContactQRLink(ctx, fresh)
	return map[string]string{"link": l}, err
}

func (a *App) OpenContactLink(ctx context.Context, link string) (map[string]string, error) {
	i := strings.Index(link, "wa.me/qr/")
	if i < 0 {
		return nil, errors.New("that isn't a WhatsApp contact code")
	}
	if a.demo {
		return map[string]string{"jid": "15550100003@s.whatsapp.net"}, nil
	}
	cli, err := a.online(ctx)
	if err != nil {
		return nil, err
	}
	t, err := cli.ResolveContactQRLink(ctx, link[i+len("wa.me/qr/"):])
	if err != nil {
		return nil, errors.New("that code no longer works")
	}
	jid := a.canonJID(t.JID)
	a.update(false, func(x *Tx) { x.SetContact(jid, "", t.PushName) })
	return map[string]string{"jid": jid}, nil
}

// ---- adding to a poll ----

func (a *App) AddPollOption(ctx context.Context, chat, id, name string) error {
	name = strings.TrimSpace(name)
	r, jid, err := a.row(chat, id)
	if err != nil {
		return err
	}
	p := r.Msg.Poll
	if p == nil || !p.Open || p.End > 0 && p.End < nowMS() {
		return errors.New("options can't be added to this poll")
	}
	if name == "" || len([]rune(name)) > 100 || len(p.Options) >= 12 || slices.ContainsFunc(p.Options, func(o PollOption) bool { return o.Name == name }) {
		return errors.New("that option can't be added")
	}
	if !a.demo {
		cli, err := a.online(ctx)
		if err != nil {
			return err
		}
		b, _ := proto.Marshal(&waE2E.Message{PollAddOptionMessage: &waE2E.PollAddOptionMessage{PollCreationMessageKey: r.key(jid), AddOption: &waE2E.PollCreationMessage_Option{OptionName: &name}}})
		enc, iv, err := cli.DangerousInternals().EncryptMsgSecret(ctx, ownFor(cli, r), r.info().Chat, r.sender(), id, whatsmeow.EncSecretPollAddOption, b)
		if err != nil {
			return err
		}
		if _, err = cli.SendMessage(ctx, jid, &waE2E.Message{SecretEncryptedMessage: &waE2E.SecretEncryptedMessage{TargetMessageKey: r.key(jid), EncPayload: enc, EncIV: iv, SecretEncType: waE2E.SecretEncryptedMessage_POLL_ADD_OPTION.Enum()}}); err != nil {
			return err
		}
	}
	a.update(false, func(t *Tx) { addOption(t, chat, id, name) })
	return nil
}

func addOption(t *Tx, chat, id, name string) {
	r := t.Get(chat, id)
	if r == nil || r.Msg.Poll == nil || !r.Msg.Poll.Open || name == "" || len(r.Msg.Poll.Options) >= 30 || slices.ContainsFunc(r.Msg.Poll.Options, func(o PollOption) bool { return o.Name == name }) {
		return
	}
	p := *r.Msg.Poll
	p.Options = append(slices.Clone(p.Options), PollOption{Name: name})
	r.Msg.Poll = &p
	t.Save(r)
}
