package main

import (
	"bytes"
	_ "embed"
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

// A ball going round, for a GIF.
//
//go:embed demo.mp4
var demoGIF []byte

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
		m.ID, m.Chat, m.Sender, m.FromMe, m.TS = m.ID+fmt.Sprintf("DEMO%08d", n), chat, from, from == demoMe, now.Add(-ago).UnixMilli()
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
	gif := func(t *Tx, chat, from string, ago time.Duration) {
		img, _, _ := image.Decode(bytes.NewReader(demoPhoto(2.6, 320, 240)))
		m := add(t, chat, from, ago, Message{Kind: "video", Media: &Media{Mime: "video/mp4", Size: int64(len(demoGIF)), W: 320, H: 240, Duration: 1, Gif: true, Thumb: toJPEG(shrink(img, 72), 55)}})
		_ = writeFile(a.mediaBase(chat, m.ID), demoGIF)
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

		// A community with announcements and three groups.
		town, news := "120363000000000010@g.us", "120363000000000011@g.us"
		folk := []Member{{JID: demoMe, Admin: true}, {JID: p(6), Admin: true, Owner: true, Tag: "Chair"}, {JID: p(0)}, {JID: p(3), Tag: "Treasurer"}, {JID: p(7)}, {JID: p(9)}, {JID: p(10)}}
		group := func(jid, name, topic string, g Group) {
			g.JID, g.Name, g.Topic, g.Owner, g.Created, g.Members = jid, name, topic, p(6), now.Add(-200*day).UnixMilli(), slices.Clone(folk)
			t.SetGroup(&g)
			c := t.Chat(jid)
			c.Name, c.Community, c.Parent, c.News, c.TS = name, g.Community, g.Parent, g.News, g.Created
		}
		group(town, "Harbour Neighbours", "Everything happening between the bridge and the lighthouse", Group{Community: true, Approval: true})
		group(news, "Harbour Neighbours", "", Group{Parent: town, News: true, Announce: true})
		garden, repair := "120363000000000012@g.us", "120363000000000015@g.us"
		group(garden, "Community garden 🌱", "Watering rota and seed swaps", Group{Parent: town, Approval: true})
		group(repair, "Repair café", "", Group{Parent: town})
		add(t, news, p(6), 50*hr, Message{Text: "Welcome everyone! Announcements go here, chat happens in the groups below."})
		quay := add(t, news, p(6), 5*hr, Message{Text: "The *quay path is closed* until Friday while they fix the railings. Please use Mill Lane.", Reactions: []Reaction{{Emoji: "👍", Sender: p(0)}, {Emoji: "🙏", Sender: p(7)}}})
		add(t, threadOf(news, quay.ID), p(7), 4*hr, Message{Text: "Is Mill Lane ok with a pushchair?"})
		add(t, threadOf(news, quay.ID), p(6), 4*hr-6*min, Message{Text: "Yes, they've put a ramp at the steps"})
		countReplies(t, threadOf(news, quay.ID))
		t.Chat(news).Unread, t.Chat(news).ReadTS = 1, now.Add(-6*hr).UnixMilli()
		rota := add(t, garden, p(3), 74*hr, Message{Text: "Watering rota: Mon Grace, Wed Ines, Fri Callum, weekends whoever is around"})
		a.pin(t, garden, p(3), rota.ID, now.Add(5*day).UnixMilli(), now.Add(-74*hr).UnixMilli()+1)
		sat := now.Add(3 * day)
		add(t, garden, p(9), 9*hr, Message{Kind: "event", Event: &Event{Name: "Spring planting", Desc: "Bring gloves. Tea and cake after.", Start: time.Date(sat.Year(), sat.Month(), sat.Day(), 10, 0, 0, 0, time.Local).UnixMilli(), Place: "Garden gate, Mill Lane", Going: []string{p(9), p(3), p(10)}, Maybe: []string{p(0)}}})
		add(t, garden, p(10), 7*hr, Message{Text: "@all who has the shed key?", Everyone: true})
		t.Chat(garden).Unread, t.Chat(garden).Mentioned, t.Chat(garden).ReadTS = 1, true, now.Add(-8*hr).UnixMilli()
		add(t, repair, p(0), 30*hr, Message{Kind: "poll", Poll: &Poll{Name: "Which evening suits you?", Options: []PollOption{{Name: "Tuesday", Voters: []string{p(0), p(7)}}, {Name: "Thursday", Voters: []string{p(3)}}}}})
		t.Chat(repair).ReadTS = t.Chat(repair).TS
		once := photo(t, p(8), p(8), 95*min, 2.2, 900, 1200, "")
		r := t.Get(p(8), once.ID)
		r.Msg.ViewOnce, r.Msg.Media.Thumb = true, nil
		t.Save(r)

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
		add(t, p(1), p(1), 6*hr, Message{ID: "call-", Kind: "system", Text: "📞 Missed voice call"})
		add(t, maya, demoMe, 27*hr, Message{ID: "call-", Kind: "system", Text: "📹 Video call · 12:40"})
		add(t, p(3), p(3), 3*day+2*hr, Message{ID: "call-", Kind: "system", Text: "📞 Voice call · 3:05"})
		odd := "15550177777@s.whatsapp.net" // nobody Sam knows
		t.SetContact(odd, "", "Delivery Support")
		add(t, odd, odd, 26*hr, Message{Text: "Your parcel is on hold. Pay the fee here: https://example.com/parcel"})
		t.Chat(odd).ReadTS = t.Chat(odd).TS
		texts := []string{"", "", "Sent you the slides, page 4 needs your numbers", "Thank you!! 🙏", "The keys are under the plant pot", "See you at the station", "Running ten minutes late, sorry", "Did the parcel arrive?", "That's hilarious", "Happy birthday! 🎂 Hope it's a good one", "Can you send me the address again?", "Let's catch up next week"}
		for i := 2; i < len(people); i++ {
			add(t, p(i), demoMe, time.Duration(i)*day+hr, Message{Text: "Hey, how's it going?"})
			add(t, p(i), pick(i%3 == 0, demoMe, p(i)), time.Duration(i)*day, Message{Text: texts[i], Status: pick(i%3 == 0, StatusDelivered, StatusSent)})
		}
		gif(t, p(4), p(4), 4*day+30*min)
		t.Chat(p(5)).MutedUntil = -1
		t.Chat(p(11)).Archived = true
		for i, ch := range []struct{ name, posts string }{{"Harbour Weather", "High tide 14:20, light winds all day|Sea fog clears by ten. A good one for the ridge ⛅️|Storm watch from Thursday night"}, {"Tiny Recipes", "Five-minute flatbread: flour, yoghurt, salt. That's it.|Reader favourite: miso butter corn 🌽"}} {
			jid := fmt.Sprintf("12036330000000%04d@newsletter", i+1)
			c := t.Chat(jid)
			c.Channel, c.Name, c.ReadOnly, c.Followers = true, ch.name, i == 0, 48210/(i*9+1)
			for n, text := range strings.Split(ch.posts, "|") {
				add(t, jid, jid, time.Duration(9-n*3+i)*hr, Message{Text: text, Post: 100 + n, Views: 9120 - n*1900, Counts: map[string]int{"👍": 210 - n*40, "❤️": 88, "😮": 7}})
			}
			c = t.Chat(jid)
			c.Unread, c.ReadTS = 1, c.TS-1
		}
		mine := add(t, statusChat, demoMe, 5*hr, Message{Text: "Ridge walk on Saturday, who's in? 🥾", Color: 0xFF7A4B9A})
		t.Receipt(statusChat, mine.ID, p(0), now.Add(-4*hr).UnixMilli(), true)
		t.Receipt(statusChat, mine.ID, p(2), now.Add(-3*hr).UnixMilli(), true)
		add(t, statusChat, p(3), 3*hr, Message{Color: 0xFF2D6CB5, Text: "New job starts Monday! 🎉"})
		photo(t, statusChat, p(0), 2*hr, 5.1, 900, 1400, "Golden hour")
		photo(t, statusChat, p(0), 1*hr, 0.4, 900, 1400, "")
	})
}

func demoSubGroups(c *CommunityInfo) []SubGroup {
	if len(c.Groups) == 0 {
		return nil
	}
	return []SubGroup{{JID: "120363000000000013@g.us", Name: "Lost and found"}, {JID: "120363000000000014@g.us", Name: "Allotments"}}
}

func (a *App) demoSend(q *SendReq) (*Message, error) {
	m := &Message{ID: q.ID, Chat: q.Chat, Sender: demoMe, FromMe: true, TS: nowMS(), Kind: "text", Text: q.Text, Status: StatusSent, Mentions: q.Mentions, Color: q.Color, Poll: q.Poll, Location: q.Location, Everyone: q.Everyone, ViewOnce: q.Once}
	switch {
	case q.Poll != nil:
		m.Kind = "poll"
	case q.Event != nil:
		m.Kind, m.Event = "event", q.Event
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
	a.update(false, func(t *Tx) {
		r := &Row{Msg: m, SenderRaw: demoMe, ChatRaw: q.Chat, Raw: raw}
		t.Insert(r)
		if isThread(q.Chat) {
			countReplies(t, q.Chat)
		}
		if m.ViewOnce {
			a.forgetOnce(r)
			t.Save(r)
		}
	})
	out := *m // the simulated receipts below keep changing the stored copy
	if q.Chat == statusChat || isChannel(q.Chat) || isThread(q.Chat) {
		return &out, nil // nobody answers these
	}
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
	switch q.Action {
	case "createcommunity":
		jid, news := fmt.Sprintf("12036388%010d@g.us", nowMS()%1e10), fmt.Sprintf("12036387%010d@g.us", nowMS()%1e10)
		a.update(false, func(t *Tx) {
			for _, g := range []*Group{{JID: jid, Community: true}, {JID: news, Parent: jid, News: true, Announce: true}} {
				g.Name, g.Owner, g.Created, g.Members = q.Name, demoMe, nowMS(), []Member{{JID: demoMe, Admin: true, Owner: true}}
				t.SetGroup(g)
				a.syncGroupChat(t, g)
			}
		})
		return a.store.Chat(jid), nil
	case "requests":
		return []JoinRequest{{"15550100011@s.whatsapp.net", nowMS() - 3600_000}}, nil
	case "approve", "reject":
		if q.Action == "approve" {
			_, _ = a.demoGroup(&GroupReq{JID: q.JID, Action: "add", Members: q.Members})
		}
		return []JoinRequest{}, nil
	case "link", "unlink", "enter":
		a.update(false, func(t *Tx) {
			g := t.Group(q.JID)
			if g == nil {
				g = &Group{JID: q.JID, Name: "Allotments", Created: nowMS(), Members: []Member{{JID: demoMe}, {JID: "15550100007@s.whatsapp.net", Admin: true}}}
			}
			g.Parent = pick(q.Action == "unlink", "", q.Parent)
			t.SetGroup(g)
			a.syncGroupChat(t, g)
		})
		return nil, nil
	}
	if q.Action == "create" {
		jid := fmt.Sprintf("12036399%010d@g.us", nowMS()%1e10)
		g := &Group{JID: jid, Name: q.Name, Owner: demoMe, Created: nowMS(), Parent: q.Parent, Members: []Member{{JID: demoMe, Admin: true, Owner: true}}}
		for _, m := range q.Members {
			g.Members = append(g.Members, Member{JID: m})
		}
		a.update(false, func(t *Tx) { t.SetGroup(g); c := t.Chat(jid); c.Name, c.TS, c.Parent = q.Name, nowMS(), q.Parent })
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
		case "approval":
			g.Approval = q.On
		case "addall":
			g.AddAll = q.On
		case "tag":
			for i := range g.Members {
				if g.Members[i].JID == demoMe {
					g.Members[i].Tag = q.Name
				}
			}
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
			if g.Community {
				t.Clear(q.JID, false)
			} else {
				t.Chat(q.JID).ReadOnly = true
			}
		}
		t.SetGroup(g)
	})
	return a.store.Group(q.JID), nil
}
