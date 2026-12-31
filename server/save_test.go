package main

import (
	"context"
	"sync"
	"testing"
	"time"
)

func TestSaveRounds(t *testing.T) {
	var mu sync.Mutex
	tries := map[string]int{}
	var last saving
	s := &saver{workers: 3, asking: 2, pause: time.Millisecond, show: func(p saving) { last = p }}
	s.get = func(_ context.Context, x attachment, ask bool) error {
		mu.Lock()
		defer mu.Unlock()
		tries[x.id]++
		switch x.id[0] {
		case 'n': // still on the servers
			return nil
		case 'p': // only the phone has it
			if ask {
				return nil
			}
			return errExpired
		case 'g':
			if ask {
				return errLacks
			}
			return errExpired
		case 's': // answers at the second request
			if ask && tries[x.id] > 2 {
				return nil
			}
			return pick(ask, errSilent, errExpired)
		}
		return errSilent
	}
	var list []attachment
	for _, k := range []string{"n", "p", "g", "s", "x"} {
		for _, d := range "0123456789" {
			list = append(list, attachment{"c", k + string(d)})
		}
	}
	left := s.rounds(t.Context(), list, false, 1)
	if len(left) != 40 || last.Saved != 10 {
		t.Fatalf("servers: %d left, %+v", len(left), last)
	}
	left = s.rounds(t.Context(), left, true, 3)
	if len(left) != 10 || last.Saved != 30 || last.Lost != 10 {
		t.Fatalf("phone: %d left, %+v", len(left), last)
	}
	ctx, stop := context.WithCancel(t.Context())
	stop()
	if left = s.rounds(ctx, list, true, 3); len(left) != len(list) {
		t.Fatalf("a stopped run lost track of %d", len(list)-len(left))
	}
}

func TestBackupAfterImport(t *testing.T) {
	a, _ := newTestApp(t)
	if err := a.backup(); err != nil || len(a.backups()) != 1 {
		t.Fatal(err, a.backups())
	}
	a.update(false, func(x *Tx) { x.Chat("1@s.whatsapp.net").Name = "Later" })
	a.imported.Store(nowMS() - 120_000)
	if err := a.backup(); err != nil || a.imported.Load() != 0 {
		t.Fatal(err)
	}
	s, err := OpenStore(a.backups()[0])
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if s.chats["1@s.whatsapp.net"] == nil {
		t.Fatal("the backup is still the early one")
	}
}
