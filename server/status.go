package main

import (
	"context"
	"errors"
	"fmt"
	"reflect"
	"slices"
	"sync"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

// whatsmeow addresses a status to phone numbers, which WhatsApp now turns down
// with "404". Here it goes out the way current apps do it: from your hidden id
// to everyone else's.

// post sends a message anywhere, statuses included.
func (a *App) post(ctx context.Context, cli *whatsmeow.Client, to types.JID, msg *waE2E.Message, extra whatsmeow.SendRequestExtra) error {
	if to != types.StatusBroadcastJID {
		_, err := cli.SendMessage(ctx, to, msg, extra)
		return err
	}
	if extra.ID == "" {
		extra.ID = cli.GenerateMessageID()
	}
	return a.postStatus(ctx, cli, msg, extra.ID)
}

func (a *App) postStatus(ctx context.Context, cli *whatsmeow.Client, msg *waE2E.Message, id string) error {
	lock := sendLock(cli)
	if lock == nil {
		return errors.New("this version of Relay can't post a status; update it on the Mac")
	}
	people, skipped, err := statusPeople(ctx, cli)
	if err != nil {
		return fmt.Errorf("couldn't work out who may see your status: %w", err)
	}
	if len(people) == 0 {
		return errors.New("nobody can see your status: none of the people it's shared with use WhatsApp")
	}
	in, me, to := cli.DangerousInternals(), cli.Store.GetLID(), types.StatusBroadcastJID

	lock.Lock()
	defer lock.Unlock()
	if err = in.AddRecentMessage(ctx, to, id, msg, nil); err != nil { // for phones that ask for it again
		return err
	}
	if s := msg.GetMessageContextInfo().GetMessageSecret(); s != nil {
		if err = cli.Store.MsgSecrets.PutMessageSecret(ctx, to, me, id, s); err != nil {
			a.log("keep a status key: %v", err)
		}
	}
	wait := in.WaitResponse(id)
	data, err := sendGroup(in.SendGroup, ctx, me, to, append(people, me.ToNonAD()), id, msg)
	if err != nil {
		in.CancelResponse(id, wait)
		return err
	}
	select {
	case res := <-wait:
		if res.Tag == "stream:error" || res.Tag == "xmlstreamend" {
			if res, err = in.RetryFrame(ctx, "message send", id, data, res, 0); err != nil {
				return err
			}
		}
		at := res.AttrGetter()
		if code := at.OptionalInt("error"); code != 0 {
			a.log("status refused: %d, for %d people (%d without an id)", code, len(people), skipped)
			return fmt.Errorf("WhatsApp didn't accept your status (error %d)", code)
		}
		a.log("status sent to %d people (%d without an id)", len(people), skipped)
		return nil
	case <-ctx.Done():
		in.CancelResponse(id, wait)
		return ctx.Err()
	}
}

// sendGroup calls whatsmeow's own function, whose last argument has a type
// that can't be named from here. Its zero value is what a status needs.
func sendGroup[X any](f func(context.Context, types.JID, types.JID, []types.JID, types.MessageID, *waE2E.Message, *whatsmeow.MessageDebugTimings, X) (string, []byte, error),
	ctx context.Context, me, to types.JID, people []types.JID, id string, msg *waE2E.Message) ([]byte, error) {
	var none X
	_, data, err := f(ctx, me, to, people, id, msg, &whatsmeow.MessageDebugTimings{}, none)
	return data, err
}

// sendLock is the client's own lock around sending. Encrypting two messages
// to one person at the same time would break the chat's keys.
func sendLock(cli *whatsmeow.Client) *sync.Mutex {
	f := reflect.ValueOf(cli).Elem().FieldByName("messageSendLock")
	if !f.IsValid() || f.Type() != reflect.TypeFor[sync.Mutex]() {
		return nil
	}
	return (*sync.Mutex)(f.Addr().UnsafePointer())
}

// statusPeople lists who gets a status, following the privacy setting on the
// account, and how many of them have no hidden id (they aren't on WhatsApp).
func statusPeople(ctx context.Context, cli *whatsmeow.Client) ([]types.JID, int, error) {
	rules, err := cli.GetStatusPrivacy(ctx)
	if err != nil {
		return nil, 0, err
	}
	contacts, err := cli.Store.Contacts.GetAllContacts(ctx)
	if err != nil {
		return nil, 0, err
	}
	var saved []types.JID
	for j, c := range contacts {
		if c.FullName != "" { // the rest are only names seen in groups
			saved = append(saved, j)
		}
	}
	rule := rules[0]
	var ask []types.JID
	for _, j := range append(slices.Clone(rule.List), saved...) {
		if j = j.ToNonAD(); j.Server == types.DefaultUserServer && !slices.Contains(ask, j) {
			ask = append(ask, j)
		}
	}
	ids, err := cli.Store.LIDs.GetManyLIDsForPNs(ctx, ask)
	if err != nil {
		return nil, 0, err
	}
	known := make(map[types.JID]types.JID, len(ask))
	for pn, lid := range ids {
		known[pn.ToNonAD()] = lid.ToNonAD()
	}
	ask = slices.DeleteFunc(ask, func(j types.JID) bool { return !known[j].IsEmpty() })
	for some := range slices.Chunk(ask, 50) {
		info, err := cli.GetUserInfo(ctx, some)
		if err != nil {
			return nil, 0, err
		}
		for pn, i := range info {
			if !i.LID.IsEmpty() {
				known[pn.ToNonAD()] = i.LID.ToNonAD()
			}
		}
	}
	return audience(rule, saved, known, cli.Store.GetJID(), cli.Store.GetLID())
}

// audience applies one privacy rule. Anything it doesn't recognise stops the
// post rather than showing it to too many people.
func audience(rule types.StatusPrivacy, saved []types.JID, known map[types.JID]types.JID, mePN, meLID types.JID) (out []types.JID, skipped int, err error) {
	hidden := func(j types.JID) types.JID {
		if j = j.ToNonAD(); j.Server == types.HiddenUserServer {
			return j
		}
		return known[j]
	}
	from := saved
	barred := map[types.JID]bool{mePN.ToNonAD(): true, meLID.ToNonAD(): true}
	switch rule.Type {
	case types.StatusPrivacyTypeContacts:
	case types.StatusPrivacyTypeWhitelist:
		from = rule.List
	case types.StatusPrivacyTypeBlacklist:
		for _, j := range rule.List {
			barred[j.ToNonAD()] = true
			if h := hidden(j); !h.IsEmpty() {
				barred[h] = true
			}
		}
	default:
		return nil, 0, fmt.Errorf("unknown status privacy %q", rule.Type)
	}
	for _, j := range from {
		h := hidden(j)
		switch {
		case barred[j.ToNonAD()] || barred[h]:
		case h.Server != types.HiddenUserServer:
			skipped++
		default:
			barred[h] = true // once is enough
			out = append(out, h)
		}
	}
	return out, skipped, nil
}
