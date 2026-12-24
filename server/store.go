package main

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync"

	_ "github.com/mattn/go-sqlite3"
)

// Store is the message database. Chats, contacts and groups are also held in
// memory because they are read constantly; every write goes through to disk.
//
// Each change gets the next sequence number, which is what lets the phone ask
// for "everything since N". Imported history carries sequence 0: it is fetched
// by page when a chat is opened, never streamed.
type Store struct {
	db  *sql.DB
	mu  sync.RWMutex
	seq int64
	ep  int64

	chats    map[string]*Chat
	contacts map[string]*Contact
	groups   map[string]*Group

	onChange func(*Delta)
	onLeaked func()
	onGone   func([]Removed)
}

// Row is a message plus what is needed to act on it later.
type Row struct {
	Msg       *Message
	SenderRaw string // as WhatsApp addressed it, needed for receipts, replies and reactions
	ChatRaw   string
	Raw       []byte // original protobuf, needed for media, quoting and forwarding
}

const schema = `
CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS chats(jid TEXT PRIMARY KEY, seq INTEGER NOT NULL, doc TEXT NOT NULL) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS contacts(jid TEXT PRIMARY KEY, seq INTEGER NOT NULL, doc TEXT NOT NULL) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS groups(jid TEXT PRIMARY KEY, doc TEXT NOT NULL) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS messages(
  rowid INTEGER PRIMARY KEY, chat TEXT NOT NULL, id TEXT NOT NULL, ts INTEGER NOT NULL,
  from_me INTEGER NOT NULL, kind TEXT NOT NULL, starred INTEGER NOT NULL DEFAULT 0,
  sender_raw TEXT NOT NULL, chat_raw TEXT NOT NULL, seq INTEGER NOT NULL, doc TEXT NOT NULL, raw BLOB);
CREATE UNIQUE INDEX IF NOT EXISTS messages_id ON messages(chat, id);
CREATE INDEX IF NOT EXISTS messages_ts ON messages(chat, ts);
CREATE INDEX IF NOT EXISTS messages_seq ON messages(seq) WHERE seq > 0;
CREATE INDEX IF NOT EXISTS messages_star ON messages(ts) WHERE starred = 1;
CREATE INDEX IF NOT EXISTS messages_expires ON messages(json_extract(doc,'$.expires')) WHERE json_extract(doc,'$.expires') IS NOT NULL;
CREATE INDEX IF NOT EXISTS messages_secret ON messages(ts) WHERE json_extract(doc,'$.secret') IS NOT NULL;
CREATE INDEX IF NOT EXISTS messages_kind ON messages(chat, kind, ts);
CREATE TABLE IF NOT EXISTS removed(chat TEXT NOT NULL, id TEXT NOT NULL, seq INTEGER NOT NULL, PRIMARY KEY(chat, id)) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS removed_seq ON removed(seq);
CREATE TABLE IF NOT EXISTS receipts(chat TEXT NOT NULL, id TEXT NOT NULL, user TEXT NOT NULL, delivered INTEGER NOT NULL DEFAULT 0, read INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(chat, id, user)) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS pins(chat TEXT NOT NULL, id TEXT NOT NULL, until INTEGER NOT NULL, PRIMARY KEY(chat, id)) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS messages_plans ON messages(kind, ts) WHERE kind IN ('event','poll');
CREATE INDEX IF NOT EXISTS messages_calls ON messages(ts) WHERE id >= 'call-' AND id < 'call.';
CREATE TABLE IF NOT EXISTS later(id TEXT PRIMARY KEY, at INTEGER NOT NULL, doc TEXT NOT NULL, file TEXT NOT NULL DEFAULT '', error TEXT NOT NULL DEFAULT '') WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS devices(token TEXT PRIMARY KEY, sandbox INTEGER NOT NULL) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS ringers(token TEXT PRIMARY KEY, sandbox INTEGER NOT NULL) WITHOUT ROWID;
CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(body, content='', contentless_delete=1, tokenize='unicode61 remove_diacritics 2', prefix='2 3');
`

func OpenStore(path string) (*Store, error) {
	db, err := sql.Open("sqlite3", "file:"+path+"?_journal_mode=WAL&_synchronous=NORMAL&_busy_timeout=10000&_cache_size=-32000&_txlock=immediate&_secure_delete=on")
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(6)
	if _, err = db.Exec(schema); err != nil {
		return nil, fmt.Errorf("create schema: %w", err)
	}
	s := &Store{db: db, chats: map[string]*Chat{}, contacts: map[string]*Contact{}, groups: map[string]*Group{}, onChange: func(*Delta) {}, onLeaked: func() {}, onGone: func([]Removed) {}}
	_ = db.QueryRow(`SELECT v FROM meta WHERE k='seq'`).Scan(&s.seq)
	_ = db.QueryRow(`SELECT v FROM meta WHERE k='epoch'`).Scan(&s.ep)
	if s.ep == 0 {
		s.ep = nowMS() // a rebuilt database must never look like the old one
		if _, err = db.Exec(`INSERT INTO meta(k,v) VALUES('epoch',?)`, s.ep); err != nil {
			return nil, err
		}
	}
	if err = loadDocs(db, "chats", s.chats, func(c *Chat) string { return c.JID }); err != nil {
		return nil, err
	}
	if err = loadDocs(db, "contacts", s.contacts, func(c *Contact) string { return c.JID }); err != nil {
		return nil, err
	}
	return s, loadDocs(db, "groups", s.groups, func(g *Group) string { return g.JID })
}

func loadDocs[T any](db *sql.DB, table string, into map[string]*T, key func(*T) string) error {
	rows, err := db.Query(`SELECT doc FROM ` + table)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var doc []byte
		if err = rows.Scan(&doc); err != nil {
			return err
		}
		v := new(T)
		if err = json.Unmarshal(doc, v); err != nil {
			return fmt.Errorf("%s: %w", table, err)
		}
		into[key(v)] = v
	}
	return rows.Err()
}

func (s *Store) Close() error { return s.db.Close() }

// Tx is one atomic batch of changes. Whatever it touches is published to
// connected phones after it commits.
type Tx struct {
	s       *Store
	tx      *sql.Tx
	history bool
	older   bool // history that only extends a chat backwards, so cached pages stay valid
	exact   bool // keep timestamps as they are
	seq     int64
	chats   map[string]*Chat
	cons    map[string]*Contact
	groups  map[string]*Group
	msgs    []*Message
	removed []Removed
	wipe    []string
	leaked  bool      // a message with a secret was deleted
	gone    []Removed // messages whose attachments must go too
	err     error
}

// Update runs f in a transaction. With history set, messages are stored
// silently and connected phones are told to refetch instead.
func (s *Store) Update(history bool, f func(*Tx)) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	t := &Tx{s: s, tx: tx, history: history, seq: s.seq, chats: map[string]*Chat{}, cons: map[string]*Contact{}, groups: map[string]*Group{}}
	f(t)
	if t.err != nil {
		return t.err
	}
	ep := s.ep
	if history && !t.older {
		ep++
	}
	for _, c := range t.chats {
		t.seq++
		c.Seq = t.seq
		t.exec(`INSERT INTO chats(jid,seq,doc) VALUES(?,?,?) ON CONFLICT(jid) DO UPDATE SET seq=excluded.seq, doc=excluded.doc`, c.JID, c.Seq, enc(c))
	}
	for _, c := range t.cons {
		t.seq++
		c.Seq = t.seq
		t.exec(`INSERT INTO contacts(jid,seq,doc) VALUES(?,?,?) ON CONFLICT(jid) DO UPDATE SET seq=excluded.seq, doc=excluded.doc`, c.JID, c.Seq, enc(c))
	}
	for _, g := range t.groups {
		t.exec(`INSERT INTO groups(jid,doc) VALUES(?,?) ON CONFLICT(jid) DO UPDATE SET doc=excluded.doc`, g.JID, enc(g))
	}
	t.exec(`INSERT INTO meta(k,v) VALUES('seq',?),('epoch',?) ON CONFLICT(k) DO UPDATE SET v=excluded.v`, t.seq, ep)
	if t.err != nil {
		return t.err
	}
	if err = tx.Commit(); err != nil {
		return err
	}
	d := &Delta{T: "delta", Seq: t.seq, Epoch: ep, Messages: t.msgs, Removed: t.removed}
	for _, jid := range t.wipe {
		delete(s.chats, jid)
	}
	for k, c := range t.chats {
		s.chats[k] = c
		d.Chats = append(d.Chats, c)
	}
	for k, c := range t.cons {
		s.contacts[k] = c
		d.Contacts = append(d.Contacts, c)
	}
	for k, g := range t.groups {
		s.groups[k] = g
	}
	changed := t.seq != s.seq || ep != s.ep
	s.seq, s.ep = t.seq, ep
	if changed {
		s.onChange(d)
	}
	if len(t.gone) > 0 {
		s.onGone(t.gone)
	}
	if t.leaked {
		s.onLeaked()
	}
	return nil
}

func (t *Tx) exec(q string, args ...any) {
	if t.err == nil {
		_, t.err = t.tx.Exec(q, args...)
	}
}

func enc(v any) string {
	b, err := json.Marshal(v)
	if err != nil {
		panic(err) // only plain structs are stored, so this cannot fail
	}
	return string(b)
}

// Chat returns an editable copy, creating the chat if needed.
func (t *Tx) Chat(jid string) *Chat {
	if c := t.chats[jid]; c != nil {
		return c
	}
	c := &Chat{JID: jid, Group: strings.HasSuffix(jid, "@g.us")}
	if old := t.s.chats[jid]; old != nil && !slices.Contains(t.wipe, jid) {
		*c = *old
	} else {
		t.exec(`DELETE FROM removed WHERE chat=? AND id=''`, jid)
	}
	t.chats[jid] = c
	return c
}

func (t *Tx) HasChat(jid string) bool {
	return t.chats[jid] != nil || (t.s.chats[jid] != nil && !slices.Contains(t.wipe, jid))
}

// SetContact merges names, ignoring blanks, and reports nothing if unchanged.
func (t *Tx) SetContact(jid, name, push string) {
	c := &Contact{JID: jid}
	if old := t.cons[jid]; old != nil {
		c = old
	} else if old := t.s.contacts[jid]; old != nil {
		*c = *old
	}
	before := *c
	if name != "" {
		c.Name = name
	}
	if push != "" && push != "-" {
		c.Push = push
	}
	if user, ok := strings.CutSuffix(jid, "@s.whatsapp.net"); ok {
		c.Phone = "+" + user
	}
	if *c != before {
		t.cons[jid] = c
	}
}

func (t *Tx) SetGroup(g *Group) { t.groups[g.JID] = g }

func (t *Tx) Group(jid string) *Group {
	g := t.groups[jid]
	if g == nil {
		g = t.s.groups[jid]
	}
	if g == nil {
		return nil
	}
	c := *g
	c.Members = slices.Clone(g.Members)
	return &c
}

func (t *Tx) Get(chat, id string) *Row {
	if t.err != nil {
		return nil
	}
	r, err := scanRow(t.tx.QueryRow(rowQuery+` WHERE chat=? AND id=?`, chat, id))
	if errors.Is(err, sql.ErrNoRows) && strings.HasSuffix(chat, "@g.us") {
		r, err = scanRow(t.tx.QueryRow(rowQuery+inThreads, chat, chat, id))
	}
	if err != nil {
		if !errors.Is(err, sql.ErrNoRows) {
			t.err = err
		}
		return nil
	}
	return r
}

const rowQuery = `SELECT doc, sender_raw, chat_raw, raw FROM messages`

// Replies to an announcement are kept under "<group>/<announcement id>", so
// they never mix with the group itself. This finds one by id alone.
const inThreads = ` WHERE chat>?||'/' AND chat<?||'0' AND id=? LIMIT 1`

func isThread(chat string) bool { return strings.Contains(chat, "/") }

func threadOf(chat, root string) string { return chat + "/" + root }

func scanRow(sc interface{ Scan(...any) error }) (*Row, error) {
	var doc []byte
	r := &Row{Msg: &Message{}}
	if err := sc.Scan(&doc, &r.SenderRaw, &r.ChatRaw, &r.Raw); err != nil {
		return nil, err
	}
	return r, json.Unmarshal(doc, r.Msg)
}

// Insert stores a message, or merges it into the one already there. It
// returns true if the message is new.
func (t *Tx) Insert(r *Row) bool {
	m := r.Msg
	if old := t.Get(m.Chat, m.ID); old != nil {
		if old.Msg.Revoked {
			return false
		}
		if old.Msg.FromMe != m.FromMe || old.Msg.Sender != m.Sender && old.Msg.Sender != "" && m.Sender != "" {
			return false // nobody may replace someone else's message by reusing its id
		}
		// Keep whatever arrived separately from the message body.
		m.TS, m.Starred = old.Msg.TS, m.Starred || old.Msg.Starred
		m.Expires = old.Msg.Expires // it may have been kept
		m.Safe = m.Safe || old.Msg.Safe && m.Text == old.Msg.Text
		if m.Text == old.Msg.Text {
			m.Secret = old.Msg.Secret
		}
		m.Status = max(m.Status, old.Msg.Status)
		m.Edited = m.Edited || old.Msg.Edited
		if len(m.Reactions) == 0 {
			m.Reactions = old.Msg.Reactions
		}
		if m.Poll != nil && old.Msg.Poll != nil && pollVotes(m.Poll) == 0 {
			m.Poll = old.Msg.Poll
		}
		if e, o := m.Event, old.Msg.Event; e != nil && o != nil && len(e.Going)+len(e.Maybe)+len(e.No) == 0 {
			e.Going, e.Maybe, e.No = o.Going, o.Maybe, o.No
		}
		m.Pinned, m.Replies = max(m.Pinned, old.Msg.Pinned), max(m.Replies, old.Msg.Replies)
		if old.Msg.Opened {
			return false // it was view-once, and it was viewed
		}
		if len(r.Raw) == 0 {
			r.Raw = old.Raw
		}
		t.save(r, false)
		return false
	}
	var gone int
	if t.err == nil && t.tx.QueryRow(`SELECT 1 FROM removed WHERE chat=? AND id=?`, m.Chat, m.ID).Scan(&gone) == nil {
		return false // deleted here earlier; a history import must not bring it back
	}
	// WhatsApp timestamps have one-second resolution. Give messages within
	// the same second increasing milliseconds so order and paging are exact.
	// Times that already carry milliseconds only move if they collide.
	from, to := m.TS, m.TS
	if m.TS%1000 == 0 && !t.exact {
		to += 999
	}
	var last sql.NullInt64
	for t.err == nil {
		t.err = t.tx.QueryRow(`SELECT MAX(ts) FROM messages WHERE chat=? AND ts BETWEEN ? AND ?`, m.Chat, from, to).Scan(&last)
		if !last.Valid {
			break
		}
		m.TS = last.Int64 + 1
		from, to = m.TS, m.TS
	}
	t.save(r, true)
	return true
}

func pollVotes(p *Poll) (n int) {
	for _, o := range p.Options {
		n += len(o.Voters)
	}
	return
}

// Save writes back a message previously returned by Get.
func (t *Tx) Save(r *Row) { t.save(r, false) }

func (t *Tx) save(r *Row, isNew bool) {
	m := r.Msg
	t.flag(m, isNew)
	if !t.history {
		t.seq++
		m.Seq = t.seq
	}
	if t.err != nil {
		return
	}
	var rowid int64
	t.err = t.tx.QueryRow(`INSERT INTO messages(chat,id,ts,from_me,kind,starred,sender_raw,chat_raw,seq,doc,raw) VALUES(?,?,?,?,?,?,?,?,?,?,?)
		ON CONFLICT(chat,id) DO UPDATE SET kind=excluded.kind, starred=excluded.starred, seq=excluded.seq, doc=excluded.doc, raw=excluded.raw
		RETURNING rowid`, m.Chat, m.ID, m.TS, m.FromMe, m.Kind, m.Starred, r.SenderRaw, r.ChatRaw, m.Seq, enc(m), r.Raw).Scan(&rowid)
	if body := searchText(m); body != "" {
		t.exec(`INSERT OR REPLACE INTO fts(rowid, body) VALUES(?,?)`, rowid, body)
	} else if !isNew {
		t.exec(`DELETE FROM fts WHERE rowid=?`, rowid)
	}
	if !t.history {
		t.msgs = append(t.msgs, m)
	}
	if m.Pinned > 0 {
		t.exec(`INSERT OR REPLACE INTO pins(chat,id,until) VALUES(?,?,?)`, m.Chat, m.ID, m.Pinned)
	} else if !isNew {
		t.exec(`DELETE FROM pins WHERE chat=? AND id=?`, m.Chat, m.ID)
	}
	if m.Chat == statusChat || isThread(m.Chat) || m.Kind == "system" && !isNew {
		return
	}
	c := t.Chat(m.Chat)
	if c.Last == nil || m.TS >= c.Last.TS || c.Last.ID == m.ID {
		c.Last = lastOf(m)
		if m.Media != nil {
			c.Last.File = m.Media.File
		}
		if m.Poll != nil {
			c.Last.Text = m.Poll.Name
		}
		if m.Event != nil {
			c.Last.Text = m.Event.Name
		}
		c.TS = max(c.TS, m.TS)
	}
}

func searchText(m *Message) string {
	if m.Revoked || m.Kind == "system" {
		return ""
	}
	parts := []string{m.Text}
	if m.Media != nil {
		parts = append(parts, m.Media.File)
	}
	if m.Poll != nil {
		parts = append(parts, m.Poll.Name)
		for _, o := range m.Poll.Options {
			parts = append(parts, o.Name)
		}
	}
	if m.Event != nil {
		parts = append(parts, m.Event.Name, m.Event.Desc, m.Event.Place)
	}
	if m.Location != nil {
		parts = append(parts, m.Location.Name)
	}
	for _, c := range m.Contacts {
		parts = append(parts, c.Name)
	}
	return strings.TrimSpace(strings.Join(parts, " "))
}

func (t *Tx) Remove(chat, id string) {
	t.leaking(`chat=? AND id=?`, chat, id)
	t.exec(`DELETE FROM fts WHERE rowid IN (SELECT rowid FROM messages WHERE chat=? AND id=?)`, chat, id)
	t.exec(`DELETE FROM messages WHERE chat=? AND id=?`, chat, id)
	t.exec(`DELETE FROM receipts WHERE chat=? AND id=?`, chat, id)
	t.exec(`DELETE FROM pins WHERE chat=? AND id=?`, chat, id)
	t.gone = append(t.gone, Removed{Chat: chat, ID: id})
	t.tombstone(chat, id)
	if t.HasChat(chat) {
		if c := t.Chat(chat); c.Last != nil && c.Last.ID == id {
			t.refreshLast(c)
		}
	}
}

// leaking notes that a secret is about to be deleted, so that backups forget it too.
func (t *Tx) leaking(where string, args ...any) {
	var n int
	if t.err == nil && t.tx.QueryRow(`SELECT 1 FROM messages WHERE `+where+` AND json_extract(doc,'$.secret') IS NOT NULL LIMIT 1`, args...).Scan(&n) == nil {
		t.leaked = true
	}
}

func (t *Tx) tombstone(chat, id string) {
	t.seq++
	t.exec(`INSERT OR REPLACE INTO removed(chat,id,seq) VALUES(?,?,?)`, chat, id, t.seq)
	t.removed = append(t.removed, Removed{Chat: chat, ID: id})
}

func (t *Tx) refreshLast(c *Chat) {
	c.Last = nil
	if t.err != nil {
		return
	}
	r, err := scanRow(t.tx.QueryRow(rowQuery+` WHERE chat=? ORDER BY ts DESC LIMIT 1`, c.JID))
	if errors.Is(err, sql.ErrNoRows) {
		return
	} else if err != nil {
		t.err = err
		return
	}
	m := r.Msg
	c.Last = lastOf(m)
}

func lastOf(m *Message) *Last {
	return &Last{ID: m.ID, Sender: m.Sender, FromMe: m.FromMe, Kind: m.Kind, Text: pick(m.hides(), hiddenText, clip(m.Text, 200)), Status: m.Status, Revoked: m.Revoked, TS: m.TS}
}

// hides is true if a message's text shouldn't show up outside its chat.
func (m *Message) hides() bool { return m.Secret != "" && m.Secret != "file" }

// Clear deletes a chat's messages, and the chat itself unless keep is set.
func (t *Tx) Clear(chat string, keep bool) {
	t.leaking(`chat=?`, chat)
	if t.err == nil {
		rows, err := t.tx.Query(`SELECT id FROM messages WHERE chat=? AND kind NOT IN ('text','system')`, chat)
		if err != nil {
			t.err = err
			return
		}
		for rows.Next() {
			g := Removed{Chat: chat}
			if rows.Scan(&g.ID) == nil {
				t.gone = append(t.gone, g)
			}
		}
		rows.Close()
	}
	t.exec(`DELETE FROM fts WHERE rowid IN (SELECT rowid FROM messages WHERE chat=?)`, chat)
	t.exec(`DELETE FROM messages WHERE chat=?`, chat)
	t.exec(`DELETE FROM receipts WHERE chat=?`, chat)
	t.exec(`DELETE FROM pins WHERE chat=?`, chat)
	t.exec(`DELETE FROM fts WHERE rowid IN (SELECT rowid FROM messages WHERE chat>?||'/' AND chat<?||'0')`, chat, chat)
	t.exec(`DELETE FROM messages WHERE chat>?||'/' AND chat<?||'0'`, chat, chat)
	if keep {
		c := t.Chat(chat)
		c.Last, c.Unread, c.MarkedUnread, c.Mentioned = nil, 0, false, false
	} else {
		delete(t.chats, chat)
		t.wipe = append(t.wipe, chat)
		t.exec(`DELETE FROM chats WHERE jid=?`, chat)
	}
	t.seq++
	t.removed = append(t.removed, Removed{Chat: chat})
	if !keep {
		t.exec(`INSERT OR REPLACE INTO removed(chat,id,seq) VALUES(?,'',?)`, chat, t.seq)
	}
}

// Rename folds a chat known by its hidden id into the phone-number one.
func (t *Tx) Rename(from, to string) {
	old := *t.Chat(from)
	var ids []string
	if t.err == nil {
		rows, err := t.tx.Query(`SELECT id FROM messages WHERE chat=? ORDER BY ts`, from)
		if err != nil {
			t.err = err
			return
		}
		for rows.Next() {
			var id string
			if t.err = rows.Scan(&id); t.err != nil {
				break
			}
			ids = append(ids, id)
		}
		rows.Close()
	}
	c := t.Chat(to)
	c.Unread = max(c.Unread, old.Unread)
	c.Pinned = max(c.Pinned, old.Pinned)
	if c.MutedUntil != -1 && old.MutedUntil != 0 {
		c.MutedUntil = old.MutedUntil
	}
	c.Archived, c.Ephemeral = c.Archived || old.Archived, max(c.Ephemeral, old.Ephemeral)
	c.TS, c.ReadTS = max(c.TS, old.TS), max(c.ReadTS, old.ReadTS)
	t.exact = true
	defer func() { t.exact = false }()
	// Hidden-id messages arrived before the number was known, so within the
	// same second they belong ahead of what is already in the other chat.
	// Going newest to oldest, each one lands just before the last.
	var sec, first int64
	for _, id := range slices.Backward(ids) {
		r := t.Get(from, id)
		if r == nil {
			return
		}
		if s := r.Msg.TS / 1000 * 1000; s != sec {
			sec, first = s, 0
			var low sql.NullInt64
			if t.err == nil {
				t.err = t.tx.QueryRow(`SELECT MIN(ts) FROM messages WHERE chat=? AND ts BETWEEN ? AND ?`, to, s, s+999).Scan(&low)
			}
			first = low.Int64
		}
		if first > 0 && r.Msg.TS >= first {
			r.Msg.TS = first - 1
		}
		first = r.Msg.TS
		t.exec(`DELETE FROM fts WHERE rowid IN (SELECT rowid FROM messages WHERE chat=? AND id=?)`, from, id)
		t.exec(`DELETE FROM messages WHERE chat=? AND id=?`, from, id)
		r.Msg.Chat = to
		if r.Msg.Sender == from {
			r.Msg.Sender = to
		}
		t.Insert(r)
	}
	t.exec(`UPDATE OR REPLACE receipts SET chat=? WHERE chat=?`, to, from)
	t.Clear(from, false)
}

// CountUnread recounts messages from others after the read marker.
func (t *Tx) CountUnread(c *Chat) {
	if t.err == nil {
		t.err = t.tx.QueryRow(`SELECT COUNT(*) FROM messages WHERE chat=? AND ts>? AND from_me=0 AND kind<>'system'`, c.JID, c.ReadTS).Scan(&c.Unread)
	}
	if c.Unread == 0 {
		c.Mentioned = false
	}
}

// Receipt records that a user got or read a message.
func (t *Tx) Receipt(chat, id, user string, ts int64, read bool) {
	d, r := ts, int64(0)
	if read {
		r = ts
	}
	t.exec(`INSERT INTO receipts(chat,id,user,delivered,read) VALUES(?,?,?,?,?) ON CONFLICT(chat,id,user) DO UPDATE SET
		delivered=CASE WHEN delivered=0 THEN excluded.delivered ELSE delivered END, read=CASE WHEN read=0 THEN excluded.read ELSE read END`, chat, id, user, d, r)
}

func (t *Tx) ReceiptCounts(chat, id string) (delivered, read int) {
	if t.err == nil {
		t.err = t.tx.QueryRow(`SELECT COUNT(*), COALESCE(SUM(read>0),0) FROM receipts WHERE chat=? AND id=?`, chat, id).Scan(&delivered, &read)
	}
	return
}

// ---- reads ----

func (s *Store) Seq() (seq, epoch int64) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.seq, s.ep
}

func (s *Store) Chat(jid string) *Chat {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if c := s.chats[jid]; c != nil {
		cp := *c
		return &cp
	}
	return nil
}

func (s *Store) Group(jid string) *Group {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.groups[jid] // replaced whole on change, never edited in place
}

// NameOf is the best display name known for a user or chat.
func (s *Store) NameOf(jid string) string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if g := s.groups[jid]; g != nil && g.Name != "" {
		return g.Name
	}
	if c := s.contacts[jid]; c != nil {
		if c.Name != "" {
			return c.Name
		}
		if c.Push != "" {
			return c.Push
		}
	}
	if c := s.chats[jid]; c != nil && c.Name != "" {
		return c.Name
	}
	user, server, _ := strings.Cut(jid, "@")
	if server == "s.whatsapp.net" {
		return "+" + user
	}
	return user
}

func (s *Store) TotalUnread() (n int) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	now := nowMS()
	for _, c := range s.chats {
		if !c.Archived && !c.Channel && !c.muted(now) {
			n += c.Unread
		}
	}
	return
}

func (c *Chat) muted(now int64) bool { return c.MutedUntil == -1 || c.MutedUntil > now }

func (s *Store) JIDs(match func(*Chat) bool) (out []string) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	for k, c := range s.chats {
		if match(c) {
			out = append(out, k)
		}
	}
	return
}

const syncLimit = 3000

// Since returns every change after seq. If there are too many, or the caller
// has a different epoch, it answers with a reset: all chats and contacts, and
// the instruction to drop cached messages.
func (s *Store) Since(seq, epoch int64) (*Delta, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	d := &Delta{T: "sync", Seq: s.seq, Epoch: s.ep}
	d.Reset = epoch != s.ep || seq > s.seq || seq <= 0
	if !d.Reset {
		var err error
		d.Messages, err = queryMessages(s.db, `SELECT doc FROM messages WHERE seq>? AND seq>0 ORDER BY seq LIMIT ?`, seq, syncLimit+1)
		if err != nil {
			return nil, err
		}
		if len(d.Messages) > syncLimit {
			d.Reset, d.Messages = true, nil
		}
	}
	if d.Reset {
		seq = 0
	} else {
		rows, err := s.db.Query(`SELECT chat,id FROM removed WHERE seq>?`, seq)
		if err != nil {
			return nil, err
		}
		defer rows.Close()
		for rows.Next() {
			var r Removed
			if err = rows.Scan(&r.Chat, &r.ID); err != nil {
				return nil, err
			}
			d.Removed = append(d.Removed, r)
		}
		if err = rows.Err(); err != nil {
			return nil, err
		}
	}
	for _, c := range s.chats {
		if c.Seq > seq {
			d.Chats = append(d.Chats, c)
		}
	}
	for _, c := range s.contacts {
		if c.Seq > seq {
			d.Contacts = append(d.Contacts, c)
		}
	}
	slices.SortFunc(d.Chats, func(a, b *Chat) int { return int(min(1, max(-1, b.TS-a.TS))) })
	return d, nil
}

func queryMessages(db *sql.DB, q string, args ...any) ([]*Message, error) {
	rows, err := db.Query(q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []*Message{}
	for rows.Next() {
		var doc []byte
		if err = rows.Scan(&doc); err != nil {
			return nil, err
		}
		m := &Message{}
		if err = json.Unmarshal(doc, m); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// Page returns up to n messages older than before (0 for the newest), newest first.
func (s *Store) Page(chat string, before int64, n int) ([]*Message, error) {
	if before <= 0 {
		before = 1 << 62
	}
	return queryMessages(s.db, `SELECT doc FROM messages WHERE chat=? AND ts<? ORDER BY ts DESC LIMIT ?`, chat, before, n)
}

// From returns everything from ts onwards, newest first, for jumping to a message.
func (s *Store) From(chat string, ts int64, n int) ([]*Message, error) {
	return queryMessages(s.db, `SELECT doc FROM messages WHERE chat=? AND ts>=? ORDER BY ts DESC LIMIT ?`, chat, ts, n)
}

func (s *Store) Get(chat, id string) (*Row, error) {
	return scanRow(s.db.QueryRow(rowQuery+` WHERE chat=? AND id=?`, chat, id))
}

func (s *Store) Starred() ([]*Message, error) {
	return queryMessages(s.db, `SELECT doc FROM messages WHERE starred=1 ORDER BY ts DESC LIMIT 500`)
}

// Calls lists the calls of every chat, newest first.
func (s *Store) Calls() ([]*Message, error) {
	return queryMessages(s.db, `SELECT doc FROM messages WHERE id >= 'call-' AND id < 'call.' ORDER BY ts DESC LIMIT 200`)
}

// Gallery lists a chat's media, documents or links.
func (s *Store) Gallery(chat, tab string, before int64) ([]*Message, error) {
	if before <= 0 {
		before = 1 << 62
	}
	where := `kind IN ('image','video')`
	switch tab {
	case "docs":
		where = `kind='document'`
	case "links":
		where = `kind='text' AND (doc LIKE '%http://%' OR doc LIKE '%https://%')`
	}
	return queryMessages(s.db, `SELECT doc FROM messages WHERE chat=? AND `+where+` AND ts<? ORDER BY ts DESC LIMIT 90`, chat, before)
}

// Search matches every word as a prefix, newest first.
func (s *Store) Search(q, chat, kind string) ([]*Message, error) {
	var terms []string
	for _, w := range strings.Fields(q) {
		terms = append(terms, `"`+strings.ReplaceAll(w, `"`, `""`)+`"*`)
	}
	only := map[string]string{"photos": `kind='image'`, "videos": `kind='video'`, "docs": `kind='document'`, "voice": `kind IN ('voice','audio')`, "polls": `kind IN ('poll','event')`,
		"links": `kind='text' AND (doc LIKE '%http://%' OR doc LIKE '%https://%')`}[kind]
	if len(terms) == 0 && only == "" {
		return []*Message{}, nil
	}
	where, args := "1", []any{}
	if len(terms) > 0 {
		where, args = `rowid IN (SELECT rowid FROM fts WHERE fts MATCH ?)`, []any{strings.Join(terms, " ")}
	}
	if only != "" {
		where += " AND " + only
	}
	return queryMessages(s.db, `SELECT doc FROM messages WHERE `+where+` AND (?='' OR chat=?) AND chat<>'status@broadcast' AND instr(chat,'/')=0 AND (?<>'' OR chat NOT IN (SELECT jid FROM chats WHERE json_extract(doc,'$.private'))) ORDER BY ts DESC LIMIT 200`,
		append(args, chat, chat, chat)...)
}

// Post finds a channel post by its number.
func (t *Tx) Post(chat string, n int) *Row {
	if t.err != nil || n == 0 {
		return nil
	}
	var id string
	err := t.tx.QueryRow(`SELECT id FROM messages WHERE chat=? AND json_extract(doc,'$.post')=?`, chat, n).Scan(&id)
	if err != nil {
		if !errors.Is(err, sql.ErrNoRows) {
			t.err = err
		}
		return nil
	}
	return t.Get(chat, id)
}

// FirstPost is the number of the oldest post kept for a channel, or 0.
func (s *Store) FirstPost(chat string) (n int) {
	_ = s.db.QueryRow(`SELECT coalesce(min(json_extract(doc,'$.post')),0) FROM messages WHERE chat=?`, chat).Scan(&n)
	return
}

func (s *Store) Statuses(since int64) ([]*Message, error) {
	return queryMessages(s.db, `SELECT doc FROM messages WHERE chat='status@broadcast' AND ts>? ORDER BY ts`, since)
}

type ReceiptInfo struct {
	User      string `json:"user"`
	Delivered int64  `json:"delivered,omitempty"`
	Read      int64  `json:"read,omitempty"`
}

func (s *Store) Receipts(chat, id string) ([]ReceiptInfo, error) {
	rows, err := s.db.Query(`SELECT user,delivered,read FROM receipts WHERE chat=? AND id=?`, chat, id)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []ReceiptInfo{}
	for rows.Next() {
		var r ReceiptInfo
		if err = rows.Scan(&r.User, &r.Delivered, &r.Read); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// UnreadRows lists messages from others after the read marker, for read receipts.
func (s *Store) UnreadRows(chat string, after int64) ([]*Row, error) {
	rows, err := s.db.Query(rowQuery+` WHERE chat=? AND ts>? AND from_me=0 AND kind<>'system' ORDER BY ts DESC LIMIT 500`, chat, after)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []*Row
	for rows.Next() {
		r, err := scanRow(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// Device is a phone's address for notifications. Apple gives out separate ones
// for calls, which are kept in their own table.
type Device struct {
	Token   string
	Sandbox bool
	Calls   bool
}

func (d Device) table() string { return pick(d.Calls, "ringers", "devices") }

func (s *Store) AddDevice(d Device) error {
	_, err := s.db.Exec(`INSERT OR REPLACE INTO `+d.table()+`(token,sandbox) VALUES(?,?)`, d.Token, d.Sandbox)
	return err
}

func (s *Store) DropDevice(d Device) {
	_, _ = s.db.Exec(`DELETE FROM `+d.table()+` WHERE token=?`, d.Token)
}

func (s *Store) Devices(calls bool) (out []Device) {
	rows, err := s.db.Query(`SELECT token,sandbox FROM ` + Device{Calls: calls}.table())
	if err != nil {
		return nil
	}
	defer rows.Close()
	for rows.Next() {
		d := Device{Calls: calls}
		if rows.Scan(&d.Token, &d.Sandbox) == nil {
			out = append(out, d)
		}
	}
	return
}

// Wipe clears everything, for unlinking or switching accounts.
func (s *Store) Wipe() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, table := range []string{"chats", "contacts", "groups", "messages", "removed", "receipts", "pins", "later", "fts"} {
		if _, err = tx.Exec(`DELETE FROM ` + table); err != nil {
			return err
		}
	}
	if _, err = tx.Exec(`UPDATE meta SET v=v+1 WHERE k='epoch'`); err != nil {
		return err
	}
	if err = tx.Commit(); err != nil {
		return err
	}
	s.ep++
	s.chats, s.contacts, s.groups = map[string]*Chat{}, map[string]*Contact{}, map[string]*Group{}
	s.onChange(&Delta{T: "delta", Seq: s.seq, Epoch: s.ep})
	if err = s.Shred(); err == nil {
		_, err = s.db.Exec(`VACUUM; PRAGMA wal_checkpoint(TRUNCATE)`)
	}
	return err
}

// Shred clears what deleting leaves behind. Rows are overwritten right away,
// but the search index and the write-ahead log keep copies until this runs.
func (s *Store) Shred() error {
	_, err := s.db.Exec(`INSERT INTO fts(fts) VALUES('optimize'); PRAGMA wal_checkpoint(TRUNCATE)`)
	return err
}

// Expired lists messages whose time to disappear has come.
func (s *Store) Expired(now int64) ([]*Message, error) {
	return queryMessages(s.db, `SELECT doc FROM messages WHERE json_extract(doc,'$.expires') < ? LIMIT 5000`, now)
}
