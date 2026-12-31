package main

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
)

const version = "1.0.0"

type Config struct {
	Token     string      `json:"token"`     // what the phone authenticates with
	AdminKey  string      `json:"adminKey"`  // opens the setup page on this Mac
	Port      int         `json:"port"`      // phone API, all interfaces, TLS
	AdminPort int         `json:"adminPort"` // setup page, this Mac only
	PublicURL string      `json:"publicURL,omitempty"`
	APNs      *APNsConfig `json:"apns,omitempty"`
	Giphy     string      `json:"giphy,omitempty"`    // key for the GIF search
	ShowText  bool        `json:"showText,omitempty"` // names and text in notifications, which pass through Apple
}

type App struct {
	ctx   context.Context
	dir   string
	cfg   Config
	store *Store
	hub   *Hub
	push  *Pusher
	phone *Phone
	demo  bool

	demoName  string // the made-up account's username
	demoPriv  map[string]string
	gifMu     sync.Mutex // guards settings changed while running
	vault     *vault
	showText  atomic.Bool
	scrubbing atomic.Bool
	dirty     atomic.Bool  // something was deleted since the last cleanup
	imported  atomic.Int64 // when history last arrived; 0 once it is backed up
	setupMu   sync.Mutex
	setups    map[string]time.Time // open setup pages
	usedKeys  map[string]bool

	container *sqlstore.Container
	cliMu     sync.RWMutex
	cli       *whatsmeow.Client

	stMu  sync.Mutex
	state State

	lids         sync.Map // hidden user id -> phone-number address
	retries      sync.Map // message id -> chan for re-uploaded media
	older        sync.Map // chat -> chan closed when older history lands
	inflight     sync.Map // message ids being sent
	avatars      *Avatars
	previews     sync.Map // url -> *Link
	channelPics  sync.Map // channel -> *types.ProfilePictureInfo
	downloads    flight
	keepArchived bool
	fingerprint  string
	hidden       atomic.Bool // the phone asked not to be shown as online
}

func NewApp(ctx context.Context, dir string) (*App, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	a := &App{ctx: ctx, dir: dir, keepArchived: true, setups: map[string]time.Time{}, usedKeys: map[string]bool{}, state: State{T: "state", WA: "connecting", Version: version}}
	if err := a.loadConfig(); err != nil {
		return nil, err
	}
	for _, d := range []string{"media", "avatars", "tmp", "later", "backups"} {
		if err := os.MkdirAll(a.path(d), 0o700); err != nil {
			return nil, err
		}
	}
	s, err := OpenStore(a.path("relay.db"))
	if err != nil {
		return nil, fmt.Errorf("open messages: %w", err)
	}
	a.store = s
	a.hub, a.phone = NewHub(a), NewPhone(a)
	s.onChange = func(d *Delta) { a.hub.Send(d) }
	s.onLeaked, s.onGone = a.scrubSoon, a.forgetMedia
	a.avatars = &Avatars{app: a, sem: make(chan struct{}, 4)}
	if a.push, err = NewPusher(a); err != nil {
		a.log("push notifications off: %v", err)
	}
	a.state.Push = a.push != nil
	a.showText.Store(a.cfg.ShowText)
	a.state.Previews = a.cfg.ShowText
	return a, nil
}

func (a *App) path(p ...string) string { return filepath.Join(append([]string{a.dir}, p...)...) }
func (a *App) log(f string, v ...any)  { log.Printf(f, v...) }

func randomKey(n int) string {
	b := make([]byte, n)
	rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

func (a *App) loadConfig() error {
	b, err := os.ReadFile(a.path("config.json"))
	if err == nil {
		if err = json.Unmarshal(b, &a.cfg); err != nil {
			return fmt.Errorf("config.json: %w", err)
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	c := &a.cfg
	was := *c
	if c.Token == "" {
		c.Token = randomKey(32)
	}
	if c.AdminKey == "" {
		c.AdminKey = randomKey(16)
	}
	if c.Port == 0 {
		c.Port = 8787
	}
	if c.AdminPort == 0 {
		c.AdminPort = 8788
	}
	// Commands like "pair" run beside the bridge, so leave a complete file alone.
	if err == nil && reflect.DeepEqual(was, *c) {
		return nil
	}
	return a.saveConfig()
}

func (a *App) saveConfig() error {
	b, _ := json.MarshalIndent(a.cfg, "", "  ")
	f, err := os.CreateTemp(a.path(""), "config-*.tmp") // private to this user
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(b)
	if e := f.Close(); err == nil {
		err = e
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), a.path("config.json"))
}

func (a *App) client() *whatsmeow.Client {
	a.cliMu.RLock()
	defer a.cliMu.RUnlock()
	return a.cli
}

func (a *App) setClient(c *whatsmeow.Client) {
	a.cliMu.Lock()
	a.cli = c
	a.cliMu.Unlock()
}

func (a *App) update(history bool, f func(*Tx)) {
	if err := a.store.Update(history, f); err != nil {
		a.log("save: %v", err)
	}
}

func (a *App) State() State {
	a.stMu.Lock()
	defer a.stMu.Unlock()
	return a.state
}

func (a *App) setState(f func(*State)) {
	a.stMu.Lock()
	before := a.state
	f(&a.state)
	now := a.state
	a.stMu.Unlock()
	if now != before {
		if now.WA != before.WA {
			a.log("whatsapp: %s %s", now.WA, now.Detail)
		}
		a.hub.Send(now)
	}
}

// presence shows you as online only while the phone app is open, so your
// other devices keep getting their notifications.
func (a *App) presence() {
	cli := a.client()
	if cli == nil || !cli.IsLoggedIn() || cli.Store.PushName == "" {
		return
	}
	p := types.PresenceUnavailable
	if a.hub.Count() > 0 && !a.hidden.Load() {
		p = types.PresenceAvailable
	}
	if err := cli.SendPresence(a.ctx, p); err != nil {
		a.log("presence: %v", err)
	}
}

// URLs lists every address the phone could reach this Mac at.
func (a *App) URLs() []string {
	var out []string
	if a.cfg.PublicURL != "" {
		out = append(out, strings.TrimRight(a.cfg.PublicURL, "/"))
	}
	port := fmt.Sprint(a.cfg.Port)
	addrs, _ := net.InterfaceAddrs()
	for _, x := range addrs {
		ip, ok := x.(*net.IPNet)
		if ok && ip.IP.To4() != nil && !ip.IP.IsLoopback() && !ip.IP.IsLinkLocalUnicast() {
			out = append(out, "https://"+net.JoinHostPort(ip.IP.String(), port))
		}
	}
	if h, err := os.Hostname(); err == nil {
		h, _, _ = strings.Cut(h, ".")
		out = append(out, "https://"+h+".local:"+port)
	}
	return out
}

// PairLink is what the phone scans: where the Mac is, how to authenticate,
// and which certificate to insist on.
func (a *App) PairLink() string {
	b, _ := json.Marshal(map[string]any{"u": a.URLs(), "t": a.cfg.Token, "f": a.fingerprint})
	return "relay://pair?d=" + base64.RawURLEncoding.EncodeToString(b)
}

// flight runs one job per key at a time; later callers share the result.
type flight struct{ m sync.Map }

type job struct {
	done chan struct{}
	val  string
	err  error
}

func (f *flight) Do(key string, fn func() (string, error)) (string, error) {
	j := &job{done: make(chan struct{})}
	if cur, busy := f.m.LoadOrStore(key, j); busy {
		c := cur.(*job)
		<-c.done
		return c.val, c.err
	}
	defer func() { f.m.Delete(key); close(j.done) }()
	j.val, j.err = fn()
	return j.val, j.err
}

func withTimeout(parent context.Context, d time.Duration) (context.Context, context.CancelFunc) {
	return context.WithTimeout(parent, d)
}
