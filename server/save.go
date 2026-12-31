package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/url"
	"os"
	"sync"
	"sync/atomic"
	"time"
)

// Saving everything: WhatsApp's servers drop attachments after a while, and
// only the main phone can send them again. Before that phone goes away, this
// copies every attachment, and the messages from before the first import.

var (
	errExpired = errors.New("this file has expired on WhatsApp's servers")
	errSilent  = errors.New("this file has expired; open WhatsApp on your phone and try again")
	errRefused = errors.New("this file has expired, and your phone couldn't send it again; try later")
	errLacks   = errors.New("this file has expired, and your phone doesn't have it any more")
)

type saving struct {
	Step  string `json:"step"`
	Total int    `json:"total"` // attachments known so far
	Saved int    `json:"saved"`
	Lost  int    `json:"lost"`  // gone from WhatsApp and the phone
	Older int    `json:"older"` // messages from before the first import
	Note  string `json:"note,omitempty"`
	Done  bool   `json:"done"`
	At    int64  `json:"at"`
}

type attachment struct{ chat, id string }

// saver holds one run. The gaps keep it at a pace a person could reach.
type saver struct {
	mu              sync.Mutex
	st              saving
	show            func(saving)
	get             func(ctx context.Context, x attachment, ask bool) error
	gap, askGap     time.Duration
	pause           time.Duration // when the phone stops answering
	workers, asking int
}

func (s *saver) set(f func(*saving)) {
	s.mu.Lock()
	defer s.mu.Unlock()
	f(&s.st)
	s.st.At = nowMS()
	s.show(s.st)
}

// round tries each attachment once and returns those worth another try.
func (s *saver) round(ctx context.Context, list []attachment, ask bool) (again []attachment) {
	n, gap := s.workers, s.gap
	if ask {
		n, gap = s.asking, s.askGap
	}
	var wg sync.WaitGroup
	var mu sync.Mutex
	var silent, expired atomic.Int32
	slots := make(chan struct{}, n)
	for i, x := range list {
		if !ask && expired.Load() >= 60 { // newest first, so the servers have dropped the rest too
			mu.Lock()
			again = append(again, list[i:]...)
			mu.Unlock()
			break
		}
		if ask && silent.Load() >= 8 {
			s.set(func(p *saving) { p.Note = "Your phone isn't answering. Open WhatsApp on it and keep it on screen." })
			sleep(ctx, s.pause)
			silent.Store(0)
			s.set(func(p *saving) { p.Note = "" })
		}
		select {
		case slots <- struct{}{}:
		case <-ctx.Done():
		}
		if ctx.Err() != nil {
			mu.Lock()
			again = append(again, list[i:]...)
			mu.Unlock()
			break
		}
		wg.Add(1)
		go func() {
			defer func() { <-slots; wg.Done() }()
			err := s.get(ctx, x, ask)
			switch {
			case err == nil:
				silent.Store(0)
				expired.Store(0)
				s.set(func(p *saving) { p.Saved++ })
			case errors.Is(err, errLacks):
				silent.Store(0)
				s.set(func(p *saving) { p.Lost++ })
			default:
				if errors.Is(err, errSilent) {
					silent.Add(1)
				} else if errors.Is(err, errRefused) { // it did answer
					silent.Store(0)
				} else if errors.Is(err, errExpired) {
					expired.Add(1)
				}
				mu.Lock()
				again = append(again, x)
				mu.Unlock()
			}
		}()
		sleep(ctx, gap)
	}
	wg.Wait()
	return again
}

func (s *saver) rounds(ctx context.Context, list []attachment, ask bool, most int) []attachment {
	for range most {
		if len(list) == 0 || ctx.Err() != nil {
			break
		}
		list = s.round(ctx, list, ask)
	}
	return list
}

// ---- in the bridge ----

func (a *App) savingWanted() string { return a.path("save-all") }
func (a *App) savingFile() string   { return a.path("saving.json") }

// savedSoFar is what the command line shows; it runs beside the bridge.
func (a *App) savedSoFar() (s saving, ok bool) {
	b, err := os.ReadFile(a.savingFile())
	return s, err == nil && json.Unmarshal(b, &s) == nil
}

func (a *App) askToSave() error {
	_ = os.Remove(a.savingFile())
	return os.WriteFile(a.savingWanted(), []byte("1"), 0o600)
}

func (a *App) saveWhenAsked(ctx context.Context) {
	for ctx.Err() == nil {
		if fileExists(a.savingWanted()) {
			a.saveAll(ctx)
			if ctx.Err() == nil {
				_ = os.Remove(a.savingWanted())
			}
		}
		sleep(ctx, 2*time.Second)
	}
}

// missing lists the attachments that aren't on this Mac, newest first.
func (a *App) missing() (list []attachment, have int, err error) {
	rows, err := a.store.db.Query(`SELECT chat, id FROM messages WHERE json_extract(doc,'$.media') IS NOT NULL
		AND json_extract(doc,'$.viewOnce') IS NULL AND raw IS NOT NULL AND chat<>'status@broadcast' ORDER BY ts DESC`)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()
	for rows.Next() {
		var x attachment
		if err = rows.Scan(&x.chat, &x.id); err != nil {
			return nil, 0, err
		}
		if fileExists(a.mediaBase(x.chat, x.id)) {
			have++
		} else {
			list = append(list, x)
		}
	}
	return list, have, rows.Err()
}

func (a *App) saveOne(ctx context.Context, x attachment, ask bool) error {
	for a.free() < 5<<30 {
		sleep(ctx, time.Minute)
		if ctx.Err() != nil {
			return ctx.Err()
		}
	}
	for ctx.Err() == nil { // wait out a lost connection rather than fail thousands of files
		if _, err := a.online(ctx); err == nil {
			break
		}
		sleep(ctx, 5*time.Second)
	}
	r, err := a.store.Get(x.chat, x.id)
	if err != nil {
		return errLacks // deleted meanwhile
	}
	base := a.mediaBase(x.chat, x.id)
	if _, err = a.downloads.Do(base, func() (string, error) { return base, a.fetch(ctx, r, base, ask) }); err != nil {
		if !errors.Is(err, errExpired) && !errors.Is(err, errLacks) && !errors.Is(err, errRefused) {
			why := err
			if u := (*url.Error)(nil); errors.As(err, &u) {
				why = u.Err // without the address
			}
			a.log("a %s didn't come through: %v", r.Msg.Kind, why)
		}
		return err
	}
	if _, err = a.store.Get(x.chat, x.id); err != nil {
		_ = os.Remove(base) // deleted while it was on its way
	}
	return nil
}

func (a *App) count() (n int) {
	_ = a.store.db.QueryRow(`SELECT count(*) FROM messages`).Scan(&n)
	return n
}

// saveOlder goes back through every chat until the phone has nothing earlier.
func (a *App) saveOlder(ctx context.Context, s *saver) {
	rows, err := a.store.db.Query(`SELECT DISTINCT chat FROM messages WHERE kind<>'system' AND chat<>'status@broadcast'`)
	if err != nil {
		a.log("older messages: %v", err)
		return
	}
	var chats []string
	for rows.Next() {
		var c string
		if rows.Scan(&c) == nil && !isChannel(c) {
			chats = append(chats, c)
		}
	}
	rows.Close()
	of := func(chat string) (n int) {
		_ = a.store.db.QueryRow(`SELECT count(*) FROM messages WHERE chat=?`, chat).Scan(&n)
		return n
	}
	for _, chat := range chats {
		for fails := 0; fails < 2 && ctx.Err() == nil; {
			was := of(chat)
			if err := a.LoadOlder(ctx, chat); err != nil {
				fails++
				continue
			}
			n := of(chat) - was
			if n <= 0 {
				break
			}
			fails = 0
			s.set(func(p *saving) { p.Older += n })
			sleep(ctx, 1500*time.Millisecond)
		}
	}
}

func (a *App) saveAll(ctx context.Context) {
	s := &saver{gap: 100 * time.Millisecond, askGap: 900 * time.Millisecond, pause: 45 * time.Second, workers: 3, asking: 4, get: a.saveOne, show: func(p saving) {
		if b, err := json.Marshal(p); err == nil {
			_ = writeFile(a.savingFile(), b)
		}
	}}
	step := func(name string) []attachment {
		list, have, err := a.missing()
		if err != nil {
			a.log("save everything: %v", err)
		}
		s.set(func(p *saving) { p.Step, p.Total, p.Saved, p.Lost = name, have+len(list), have, 0 })
		return list
	}
	a.log("saving everything")
	s.rounds(ctx, step("recent"), false, 1)
	// Both of these need the phone, so do them together.
	older := make(chan struct{})
	list := step("from your phone")
	go func() { defer close(older); a.saveOlder(ctx, s) }()
	s.rounds(ctx, list, true, 1)
	<-older
	left := s.rounds(ctx, step("last ones"), true, 3) // with the attachments of the older messages
	if ctx.Err() != nil {
		return // carries on at the next start
	}
	err := a.remakeBackup()
	if err != nil {
		a.log("backup: %v", err)
	}
	s.set(func(p *saving) {
		p.Done = true
		if len(left) > 0 {
			p.Note = "Some files didn't come through. Run it again to retry them."
		}
		if err != nil {
			p.Note = "The backup failed: " + err.Error()
		}
	})
	a.log("saved everything: %d of %d attachments, %d older messages", s.st.Saved, s.st.Total, s.st.Older)
}
