package main

import (
	"os"
	"sync"
	"testing"
)

// Commands such as "pair" load the settings while the bridge is running.
func TestConfigSurvivesParallelCommands(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	first := &App{dir: dir}
	if err := first.loadConfig(); err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	for i := 0; i < 20; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			a := &App{dir: dir}
			if err := a.loadConfig(); err != nil || a.cfg.Token != first.cfg.Token {
				t.Errorf("%v %q", err, a.cfg.Token)
			}
			if err := a.saveConfig(); err != nil {
				t.Error(err)
			}
		}()
	}
	wg.Wait()
	st, err := os.Stat(first.path("config.json"))
	if err != nil || st.Mode().Perm() != 0o600 {
		t.Fatal(st, err)
	}
	if l, _ := os.ReadDir(dir); len(l) != 1 {
		t.Fatal("left temporary files behind", l)
	}
}
