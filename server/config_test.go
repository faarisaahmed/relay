package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"os"
	"path/filepath"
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

func TestPushSetup(t *testing.T) {
	t.Parallel()
	a := &App{dir: t.TempDir()}
	if err := a.loadConfig(); err != nil {
		t.Fatal(err)
	}
	from := t.TempDir()
	good, junk := filepath.Join(from, "AuthKey_ABC1234567.p8"), filepath.Join(from, "AuthKey_JUNK123456.p8")
	_ = os.WriteFile(good, testKey(), 0o644)
	_ = os.WriteFile(junk, []byte("not a key"), 0o644)
	for _, x := range [][3]string{{junk, "TEAM123456", "x.y"}, {good, "nope", "x.y"}, {good, "TEAM123456", ""}, {from + "/missing.p8", "TEAM123456", "x.y"}} {
		if err := a.setPush(x[0], x[1], x[2]); err == nil || a.cfg.APNs != nil {
			t.Fatalf("%v was accepted", x)
		}
	}
	if err := a.setPush(good, "TEAM123456", "com.example.relay"); err != nil {
		t.Fatal(err)
	}
	os.Remove(good) // the copy is what counts
	b := &App{dir: a.dir}
	if err := b.loadConfig(); err != nil {
		t.Fatal(err)
	}
	p, err := NewPusher(b)
	if err != nil || p.cfg.KeyID != "ABC1234567" || p.cfg.BundleID != "com.example.relay" || b.cfg.Token != a.cfg.Token {
		t.Fatal(err, b.cfg.APNs)
	}
	if st, err := os.Stat(b.cfg.APNs.KeyFile); err != nil || st.Mode().Perm() != 0o600 {
		t.Fatal("key isn't private", err)
	}
	if _, err = p.token(); err != nil {
		t.Fatal(err)
	}
}

func testKey() []byte {
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	der, _ := x509.MarshalPKCS8PrivateKey(k)
	return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

func writeTestKey(t *testing.T, a *App) {
	t.Helper()
	f := filepath.Join(t.TempDir(), "AuthKey_ABC1234567.p8")
	_ = os.WriteFile(f, testKey(), 0o600)
	if err := a.setPush(f, "TEAM123456", "com.example.relay"); err != nil {
		t.Fatal(err)
	}
}
