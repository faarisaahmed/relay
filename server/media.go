package main

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/jpeg"
	_ "image/png"
	"io"
	"math"
	"mime"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waMmsRetry"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"go.mau.fi/whatsmeow/util/cbcutil"
	"go.mau.fi/whatsmeow/util/hkdfutil"
	"golang.org/x/image/draw"
	"golang.org/x/net/html"
	"google.golang.org/protobuf/proto"
)

// ---- helper programs ----

// tool finds a Homebrew program even under launchd's bare PATH.
func tool(name string) (string, error) {
	if p, err := exec.LookPath(name); err == nil {
		return p, nil
	}
	for _, d := range []string{"/opt/homebrew/bin", "/usr/local/bin"} {
		if p := filepath.Join(d, name); fileExists(p) {
			return p, nil
		}
	}
	return "", fmt.Errorf("%s isn't installed on the Mac (brew install %s)", name, pick(name == "cwebp", "webp", "ffmpeg"))
}

func fileExists(p string) bool {
	st, err := os.Stat(p)
	return err == nil && !st.IsDir() && st.Size() > 0
}

func run(ctx context.Context, name string, args ...string) ([]byte, error) {
	bin, err := tool(name)
	if err != nil {
		return nil, err
	}
	var out, errs bytes.Buffer
	c := exec.CommandContext(ctx, bin, args...)
	c.Stdout, c.Stderr = &out, &errs
	if err = c.Run(); err != nil {
		return nil, fmt.Errorf("%s: %w: %s", name, err, clip(strings.TrimSpace(errs.String()), 300))
	}
	return out.Bytes(), nil
}

func ffmpeg(ctx context.Context, args ...string) ([]byte, error) {
	return run(ctx, "ffmpeg", append([]string{"-hide_banner", "-loglevel", "error", "-nostdin", "-y"}, args...)...)
}

// ---- images ----

func shrink(src image.Image, limit int) image.Image {
	b := src.Bounds()
	w, h := b.Dx(), b.Dy()
	if m := max(w, h); m > limit {
		w, h = max(1, w*limit/m), max(1, h*limit/m)
	}
	dst := image.NewRGBA(image.Rect(0, 0, w, h))
	draw.ApproxBiLinear.Scale(dst, dst.Bounds(), src, b, draw.Src, nil)
	return dst
}

func toJPEG(img image.Image, q int) []byte {
	var b bytes.Buffer
	if jpeg.Encode(&b, img, &jpeg.Options{Quality: q}) != nil {
		return nil
	}
	return b.Bytes()
}

// picture decodes an image only after checking that its size is sane. A few
// bytes can claim billions of pixels, which would end the whole program.
func picture(r io.ReadSeeker, megapixels int64) (image.Image, string, error) {
	c, _, err := image.DecodeConfig(r)
	if err != nil {
		return nil, "", err
	}
	if c.Width <= 0 || c.Height <= 0 || int64(c.Width) > megapixels*1e6/int64(c.Height) {
		return nil, "", errors.New("that picture is too large")
	}
	if _, err = r.Seek(0, io.SeekStart); err != nil {
		return nil, "", err
	}
	return image.Decode(r)
}

// squarePhoto crops to the middle and sizes it the way WhatsApp wants.
func squarePhoto(b []byte) ([]byte, error) {
	src, _, err := picture(bytes.NewReader(b), 100)
	if err != nil {
		return nil, err
	}
	r := src.Bounds()
	side := min(r.Dx(), r.Dy())
	at := image.Pt(r.Min.X+(r.Dx()-side)/2, r.Min.Y+(r.Dy()-side)/2)
	sq := image.NewRGBA(image.Rect(0, 0, side, side))
	draw.Draw(sq, sq.Bounds(), src, at, draw.Src)
	return toJPEG(shrink(sq, 640), 80), nil
}

// smallThumb keeps inline previews tiny, since they travel with every message.
func smallThumb(b []byte) []byte {
	if len(b) == 0 {
		return nil
	}
	img, _, err := picture(bytes.NewReader(b), 4)
	if err != nil {
		return nil
	}
	if len(b) <= 4096 {
		return b
	}
	return toJPEG(shrink(img, 96), 60)
}

// ---- outgoing ----

type prepared struct {
	path, mime string
	w, h, secs int
	thumb      []byte
	wave       []byte
	temp       []string
}

func (p *prepared) cleanup() {
	for _, t := range p.temp {
		os.Remove(t)
	}
}

type probe struct {
	Streams []struct {
		Type   string            `json:"codec_type"`
		Codec  string            `json:"codec_name"`
		W      int               `json:"width"`
		H      int               `json:"height"`
		PixFmt string            `json:"pix_fmt"`
		Tags   map[string]string `json:"tags"`
		Side   []struct {
			Rotation float64 `json:"rotation"`
		} `json:"side_data_list"`
	} `json:"streams"`
	Format struct {
		Duration string `json:"duration"`
		Name     string `json:"format_name"`
	} `json:"format"`
}

func probeFile(ctx context.Context, path string) (*probe, error) {
	out, err := run(ctx, "ffprobe", "-v", "error", "-of", "json", "-show_streams", "-show_format", path)
	if err != nil {
		return nil, err
	}
	p := &probe{}
	return p, json.Unmarshal(out, p)
}

func (p *probe) secs() int {
	f, _ := strconv.ParseFloat(p.Format.Duration, 64)
	return int(math.Round(f))
}

// prepare converts a file from the phone into what WhatsApp clients accept.
func prepare(ctx context.Context, q *SendReq) (*prepared, error) {
	p := &prepared{path: q.file, mime: q.Mime}
	tmp := func(ext string) string {
		t := q.file + ext
		p.temp = append(p.temp, t)
		return t
	}
	fail := func(err error) (*prepared, error) { p.cleanup(); return nil, err }
	switch q.Kind {
	case "image":
		f, err := os.Open(q.file)
		if err != nil {
			return nil, err
		}
		img, format, err := picture(f, 100)
		f.Close()
		if err != nil {
			return nil, errors.New("couldn't read that photo")
		}
		p.w, p.h, p.mime = img.Bounds().Dx(), img.Bounds().Dy(), "image/jpeg"
		if format != "jpeg" {
			p.path = tmp(".jpg")
			if err = os.WriteFile(p.path, toJPEG(img, 88), 0o600); err != nil {
				return fail(err)
			}
		}
		p.thumb = toJPEG(shrink(img, 100), 55)
	case "sticker":
		if q.Mime != "image/webp" {
			sq, webp := tmp(".png"), tmp(".webp")
			if _, err := ffmpeg(ctx, "-i", q.file, "-vf", "scale=512:512:force_original_aspect_ratio=decrease,format=rgba,pad=512:512:-1:-1:color=0x00000000", "-frames:v", "1", sq); err != nil {
				return fail(err)
			}
			if _, err := run(ctx, "cwebp", "-quiet", "-q", "80", sq, "-o", webp); err != nil {
				return fail(err)
			}
			p.path = webp
		}
		p.w, p.h, p.mime = 512, 512, "image/webp"
	case "video", "gif":
		pr, err := probeFile(ctx, q.file)
		if err != nil {
			return nil, err
		}
		playable := strings.Contains(pr.Format.Name, "mp4")
		for _, s := range pr.Streams {
			switch s.Type {
			case "video":
				p.w, p.h = s.W, s.H
				for _, d := range s.Side {
					if r := int(math.Abs(d.Rotation)); r == 90 || r == 270 {
						p.w, p.h = s.H, s.W
					}
				}
				playable = playable && s.Codec == "h264" && strings.HasPrefix(s.PixFmt, "yuv") && !strings.Contains(s.PixFmt, "10")
			case "audio":
				playable = playable && s.Codec == "aac"
			}
		}
		p.secs, p.mime = max(1, pr.secs()), "video/mp4"
		if !playable {
			p.path = tmp(".mp4")
			args := []string{"-i", q.file, "-map", "0:v:0", "-map", "0:a:0?", "-vf", "scale='min(1920,iw)':'min(1920,ih)':force_original_aspect_ratio=decrease:force_divisible_by=2,format=yuv420p",
				"-c:v", "h264_videotoolbox", "-b:v", "4M", "-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart", p.path}
			if _, err = ffmpeg(ctx, args...); err != nil {
				return fail(err)
			}
		}
		if out, err := ffmpeg(ctx, "-i", p.path, "-vf", "scale=100:100:force_original_aspect_ratio=decrease", "-frames:v", "1", "-q:v", "8", "-f", "mjpeg", "-"); err == nil {
			p.thumb = out
		}
	case "voice":
		p.path, p.mime = tmp(".ogg"), "audio/ogg; codecs=opus"
		if _, err := ffmpeg(ctx, "-i", q.file, "-vn", "-map_metadata", "-1", "-ac", "1", "-ar", "48000", "-c:a", "libopus", "-b:a", "32k", "-application", "voip", p.path); err != nil {
			return fail(err)
		}
		pcm, err := ffmpeg(ctx, "-i", p.path, "-f", "s16le", "-ac", "1", "-ar", "8000", "-")
		if err != nil {
			return fail(err)
		}
		p.secs, p.wave = max(1, len(pcm)/16000), waveform(pcm)
	case "audio":
		pr, err := probeFile(ctx, q.file)
		if err != nil {
			return nil, err
		}
		p.secs = max(1, pr.secs())
		if p.mime == "" || p.mime == "audio/x-m4a" || p.mime == "audio/m4a" {
			p.mime = "audio/mp4"
		}
	default:
		if q.Name == "" {
			q.Name = "Document"
		}
		if p.mime == "" {
			p.mime = mime.TypeByExtension(filepath.Ext(q.Name))
		}
		if p.mime == "" {
			p.mime = "application/octet-stream"
		}
	}
	return p, nil
}

// waveform reduces 16-bit audio to the 64 bars WhatsApp draws, 0 to 100.
func waveform(pcm []byte) []byte {
	const bars = 64
	n := len(pcm) / 2
	out := make([]byte, bars)
	if n == 0 {
		return out
	}
	level := make([]float64, bars)
	top := 1.0
	for i := range bars {
		from, to := i*n/bars, max((i+1)*n/bars, i*n/bars+1)
		sum := 0.0
		for j := from; j < min(to, n); j++ {
			v := float64(int16(uint16(pcm[2*j]) | uint16(pcm[2*j+1])<<8))
			sum += v * v
		}
		level[i] = math.Sqrt(sum / float64(to-from))
		top = max(top, level[i])
	}
	for i, l := range level {
		out[i] = byte(l / top * 100)
	}
	return out
}

// ---- incoming ----

func (a *App) mediaBase(chat, id string) string {
	h := sha256.Sum256([]byte(chat + "\x00" + id))
	return a.path("media", hex.EncodeToString(h[:16]))
}

func (a *App) keepCopy(chat, id, from, mime string) {
	b, err := os.ReadFile(from)
	if err == nil {
		err = writeFile(a.mediaBase(chat, id), b)
	}
	if err != nil {
		a.log("keep copy: %v", err)
	}
}

func writeFile(path string, b []byte) error {
	tmp := path + ".part"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// Media returns a local file for a message's attachment, fetching it from
// WhatsApp the first time. Voice messages can be converted for iOS playback.
func (a *App) Media(ctx context.Context, chat, id string, m4a bool) (path, mimeType string, err error) {
	r, err := a.store.Get(chat, id)
	if err != nil {
		return "", "", errors.New("that message is no longer here")
	}
	if r.Msg.Media == nil {
		return "", "", errors.New("this message has no attachment")
	}
	if r.Msg.ViewOnce && (r.Msg.Opened || r.Msg.FromMe) {
		return "", "", errors.New("view-once messages can only be opened one time")
	}
	base := a.mediaBase(chat, id)
	mimeType = r.Msg.Media.Mime
	if !fileExists(base) {
		if a.demo {
			return "", "", errors.New("not available in the demo")
		}
		if _, err = a.downloads.Do(base, func() (string, error) { return base, a.fetch(ctx, r, base, true) }); err != nil {
			return "", "", err
		}
	}
	if m4a && strings.HasPrefix(mimeType, "audio/ogg") {
		out := base + ".m4a"
		if !fileExists(out) {
			_, err = a.downloads.Do(out, func() (string, error) {
				tmp := base + ".part.m4a"
				if _, err := ffmpeg(ctx, "-protocol_whitelist", "file", "-f", "ogg", "-i", base, "-vn", "-t", "14400", "-fs", "200M", "-c:a", "aac", "-b:a", "64k", "-movflags", "+faststart", tmp); err != nil {
					return "", err
				}
				return out, os.Rename(tmp, out)
			})
		}
		return out, "audio/mp4", err
	}
	return base, mimeType, nil
}

// fetch downloads an attachment. If it has expired, ask lets it bother the phone.
func (a *App) fetch(ctx context.Context, r *Row, dest string, ask bool) error {
	m := &waE2E.Message{}
	if err := proto.Unmarshal(r.Raw, m); err != nil {
		return err
	}
	d := downloadable(unwrap(m))
	if d == nil {
		return errors.New("this message has no attachment")
	}
	cli, err := a.online(ctx)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(a.path("tmp"), "dl-")
	if err != nil {
		return err
	}
	defer func() { f.Close(); os.Remove(f.Name()) }()
	if len(d.GetMediaKey()) == 0 { // channel posts aren't encrypted
		b, err := cli.Download(ctx, d)
		if err != nil {
			return fmt.Errorf("download: %w", err)
		}
		return writeFile(dest, b)
	}
	err = cli.DownloadToFile(ctx, d, f)
	if isGone(err) && !ask {
		return errExpired
	}
	if isGone(err) { // expired on WhatsApp's servers: ask the phone to upload it again
		var path string
		if path, err = a.reupload(ctx, cli, r, d.GetMediaKey()); err == nil {
			setPath(unwrap(m), path)
			err = cli.DownloadToFile(ctx, d, f)
			if errors.Is(err, whatsmeow.ErrInvalidMediaEncSHA256) {
				err = openResent(f, d.GetMediaKey(), whatsmeow.GetMediaType(d))
			}
		}
	}
	if err != nil {
		return fmt.Errorf("download: %w", err)
	}
	return os.Rename(f.Name(), dest)
}

// openResent decrypts, in place, a file the phone encrypted again before sending
// it. The hash in the message no longer fits then, but the signature made with
// the message's own key still shows that the file is genuine.
func openResent(f *os.File, key []byte, kind whatsmeow.MediaType) error {
	const macSize = 10
	st, err := f.Stat()
	if err != nil {
		return err
	}
	size := st.Size() - macSize
	if size <= 0 {
		return whatsmeow.ErrTooShortFile
	}
	mac := make([]byte, macSize)
	if _, err = f.ReadAt(mac, size); err != nil {
		return err
	}
	k := hkdfutil.SHA256(key, nil, []byte(kind), 112)
	iv, cipherKey, macKey := k[:16], k[16:48], k[48:80]
	h := hmac.New(sha256.New, macKey)
	h.Write(iv)
	if _, err = io.Copy(h, io.NewSectionReader(f, 0, size)); err != nil {
		return err
	}
	if !hmac.Equal(h.Sum(nil)[:macSize], mac) {
		return whatsmeow.ErrInvalidMediaHMAC
	}
	if err = f.Truncate(size); err != nil {
		return err
	}
	if _, err = f.Seek(0, io.SeekStart); err != nil {
		return err
	}
	return cbcutil.DecryptFile(cipherKey, iv, f)
}

func isGone(err error) bool {
	return errors.Is(err, whatsmeow.ErrMediaDownloadFailedWith403) || errors.Is(err, whatsmeow.ErrMediaDownloadFailedWith404) || errors.Is(err, whatsmeow.ErrMediaDownloadFailedWith410) || errors.Is(err, whatsmeow.ErrNoURLPresent)
}

func setPath(m *waE2E.Message, path string) {
	switch {
	case m.ImageMessage != nil:
		m.ImageMessage.DirectPath, m.ImageMessage.URL = &path, nil
	case m.VideoMessage != nil:
		m.VideoMessage.DirectPath, m.VideoMessage.URL = &path, nil
	case m.PtvMessage != nil:
		m.PtvMessage.DirectPath, m.PtvMessage.URL = &path, nil
	case m.AudioMessage != nil:
		m.AudioMessage.DirectPath, m.AudioMessage.URL = &path, nil
	case m.DocumentMessage != nil:
		m.DocumentMessage.DirectPath, m.DocumentMessage.URL = &path, nil
	case m.StickerMessage != nil:
		m.StickerMessage.DirectPath, m.StickerMessage.URL = &path, nil
	}
}

func (a *App) reupload(ctx context.Context, cli *whatsmeow.Client, r *Row, key []byte) (string, error) {
	ch := make(chan *events.MediaRetry, 1)
	a.retries.Store(r.Msg.ID, ch)
	defer a.retries.Delete(r.Msg.ID)
	chat, _ := types.ParseJID(r.ChatRaw)
	info := &types.MessageInfo{ID: r.Msg.ID, MessageSource: types.MessageSource{Chat: chat, Sender: r.sender(), IsFromMe: r.Msg.FromMe, IsGroup: chat.Server == types.GroupServer}}
	if err := cli.SendMediaRetryReceipt(ctx, info, key); err != nil {
		return "", err
	}
	select {
	case e := <-ch:
		n, err := whatsmeow.DecryptMediaRetryNotification(e, key)
		return a.answer(n, err)
	case <-ctx.Done():
	case <-time.After(25 * time.Second):
	}
	return "", errSilent
}

// answer tells a file the phone no longer has from one it couldn't send just now.
func (a *App) answer(n *waMmsRetry.MediaRetryNotification, err error) (string, error) {
	why := n.GetResult()
	switch {
	case err == nil && why == waMmsRetry.MediaRetryNotification_SUCCESS:
		return n.GetDirectPath(), nil
	case errors.Is(err, whatsmeow.ErrMediaNotAvailableOnPhone), err == nil && why == waMmsRetry.MediaRetryNotification_NOT_FOUND:
		a.log("your phone no longer has a file")
		return "", errLacks
	case err != nil:
		a.log("your phone couldn't send a file: %v", err)
	default:
		a.log("your phone couldn't send a file: %s", why)
	}
	return "", errRefused
}

// ---- profile photos ----

type Avatars struct {
	app *App
	sem chan struct{}
	fl  flight
}

func (v *Avatars) file(jid string, full bool) string {
	h := sha256.Sum256([]byte(jid))
	return v.app.path("avatars", hex.EncodeToString(h[:12])+pick(full, "-full", ""))
}

func (v *Avatars) Forget(jid string) {
	for _, full := range []bool{false, true} {
		os.Remove(v.file(jid, full))
	}
}

// Get returns a local photo, or "" if they have none we can see. Answers,
// including "none", are kept for a few days.
func (v *Avatars) Get(ctx context.Context, jid string, full bool) (string, error) {
	path := v.file(jid, full)
	if st, err := os.Stat(path); err == nil && time.Since(st.ModTime()) < 72*time.Hour {
		return pick(st.Size() > 0, path, ""), nil
	}
	if v.app.demo {
		return "", nil
	}
	return v.fl.Do(path, func() (string, error) {
		v.sem <- struct{}{}
		defer func() { <-v.sem }()
		cli, err := v.app.online(ctx)
		if err != nil {
			return "", err
		}
		j, err := parseChat(jid)
		if err != nil {
			return "", err
		}
		if isChannel(jid) {
			p, _ := v.app.channelPics.Load(jid)
			pic, _ := p.(*types.ProfilePictureInfo)
			if pic == nil || pic.URL == "" && pic.DirectPath == "" {
				return "", nil
			}
			var b []byte
			if pic.URL != "" {
				b, _, err = get(ctx, pic.URL, 8<<20)
			} else {
				b, err = cli.DownloadMediaWithPath(ctx, pic.DirectPath, nil, nil, nil, whatsmeow.MediaImage, "", true)
			}
			if err != nil {
				return "", fmt.Errorf("channel photo: %w", err)
			}
			return path, writeFile(path, b)
		}
		info, err := cli.GetProfilePictureInfo(ctx, j, &whatsmeow.GetProfilePictureParams{Preview: !full})
		if errors.Is(err, whatsmeow.ErrProfilePictureNotSet) || errors.Is(err, whatsmeow.ErrProfilePictureUnauthorized) || err == nil && info == nil {
			return "", os.WriteFile(path, nil, 0o600)
		} else if err != nil {
			return "", err
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, info.URL, nil)
		if err != nil {
			return "", err
		}
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			return "", err
		}
		defer res.Body.Close()
		b, err := io.ReadAll(io.LimitReader(res.Body, 8<<20))
		if err != nil || res.StatusCode != 200 {
			return "", fmt.Errorf("photo: status %d %v", res.StatusCode, err)
		}
		return path, writeFile(path, b)
	})
}

// ---- link previews ----

// publicOnly stops previews from reaching into the home network.
var publicOnly = &http.Client{Timeout: 8 * time.Second, Transport: &http.Transport{
	DialContext: (&net.Dialer{Timeout: 5 * time.Second, Control: func(_, addr string, _ syscall.RawConn) error {
		host, _, _ := net.SplitHostPort(addr)
		ip := net.ParseIP(host)
		cgnat := net.IPNet{IP: net.IPv4(100, 64, 0, 0).To4(), Mask: net.CIDRMask(10, 32)}
		if ip == nil || ip.IsPrivate() || ip.IsLoopback() || ip.IsLinkLocalUnicast() || ip.IsUnspecified() || ip.IsMulticast() || cgnat.Contains(ip) {
			return errors.New("not a public address")
		}
		return nil
	}}).DialContext,
	TLSHandshakeTimeout: 5 * time.Second, MaxIdleConns: 4, IdleConnTimeout: 30 * time.Second,
}}

func get(ctx context.Context, u string, limit int64) ([]byte, string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return nil, "", err
	}
	req.Header.Set("User-Agent", "Mozilla/5.0 (compatible; LinkPreview/1.0)")
	req.Header.Set("Accept-Language", "en")
	res, err := publicOnly.Do(req)
	if err != nil {
		return nil, "", err
	}
	defer res.Body.Close()
	if res.StatusCode != 200 {
		return nil, "", fmt.Errorf("status %d", res.StatusCode)
	}
	b, err := io.ReadAll(io.LimitReader(res.Body, limit))
	return b, res.Header.Get("Content-Type"), err
}

func (a *App) Preview(ctx context.Context, raw string) (*Link, error) {
	if l, ok := a.previews.Load(raw); ok {
		return l.(*Link), nil
	}
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") {
		return nil, errors.New("not a web address")
	}
	body, ct, err := get(ctx, raw, 1<<20)
	if err != nil {
		return nil, err
	}
	if !strings.Contains(ct, "html") {
		return nil, errors.New("no preview")
	}
	meta := pageMeta(body)
	l := &Link{URL: raw, Title: first(meta["og:title"], meta["twitter:title"], meta["title"]), Desc: clip(first(meta["og:description"], meta["description"]), 300)}
	if l.Title == "" {
		return nil, errors.New("no preview")
	}
	if img := first(meta["og:image"], meta["twitter:image"]); img != "" {
		if iu, err := u.Parse(img); err == nil {
			if b, _, err := get(ctx, iu.String(), 6<<20); err == nil {
				if pic, _, err := picture(bytes.NewReader(b), 16); err == nil {
					l.Thumb = toJPEG(shrink(pic, 200), 60)
				}
			}
		}
	}
	a.previews.Store(raw, l)
	return l, nil
}

func first(s ...string) string {
	i := slices.IndexFunc(s, func(x string) bool { return strings.TrimSpace(x) != "" })
	if i < 0 {
		return ""
	}
	return strings.TrimSpace(s[i])
}

func pageMeta(b []byte) map[string]string {
	out := map[string]string{}
	z := html.NewTokenizer(bytes.NewReader(b))
	for {
		switch z.Next() {
		case html.ErrorToken:
			return out
		case html.StartTagToken, html.SelfClosingTagToken:
			t := z.Token()
			switch t.Data {
			case "body":
				return out
			case "title":
				if out["title"] == "" && z.Next() == html.TextToken {
					out["title"] = z.Token().Data
				}
			case "meta":
				var k, v string
				for _, at := range t.Attr {
					switch at.Key {
					case "property", "name":
						k = strings.ToLower(at.Val)
					case "content":
						v = at.Val
					}
				}
				if k != "" && out[k] == "" {
					out[k] = v
				}
			}
		}
	}
}
