package main

import (
	"fmt"
	"math/rand"
	"os"
	"testing"
	"time"
)

// Everything the phone waits for must stay quick with years of history.
// Run with RELAY_LARGE=1; it takes a little while to fill the database.
func TestLargeHistory(t *testing.T) {
	if os.Getenv("RELAY_LARGE") == "" {
		t.Skip("set RELAY_LARGE=1")
	}
	s, err := OpenStore(t.TempDir() + "/relay.db")
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	words := []string{"dinner", "tomorrow", "running", "late", "photo", "kitchen", "really", "train", "weekend", "called", "ticket", "coffee"}
	const chats, each = 200, 500
	start := time.Now()
	for c := 0; c < chats; c++ {
		who := fmt.Sprintf("1555%07d@s.whatsapp.net", c)
		if err := s.Update(true, func(tx *Tx) {
			tx.Chat(who).Name = "Someone"
			tx.SetContact(who, "Someone", "")
			for i := 0; i < each; i++ {
				txt := ""
				for w := 0; w < 9; w++ {
					txt += words[rand.Intn(len(words))] + " "
				}
				tx.Insert(&Row{Msg: &Message{ID: fmt.Sprintf("M%d-%d", c, i), Chat: who, Sender: who, TS: int64(1700000000+c*7+i*600) * 1000, Kind: "text", Text: txt}})
			}
		}); err != nil {
			t.Fatal(err)
		}
	}
	t.Logf("stored %d messages in %v", chats*each, time.Since(start).Round(time.Millisecond))
	check := func(name string, limit time.Duration, f func(i int) error) {
		var worst, sum time.Duration
		for i := 0; i < 15; i++ {
			at := time.Now()
			if err := f(i); err != nil {
				t.Fatal(name, err)
			}
			d := time.Since(at)
			worst, sum = max(worst, d), sum+d
		}
		t.Logf("%-14s average %8v  worst %8v", name, (sum / 15).Round(10*time.Microsecond), worst.Round(10*time.Microsecond))
		if sum/15 > limit {
			t.Errorf("%s is slower than %v", name, limit)
		}
	}
	who := func(i int) string { return fmt.Sprintf("1555%07d@s.whatsapp.net", i) }
	check("open chat", 30*time.Millisecond, func(i int) error { _, err := s.Page(who(i), 0, 60); return err })
	check("first sync", 100*time.Millisecond, func(int) error {
		d, err := s.Since(0, 0)
		if err == nil && (len(d.Chats) != chats || len(d.Contacts) != chats) {
			err = fmt.Errorf("%d chats, %d contacts", len(d.Chats), len(d.Contacts))
		}
		return err
	})
	seq, ep := s.Seq()
	check("catch up", 30*time.Millisecond, func(int) error { _, err := s.Since(max(seq, 1), ep); return err })
	check("rare search", 150*time.Millisecond, func(i int) error { _, err := s.Search("dinner tomorrow late", who(i), ""); return err })
	check("common search", 400*time.Millisecond, func(i int) error { _, err := s.Search(words[i%len(words)][:3], "", ""); return err })
	check("gallery", 50*time.Millisecond, func(i int) error { _, err := s.Gallery(who(i), "links", 0); return err })
	check("new message", 50*time.Millisecond, func(i int) error {
		return s.Update(false, func(tx *Tx) {
			tx.Insert(&Row{Msg: &Message{ID: fmt.Sprint("N", i), Chat: who(i), Sender: who(i), TS: time.Now().UnixMilli(), Kind: "text", Text: "hello"}})
		})
	})
}
