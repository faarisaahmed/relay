package main

import (
	"bytes"
	"errors"
	"fmt"
	"image"
	"image/color"
	"math"
	"os"
	"slices"
	"strings"
	"time"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"google.golang.org/protobuf/proto"
)

// The demo fills an empty database with invented people, so the app can be
// tried and tested without touching a real account.

const demoMe = "15550000001@s.whatsapp.net"

func demoPhoto(hue float64, w, h int) []byte {
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := range h {
		for x := range w {
			fy, fx := float64(y)/float64(h), float64(x)/float64(w)
			ridge := 0.62 + 0.1*math.Sin(fx*7+hue) + 0.05*math.Sin(fx*19)
			c := color.RGBA{uint8(120 + 110*fy), uint8(150 + 50*math.Sin(hue+fy)), uint8(210 - 90*fy), 255}
			if fy > ridge {
				d := (fy - ridge) / (1 - ridge)
				c = color.RGBA{uint8(40 + 30*d), uint8(80 + 40*math.Sin(hue)*d), uint8(70 + 10*d), 255}
			}
			img.Set(x, y, c)
		}
	}
	return toJPEG(img, 82)
}

func (a *App) startDemo() {
	a.demo = true
	a.setState(func(s *State) { s.WA, s.Me, s.Name, s.Demo = "connected", demoMe, "Sam Rivers", true })
	if len(a.store.JIDs(func(*Chat) bool { return true })) > 0 {
		return
	}
	p := func(n int) string { return fmt.Sprintf("1555010%04d@s.whatsapp.net", n) }
	people := []string{"Maya Okafor", "Dad", "Jonas Lindqvist", "Priya Raman", "Theo Marsh", "Lena Fischer", "Omar Haddad", "Grace Whitlock", "Ravi Menon", "Ines Duarte", "Callum Reid", "Yuki Tanabe"}
	now := time.Now().Truncate(time.Minute)
	n := 0
	add := func(t *Tx, chat, from string, ago time.Duration, m Message) *Message {
		n++
		m.ID, m.Chat, m.Sender, m.FromMe, m.TS = fmt.Sprintf("DEMO%08d", n), chat, from, from == demoMe, now.Add(-ago).UnixMilli()
		if m.Kind == "" {
			m.Kind = "text"
		}
		if m.Status == 0 {
			m.Status = pick(m.FromMe, StatusRead, StatusSent)
		}
		raw, _ := proto.Marshal(&waE2E.Message{Conversation: &m.Text})
		t.Insert(&Row{Msg: &m, SenderRaw: from, ChatRaw: chat, Raw: raw})
		return &m
	}
	photo := func(t *Tx, chat, from string, ago time.Duration, hue float64, w, h int, caption string) *Message {
		full := demoPhoto(hue, w, h)
		img, _, _ := image.Decode(bytes.NewReader(full))
		m := add(t, chat, from, ago, Message{Kind: "image", Text: caption, Media: &Media{Mime: "image/jpeg", Size: int64(len(full)), W: w, H: h, Thumb: toJPEG(shrink(img, 72), 55)}})
		_ = writeFile(a.mediaBase(chat, m.ID), full)
		return m
	}
	min, hr, day := time.Minute, time.Hour, 24*time.Hour
	hike := "120363000000000001@g.us"
	a.update(false, func(t *Tx) {
		for i, name := range people {
			t.SetContact(p(i), name, "")
		}
		t.SetContact("15550199999@s.whatsapp.net", "", "kit")
		t.SetGroup(&Group{JID: hike, Name: "Saturday hike 🥾", Topic: "Trail plans and lifts. Leave the car park by 8!", Owner: p(0), Created: now.Add(-90 * day).UnixMilli(),
			Members: []Member{{JID: demoMe, Admin: true}, {JID: p(0), Admin: true, Owner: true}, {JID: p(2)}, {JID: p(3)}, {JID: p(4)}, {JID: "15550199999@s.whatsapp.net"}}})
		t.Chat(hike).Name = "Saturday hike 🥾"

		add(t, hike, "", 26*hr, Message{Kind: "system", Text: "@" + userPart(p(0)) + " added @15550199999"})
		add(t, hike, p(0), 25*hr, Message{Text: "Morning all! Forecast looks *clear until 3pm* so I'd say we go for the ridge route"})
		photo(t, hike, p(2), 24*hr, 1.2, 1200, 800, "This was the view last year")
		ridge := add(t, hike, p(3), 23*hr, Message{Text: "Wow ok I'm in. How long is it?"})
		add(t, hike, p(0), 23*hr-2*min, Message{Text: "About 14 km, call it five hours with lunch", Quote: &Quote{ID: ridge.ID, Sender: p(3), Kind: "text", Text: ridge.Text}, Reactions: []Reaction{{Emoji: "👍", Sender: p(3)}, {Emoji: "👍", Sender: demoMe}, {Emoji: "🥾", Sender: p(2)}}})
		add(t, hike, demoMe, 22*hr, Message{Text: "I can drive, room for three"})
		add(t, hike, p(4), 3*hr, Message{Kind: "poll", Poll: &Poll{Name: "Where do we meet?", Options: []PollOption{{Name: "North car park", Voters: []string{p(0), p(2), demoMe}}, {Name: "Train station", Voters: []string{p(3)}}, {Name: "Mine, for coffee first"}}}})
		add(t, hike, p(2), 40*min, Message{Kind: "location", Location: &Location{Lat: 54.4609, Lng: -3.0886, Name: "North car park", Addr: "Ridge Road"}})
		add(t, hike, "15550199999@s.whatsapp.net", 12*min, Message{Text: "@15550000001 is there space for one more in your car?", Mentions: []string{demoMe}})
		c := t.Chat(hike)
		c.Pinned, c.Unread, c.Mentioned = now.UnixMilli(), 2, true
		c.ReadTS = now.Add(-41 * min).UnixMilli()

		maya := p(0)
		for i := range 160 {
			lines := []string{"Did you see the new place on Harbour Street?", "Not yet, is it any good?", "The dumplings are unreal", "Ok that settles it", "Friday?", "Friday works. 7?", "Booked it 🎉", "You're the best"}
			from := pick(i%2 == 0, maya, demoMe)
			add(t, maya, from, 20*day-time.Duration(i)*2*hr, Message{Text: lines[i%len(lines)]})
		}
		add(t, maya, maya, 5*hr, Message{Text: "Are you still ok to look after Biscuit this weekend?"})
		add(t, maya, demoMe, 5*hr-3*min, Message{Text: "Of course! Drop him round whenever"})
		photo(t, maya, maya, 4*hr, 3.4, 900, 1200, "")
		add(t, maya, maya, 4*hr-1*min, Message{Text: "He's already packed", Reactions: []Reaction{{Emoji: "❤️", Sender: demoMe}}})
		add(t, maya, demoMe, 2*hr, Message{Text: "Haha what does he eat? Same as last time?", Edited: true})
		wave := make([]byte, 64)
		for i := range wave {
			wave[i] = byte(20 + 70*math.Abs(math.Sin(float64(i)*0.37)*math.Sin(float64(i)*0.11+1)))
		}
		add(t, maya, maya, 9*min, Message{Kind: "voice", Media: &Media{Mime: "audio/ogg; codecs=opus", Duration: 14, Size: 31000, Wave: wave}})
		add(t, maya, maya, 8*min, Message{Text: "Everything's in the blue bag 💙 https://example.com/biscuit-care", Link: &Link{URL: "https://example.com/biscuit-care", Title: "Looking after Biscuit", Desc: "Meals, walks and the good treats"}})
		c = t.Chat(maya)
		c.Unread, c.ReadTS = 2, now.Add(-10*min).UnixMilli()

		add(t, p(1), p(1), 30*hr, Message{Kind: "document", Media: &Media{Mime: "application/pdf", File: "Boiler warranty.pdf", Size: 482113}})
		add(t, p(1), demoMe, 29*hr, Message{Text: "Got it, thanks Dad"})
		add(t, p(1), p(1), 28*hr, Message{Text: "Call your mother"})
		add(t, p(1), "", 6*hr, Message{Kind: "system", Text: "📞 Missed voice call"})
		texts := []string{"", "", "Sent you the slides, page 4 needs your numbers", "Thank you!! 🙏", "The keys are under the plant pot", "See you at the station", "Running ten minutes late, sorry", "Did the parcel arrive?", "That's hilarious", "Happy birthday! 🎂 Hope it's a good one", "Can you send me the address again?", "Let's catch up next week"}
		for i := 2; i < len(people); i++ {
			add(t, p(i), demoMe, time.Duration(i)*day+hr, Message{Text: "Hey, how's it going?"})
			add(t, p(i), pick(i%3 == 0, demoMe, p(i)), time.Duration(i)*day, Message{Text: texts[i], Status: pick(i%3 == 0, StatusDelivered, StatusSent)})
		}
		t.Chat(p(5)).MutedUntil = -1
		t.Chat(p(11)).Archived = true
		add(t, statusChat, p(3), 3*hr, Message{Text: "New job starts Monday! 🎉"})
		photo(t, statusChat, p(0), 2*hr, 5.1, 900, 1400, "Golden hour")
		photo(t, statusChat, p(0), 1*hr, 0.4, 900, 1400, "")
	})
}

func (a *App) demoSend(q *SendReq) (*Message, error) {
	m := &Message{ID: q.ID, Chat: q.Chat, Sender: demoMe, FromMe: true, TS: nowMS(), Kind: "text", Text: q.Text, Status: StatusSent, Mentions: q.Mentions, Poll: q.Poll, Location: q.Location}
	switch {
	case q.Poll != nil:
		m.Kind = "poll"
	case q.Location != nil:
		m.Kind = "location"
	case q.Contact != nil:
		m.Kind, m.Contacts = "contact", []ContactCard{*q.Contact}
	case q.Forward != nil:
		r, err := a.store.Get(q.Forward.Chat, q.Forward.ID)
		if err != nil {
			return nil, err
		}
		m.Kind, m.Text, m.Media, m.Forwarded = r.Msg.Kind, r.Msg.Text, r.Msg.Media, !q.Plain
		if b, err := os.ReadFile(a.mediaBase(q.Forward.Chat, q.Forward.ID)); err == nil {
			_ = writeFile(a.mediaBase(q.Chat, q.ID), b)
		}
	case q.file != "":
		f, err := prepare(a.ctx, q)
		if err != nil {
			return nil, err
		}
		defer f.cleanup()
		a.keepCopy(q.Chat, q.ID, f.path, f.mime)
		st, err := os.Stat(f.path)
		if err != nil {
			return nil, err
		}
		m.Kind = pick(q.Kind == "gif", "video", q.Kind)
		m.Media = &Media{Mime: f.mime, Size: st.Size(), W: f.w, H: f.h, Duration: f.secs, Thumb: f.thumb, Wave: f.wave, File: q.Name, Gif: q.Kind == "gif"}
	case strings.TrimSpace(q.Text) == "":
		return nil, errors.New("empty message")
	}
	if l, ok := a.previews.Load(q.Link); ok && q.Link != "" {
		m.Link = l.(*Link)
	}
	if q.Quote != nil {
		if r, err := a.store.Get(q.Quote.Chat, q.Quote.ID); err == nil {
			m.Quote = &Quote{ID: r.Msg.ID, Sender: r.Msg.Sender, Kind: r.Msg.Kind, Text: clip(preview(r.Msg), 300)}
		}
	}
	raw, _ := proto.Marshal(&waE2E.Message{Conversation: &m.Text})
	a.update(false, func(t *Tx) { t.Insert(&Row{Msg: m, SenderRaw: demoMe, ChatRaw: q.Chat, Raw: raw}) })
	out := *m // the simulated receipts below keep changing the stored copy
	go func() {
		peer := q.Chat
		if g := a.store.Group(q.Chat); g != nil {
			peer = g.Members[1].JID
		}
		set := func(s int) {
			a.update(false, func(t *Tx) {
				if r := t.Get(q.Chat, q.ID); r != nil {
					r.Msg.Status = s
					t.Save(r)
				}
			})
		}
		sleep(a.ctx, 400*time.Millisecond)
		set(StatusDelivered)
		sleep(a.ctx, 600*time.Millisecond)
		set(StatusRead)
		a.hub.Send(map[string]any{"t": "typing", "chat": q.Chat, "sender": peer, "on": true})
		sleep(a.ctx, 1500*time.Millisecond)
		text := "Got it 👍"
		var fresh *Message
		a.update(false, func(t *Tx) {
			fresh = &Message{ID: "ECHO" + q.ID, Chat: q.Chat, Sender: peer, TS: nowMS(), Kind: "text", Text: text, Status: StatusSent}
			t.Insert(&Row{Msg: fresh, SenderRaw: peer, ChatRaw: q.Chat, Raw: raw})
			t.Chat(q.Chat).Unread++
		})
		a.hub.Send(map[string]any{"t": "typing", "chat": q.Chat, "sender": peer, "on": false})
	}()
	return &out, nil
}

func (a *App) demoGroup(q *GroupReq) (any, error) {
	if q.Action == "create" {
		jid := fmt.Sprintf("12036399%010d@g.us", nowMS()%1e10)
		g := &Group{JID: jid, Name: q.Name, Owner: demoMe, Created: nowMS(), Members: []Member{{JID: demoMe, Admin: true, Owner: true}}}
		for _, m := range q.Members {
			g.Members = append(g.Members, Member{JID: m})
		}
		a.update(false, func(t *Tx) { t.SetGroup(g); c := t.Chat(jid); c.Name, c.TS = q.Name, nowMS() })
		return a.store.Chat(jid), nil
	}
	if q.Action == "invite" {
		return map[string]string{"link": "https://example.com/demo-invite"}, nil
	}
	a.update(false, func(t *Tx) {
		g := t.Group(q.JID)
		if g == nil {
			return
		}
		has := func(m Member) bool { return slices.Contains(q.Members, m.JID) }
		switch q.Action {
		case "name":
			g.Name = q.Name
			t.Chat(q.JID).Name = q.Name
		case "topic":
			g.Topic = q.Name
		case "announce":
			g.Announce = q.On
		case "locked":
			g.Locked = q.On
		case "remove":
			g.Members = slices.DeleteFunc(g.Members, has)
		case "add":
			for _, m := range q.Members {
				g.Members = append(g.Members, Member{JID: m})
			}
		case "promote", "demote":
			for i := range g.Members {
				if has(g.Members[i]) {
					g.Members[i].Admin = q.Action == "promote"
				}
			}
		case "leave":
			t.Chat(q.JID).ReadOnly = true
		}
		t.SetGroup(g)
	})
	return a.store.Group(q.JID), nil
}
