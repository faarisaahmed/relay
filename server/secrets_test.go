package main

import (
	"encoding/binary"
	"hash/crc32"
	"image"

	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"google.golang.org/protobuf/proto"

	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestSecretKind(t *testing.T) {
	for text, want := range map[string]string{
		"the wifi password is bluefish":        "password",
		"Password: hunter2":                    "password",
		"netflix login - sam@example.com / x9": "password",
		"pw hunter22":                          "password",
		"my pin is 4821":                       "password",
		"PIN 4821":                             "password",
		"la contraseña es gatito":              "password",
		"mot de passe : soleil9":               "password",
		"Harbour7!boat":                        "password",
		"Summer2024":                           "password",
		"Your code is 483920":                  "code",
		"483-920 is your verification code":    "code",
		"the gate code 4512":                   "code",
		"4111 1111 1111 1111":                  "card",
		"card 5500-0000-0000-0004 exp 12/28":   "card",
		"GB82 WEST 1234 5698 7654 32":          "bank",
		"ssn 078-05-1120":                      "id",
		"ghp_abcdefghijklmnopqrstuvwxyz0123":   "key",
		"-----BEGIN OPENSSH PRIVATE KEY-----":  "key",
		"witch collapse practice feed shame open despair creek road again ice least": "key",

		"":                                   "",
		"see you at 7":                       "",
		"I forgot my password again":         "",
		"my password is wrong":               "",
		"what's the wifi password?":          "",
		"the zip code is 90210":              "",
		"dress code is smart":                "",
		"call me on +1 555 010 0000":         "",
		"+15550100000":                       "",
		"https://example.com/a?b=C1d2E3f4":   "",
		"sam.Rivers99@example.com":           "",
		"we were born in 1998 and 2001":      "",
		"let's meet 10:30-11:45 tomorrow":    "",
		"pin this message please":            "",
		"order 1234567890123 has shipped":    "",
		"can you log in and check the thing": "",
	} {
		if got := secretKind(text); got != want {
			t.Errorf("%q: %q, not %q", text, got, want)
		}
	}
}

func add(a *App, id, from, text string, ago time.Duration, history bool) {
	a.update(history, func(x *Tx) {
		x.Insert(&Row{Msg: &Message{ID: id, Chat: priyaJID, Sender: from, TS: nowMS() - ago.Milliseconds(), Kind: "text", Text: text}, Raw: []byte(text)})
	})
}

func TestSecretsAreHidden(t *testing.T) {
	a := demoApp(t)
	add(a, "SEC1", priyaJID, "the password is Bluefish77", time.Second, false)
	if m := last(t, a, priyaJID); m.Secret != "password" || m.Text != "the password is Bluefish77" {
		t.Fatal(m.Secret, m.Text)
	}
	if l := a.store.Chat(priyaJID).Last; l.Text != hiddenText {
		t.Error("in the chat list:", l.Text)
	}
	a.update(false, func(x *Tx) {
		x.Insert(&Row{Msg: &Message{ID: "SEC2", Chat: priyaJID, Sender: priyaJID, TS: nowMS(), Kind: "text", Text: "got it", Quote: &Quote{ID: "SEC1", Text: "the password is Bluefish77"}}})
	})
	if m := last(t, a, priyaJID); m.Quote.Text != hiddenText || m.Secret != "" {
		t.Error("in a quote:", m.Quote.Text)
	}
	var b strings.Builder
	if err := a.Export(&b, priyaJID); err != nil || strings.Contains(b.String(), "Bluefish77") {
		t.Error("in an export", err)
	}
	if err := a.NotSecret(priyaJID, "SEC1", true); err != nil {
		t.Fatal(err)
	}
	if r, _ := a.store.Get(priyaJID, "SEC1"); r.Msg.Secret != "" || !r.Msg.Safe {
		t.Error("still hidden")
	}
	add(a, "SEC1", priyaJID, "the password is Bluefish77", time.Second, true) // history repeats it
	if r, _ := a.store.Get(priyaJID, "SEC1"); r.Msg.Secret != "" || !r.Msg.Safe {
		t.Error("your choice was forgotten")
	}
}

func TestSecretAnswers(t *testing.T) {
	a := demoApp(t)
	add(a, "ASK1", a.me(), "what's the wifi password?", time.Minute, false)
	add(a, "ANS1", priyaJID, "bluefish77", 50*time.Second, false)
	if m := last(t, a, priyaJID); m.Secret != "password" {
		t.Error("the answer wasn't noticed")
	}
	add(a, "ANS2", priyaJID, "moonboat12", 40*24*time.Hour-10*time.Second, true) // history comes newest first
	add(a, "ASK2", a.me(), "whats ur netflix login", 40*24*time.Hour, true)
	l, err := a.Secrets()
	if err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"ANS1", "ANS2"} {
		if !slices.ContainsFunc(l, func(m *Message) bool { return m.ID == id }) {
			t.Error("missing", id)
		}
	}
}

// What's deleted must not be readable in any file any more.
func TestDeletedSecretsAreErased(t *testing.T) {
	a := demoApp(t)
	const pw = "Zanzibar77xq"
	add(a, "SEC3", priyaJID, "password: "+pw, time.Second, false)
	if err := a.backup(); err != nil {
		t.Fatal(err)
	}
	holds := func() (l []string) {
		_ = filepath.Walk(a.dir, func(p string, st os.FileInfo, err error) error {
			if err == nil && st.Mode().IsRegular() {
				if b, _ := os.ReadFile(p); strings.Contains(strings.ToLower(string(b)), strings.ToLower(pw)) {
					l = append(l, filepath.Base(p))
				}
			}
			return nil
		})
		return
	}
	if len(holds()) == 0 {
		t.Fatal("the check itself doesn't work")
	}
	if err := a.Delete(t.Context(), priyaJID, "SEC3", false); err != nil {
		t.Fatal(err)
	}
	if err := a.scrub(); err != nil {
		t.Fatal(err)
	}
	if l := holds(); len(l) > 0 {
		t.Error("still in", l)
	}
}

func TestUnpairAndNearby(t *testing.T) {
	a := demoApp(t)
	old := a.cfg.Token
	_ = a.store.AddDevice(Device{strings.Repeat("ab", 32), false, false})
	if err := a.Unpair(); err != nil || a.cfg.Token == old || len(a.store.Devices(false)) != 0 {
		t.Error("not unpaired", err)
	}
	for ip, want := range map[string]bool{"192.168.1.9:1": true, "100.101.2.3:1": true, "127.0.0.1:1": true, "[::ffff:10.0.0.2]:1": true, "[fe80::1%en0]:1": true, "8.8.8.8:1": false, "[2001:4860::8]:1": false, "100.200.1.1:1": false} {
		if nearby(addr(ip)) != want {
			t.Error(ip)
		}
	}
}

type addr string

func (addr) Network() string  { return "tcp" }
func (a addr) String() string { return string(a) }

// Uses the real keychain and a disk image, so only on request.
func TestVault(t *testing.T) {
	if runtime.GOOS != "darwin" || os.Getenv("RELAY_VAULT") == "" {
		t.Skip("set RELAY_VAULT=1 to run")
	}
	vaultItem = "Relay vault test"
	drop := func() { _ = exec.Command("/usr/bin/security", "delete-generic-password", "-s", vaultItem).Run() }
	drop()
	defer drop()
	base := t.TempDir()
	const pw = "Zanzibar77xq"
	if err := os.WriteFile(filepath.Join(base, "relay.db"), []byte(pw), 0o600); err != nil { // from before there was a vault
		t.Fatal(err)
	}
	v, err := openVault(base)
	if err != nil {
		t.Fatal(err)
	}
	inside := filepath.Join(v.mount, "relay.db")
	if b, _ := os.ReadFile(inside); string(b) != pw || fileExists(filepath.Join(base, "relay.db")) {
		t.Error("not moved in")
	}
	if err = v.close(); err != nil || mounted(v.mount) || fileExists(inside) {
		t.Fatal("still open", err)
	}
	if exec.Command("/usr/bin/grep", "-rq", pw, base).Run() == nil {
		t.Error("readable while closed")
	}
	if v, err = openVault(base); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(inside); string(b) != pw {
		t.Error("lost after reopening")
	}
	if err = v.close(); err != nil {
		t.Fatal(err)
	}
	drop()
	if _, err = openVault(base); err == nil || !strings.Contains(err.Error(), "keychain") {
		t.Error("opened without its password:", err)
	}
}

func TestPictureBombs(t *testing.T) {
	b := []byte("\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x7a\x12\x00\x00\x7a\x12\x00\x08\x06\x00\x00\x00")
	b = binary.BigEndian.AppendUint32(b, crc32.ChecksumIEEE(b[12:]))
	b = append(b, make([]byte, 5000)...)
	if smallThumb(b) != nil || smallThumb(b[:40]) != nil {
		t.Error("kept")
	}
	if _, err := squarePhoto(b); err == nil || !strings.Contains(err.Error(), "too large") {
		t.Error(err)
	}
	if ok := toJPEG(image.NewRGBA(image.Rect(0, 0, 40, 40)), 80); smallThumb(ok) == nil {
		t.Error("a good one was refused")
	}
}

func TestDisappearing(t *testing.T) {
	a := demoApp(t)
	at := func(id string, ago time.Duration, exp uint32) {
		m := arrives(yardJID, priyaJID, id, &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: proto.String("poof " + id), ContextInfo: &waE2E.ContextInfo{Expiration: &exp}}})
		m.Info.Timestamp = time.Now().Add(-ago)
		a.update(false, func(x *Tx) { a.apply(x, nil, m, nil) })
	}
	at("EXPIRED01", 25*time.Hour, 86400)
	at("KEPT00001", 25*time.Hour, 86400)
	at("FRESH0001", time.Hour, 86400)
	a.update(false, func(x *Tx) {
		a.apply(x, nil, arrives(yardJID, priyaJID, "KEEP00001", &waE2E.Message{KeepInChatMessage: &waE2E.KeepInChatMessage{Key: &waCommon.MessageKey{ID: proto.String("KEPT00001")}, KeepType: waE2E.KeepType_KEEP_FOR_ALL.Enum()}}), nil)
	})
	file := a.mediaBase(yardJID, "EXPIRED01")
	_ = os.WriteFile(file, []byte("x"), 0o600)
	a.expire()
	for id, want := range map[string]bool{"EXPIRED01": false, "KEPT00001": true, "FRESH0001": true} {
		if _, err := a.store.Get(yardJID, id); (err == nil) != want {
			t.Error(id, err)
		}
	}
	if fileExists(file) {
		t.Error("its attachment is still there")
	}
}

func TestOthersCantEraseMessages(t *testing.T) {
	a := demoApp(t)
	a.update(false, func(x *Tx) {
		x.SetGroup(&Group{JID: yardJID, Name: "Yard", Members: []Member{{JID: priyaJID}, {JID: "15550100009@s.whatsapp.net"}, {JID: "15550100008@s.whatsapp.net", Admin: true}}})
		x.Insert(&Row{Msg: &Message{ID: "THEIRS001", Chat: yardJID, Sender: priyaJID, TS: nowMS(), Kind: "text", Text: "mine"}})
		x.Insert(&Row{Msg: &Message{ID: "THEIRS001", Chat: yardJID, Sender: "15550100009@s.whatsapp.net", TS: nowMS(), Kind: "text", Text: "replaced"}})
		a.revoke(x, yardJID, "15550100009@s.whatsapp.net", "THEIRS001")
	})
	if r, err := a.store.Get(yardJID, "THEIRS001"); err != nil || r.Msg.Text != "mine" {
		t.Error("changed by someone else")
	}
	a.update(false, func(x *Tx) { a.revoke(x, yardJID, "15550100008@s.whatsapp.net", "THEIRS001") })
	if r, _ := a.store.Get(yardJID, "THEIRS001"); !r.Msg.Revoked {
		t.Error("an admin couldn't delete it")
	}
}
