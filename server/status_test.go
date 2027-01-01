package main

import (
	"slices"
	"testing"

	"go.mau.fi/whatsmeow/types"
)

func TestStatusAudience(t *testing.T) {
	t.Parallel()
	pn := func(s string) types.JID { return types.NewJID(s, types.DefaultUserServer) }
	lid := func(s string) types.JID { return types.NewJID(s, types.HiddenUserServer) }
	known := map[types.JID]types.JID{pn("1"): lid("91"), pn("2"): lid("92"), pn("3"): lid("93"), pn("7"): lid("97")}
	saved := []types.JID{pn("1"), pn("2"), lid("92"), pn("3"), pn("4"), pn("7")} // 4 isn't on WhatsApp, 7 is me
	for name, c := range map[string]struct {
		rule    types.StatusPrivacy
		want    []string
		skipped int
	}{
		"contacts":         {types.StatusPrivacy{Type: types.StatusPrivacyTypeContacts}, []string{"91", "92", "93"}, 1},
		"except a number":  {types.StatusPrivacy{Type: types.StatusPrivacyTypeBlacklist, List: []types.JID{pn("2")}}, []string{"91", "93"}, 1},
		"except an id":     {types.StatusPrivacy{Type: types.StatusPrivacyTypeBlacklist, List: []types.JID{lid("92"), pn("4")}}, []string{"91", "93"}, 0},
		"only these":       {types.StatusPrivacy{Type: types.StatusPrivacyTypeWhitelist, List: []types.JID{pn("3"), lid("55")}}, []string{"93", "55"}, 0},
		"only nobody":      {types.StatusPrivacy{Type: types.StatusPrivacyTypeWhitelist}, nil, 0},
		"only me, in fact": {types.StatusPrivacy{Type: types.StatusPrivacyTypeWhitelist, List: []types.JID{lid("97")}}, nil, 0},
	} {
		me := pn("7")
		me.Device = 5
		got, skipped, err := audience(c.rule, saved, known, me, lid("97"))
		var users []string
		for _, j := range got {
			if j.Server != types.HiddenUserServer {
				t.Errorf("%s: %s isn't a hidden id", name, j)
			}
			users = append(users, j.User)
		}
		if err != nil || !slices.Equal(users, c.want) || skipped != c.skipped {
			t.Errorf("%s: %v, %d skipped, %v", name, users, skipped, err)
		}
	}
	if got, _, err := audience(types.StatusPrivacy{Type: "closefriends"}, saved, known, pn("7"), lid("97")); err == nil || got != nil {
		t.Errorf("an unknown rule let %v through", got)
	}
}

// The lock is reached by name, so a library update that renames it must fail here.
func TestStatusSendLock(t *testing.T) {
	t.Parallel()
	_, cli := newTestApp(t)
	l := sendLock(cli)
	if l == nil || !l.TryLock() {
		t.Fatal("the client's send lock has moved")
	}
	if sendLock(cli).TryLock() {
		t.Fatal("not the same lock")
	}
	l.Unlock()
}
