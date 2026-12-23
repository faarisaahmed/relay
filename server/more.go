package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

// ---- usernames ----

// The ids of the queries WhatsApp Web uses, as recorded by Baileys (mex.json).
const (
	mexMyUsername    = "25347099718279209"
	mexSetUsername   = "25757341163897635"
	mexCheckUsername = "26122779627399568"
	mexFindChannels  = "26301059626252132"
	mexChannelList   = "26125047313831973"
)

var usernameRule = regexp.MustCompile(`^[a-zA-Z0-9_.]{3,35}$`)

func cleanUsername(s string) (string, error) {
	s = strings.TrimPrefix(strings.TrimSpace(s), "@")
	low := strings.ToLower(s)
	switch {
	case !usernameRule.MatchString(s):
		return "", errors.New("usernames have 3 to 35 letters, numbers, dots or underscores")
	case !strings.ContainsAny(low, "abcdefghijklmnopqrstuvwxyz"):
		return "", errors.New("a username needs at least one letter")
	case strings.HasPrefix(s, "."), strings.HasSuffix(s, "."), strings.Contains(s, ".."), strings.HasPrefix(low, "www."):
		return "", errors.New("the dots aren't allowed there")
	}
	return s, nil
}

// Found is who a username belongs to.
type Found struct {
	JID string `json:"jid,omitempty"`
	Key bool   `json:"key,omitempty"` // they set a key you have to enter first
}

func (a *App) FindUsername(ctx context.Context, name, key string) (*Found, error) {
	name, err := cleanUsername(name)
	if err != nil {
		return nil, err
	}
	if a.demo {
		if name == "locked.one" && key != "4821" {
			return &Found{Key: true}, nil
		}
		return &Found{JID: "15550100003@s.whatsapp.net"}, nil
	}
	cli, err := a.online(ctx)
	if err != nil {
		return nil, err
	}
	who := waBinary.Attrs{"username": name}
	if key != "" {
		who["pin"] = key
	}
	in := cli.DangerousInternals()
	res, err := in.SendIQ(ctx, whatsmeow.DangerousInfoQuery{Namespace: "usync", Type: "get", To: types.ServerJID, Content: []waBinary.Node{{
		Tag: "usync", Attrs: waBinary.Attrs{"sid": cli.GenerateMessageID(), "mode": "query", "last": "true", "index": "0", "context": "interactive"},
		Content: []waBinary.Node{
			{Tag: "query", Content: []waBinary.Node{{Tag: "contact", Attrs: waBinary.Attrs{"addressing_mode": "lid"}}}},
			{Tag: "list", Content: []waBinary.Node{{Tag: "user", Content: []waBinary.Node{{Tag: "contact", Attrs: who}}}}},
		},
	}}})
	if err != nil {
		return nil, err
	}
	out, jid, err := readUsername(res)
	if err != nil || out.Key {
		return out, err
	}
	out.JID = a.canonJID(jid)
	a.update(false, func(t *Tx) { t.SetContact(out.JID, "", "@"+name) })
	return out, nil
}

func readUsername(res *waBinary.Node) (*Found, types.JID, error) {
	list := res.GetChildByTag("usync", "list")
	users := list.GetChildrenByTag("user")
	if len(users) != 1 {
		return nil, types.EmptyJID, errors.New("nobody has that username")
	}
	contact, ok := users[0].GetOptionalChildByTag("contact")
	if e, bad := contact.GetOptionalChildByTag("error"); bad {
		if strings.HasPrefix(e.AttrGetter().OptionalString("code"), "429") {
			return nil, types.EmptyJID, errors.New("too many tries. Wait a while")
		}
		return nil, types.EmptyJID, errors.New("WhatsApp didn't answer that")
	}
	if !ok || contact.AttrGetter().OptionalString("type") == "out" {
		return nil, types.EmptyJID, errors.New("nobody has that username")
	}
	jid := users[0].AttrGetter().OptionalJIDOrEmpty("jid")
	if jid.IsEmpty() {
		return &Found{Key: true}, jid, nil
	}
	return &Found{}, jid, nil
}

type Username struct {
	Name     string   `json:"name"`
	Reserved bool     `json:"reserved,omitempty"` // held for you, not in use yet
	Others   []string `json:"others,omitempty"`   // free ones, when yours is taken
}

func (a *App) mex(ctx context.Context, id string, vars, out any) error {
	cli, err := a.online(ctx)
	if err != nil {
		return err
	}
	b, err := cli.DangerousInternals().SendMexIQ(ctx, id, vars)
	if err != nil {
		return err
	}
	return json.Unmarshal(b, out)
}

func (a *App) MyUsername(ctx context.Context) (*Username, error) {
	if a.demo {
		return &Username{Name: a.demoName}, nil
	}
	var r struct {
		Get struct {
			Info *struct{ Username, State string } `json:"username_info"`
		} `json:"xwa2_username_get"`
	}
	if err := a.mex(ctx, mexMyUsername, map[string]any{}, &r); err != nil {
		if strings.Contains(err.Error(), "404") { // WhatsApp's way of saying there is none
			return &Username{}, nil
		}
		return nil, err
	}
	if r.Get.Info == nil {
		return &Username{}, nil
	}
	return &Username{Name: strings.TrimPrefix(r.Get.Info.Username, "@"), Reserved: r.Get.Info.State == "RESERVED"}, nil
}

// SetUsername takes a username, or gives yours up if name is empty.
func (a *App) SetUsername(ctx context.Context, name string) (*Username, error) {
	vars := map[string]any{}
	if name != "" {
		var err error
		if name, err = cleanUsername(name); err != nil {
			return nil, err
		}
		if a.demo {
			a.demoName = name
			return &Username{Name: name}, nil
		}
		var free struct {
			Check struct {
				Result      string   `json:"result"`
				Suggestions []string `json:"suggestions"`
			} `json:"xwa2_username_check"`
		}
		session := randomKey(16)
		if err = a.mex(ctx, mexCheckUsername, map[string]any{"input": name, "session_id": session, "source": "USER_INPUT"}, &free); err != nil {
			return nil, err
		}
		if free.Check.Result != "SUCCESS" {
			return &Username{Others: free.Check.Suggestions}, nil
		}
		mine, err := a.MyUsername(ctx)
		if err != nil {
			return nil, err
		}
		vars = map[string]any{"input": name, "reserved": mine.Reserved, "session_id": session, "source": "USER_INPUT"}
	}
	if a.demo {
		a.demoName = ""
		return &Username{}, nil
	}
	var r struct {
		Set struct {
			Result string `json:"result"`
		} `json:"xwa2_username_set"`
	}
	if err := a.mex(ctx, mexSetUsername, vars, &r); err != nil {
		return nil, err
	}
	if r.Set.Result != "SUCCESS" {
		return nil, errors.New("WhatsApp didn't accept that username")
	}
	return &Username{Name: name}, nil
}

// ---- finding channels ----

type channelPage struct {
	Result []types.NewsletterMetadata `json:"result"`
}

// FindChannels searches WhatsApp's directory, or lists what it recommends.
func (a *App) FindChannels(ctx context.Context, q string) ([]*ChannelInfo, error) {
	out := []*ChannelInfo{}
	if a.demo {
		for i, n := range []string{"Harbour Weather", "Slow Cooking", "Night Sky Tonight"} {
			if strings.Contains(strings.ToLower(n), strings.ToLower(q)) {
				out = append(out, &ChannelInfo{JID: fmt.Sprintf("12036399990000%d@newsletter", i), Name: n, About: "Short updates, once a day", Followers: 48200 / (i + 1), Verified: i == 0})
			}
		}
		return out, nil
	}
	var r struct {
		Search channelPage `json:"xwa2_newsletters_directory_search"`
		List   channelPage `json:"xwa2_newsletters_directory_list"`
	}
	input := map[string]any{"limit": 30, "start_cursor": nil}
	id := mexChannelList
	if q = strings.TrimSpace(q); q != "" {
		id = mexFindChannels
		input["search_text"], input["categories"] = q, []string{}
	} else {
		input["view"], input["filters"] = "RECOMMENDED", map[string]any{"country_codes": []string{}, "categories": []string{}}
	}
	if err := a.mex(ctx, id, map[string]any{"input": input, "fetch_status_metadata": false}, &r); err != nil {
		return nil, err
	}
	for _, l := range [][]types.NewsletterMetadata{r.Search.Result, r.List.Result} {
		for i := range l {
			c := channelInfo(&l[i])
			if x := a.store.Chat(c.JID); x != nil && x.Channel {
				c.Following = true
			}
			out = append(out, c)
		}
	}
	return out, nil
}

// ---- GIFs ----

// Gif is one search result. Both addresses are fetched through the Mac.
type Gif struct {
	ID    string `json:"id"`
	W     int    `json:"w"`
	H     int    `json:"h"`
	Small string `json:"small"` // to look at, a GIF
	Video string `json:"video"` // to send, an MP4
	Title string `json:"title,omitempty"`
}

var (
	giphyAPI  = "https://api.giphy.com"
	giphyHost = regexp.MustCompile(`^(media\d*|i)\.giphy\.com$`)
	gifClient = &http.Client{Timeout: 20 * time.Second, CheckRedirect: func(r *http.Request, via []*http.Request) error {
		if len(via) > 3 || r.URL.Scheme != "https" || !giphyHost.MatchString(r.URL.Hostname()) {
			return errors.New("unexpected redirect")
		}
		return nil
	}}
)

// SetGifKey checks a GIPHY key and keeps it. An empty one turns GIFs off.
func (a *App) SetGifKey(ctx context.Context, key string) error {
	key = strings.TrimSpace(key)
	if key != "" && !a.demo {
		if _, err := findGifs(ctx, key, "hello"); err != nil {
			return err
		}
	}
	a.gifMu.Lock()
	defer a.gifMu.Unlock()
	a.cfg.Giphy = key
	return a.saveConfig()
}

func (a *App) gifKey() string {
	a.gifMu.Lock()
	defer a.gifMu.Unlock()
	return a.cfg.Giphy
}

func (a *App) Gifs(ctx context.Context, q string) (map[string]any, error) {
	key := a.gifKey()
	if key == "" {
		return map[string]any{"ready": false}, nil
	}
	if a.demo {
		return map[string]any{"ready": true, "list": []Gif{{ID: "demo", W: 200, H: 150, Small: "demo", Video: "demo", Title: q}}}, nil
	}
	l, err := findGifs(ctx, key, q)
	return map[string]any{"ready": true, "list": l}, err
}

func findGifs(ctx context.Context, key, q string) ([]Gif, error) {
	v := url.Values{"api_key": {key}, "limit": {"30"}, "rating": {"pg-13"}}
	path := "/v1/gifs/trending"
	if q = strings.TrimSpace(q); q != "" {
		path = "/v1/gifs/search"
		v.Set("q", string([]rune(q)[:min(50, len([]rune(q)))]))
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, giphyAPI+path+"?"+v.Encode(), nil)
	if err != nil {
		return nil, err
	}
	res, err := gifClient.Do(req)
	if err != nil {
		return nil, errors.New("couldn't reach GIPHY") // the full error would show the key
	}
	defer res.Body.Close()
	switch res.StatusCode {
	case http.StatusOK:
	case http.StatusUnauthorized, http.StatusForbidden:
		return nil, errors.New("GIPHY doesn't accept that key")
	case http.StatusTooManyRequests:
		return nil, errors.New("that's all the GIF searches for this hour. Try again later")
	default:
		return nil, fmt.Errorf("GIPHY answered %d", res.StatusCode)
	}
	type file struct {
		URL    string `json:"url"`
		MP4    string `json:"mp4"`
		Width  string `json:"width"`
		Height string `json:"height"`
	}
	var r struct {
		Data []struct {
			ID     string `json:"id"`
			Title  string `json:"title"`
			Images struct {
				Small file `json:"fixed_width"`
				Orig  struct {
					MP4 string `json:"mp4"`
				} `json:"original"`
			} `json:"images"`
		} `json:"data"`
	}
	if err = json.NewDecoder(io.LimitReader(res.Body, 8<<20)).Decode(&r); err != nil {
		return nil, errors.New("GIPHY sent something unexpected")
	}
	out := []Gif{}
	for _, d := range r.Data {
		s := d.Images.Small
		width, _ := strconv.Atoi(s.Width)
		height, _ := strconv.Atoi(s.Height)
		if g := (Gif{ID: d.ID, Title: d.Title, W: width, H: height, Small: s.URL, Video: pick(d.Images.Orig.MP4 != "", d.Images.Orig.MP4, s.MP4)}); g.Small != "" && g.Video != "" {
			out = append(out, g)
		}
	}
	return out, nil
}

// GifFile passes on one of GIPHY's files, so GIPHY never sees the iPhone.
func (a *App) GifFile(w http.ResponseWriter, r *http.Request) {
	u, err := url.Parse(r.URL.Query().Get("u"))
	if err != nil || u.Scheme != "https" || u.Port() != "" || u.User != nil || !giphyHost.MatchString(u.Hostname()) {
		reply(w, r, http.StatusBadRequest, map[string]string{"error": "not a GIPHY address"})
		return
	}
	req, _ := http.NewRequestWithContext(r.Context(), http.MethodGet, u.String(), nil)
	res, err := gifClient.Do(req)
	if err != nil {
		reply(w, r, http.StatusBadGateway, map[string]string{"error": "couldn't reach GIPHY"})
		return
	}
	defer res.Body.Close()
	mime := res.Header.Get("Content-Type")
	if res.StatusCode != http.StatusOK || !strings.HasPrefix(mime, "image/") && !strings.HasPrefix(mime, "video/") {
		reply(w, r, http.StatusBadGateway, map[string]string{"error": "that GIF isn't there any more"})
		return
	}
	w.Header().Set("Content-Type", mime)
	w.Header().Set("Cache-Control", "private, max-age=86400")
	_, _ = io.Copy(w, io.LimitReader(res.Body, 24<<20))
}

// ---- Meta AI ----

// botText joins the parts of an answer from Meta AI that can be read as text.
func botText(m *waE2E.AIRichResponseMessage) string {
	var parts []string
	for _, s := range m.GetSubmessages() {
		if t := strings.TrimSpace(s.GetMessageText()); t != "" {
			parts = append(parts, t)
		}
		if c := s.GetCodeMetadata(); c != nil {
			var b strings.Builder
			for _, x := range c.GetCodeBlocks() {
				b.WriteString(x.GetCodeContent())
			}
			parts = append(parts, "```"+b.String()+"```")
		}
		if t := s.GetTableMetadata(); t != nil {
			var rows []string
			for _, r := range t.GetRows() {
				rows = append(rows, strings.Join(r.GetItems(), " | "))
			}
			parts = append(parts, strings.Join(rows, "\n"))
		}
	}
	return strings.Join(parts, "\n\n")
}

func isBot(chat string) bool {
	j, err := types.ParseJID(chat)
	return err == nil && j.IsBot()
}
