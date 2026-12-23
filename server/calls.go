package main

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"math"
	"net/http"
	"os"
	"reflect"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"github.com/purpshell/meowcaller"
	"github.com/rs/zerolog"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
)

const (
	ringTime  = 60 * time.Second // then a call counts as unanswered
	quietTime = 8 * time.Second  // answered, but nothing heard from them
	lostTime  = 25 * time.Second // the iPhone went away during a call
)

// PhoneCall is what the iPhone knows about the current call.
type PhoneCall struct {
	T         string `json:"t"`
	ID        string `json:"id"`
	Chat      string `json:"chat"`
	Incoming  bool   `json:"incoming"`
	Group     bool   `json:"group"`
	Video     bool   `json:"video"`            // it was started as a video call
	Phase     string `json:"phase"`            // calling, ringing, connecting, active, ended
	Reason    string `json:"reason,omitempty"` // once ended
	Since     int64  `json:"since,omitempty"`  // when it was answered
	Muted     bool   `json:"muted"`
	Camera    bool   `json:"camera"` // this side sends video
	PeerMuted bool   `json:"peerMuted"`
	PeerVideo bool   `json:"peerVideo"`
	Quiet     bool   `json:"quiet"` // no sound has arrived from them

	// Calls with several people.
	Title   string   `json:"title,omitempty"` // for calls that belong to no chat
	Link    string   `json:"link,omitempty"`
	People  []Talker `json:"people,omitempty"`
	Sharing string   `json:"sharing,omitempty"` // whose screen is in the picture
	Hand    bool     `json:"hand,omitempty"`    // yours is up
	Waiting bool     `json:"waiting,omitempty"` // someone has to let you in
	Asking  []string `json:"asking,omitempty"`  // waiting for you to let them in
}

// Talker is someone else in a group call.
type Talker struct {
	JID    string `json:"jid"`
	On     bool   `json:"on"` // in the call, rather than still being rung
	Hand   bool   `json:"hand,omitempty"`
	Stream int    `json:"stream,omitempty"` // which pictures are theirs
}

// line is one WhatsApp call, real or made up.
type line interface {
	ID() string
	Answer() error
	Reject() error
	Hangup() error
	SetMuted(bool) error
	SendVideo([]byte) error
	Camera(on bool) error
}

// party is a line that several people can be on.
type party interface {
	SendReaction(emoji string) error
	SetHandRaised(bool) error
	AddParticipant(ctx context.Context, who string) error
	AdmitParticipant(ctx context.Context, who string) error
	DenyParticipant(ctx context.Context, who string) error
}

// waLine is a real call.
type waLine struct {
	*meowcaller.Call
	group bool
	video atomic.Bool // video was agreed on, so the camera only needs switching
}

func (l *waLine) Camera(on bool) error {
	switch {
	case !on && l.group:
		return l.SetVideoEnabled(false)
	case !on:
		return l.StopVideo()
	case l.group:
		return l.StartVideo()
	case l.video.Load():
		return l.SetVideoEnabled(true)
	default:
		return l.StartVideo()
	}
}

// Phone joins one WhatsApp call at a time to the iPhone. The Mac carries the
// call; the iPhone is its microphone, speaker, camera and screen.
type Phone struct {
	app *App
	mc  atomic.Pointer[meowcaller.Client]

	mu   sync.Mutex
	cur  *PhoneCall
	line line
	mic  *mic

	accepted bool
	heard    int              // frames of sound from them since it was answered
	out      chan []byte      // to the iPhone, while it's attached
	kick     func()           // detaches it
	gop      map[int][][]byte // each person's video since the last full picture
	skip     map[int]bool     // whose video is waiting for the next full picture
	streams  map[string]int
	expected map[string]expected
	starting bool
}

type expected struct {
	msg   *Message
	video bool
}

func NewPhone(a *App) *Phone { return &Phone{app: a, expected: map[string]expected{}} }

func callText(video bool, f string) string {
	return pick(video, "📹 ", "📞 ") + strings.TrimSpace(fmt.Sprintf(f, pick(video, "video", "voice")))
}

// Listen gets ready for calls on a new session, before it connects.
func (p *Phone) Listen(cli *whatsmeow.Client) {
	mc := meowcaller.NewClient(cli, meowcaller.WithLogger(zerolog.New(os.Stderr).Level(zerolog.InfoLevel)), meowcaller.WithOfferGate(func(o meowcaller.IncomingOffer) bool {
		p.mu.Lock()
		defer p.mu.Unlock()
		_, ok := p.expected[o.CallID]
		return ok && p.cur == nil && !p.starting
	}))
	if err := mc.HookError(); err != nil {
		p.app.log("calls are off until the next update: %v", err)
		p.mc.Store(nil)
		return
	}
	mc.OnIncomingCall(p.incoming)
	p.mc.Store(mc)
}

// expect notes a call WhatsApp announced and says whether the iPhone will ring
// for it. If not, it gets an ordinary notification.
func (p *Phone) expect(id string, m *Message, video bool) bool {
	a := p.app
	reachable := a.hub.Count() > 0 || a.push != nil && len(a.store.Devices(true)) > 0
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.mc.Load() == nil || p.cur != nil || p.starting || !reachable {
		return false
	}
	p.expected[id] = expected{m, video}
	time.AfterFunc(5*time.Second, func() {
		p.mu.Lock()
		_, missed := p.expected[id]
		delete(p.expected, id)
		p.mu.Unlock()
		if missed { // the call never got as far as ringing
			a.notify(m)
		}
	})
	return true
}

func (p *Phone) incoming(c *meowcaller.Call) {
	p.mu.Lock()
	e, ok := p.expected[c.ID()]
	delete(p.expected, c.ID())
	p.mu.Unlock()
	if !ok {
		return
	}
	l := &waLine{Call: c, group: strings.HasSuffix(e.msg.Chat, "@"+types.GroupServer)}
	l.video.Store(e.video)
	if p.begin(PhoneCall{ID: c.ID(), Chat: e.msg.Chat, Incoming: true, Video: e.video, PeerVideo: e.video, Phase: "ringing"}, l) {
		p.wire(l)
	}
}

// begin makes a call the current one and rings the iPhone if it's incoming.
func (p *Phone) begin(c PhoneCall, l line) bool {
	c.T, c.Group = "call", c.Group || strings.HasSuffix(c.Chat, "@"+types.GroupServer)
	p.mu.Lock()
	if p.cur != nil {
		p.mu.Unlock()
		return false
	}
	p.cur, p.line, p.mic = &c, l, &mic{}
	p.accepted, p.heard, p.gop, p.skip, p.streams = false, 0, map[int][][]byte{}, map[int]bool{}, map[string]int{}
	p.mu.Unlock()
	p.app.hub.Send(c)
	if c.Incoming && p.app.push != nil && p.app.hub.Count() == 0 {
		go p.app.push.ring(c)
	}
	time.AfterFunc(ringTime, func() {
		p.mu.Lock()
		late := p.cur != nil && p.cur.ID == c.ID && !p.accepted
		p.mu.Unlock()
		if late {
			if !c.Incoming {
				_ = l.Hangup()
			}
			p.end(c.ID, "timeout")
		}
	})
	return true
}

// wire connects a real call's sound, picture and events.
func (p *Phone) wire(l *waLine) {
	c, id := l.Call, l.ID()
	p.mu.Lock()
	m := p.mic
	p.mu.Unlock()
	c.OnEnd(func(reason string) { p.end(id, reason) })
	c.OnReady(func() { p.hear(id) })
	c.OnPeerAccept(func() { p.answered(id) })
	c.OnStateChange(func(s meowcaller.CallPhase) {
		if s == meowcaller.CallPhaseRinging {
			p.change(id, func(c *PhoneCall) { c.Phase = pick(c.Phase == "calling", "ringing", c.Phase) })
		}
	})
	c.OnMuteState(func(on bool) { p.change(id, func(c *PhoneCall) { c.PeerMuted = on }) })
	c.OnScreenShare(func(s meowcaller.ScreenShareState) {
		who := p.whoIs(types.EmptyJID, s.Participant)
		p.change(id, func(c *PhoneCall) { c.Sharing = pick(s.Active, who, pick(c.Sharing == who, "", c.Sharing)) })
	})
	c.OnVideoState(func(s meowcaller.VideoState) {
		if s.Upgrade { // they turned their camera on; seeing it doesn't turn ours on
			l.video.Store(true)
			go func() { _ = c.AcceptVideo() }()
		}
		p.change(id, func(c *PhoneCall) { c.PeerVideo = s.Active || s.Upgrade })
	})
	c.OnVideoKeyframeRequest(func() { p.tell([]byte{frameWantKey}) })
	c.Receive(meowcaller.SinkFunc(func(f []float32) { p.hear(id); p.play(f) }))
	if p.isGroup() {
		p.wireGroup(l)
	} else {
		c.ReceiveVideo(&screen{p: p})
		c.OnGroupState(func(s meowcaller.GroupCallState) { // someone was added to an ordinary call
			if len(s.Participants) > 2 {
				p.change(id, func(c *PhoneCall) { c.Group = true })
				p.wireGroup(l)
			}
		})
	}
	c.Play(m)
	if c.State() == meowcaller.CallPhaseEnded { // before the listeners were in place
		p.end(id, "ended")
	}
}

func (p *Phone) isGroup() bool { return p.Current().Group }

// Current is the call in progress, or an ended one with no id.
func (p *Phone) Current() PhoneCall {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.cur == nil {
		return PhoneCall{T: "call", Phase: "ended"}
	}
	return *p.cur
}

func (p *Phone) change(id string, f func(*PhoneCall)) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.cur == nil || p.cur.ID != id {
		return
	}
	was := *p.cur // lists inside are replaced, never changed in place
	if f(p.cur); !reflect.DeepEqual(*p.cur, was) {
		p.app.hub.Send(*p.cur)
	}
}

// hear notes that sound arrived from them.
func (p *Phone) hear(id string) {
	p.mu.Lock()
	if p.cur == nil || p.cur.ID != id {
		p.mu.Unlock()
		return
	}
	p.heard++
	news := p.cur.Phase == "connecting" || p.cur.Quiet
	p.mu.Unlock()
	if news {
		p.change(id, func(c *PhoneCall) {
			c.Phase, c.Quiet = pick(c.Phase == "connecting", "active", c.Phase), false
		})
	}
}

// answered starts the clock once either side picks up.
func (p *Phone) answered(id string) {
	p.mu.Lock()
	if p.cur == nil || p.cur.ID != id || p.accepted {
		p.mu.Unlock()
		return
	}
	p.accepted, p.heard = true, 0
	p.mu.Unlock()
	p.change(id, func(c *PhoneCall) { c.Phase, c.Since = "connecting", nowMS() })
	time.AfterFunc(quietTime, func() {
		p.mu.Lock()
		heard := p.heard
		p.mu.Unlock()
		if heard < 20 { // calls that go silent still start with a few empty frames
			p.change(id, func(c *PhoneCall) { c.Phase, c.Quiet = "active", !c.PeerMuted })
		}
	})
	p.watch(id)
}

// watch hangs up if the iPhone isn't there for a while, so nobody is left
// talking to an empty line.
func (p *Phone) watch(id string) {
	time.AfterFunc(lostTime, func() {
		p.mu.Lock()
		gone := p.cur != nil && p.cur.ID == id && p.accepted && p.out == nil
		l := p.line
		p.mu.Unlock()
		if gone {
			_ = l.Hangup()
			p.end(id, "lost")
		}
	})
}

// end finishes a call and writes down what became of it.
func (p *Phone) end(id, reason string) {
	p.mu.Lock()
	if p.cur == nil || p.cur.ID != id {
		p.mu.Unlock()
		return
	}
	c, accepted, kick := *p.cur, p.accepted, p.kick
	c.Phase, c.Reason = "ended", callReason(c, reason, accepted)
	p.cur, p.line, p.gop = nil, nil, nil
	p.mu.Unlock()
	p.app.hub.Send(c)
	if kick != nil {
		kick()
	}
	if c.Chat != "" {
		p.app.logCall(c, accepted)
	}
}

// callReason reduces WhatsApp's many endings to the few worth telling apart.
func callReason(c PhoneCall, raw string, accepted bool) string {
	switch {
	case strings.Contains(raw, "elsewhere"):
		return "elsewhere"
	case raw == "media_lost" || raw == "lost":
		return "lost"
	case accepted:
		return "hangup"
	case raw == "rejected":
		return "declined"
	case strings.HasPrefix(raw, "server:"), raw == "offer_failed":
		return "failed"
	case c.Incoming:
		return "missed"
	case raw == "hangup":
		return "cancelled"
	default:
		return "unanswered"
	}
}

// logCall leaves a line in the chat, like WhatsApp's own apps.
func (a *App) logCall(c PhoneCall, accepted bool) {
	var text string
	secs := (nowMS() - c.Since) / 1000
	switch {
	case accepted:
		text = callText(c.Video, "%s call") + fmt.Sprintf(" · %d:%02d", secs/60, secs%60)
	case c.Reason == "missed":
		text = callText(c.Video, "Missed %s call")
	case c.Reason == "elsewhere":
		text = callText(c.Video, "%s call answered on another device")
	case c.Reason == "declined" && c.Incoming:
		text = callText(c.Video, "Declined %s call")
	case c.Reason == "declined":
		text = callText(c.Video, "%s call declined")
	default:
		text = callText(c.Video, "%s call, no answer")
	}
	// "📞 voice call" → "📞 Voice call"
	if i := strings.IndexByte(text, ' ') + 1; i > 0 && i < len(text) {
		text = text[:i] + strings.ToUpper(text[i:i+1]) + text[i+1:]
	}
	var m *Message
	a.update(false, func(t *Tx) {
		if r := t.Get(c.Chat, "call-"+c.ID); r != nil {
			r.Msg.Text = text
			t.Save(r)
			m = r.Msg
			return
		}
		from := pick(c.Incoming, c.Chat, a.me())
		m = &Message{ID: "call-" + c.ID, Chat: c.Chat, Sender: from, FromMe: !c.Incoming, TS: nowMS(), Kind: "system", Text: text}
		t.Insert(&Row{Msg: m, SenderRaw: from, ChatRaw: c.Chat})
	})
	if c.Reason == "missed" {
		a.notify(m)
	}
}

// Act does what the iPhone asks. Repeating a request does no harm.
func (p *Phone) Act(ctx context.Context, t *target) (any, error) {
	if t.Action == "start" {
		return p.start(ctx, t)
	}
	if t.Action == "ring" && p.app.demo {
		return p.demoRing(t.Chat, t.On), nil
	}
	p.mu.Lock()
	c, l, accepted := p.cur, p.line, p.accepted
	p.mu.Unlock()
	if c == nil || c.ID != t.ID {
		if t.Action == "decline" || t.Action == "hangup" {
			return p.Current(), nil
		}
		return nil, errors.New("that call has ended")
	}
	var err error
	switch t.Action {
	case "answer":
		if !accepted {
			if err = l.Answer(); err == nil {
				p.answered(t.ID)
			}
		}
	case "decline":
		if err = l.Reject(); err == nil {
			p.end(t.ID, "rejected")
		}
	case "hangup":
		err = l.Hangup()
		p.end(t.ID, "hangup")
	case "mute":
		if err = l.SetMuted(t.On); err == nil {
			p.change(t.ID, func(c *PhoneCall) { c.Muted = t.On })
		}
	case "camera":
		if c := p.Current(); t.On && c.Group && !c.Video {
			return nil, errors.New("this is a voice call. Start a video call to use the camera")
		}
		if err = l.Camera(t.On); err == nil {
			p.change(t.ID, func(c *PhoneCall) { c.Camera = t.On })
		}
	default:
		err = p.actGroup(ctx, l, t)
	}
	if err != nil {
		p.app.log("call %s: %v", t.Action, err)
		return nil, errors.New("WhatsApp didn't accept that. Try again")
	}
	return p.Current(), nil
}

// start calls a chat, several people at once (Options) or a call link (Text).
func (p *Phone) start(ctx context.Context, t *target) (any, error) {
	chat, video := t.Chat, t.On
	if len(t.Options) > 31 {
		return nil, errors.New("a call can have up to 32 people")
	}
	p.mu.Lock()
	if c := p.cur; c != nil || p.starting {
		defer p.mu.Unlock()
		if c != nil && chat != "" && c.Chat == chat && !c.Incoming {
			return *c, nil
		}
		return nil, errors.New("you're already on a call")
	}
	p.starting = true
	p.mu.Unlock()
	defer func() { p.mu.Lock(); p.starting = false; p.mu.Unlock() }()

	c := PhoneCall{Chat: chat, Video: video, Camera: video, Phase: "calling"}
	if chat == "" {
		c.Group, c.Title = true, pick(t.Text != "", "Call link", "Group call")
		c.Link = t.Text
	}
	if p.app.demo {
		l := &demoLine{p: p, id: randomKey(8), video: video, group: c.Group || strings.HasSuffix(chat, "@"+types.GroupServer)}
		c.ID = l.id
		if l.group {
			c.People = demoPeople(p.app, chat, t.Options, false)
		}
		p.begin(c, l)
		go l.pickUp()
		return p.Current(), nil
	}
	mc, cli := p.mc.Load(), p.app.client()
	if mc == nil {
		return nil, errors.New("calls need an update of the bridge. Run ./relay.sh update on the Mac")
	}
	if cli == nil || !cli.IsLoggedIn() {
		return nil, errors.New("the Mac isn't connected to WhatsApp right now")
	}
	var jid types.JID
	var err error
	if chat != "" {
		if jid, err = types.ParseJID(chat); err != nil || jid.ToNonAD().String() == p.app.me() {
			return nil, errors.New("this chat can't be called")
		}
	}
	var wc *meowcaller.Call
	switch {
	case t.Text != "":
		wc, err = mc.JoinCallLink(ctx, t.Text, meowcaller.CallLinkOptions{Video: video})
	case len(t.Options) > 0:
		wc, err = mc.GroupCallWithOptions(ctx, t.Options, meowcaller.GroupCallOptions{Video: video})
	case jid.Server == types.GroupServer:
		wc, err = mc.GroupCallByIDWithOptions(ctx, chat, meowcaller.GroupCallOptions{Video: video})
	case jid.Server == types.DefaultUserServer, jid.Server == types.HiddenUserServer:
		wc, err = mc.CallWithOptions(ctx, chat, meowcaller.CallOptions{Video: video})
	default:
		return nil, errors.New("this chat can't be called")
	}
	if err != nil {
		p.app.log("place call: %v", err)
		return nil, errors.New("the call didn't go through")
	}
	c.ID = wc.ID()
	l := &waLine{Call: wc, group: c.Group || jid.Server == types.GroupServer}
	l.video.Store(video)
	c.Waiting = wc.State() == meowcaller.CallPhaseWaitingRoom
	p.begin(c, l)
	p.wire(l)
	if t.Text != "" && !c.Waiting { // nobody has to pick up
		p.answered(c.ID)
	}
	return p.Current(), nil
}

// ---- sound and picture ----

// Each frame between the Mac and the iPhone starts with what it is.
const (
	frameSound   = 0 // 16-bit 16 kHz mono
	frameVideo   = 1 // then quarter turns clockwise, then an H.264 picture
	frameWantKey = 2 // send a full picture next
	frameOne     = 3 // group calls: whose picture, quarter turns, then the picture
)

// Serve carries a call's sound and picture to and from the iPhone.
func (p *Phone) Serve(w http.ResponseWriter, r *http.Request) {
	id := r.URL.Query().Get("id")
	if id == "" || p.Current().ID != id {
		reply(w, r, http.StatusNotFound, map[string]string{"error": "that call has ended"})
		return
	}
	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{CompressionMode: websocket.CompressionDisabled})
	if err != nil {
		return
	}
	defer ws.CloseNow()
	ws.SetReadLimit(1 << 20)
	ctx, cancel := context.WithCancel(p.app.ctx)
	defer cancel()

	p.mu.Lock()
	if p.cur == nil || p.cur.ID != id {
		p.mu.Unlock()
		return
	}
	if p.kick != nil {
		p.kick() // the same phone, back on a new connection
	}
	size := 256
	for _, g := range p.gop {
		size += len(g)
	}
	out := make(chan []byte, size)
	for _, g := range p.gop {
		for _, f := range g {
			out <- f
		}
	}
	p.out, p.kick = out, cancel
	l, m := p.line, p.mic
	p.mu.Unlock()
	defer func() {
		p.mu.Lock()
		if p.out == out {
			p.out, p.kick = nil, nil
			m.clear()
		}
		p.mu.Unlock()
		p.watch(id)
	}()

	go func() {
		defer cancel()
		for {
			_, b, err := ws.Read(ctx)
			if err != nil {
				return
			}
			p.mu.Lock()
			live := p.accepted && p.out == out
			p.mu.Unlock()
			if len(b) < 2 || !live { // nothing leaves before the call is answered
				continue
			}
			switch b[0] {
			case frameSound:
				m.push(b[1:])
			case frameVideo:
				_ = l.SendVideo(b[2:]) // fails harmlessly while the camera is being agreed on
			}
		}
	}()
	for {
		select {
		case <-ctx.Done():
			ws.Close(websocket.StatusNormalClosure, "")
			return
		case b := <-out:
			wctx, done := withTimeout(ctx, 5*time.Second)
			err = ws.Write(wctx, websocket.MessageBinary, b)
			done()
			if err != nil {
				return
			}
		}
	}
}

// tell sends a frame to the iPhone, or drops it if the connection is behind:
// late sound is worse than missing sound.
func (p *Phone) tell(b []byte) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.out == nil || len(p.out) > 24 && b[0] == frameSound {
		return false
	}
	select {
	case p.out <- b:
		return true
	default:
		return false
	}
}

func (p *Phone) play(f []float32) {
	b := make([]byte, 1+2*len(f))
	for i, v := range f {
		binary.LittleEndian.PutUint16(b[1+2*i:], uint16(int16(math.Round(float64(max(-1, min(1, v)))*32767))))
	}
	p.tell(b)
}

// screen receives their video.
type screen struct {
	p    *Phone
	turn atomic.Int32
}

func (s *screen) SetOrientation(n int) { s.turn.Store(int32(n & 3)) }
func (s *screen) Close() error         { return nil }
func (s *screen) WriteVideo(au []byte) error {
	s.p.show(0, au, int(s.turn.Load()))
	return nil
}

// show passes a picture on. Each one builds on those before it, so after a
// gap nothing is shown until the next full one.
func (p *Phone) show(who int, au []byte, turn int) {
	head := []byte{frameVideo, byte(turn)}
	if who > 0 {
		head = []byte{frameOne, byte(who), byte(turn)}
	}
	b := append(head, au...)
	p.mu.Lock()
	if p.cur == nil {
		p.mu.Unlock()
		return
	}
	full := hasKeyframe(au)
	if full {
		p.gop[who], p.skip[who] = nil, false
	}
	if n := len(p.gop[who]); n < 120 && (full || n > 0) {
		p.gop[who] = append(p.gop[who], b)
	}
	wait, id, joining := p.skip[who] || p.out == nil, p.cur.ID, p.cur.Phase == "connecting"
	p.mu.Unlock()
	if joining {
		p.change(id, func(c *PhoneCall) { c.Phase = pick(c.Phase == "connecting", "active", c.Phase) })
	}
	if !wait && !p.tell(b) {
		p.mu.Lock()
		if p.skip != nil {
			p.skip[who] = true
		}
		p.mu.Unlock()
	}
}

// hasKeyframe looks for an H.264 picture that stands on its own (type 5).
func hasKeyframe(au []byte) bool {
	for i := 0; i+3 < len(au); i++ {
		if au[i] == 0 && au[i+1] == 0 && au[i+2] == 1 && au[i+3]&31 == 5 {
			return true
		}
	}
	return false
}

// mic holds what the iPhone recorded until the call wants it, 60 ms at a time.
// It waits for a little reserve after running dry, and skips ahead when the
// network delivers a backlog, so the delay never builds up.
type mic struct {
	mu   sync.Mutex
	buf  []float32
	flow bool
}

const (
	micReserve = 2 * meowcaller.FrameSamples
	micLimit   = 6 * meowcaller.FrameSamples
)

func (m *mic) push(b []byte) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for i := 0; i+1 < len(b); i += 2 {
		m.buf = append(m.buf, float32(int16(binary.LittleEndian.Uint16(b[i:])))/32768)
	}
	if n := len(m.buf); n > micLimit {
		m.buf = append([]float32(nil), m.buf[n-micReserve:]...)
	}
}

func (m *mic) clear() {
	m.mu.Lock()
	m.buf, m.flow = nil, false
	m.mu.Unlock()
}

func (m *mic) ReadFrame() ([]float32, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	n := meowcaller.FrameSamples
	if m.flow = len(m.buf) >= pick(m.flow, n, micReserve); !m.flow {
		return nil, nil // silence for now
	}
	f := append([]float32(nil), m.buf[:n]...)
	m.buf = m.buf[n:]
	return f, nil
}

func (m *mic) Close() error { return nil }

// ---- made-up calls ----

// demoLine answers by itself and plays back what it hears.
type demoLine struct {
	p     *Phone
	id    string
	video bool
	group bool
	done  atomic.Bool
}

func (l *demoLine) ID() string { return l.id }

func (p *Phone) demoRing(chat string, video bool) PhoneCall {
	l := &demoLine{p: p, id: randomKey(8), video: video}
	p.begin(PhoneCall{ID: l.id, Chat: chat, Incoming: true, Video: video, PeerVideo: video, Phase: "ringing"}, l)
	return p.Current()
}

func (l *demoLine) pickUp() {
	sleep(l.p.app.ctx, 700*time.Millisecond)
	l.p.change(l.id, func(c *PhoneCall) { c.Phase = "ringing" })
	sleep(l.p.app.ctx, 1200*time.Millisecond)
	if !l.done.Load() {
		l.p.answered(l.id)
		l.p.change(l.id, func(c *PhoneCall) {
			c.PeerVideo = l.video && !l.group
			c.People = slices.Clone(c.People)
			for i := range c.People {
				c.People[i].On = true
			}
		})
		l.talk()
	}
}

func (l *demoLine) talk() {
	l.p.mu.Lock()
	m := l.p.mic
	l.p.mu.Unlock()
	tick := time.NewTicker(60 * time.Millisecond)
	defer tick.Stop()
	for range tick.C {
		if l.done.Load() || l.p.app.ctx.Err() != nil {
			return
		}
		if f, _ := m.ReadFrame(); f != nil {
			l.p.hear(l.id)
			l.p.play(f)
		}
	}
}

func (l *demoLine) Answer() error       { go l.talk(); return nil }
func (l *demoLine) Reject() error       { l.done.Store(true); return nil }
func (l *demoLine) Hangup() error       { l.done.Store(true); return nil }
func (l *demoLine) SetMuted(bool) error { return nil }
func (l *demoLine) Camera(on bool) error {
	if !l.group {
		l.p.change(l.id, func(c *PhoneCall) { c.PeerVideo = on })
	}
	return nil
}
func (l *demoLine) SendVideo(au []byte) error {
	if !l.group {
		l.p.show(0, au, 0)
		return nil
	}
	for i, t := range l.p.Current().People { // everyone but the last has a camera
		if t.On && i < len(l.p.Current().People)-1 {
			l.p.show(l.p.stream(l.id, t.JID), au, 0)
		}
	}
	return nil
}
