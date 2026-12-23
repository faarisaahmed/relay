// Relay keeps a WhatsApp linked-device session on this Mac and serves it to
// the Relay iPhone app.
package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	_ "embed"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"log"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/mdp/qrterminal/v3"
	qrcode "github.com/skip2/go-qrcode"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types/events"
)

//go:embed setup.html
var setupPage []byte

func main() {
	home, _ := os.UserHomeDir()
	dir := flag.String("dir", filepath.Join(home, "Library/Application Support/Relay"), "where messages and settings are kept")
	demo := flag.Bool("demo", false, "serve made-up chats instead of WhatsApp")
	port := flag.Int("port", 0, "override the phone port")
	admin := flag.Int("admin-port", 0, "override the setup page port")
	flag.Usage = func() {
		fmt.Fprintln(os.Stderr, "usage: relay [flags] run | pair | setup-url | push <key.p8> <team id> <bundle id>")
		flag.PrintDefaults()
	}
	flag.Parse()
	log.SetFlags(log.LstdFlags)
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	a, err := NewApp(ctx, *dir)
	if err != nil {
		log.Fatal(err)
	}
	if *port != 0 {
		a.cfg.Port = *port
	}
	if *admin != 0 {
		a.cfg.AdminPort = *admin
	}
	cert, err := a.certificate()
	if err != nil {
		log.Fatal(err)
	}
	switch flag.Arg(0) {
	case "", "run":
		if err = a.run(ctx, cert, *demo); err != nil {
			log.Fatal(err)
		}
	case "pair":
		fmt.Println("Scan this in the Relay app. It grants full access to your chats, so don't share it.")
		qrterminal.GenerateHalfBlock(a.PairLink(), qrterminal.L, os.Stdout)
		fmt.Println(a.PairLink())
	case "setup-url":
		fmt.Printf("http://127.0.0.1:%d/?k=%s\n", a.cfg.AdminPort, a.cfg.AdminKey)
	case "push":
		if err = a.setPush(flag.Arg(1), flag.Arg(2), flag.Arg(3)); err != nil {
			log.Fatal(err)
		}
		fmt.Println("Notifications are set up.")
	default:
		flag.Usage()
		os.Exit(2)
	}
}

func (a *App) run(ctx context.Context, cert tls.Certificate, demo bool) error {
	quiet := log.New(quietLog{}, "", 0)
	api := &http.Server{Handler: a.Routes(), ReadHeaderTimeout: 15 * time.Second, IdleTimeout: 5 * time.Minute, ErrorLog: quiet}
	ln, err := net.Listen("tcp", fmt.Sprintf(":%d", a.cfg.Port))
	if err != nil {
		return fmt.Errorf("another copy may be running: %w", err)
	}
	adm := &http.Server{Handler: a.adminRoutes(), ReadHeaderTimeout: 15 * time.Second}
	aln, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", a.cfg.AdminPort))
	if err != nil {
		return err
	}
	fail := make(chan error, 2)
	tl := tls.NewListener(ln, &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS13, NextProtos: []string{"h2", "http/1.1"}})
	go func() { fail <- api.Serve(tl) }()
	go func() { fail <- adm.Serve(aln) }()
	a.log("listening for the phone on port %d", a.cfg.Port)

	if demo {
		a.startDemo()
	} else if err = a.StartWA(ctx); err != nil {
		return err
	}
	go a.sendLater(ctx)
	go a.lookAfter(ctx)
	select {
	case err = <-fail:
		return err
	case <-ctx.Done():
	}
	sctx, cancel := withTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_ = api.Shutdown(sctx)
	if cli := a.client(); cli != nil {
		cli.Disconnect()
	}
	return a.store.Close()
}

type quietLog struct{} // handshake noise from port scans isn't worth logging

func (quietLog) Write(b []byte) (int, error) { return len(b), nil }

// certificate loads or creates this Mac's TLS identity. The phone pins its
// fingerprint at pairing, which is stronger than trusting a public authority.
func (a *App) certificate() (tls.Certificate, error) {
	cf, kf := a.path("cert.pem"), a.path("key.pem")
	c, err := tls.LoadX509KeyPair(cf, kf)
	if err != nil {
		if fileExists(cf) || fileExists(kf) {
			return c, fmt.Errorf("the saved certificate is damaged: %w", err)
		}
		key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			return c, err
		}
		serial, _ := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 120))
		t := &x509.Certificate{SerialNumber: serial, Subject: pkix.Name{CommonName: "Relay"}, DNSNames: []string{"relay.local"},
			NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().AddDate(20, 0, 0), KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
		der, err := x509.CreateCertificate(rand.Reader, t, t, &key.PublicKey, key)
		if err != nil {
			return c, err
		}
		kb, err := x509.MarshalPKCS8PrivateKey(key)
		if err != nil {
			return c, err
		}
		if err = os.WriteFile(kf, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: kb}), 0o600); err != nil {
			return c, err
		}
		if err = os.WriteFile(cf, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o600); err != nil {
			return c, err
		}
		if c, err = tls.LoadX509KeyPair(cf, kf); err != nil {
			return c, err
		}
	}
	h := sha256.Sum256(c.Certificate[0])
	a.fingerprint = hex.EncodeToString(h[:])
	return c, nil
}

// adminRoutes serves the setup page. It only listens on this Mac, needs the
// key from the setup link, and refuses requests other websites could forge.
func (a *App) adminRoutes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = w.Write(setupPage)
	})
	mux.HandleFunc("GET /state", func(w http.ResponseWriter, r *http.Request) {
		s := a.State()
		reply(w, r, 200, map[string]any{"wa": s.WA, "name": s.Name, "me": strings.TrimSuffix(s.Me, "@s.whatsapp.net"), "detail": s.Detail, "qr": s.QR != "", "syncing": s.Syncing, "push": s.Push, "phones": a.hub.Count(), "urls": a.URLs()})
	})
	png := func(w http.ResponseWriter, text string) {
		w.Header().Set("Content-Type", "image/png")
		w.Header().Set("Cache-Control", "no-store")
		if text == "" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		b, err := qrcode.Encode(text, qrcode.Low, 640)
		if err != nil {
			w.WriteHeader(500)
			return
		}
		_, _ = w.Write(b)
	}
	mux.HandleFunc("GET /link.png", func(w http.ResponseWriter, _ *http.Request) { png(w, a.State().QR) })
	mux.HandleFunc("GET /pair.png", func(w http.ResponseWriter, _ *http.Request) { png(w, a.PairLink()) })
	host := fmt.Sprintf("127.0.0.1:%d", a.cfg.AdminPort)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("X-Frame-Options", "DENY")
		if r.Host != host || subtle.ConstantTimeCompare([]byte(r.URL.Query().Get("k")), []byte(a.cfg.AdminKey)) != 1 {
			http.Error(w, "Open this page with: ./relay.sh setup", http.StatusForbidden)
			return
		}
		mux.ServeHTTP(w, r)
	})
}

// PairCode links WhatsApp with a typed code instead of the QR code, for when
// the only screen to hand is the phone itself.
func (a *App) PairCode(ctx context.Context, phone string) (string, error) {
	cli := a.client()
	if a.demo || cli == nil {
		return "", errors.New("not available in the demo")
	}
	if cli.Store.ID != nil {
		return "", errors.New("WhatsApp is already linked")
	}
	for range 20 {
		if a.State().QR != "" {
			code, err := cli.PairPhone(ctx, phone, true, whatsmeow.PairClientChrome, "Chrome (Mac OS)")
			if err != nil {
				return "", fmt.Errorf("WhatsApp refused: %w", err)
			}
			return code, nil
		}
		sleep(ctx, 500*time.Millisecond)
	}
	return "", errors.New("not ready yet, try again in a moment")
}

// Unlink signs out of WhatsApp and erases the copy of your chats on this Mac.
func (a *App) Unlink(ctx context.Context) error {
	if a.demo {
		return errors.New("not available in the demo")
	}
	cli := a.client()
	if cli != nil && cli.Store.ID != nil {
		if err := cli.Logout(ctx); err != nil {
			return err
		}
	}
	if err := a.store.Wipe(); err != nil {
		return err
	}
	for _, d := range []string{"media", "avatars", "later", "backups"} {
		list, _ := os.ReadDir(a.path(d))
		for _, f := range list {
			_ = os.Remove(a.path(d, f.Name()))
		}
	}
	a.setState(func(s *State) { s.WA, s.Me, s.Name, s.Detail = "unlinked", "", "", "" })
	return a.newClient(a.ctx)
}

func (a *App) Block(ctx context.Context, jid string, on bool) error {
	j, err := parseChat(jid)
	if err != nil {
		return err
	}
	if a.demo {
		return nil
	}
	cli, err := a.online(ctx)
	if err != nil {
		return err
	}
	_, err = cli.UpdateBlocklist(ctx, j, pick(on, events.BlocklistChangeActionBlock, events.BlocklistChangeActionUnblock), "")
	return err
}

func replaceMention(text, jid, name string) string {
	if jid == "" {
		return text
	}
	return strings.ReplaceAll(text, "@"+userPart(jid), "@"+name)
}

// RecentStickers lists distinct stickers from your chats, newest first.
func (s *Store) RecentStickers() ([]*Message, error) {
	list, err := queryMessages(s.db, `SELECT doc FROM messages WHERE kind='sticker' ORDER BY ts DESC LIMIT 400`)
	if err != nil {
		return nil, err
	}
	seen := map[int64]bool{}
	out := []*Message{}
	for _, m := range list {
		if m.Media == nil || seen[m.Media.Size] || len(out) == 60 { // equal sizes are the same file in practice
			continue
		}
		seen[m.Media.Size] = true
		out = append(out, m)
	}
	return out, nil
}
