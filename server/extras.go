package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/types"
)

// Things an always-on Mac makes possible: sending later, a summary of what
// needs you, daily backups, and keeping an eye on itself.

func randomBytes(n int) []byte {
	b := make([]byte, n)
	rand.Read(b)
	return b
}

// ---- sending later ----

type Later struct {
	ID    string `json:"id"`
	Chat  string `json:"chat"`
	At    int64  `json:"at"`
	Kind  string `json:"kind"`
	Text  string `json:"text,omitempty"`
	Error string `json:"error,omitempty"`
}

// tooLate is how long after its time a message still makes sense.
const tooLate = 6 * time.Hour

func (a *App) Schedule(q *SendReq) (*Later, error) {
	if _, err := parseChat(q.Chat); err != nil {
		return nil, err
	}
	if len(q.ID) < 8 || len(q.ID) > 64 {
		return nil, errors.New("message id missing")
	}
	if q.At < nowMS() || q.At > nowMS()+366*24*3600*1000 {
		return nil, errors.New("pick a time within the next year")
	}
	if q.file == "" && strings.TrimSpace(q.Text) == "" && q.Poll == nil && q.Event == nil && q.Location == nil && q.Contact == nil && q.Forward == nil {
		return nil, errors.New("empty message")
	}
	file := ""
	if q.file != "" {
		file = filepath.Base(a.mediaBase("later", q.ID))
		if err := os.Rename(q.file, a.path("later", file)); err != nil {
			return nil, err
		}
	}
	b, _ := json.Marshal(q)
	if _, err := a.store.db.Exec(`INSERT INTO later(id,at,doc,file) VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET at=excluded.at, doc=excluded.doc, error=''`, q.ID, q.At, string(b), file); err != nil {
		return nil, err
	}
	a.hub.Send(map[string]any{"t": "later", "chat": q.Chat})
	return q.later(""), nil
}

func (q *SendReq) later(problem string) *Later {
	l := &Later{ID: q.ID, Chat: q.Chat, At: q.At, Kind: q.Kind, Text: q.Text, Error: problem}
	switch {
	case q.Poll != nil:
		l.Kind, l.Text = "poll", q.Poll.Name
	case q.Event != nil:
		l.Kind, l.Text = "event", q.Event.Name
	case q.Location != nil:
		l.Kind = "location"
	case q.Contact != nil:
		l.Kind = "contact"
	case l.Kind == "":
		l.Kind = "text"
	}
	return l
}

type waiting struct {
	req   *SendReq
	file  string
	error string
}

func (s *Store) laterRows(where string, args ...any) ([]waiting, error) {
	rows, err := s.db.Query(`SELECT at,doc,file,error FROM later WHERE `+where+` ORDER BY at`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []waiting
	for rows.Next() {
		w, doc, at := waiting{req: &SendReq{}}, "", int64(0)
		if err = rows.Scan(&at, &doc, &w.file, &w.error); err != nil {
			return nil, err
		}
		if err = json.Unmarshal([]byte(doc), w.req); err != nil {
			return nil, err
		}
		w.req.At = at
		out = append(out, w)
	}
	return out, rows.Err()
}

func (s *Store) Later(chat string) ([]*Later, error) {
	rows, err := s.laterRows("1=1")
	out := []*Later{}
	for _, w := range rows {
		if chat == "" || w.req.Chat == chat {
			out = append(out, w.req.later(w.error))
		}
	}
	return out, err
}

// ChangeLater moves, cancels or immediately sends a waiting message.
func (a *App) ChangeLater(ctx context.Context, id, action string, at int64) error {
	list, err := a.store.laterRows("id=?", id)
	if err != nil {
		return err
	}
	if len(list) == 0 {
		return errors.New("that message was already sent")
	}
	w := list[0]
	switch action {
	case "cancel":
		err = a.dropLater(w)
	case "move":
		if at < nowMS() {
			return errors.New("that time has passed")
		}
		_, err = a.store.db.Exec(`UPDATE later SET at=?, error='' WHERE id=?`, at, id)
	case "now":
		err = a.sendWaiting(ctx, w)
	default:
		err = fmt.Errorf("unknown action %q", action)
	}
	a.hub.Send(map[string]any{"t": "later", "chat": w.req.Chat})
	return err
}

func (a *App) dropLater(w waiting) error {
	if w.file != "" {
		_ = os.Remove(a.path("later", w.file))
	}
	_, err := a.store.db.Exec(`DELETE FROM later WHERE id=?`, w.req.ID)
	return err
}

func (a *App) sendWaiting(ctx context.Context, w waiting) error {
	if w.req.At = 0; w.file != "" {
		w.req.file = a.path("later", w.file)
	}
	ctx, cancel := withTimeout(ctx, 10*time.Minute)
	defer cancel()
	if _, err := a.Send(ctx, w.req); err != nil {
		return err
	}
	return a.dropLater(w)
}

func (a *App) sendLater(ctx context.Context) {
	for ctx.Err() == nil {
		due, err := a.store.laterRows("error='' AND at<=?", nowMS())
		if err != nil {
			a.log("later: %v", err)
		}
		for _, w := range due {
			a.sendDue(ctx, w)
		}
		sleep(ctx, time.Second)
	}
}

func (a *App) sendDue(ctx context.Context, w waiting) {
	late, chat, at := time.Since(time.UnixMilli(w.req.At)), w.req.Chat, w.req.At
	var err error
	if late > tooLate {
		err = errors.New("the Mac was off or offline at the time")
	} else if err = a.sendWaiting(ctx, w); errors.Is(err, errOffline) || ctx.Err() != nil {
		return // tried again shortly
	}
	if err != nil {
		if _, e := a.store.db.Exec(`UPDATE later SET error=? WHERE id=?`, err.Error(), w.req.ID); e != nil {
			a.log("later: %v", e)
		}
		m := &Message{ID: fmt.Sprintf("sys-later-%s-%d", w.req.ID, at), Chat: chat, TS: nowMS(), Kind: "system", Text: "⏰ A scheduled message wasn't sent: " + err.Error()}
		if !isThread(chat) {
			a.update(false, func(t *Tx) { t.Insert(&Row{Msg: m, ChatRaw: chat}) })
			a.notify(m)
		}
	}
	a.hub.Send(map[string]any{"t": "later", "chat": chat})
}

// ---- catching up ----

type CatchUp struct {
	ForYou  []*Message `json:"forYou"`  // unread mentions and replies to you
	News    []*Message `json:"news"`    // unread community announcements
	Events  []*Message `json:"events"`  // coming up
	Polls   []*Message `json:"polls"`   // you haven't voted
	Waiting []*Message `json:"waiting"` // questions you read but didn't answer
}

func (a *App) CatchUp() (*CatchUp, error) {
	now, me := nowMS(), a.me()
	out := &CatchUp{ForYou: []*Message{}, News: []*Message{}, Events: []*Message{}, Polls: []*Message{}, Waiting: []*Message{}}
	a.store.mu.RLock()
	var chats []Chat
	for _, c := range a.store.chats {
		if !c.Archived && !c.Channel && !c.Community && !c.Private {
			chats = append(chats, *c)
		}
	}
	a.store.mu.RUnlock()
	open := map[string]bool{}
	for _, c := range chats {
		open[c.JID] = true
		if c.Unread > 0 && (c.Mentioned || c.News) {
			rows, err := a.store.UnreadRows(c.JID, c.ReadTS)
			if err != nil {
				return nil, err
			}
			for _, r := range rows {
				if c.News {
					out.News = append(out.News, r.Msg)
				} else if a.forMe(r.Msg) {
					out.ForYou = append(out.ForYou, r.Msg)
				}
			}
		}
		if l := c.Last; l != nil && !c.Group && !c.muted(now) && c.Unread == 0 && !l.FromMe && l.Kind == "text" && !l.Revoked && asks(l.Text) && now-l.TS > 3*3600*1000 && now-l.TS < 14*24*3600*1000 {
			if r, err := a.store.Get(c.JID, l.ID); err == nil {
				out.Waiting = append(out.Waiting, r.Msg)
			}
		}
	}
	plans, err := queryMessages(a.store.db, `SELECT doc FROM messages WHERE kind='event' AND ts>? ORDER BY ts DESC LIMIT 300`, now-180*24*3600*1000)
	if err != nil {
		return nil, err
	}
	for _, m := range plans {
		if x := m.Event; x != nil && open[m.Chat] && !x.Canceled && max(x.End, x.Start+2*3600*1000) > now && !slices.Contains(x.No, me) {
			out.Events = append(out.Events, m)
		}
	}
	polls, err := queryMessages(a.store.db, `SELECT doc FROM messages WHERE kind='poll' AND ts>? ORDER BY ts DESC LIMIT 100`, now-7*24*3600*1000)
	if err != nil {
		return nil, err
	}
	for _, m := range polls {
		if p := m.Poll; p != nil && open[m.Chat] && !m.FromMe && !m.Revoked && (p.End == 0 || p.End > now) && !slices.ContainsFunc(p.Options, func(o PollOption) bool { return slices.Contains(o.Voters, me) }) {
			out.Polls = append(out.Polls, m)
		}
	}
	newest := func(x, y *Message) int { return int(min(1, max(-1, y.TS-x.TS))) }
	slices.SortFunc(out.ForYou, newest)
	slices.SortFunc(out.News, newest)
	slices.SortFunc(out.Waiting, newest)
	slices.SortFunc(out.Events, func(x, y *Message) int { return int(min(1, max(-1, x.Event.Start-y.Event.Start))) })
	out.Waiting = out.Waiting[:min(len(out.Waiting), 15)]
	return out, nil
}

func (a *App) isPrivate(chat string) bool { c := a.store.Chat(chat); return c != nil && c.Private }

func asks(text string) bool { return strings.ContainsAny(text, "?？؟") }

// ---- backups and exports ----

// backup keeps the last three days' copies of the message database.
func (a *App) backup() error {
	// The first one can catch an import halfway, so make it again once that's over.
	if t := a.imported.Load(); t > 0 && nowMS()-t > 60_000 && a.imported.CompareAndSwap(t, 0) {
		return a.remakeBackup()
	}
	return a.makeBackup(false, 3)
}

func (a *App) remakeBackup() error { return a.makeBackup(true, 3) }

// freshBackup replaces today's backup and drops older ones, so that nothing deleted is left in them.
func (a *App) freshBackup() error { return a.makeBackup(true, 1) }

func (a *App) makeBackup(replace bool, keep int) error {
	name := a.path("backups", "relay-"+time.Now().Format("2006-01-02")+".db")
	if fileExists(name) && !replace {
		return nil
	}
	if st, err := os.Stat(a.path("relay.db")); err == nil && a.free() < st.Size()*2+1<<30 {
		return errors.New("not enough free space for a backup")
	}
	tmp := name + ".part"
	_ = os.Remove(tmp)
	if _, err := a.store.db.Exec(`VACUUM INTO ?`, tmp); err != nil {
		return err
	}
	_ = os.Chmod(tmp, 0o600)
	if err := os.Rename(tmp, name); err != nil {
		return err
	}
	for _, old := range a.backups()[min(keep, len(a.backups())):] {
		_ = os.Remove(old)
	}
	return nil
}

// backups lists them, newest first.
func (a *App) backups() []string {
	list, _ := filepath.Glob(a.path("backups", "relay-*.db"))
	slices.Sort(list)
	slices.Reverse(list)
	return list
}

// free counts the disk the vault is on too; the vault itself always looks roomy.
func (a *App) free() int64 {
	if a.vault == nil {
		return freeSpace(a.dir)
	}
	return min(freeSpace(a.dir), freeSpace(filepath.Dir(a.vault.image)))
}

func freeSpace(dir string) int64 {
	var s syscall.Statfs_t
	if syscall.Statfs(dir, &s) != nil {
		return 0
	}
	return int64(s.Bavail) * int64(s.Bsize)
}

// Export writes a chat as plain text, oldest first.
func (a *App) Export(w io.Writer, chat string) error {
	if a.store.Chat(chat) == nil {
		return errors.New("no such chat")
	}
	b := bufio.NewWriter(w)
	fmt.Fprintf(b, "%s\nExported from Relay on %s\n\n", a.store.NameOf(chat), time.Now().Format("2 Jan 2006, 15:04"))
	rows, err := a.store.db.Query(`SELECT doc FROM messages WHERE chat=? ORDER BY ts`, chat)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var doc []byte
		m := &Message{}
		if err = rows.Scan(&doc); err != nil {
			return err
		}
		if err = json.Unmarshal(doc, m); err != nil {
			return err
		}
		text := pick(m.hides(), hiddenText, preview(m))
		for _, x := range m.Mentions {
			text = replaceMention(text, x, a.store.NameOf(x))
		}
		who := pick(m.FromMe, "You", a.store.NameOf(m.Sender)) + ": "
		if m.Kind == "system" {
			who = ""
		}
		fmt.Fprintf(b, "[%s] %s%s\n", time.UnixMilli(m.TS).Format("2006-01-02 15:04"), who, text)
	}
	if err = rows.Err(); err != nil {
		return err
	}
	return b.Flush()
}

// Recent writes a group's last two weeks, 100 messages at most, to give to
// someone new. Names are the ones people chose, not the ones in your contacts.
func (a *App) Recent(w io.Writer, chat string) error {
	c := a.store.Chat(chat)
	if c == nil || !c.Group {
		return errors.New("no such group")
	}
	l, err := a.store.Page(chat, 0, 100)
	if err != nil {
		return err
	}
	from := time.Now().Add(-14 * 24 * time.Hour).UnixMilli()
	b := bufio.NewWriter(w)
	fmt.Fprintf(b, "%s\nRecent messages\n\n", a.store.NameOf(chat))
	for _, m := range slices.Backward(l) {
		if m.TS < from || m.Kind == "system" || m.ViewOnce || m.Revoked || m.Secret != "" {
			continue
		}
		text := preview(m)
		for _, x := range m.Mentions {
			text = replaceMention(text, x, a.store.ownName(x))
		}
		name := a.store.ownName(m.Sender)
		if m.FromMe {
			name = a.State().Name
		}
		fmt.Fprintf(b, "[%s] %s: %s\n", time.UnixMilli(m.TS).Format("2006-01-02 15:04"), name, text)
	}
	return b.Flush()
}

// ownName is what someone calls themself, or their number.
func (s *Store) ownName(jid string) string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if c := s.contacts[jid]; c != nil && c.Push != "" {
		return c.Push
	}
	if user, server, _ := strings.Cut(jid, "@"); server == "s.whatsapp.net" {
		return "+" + user
	}
	return "Someone"
}

// ---- looking after itself ----

type Health struct {
	Backup    int64  `json:"backup,omitempty"` // when the newest one was made
	Free      int64  `json:"free"`
	Tailscale bool   `json:"tailscale"`
	Battery   int    `json:"battery"` // percent if running on it, otherwise -1
	Push      bool   `json:"push"`
	Vault     bool   `json:"vault"`     // everything is stored encrypted
	FileVault bool   `json:"fileVault"` // so is the rest of the disk
	Since     int64  `json:"since"`     // when the bridge started
	Later     int    `json:"later"`
	WA        string `json:"wa"`
}

var started = nowMS()

func (a *App) Health(ctx context.Context) *Health {
	h := &Health{Free: a.free(), Tailscale: tailscale(), Battery: battery(ctx), Push: a.push != nil, Vault: a.vault != nil, FileVault: fileVault(ctx), Since: started, WA: a.State().WA}
	if l := a.backups(); len(l) > 0 {
		if st, err := os.Stat(l[0]); err == nil {
			h.Backup = st.ModTime().UnixMilli()
		}
	}
	_ = a.store.db.QueryRow(`SELECT COUNT(*) FROM later`).Scan(&h.Later)
	return h
}

func tailscale() bool {
	addrs, _ := net.InterfaceAddrs()
	_, cg, _ := net.ParseCIDR("100.64.0.0/10")
	return slices.ContainsFunc(addrs, func(x net.Addr) bool { n, ok := x.(*net.IPNet); return ok && cg.Contains(n.IP) })
}

func fileVault(ctx context.Context) bool {
	return runtime.GOOS == "darwin" && exec.CommandContext(ctx, "/usr/bin/fdesetup", "isactive").Run() == nil
}

var percent = regexp.MustCompile(`(\d+)%`)

func battery(ctx context.Context) int {
	if runtime.GOOS != "darwin" {
		return -1
	}
	out, err := run(ctx, "/usr/bin/pmset", "-g", "batt")
	return parseBattery(string(out), err)
}

func parseBattery(out string, err error) int {
	m := percent.FindStringSubmatch(out)
	if err != nil || !strings.Contains(out, "'Battery Power'") || m == nil {
		return -1
	}
	n, _ := strconv.Atoi(m[1])
	return n
}

func (a *App) lookAfter(ctx context.Context) {
	warned := false
	sleep(ctx, time.Minute) // let it settle first
	for ctx.Err() == nil {
		a.expire()
		if err := a.backup(); err != nil {
			a.log("backup: %v", err)
		}
		switch b := battery(ctx); {
		case b < 0 || b > 50:
			warned = false
		case b <= 25 && !warned:
			warned = true
			a.log("running on battery, %d%% left", b)
			if a.push != nil {
				a.push.tell("Your Mac is on battery", fmt.Sprintf("%d%% left. Plug it in, or WhatsApp stops reaching you when it runs out.", b))
			}
		}
		sleep(ctx, 5*time.Minute)
	}
}

func (p *Pusher) tell(title, text string) {
	b, _ := json.Marshal(map[string]any{"aps": map[string]any{"alert": map[string]string{"title": title, "body": text}, "sound": "default"}})
	p.deliver(false, b, "relay-mac")
}

// ---- your profile ----

func (a *App) SetProfile(ctx context.Context, what, text string) error {
	text = strings.TrimSpace(text)
	if what == "name" && (text == "" || len([]rune(text)) > 25) {
		return errors.New("a name needs 1 to 25 characters")
	}
	if len([]rune(text)) > 139 {
		return errors.New("that's too long; 139 characters at most")
	}
	if !a.demo {
		cli, err := a.online(ctx)
		if err != nil {
			return err
		}
		if what == "name" {
			err = cli.SendAppState(ctx, appstate.BuildSettingPushName(text))
		} else {
			err = cli.SetStatusMessage(ctx, types.SetStatusInput{Text: &text})
		}
		if err != nil {
			return err
		}
	}
	if what == "name" {
		a.setState(func(s *State) { s.Name = text })
	}
	return nil
}

// SetPhoto changes your own photo, or a group's. No bytes removes it.
func (a *App) SetPhoto(ctx context.Context, jid string, b []byte) error {
	j, err := parseChat(jid)
	if err != nil {
		return err
	}
	if len(b) > 0 {
		if b, err = squarePhoto(b); err != nil {
			return errors.New("that photo can't be used")
		}
	}
	if !a.demo {
		cli, err := a.online(ctx)
		if err != nil {
			return err
		}
		if jid == a.me() {
			j = types.EmptyJID
		}
		if len(b) == 0 {
			b = nil
		}
		if _, err = cli.SetGroupPhoto(ctx, j, b); err != nil {
			return err
		}
	}
	a.avatars.Forget(jid)
	if a.demo && len(b) > 0 {
		for _, full := range []bool{true, false} {
			_ = writeFile(a.avatars.file(jid, full), b)
		}
	}
	a.update(false, func(t *Tx) {
		if t.HasChat(jid) {
			t.Chat(jid).Avatar = fmt.Sprint(nowMS())
		}
	})
	return nil
}
