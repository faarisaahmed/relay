package main

import (
	"context"
	"errors"
	"slices"
	"strings"
	"time"

	"github.com/purpshell/meowcaller"
	"go.mau.fi/whatsmeow/types"
)

// Calls with several people: who is there, whose picture is whose, raised
// hands, reactions, links and the waiting room.

func (p *Phone) wireGroup(l *waLine) {
	c, id := l.Call, l.ID()
	c.ReceiveVideo(nil) // pictures come with their owner from here on
	c.OnGroupState(func(s meowcaller.GroupCallState) {
		var people []Talker
		for _, x := range s.Participants {
			t := Talker{JID: p.whoIs(x.PN, x.JID), On: x.State == "connected", Hand: x.HandRaised}
			if t.JID != p.app.me() && !slices.ContainsFunc(people, func(o Talker) bool { return o.JID == t.JID }) {
				people = append(people, t)
			}
		}
		p.change(id, func(c *PhoneCall) { c.People = p.withStreams(people) })
		if slices.ContainsFunc(people, func(t Talker) bool { return t.On }) {
			p.answered(id)
		}
	})
	c.OnHandRaise(func(h meowcaller.HandRaiseState) {
		who := p.whoIs(types.EmptyJID, h.Participant)
		p.change(id, func(c *PhoneCall) {
			if who == p.app.me() {
				c.Hand = h.Raised
				return
			}
			c.People = slices.Clone(c.People)
			for i := range c.People {
				if c.People[i].JID == who {
					c.People[i].Hand = h.Raised
				}
			}
		})
	})
	c.OnReaction(func(r meowcaller.CallReaction) {
		if !r.Removed && r.Emoji != "" {
			p.reacted(id, p.whoIs(types.EmptyJID, r.Sender), r.Emoji)
		}
	})
	c.OnParticipantVideoFrame(func(f meowcaller.ParticipantVideoFrame) {
		if n := p.stream(id, p.whoIs(types.EmptyJID, f.Sender)); n > 0 {
			p.show(n, f.AccessUnit, f.Orientation&3)
		}
	})
	c.OnWaitingRoomState(func(s meowcaller.WaitingRoomState) {
		var asking []string
		if s.IsAdmin {
			for _, u := range s.Users {
				asking = append(asking, p.whoIs(u.PN, u.JID))
			}
		}
		p.change(id, func(c *PhoneCall) { c.Waiting, c.Asking = s.InWaitingRoom, asking })
		if !s.InWaitingRoom && p.Current().Link != "" {
			p.answered(id)
		}
	})
}

func (p *Phone) whoIs(pn, jid types.JID) string {
	p.app.learn(jid, pn)
	return p.app.canonJID(pick(pn.IsEmpty(), jid, pn))
}

func (p *Phone) reacted(id, who, emoji string) {
	p.app.hub.Send(map[string]any{"t": "callReaction", "id": id, "sender": who, "emoji": emoji})
}

// stream is the number a person's pictures carry, 0 if there is no such call.
func (p *Phone) stream(id, who string) int {
	p.mu.Lock()
	if p.cur == nil || p.cur.ID != id || who == "" || who == p.app.me() {
		p.mu.Unlock()
		return 0
	}
	n, ok := p.streams[who]
	if !ok {
		if n = len(p.streams) + 1; n > 250 {
			p.mu.Unlock()
			return 0
		}
		p.streams[who] = n
	}
	p.mu.Unlock()
	if !ok {
		p.change(id, func(c *PhoneCall) {
			if !slices.ContainsFunc(c.People, func(t Talker) bool { return t.JID == who }) {
				c.People = append(slices.Clone(c.People), Talker{JID: who, On: true})
			}
			c.People = p.withStreams(c.People)
		})
	}
	return n
}

// withStreams needs p.mu.
func (p *Phone) withStreams(l []Talker) []Talker {
	l = slices.Clone(l)
	for i := range l {
		l[i].Stream = p.streams[l[i].JID]
	}
	return l
}

// actGroup does what only makes sense with several people on the line.
func (p *Phone) actGroup(ctx context.Context, l line, t *target) error {
	g, ok := l.(party)
	if !ok {
		return errors.New("not possible in this call")
	}
	switch t.Action {
	case "hand":
		err := g.SetHandRaised(t.On)
		if err == nil {
			p.change(t.ID, func(c *PhoneCall) { c.Hand = t.On })
		}
		return err
	case "react":
		if t.Emoji == "" || len(t.Emoji) > 64 {
			return errors.New("no emoji")
		}
		return g.SendReaction(t.Emoji)
	case "add":
		return g.AddParticipant(ctx, t.Text)
	case "admit":
		return g.AdmitParticipant(ctx, t.Text)
	case "deny":
		return g.DenyParticipant(ctx, t.Text)
	}
	return errors.New("unknown action")
}

// CallLink makes a link others can use to join a call.
func (p *Phone) CallLink(ctx context.Context, video bool) (string, error) {
	if p.app.demo {
		return "https://call.whatsapp.com/" + pick(video, "video", "voice") + "/demo" + randomKey(6), nil
	}
	mc := p.mc.Load()
	if mc == nil {
		return "", errors.New("calls need an update of the bridge. Run ./relay.sh update on the Mac")
	}
	if _, err := p.app.online(ctx); err != nil {
		return "", err
	}
	l, err := mc.CreateCallLink(ctx, meowcaller.CallLinkOptions{Video: video})
	if err != nil {
		p.app.log("call link: %v", err)
		return "", errors.New("WhatsApp didn't make a link. Try again")
	}
	return l.URL, nil
}

// ---- made-up group calls ----

func demoPeople(a *App, chat string, picked []string, on bool) (out []Talker) {
	if len(picked) == 0 {
		if g := a.store.Group(chat); g != nil {
			for _, m := range g.Members {
				if m.JID != demoMe && len(picked) < 3 {
					picked = append(picked, m.JID)
				}
			}
		} else {
			picked = []string{"15550100000@s.whatsapp.net", "15550100001@s.whatsapp.net"}
		}
	}
	for _, j := range picked {
		out = append(out, Talker{JID: j, On: on})
	}
	return
}

func (l *demoLine) SendReaction(e string) error {
	if people := l.p.Current().People; len(people) > 0 {
		time.AfterFunc(300*time.Millisecond, func() { l.p.reacted(l.id, people[0].JID, e) })
	}
	return nil
}
func (l *demoLine) SetHandRaised(on bool) error {
	l.p.change(l.id, func(c *PhoneCall) {
		if c.People = slices.Clone(c.People); len(c.People) > 1 {
			c.People[1].Hand = on
		}
	})
	return nil
}
func (l *demoLine) AddParticipant(_ context.Context, who string) error {
	if !strings.Contains(who, "@") {
		return errors.New("nobody")
	}
	l.group = true
	l.p.change(l.id, func(c *PhoneCall) {
		if !c.Group {
			c.Group, c.PeerVideo = true, false
			c.People = []Talker{{JID: c.Chat, On: true}}
		}
		c.People = append(slices.Clone(c.People), Talker{JID: who, On: true})
		c.Asking = slices.DeleteFunc(slices.Clone(c.Asking), func(j string) bool { return j == who })
	})
	return nil
}
func (l *demoLine) AdmitParticipant(ctx context.Context, who string) error {
	return l.AddParticipant(ctx, who)
}
func (l *demoLine) DenyParticipant(_ context.Context, who string) error {
	l.p.change(l.id, func(c *PhoneCall) {
		c.Asking = slices.DeleteFunc(slices.Clone(c.Asking), func(j string) bool { return j == who })
	})
	return nil
}
