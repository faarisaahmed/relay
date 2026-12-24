package main

import (
	"context"
	"errors"
	"math/big"
	"os"
	"regexp"
	"strings"
	"time"
	"unicode"
)

// Passwords, codes and card numbers that end up in chats are spotted here, on
// the Mac. Such a message stays readable in its chat after a tap, but its text
// is left out of chat previews, quotes, notifications, exports and shared
// history. Guessing wrong costs a tap, so this leans towards hiding.

const hiddenText = "🔒 Hidden, looks private"

const secretWords = `pass ?words?|pass ?codes?|pass ?phrases?|passwd|pwd|pw|log ?in|pin(?: ?code| number)?|security code|cvv|cvc|contraseñas?|clave|mot de passe|mdp|passwort|kennwort|senha|parola|şifre|пароль|كلمة (?:السر|المرور)|पासवर्ड|密码|パスワード`

var (
	labelled  = regexp.MustCompile(`(?i)(?:^|[^\p{L}\p{N}])(?:` + secretWords + `)(?:[^\p{L}\p{N}\n][^\n:=]{0,30}?)??\s*(?:\bis\b|\bes\b|\best\b|\bist\b|\bé\b|[:=：]|->|\s[-–]\s)\s*["'“‘` + "`" + `]?(\S{3,})`)
	follows   = regexp.MustCompile(`(?i)(?:^|[^\p{L}\p{N}])(?:` + secretWords + `)\s+["'“‘` + "`" + `]?(\S{4,})`)
	mentions  = regexp.MustCompile(`(?i)(?:^|[^\p{L}\p{N}])(?:` + secretWords + `|code|otp)(?:$|[^\p{L}\p{N}])`)
	codeWord  = regexp.MustCompile(`(?i)\b(?:codes?|otp|2fa|verification|código|codigo)\b`)
	otherCode = regexp.MustCompile(`(?i)\b(?:zip|post(?:al)?|area|promo|discount|coupon|dress|source|error|country) ?codes?\b`)
	codeValue = regexp.MustCompile(`(?:^|[^\p{L}\p{N}.,/:+-])(\d{4,8}|\d{3}[- ]\d{3})(?:$|[^\p{L}\p{N}/:%-])`)
	digits    = regexp.MustCompile(`\d(?:[ -]?\d){12,18}`)
	iban      = regexp.MustCompile(`\b[A-Z]{2}\d{2}(?: ?[A-Z0-9]{4}){2,7}(?: ?[A-Z0-9]{1,3})?\b`)
	ssn       = regexp.MustCompile(`\b(?:\d{3}-\d{2}-\d{4})\b`)
	apiKey    = regexp.MustCompile(`-----BEGIN [A-Z ]*PRIVATE KEY|\b(?:sk|pk|rk)[-_](?:live|test|ant|proj)[-_A-Za-z0-9]{12,}|\bsk-[A-Za-z0-9]{20,}|\bgh[pousr]_[A-Za-z0-9]{20,}|\bgithub_pat_\w{20,}|\bAKIA[A-Z0-9]{16}\b|\bAIza[\w-]{30,}|\bxox[abprs]-[\w-]{10,}`)
	secretDoc = regexp.MustCompile(`(?i)pass ?words?|passwort|contraseña|mot de passe|recovery.?(?:key|code|phrase)|seed.?phrase|backup.?codes?|\.(?:pem|p12|pfx|kdbx|ovpn)$`)
	notValue  = map[string]bool{}
)

func init() {
	for _, w := range strings.Fields("the a an my your our his her its their this that same still wrong not now too so in on at to for of and or but correct incorrect right different expired needed required changed changing what where which who how when why please pls protected reset manager field screen page again long short weak strong easy hard fine good bad ok okay gone lost there here just very really never always only also being getting set saved stored hidden written safe secure working broken invalid blank empty optional missing unknown secret something anything nothing") {
		notValue[w] = true
	}
}

// secretKind says what private thing a text seems to hold, or "".
func secretKind(text string) string {
	if len(text) < 4 {
		return ""
	}
	if len(text) > 20000 {
		text = text[:20000]
	}
	if apiKey.MatchString(text) || seedPhrase(text) {
		return "key"
	}
	for _, re := range []*regexp.Regexp{labelled, follows} {
		for _, m := range re.FindAllStringSubmatch(text, 20) {
			v := strings.Trim(m[1], `"'“”‘’.,;:!?()`+"`")
			if len([]rune(v)) < 3 || notValue[strings.ToLower(v)] || strings.Contains(v, "://") {
				continue
			}
			// Without "is" or ":" in between, only something that isn't a plain word counts.
			if re == labelled || strings.ContainsFunc(v, unicode.IsDigit) {
				return "password"
			}
		}
	}
	for _, m := range digits.FindAllString(text, 20) {
		if card(m) {
			return "card"
		}
	}
	for _, m := range iban.FindAllString(text, 20) {
		if validIBAN(m) {
			return "bank"
		}
	}
	if ssn.MatchString(text) {
		return "id"
	}
	if codeWord.MatchString(text) && !otherCode.MatchString(text) && codeValue.MatchString(text) {
		return "code"
	}
	if t := strings.TrimSpace(text); strongToken(t) {
		return "password"
	}
	return ""
}

func card(s string) bool {
	sum, n := 0, 0
	for i := len(s) - 1; i >= 0; i-- {
		if s[i] < '0' || s[i] > '9' {
			continue
		}
		d := int(s[i] - '0')
		if n%2 == 1 {
			if d *= 2; d > 9 {
				d -= 9
			}
		}
		sum, n = sum+d, n+1
	}
	first := strings.TrimLeft(s, " -")[0]
	return n >= 13 && n <= 19 && sum%10 == 0 && first >= '2' && first <= '6'
}

func validIBAN(s string) bool {
	s = strings.ReplaceAll(s, " ", "")
	if len(s) < 15 || len(s) > 34 {
		return false
	}
	var b strings.Builder
	for _, c := range s[4:] + s[:4] {
		if c >= 'A' {
			b.WriteString([]string{"10", "11", "12", "13", "14", "15", "16", "17", "18", "19", "20", "21", "22", "23", "24", "25", "26", "27", "28", "29", "30", "31", "32", "33", "34", "35"}[c-'A'])
		} else {
			b.WriteRune(c)
		}
	}
	n, ok := new(big.Int).SetString(b.String(), 10)
	return ok && new(big.Int).Mod(n, big.NewInt(97)).Int64() == 1
}

// seedPhrase spots the 12 to 24 words that open a crypto wallet.
func seedPhrase(text string) bool {
	w := strings.Fields(text)
	if len(w) < 12 || len(w) > 24 || len(w)%3 != 0 {
		return false
	}
	for _, x := range w {
		if len(x) < 3 || len(x) > 8 || strings.Trim(x, "abcdefghijklmnopqrstuvwxyz") != "" || strings.Contains(" the and for are was with have had has his her our they them were been from ", " "+x+" ") {
			return false
		}
	}
	return true
}

// strongToken spots a password sent on its own, like "Harbour7!boat".
func strongToken(t string) bool {
	if n := len([]rune(t)); n < 8 || n > 64 || strings.ContainsFunc(t, unicode.IsSpace) || strings.Contains(t, "://") || strings.HasPrefix(t, "@") || strings.HasPrefix(t, "#") || strings.HasPrefix(t, "www.") {
		return false
	}
	if at := strings.Index(t, "@"); at > 0 && strings.Contains(t[at:], ".") { // an email address
		return false
	}
	var lower, upper, digit, symbol bool
	for _, c := range strings.TrimRight(t, ".,!?") {
		switch {
		case unicode.IsLower(c):
			lower = true
		case unicode.IsUpper(c):
			upper = true
		case unicode.IsDigit(c):
			digit = true
		case strings.ContainsRune("!@#$%^&*_+=?~|<>{}[]", c):
			symbol = true
		case c > unicode.MaxASCII:
			return false
		}
	}
	return digit && lower && (upper || symbol)
}

// asksForSecret is true for "what's the wifi password?" and the like.
func asksForSecret(text string) bool { return len(text) < 300 && mentions.MatchString(text) }

// shortAnswer could be a password given in reply to such a question.
func shortAnswer(t string) bool {
	t = strings.TrimSpace(t)
	n := len([]rune(t))
	if n < 4 || n > 64 || len(strings.Fields(t)) > 2 || strings.Contains(t, "://") {
		return false
	}
	return strings.ContainsFunc(t, unicode.IsDigit) || strings.ContainsAny(t, "!@#$%^&*_+=")
}

// flag marks a message that seems to hold a secret, and keeps other people's
// secrets out of its quote.
func (t *Tx) flag(m *Message, isNew bool) {
	if m.Quote != nil && m.Quote.Text != hiddenText && secretKind(m.Quote.Text) != "" {
		q := *m.Quote
		q.Text = hiddenText
		m.Quote = &q
	}
	if m.Safe || m.Revoked || m.Kind == "system" || isChannel(m.Chat) {
		m.Secret = ""
		return
	}
	kind := secretKind(m.Text)
	if kind == "" && m.Media != nil && m.Kind == "document" && secretDoc.MatchString(m.Media.File) {
		kind = "file"
	}
	if kind == "" && m.Kind == "text" && m.Secret == "password" && shortAnswer(m.Text) {
		return // known from the question before it
	}
	if kind == "" && isNew && !t.history && m.Kind == "text" && shortAnswer(m.Text) {
		if m.Quote != nil && asksForSecret(m.Quote.Text) || t.asked(m) {
			kind = "password"
		}
	}
	m.Secret = kind
}

const answerWithin = 10 * 60 * 1000 // ms

// asked looks for a question about a password just before m.
func (t *Tx) asked(m *Message) bool {
	if t.err != nil {
		return false
	}
	rows, err := t.tx.Query(`SELECT coalesce(json_extract(doc,'$.text'),'') FROM messages WHERE chat=? AND ts<? AND ts>? ORDER BY ts DESC LIMIT 3`, m.Chat, m.TS, m.TS-answerWithin)
	if err != nil {
		t.err = err
		return false
	}
	defer rows.Close()
	for rows.Next() {
		var s string
		if rows.Scan(&s) == nil && asksForSecret(s) {
			return true
		}
	}
	return false
}

// Secrets lists every message that seems to hold one, newest first. History
// arrives newest first, so answers to questions are only matched up here.
func (a *App) Secrets() ([]*Message, error) {
	asked, err := queryMessages(a.store.db, `SELECT doc FROM messages WHERE rowid IN (SELECT rowid FROM fts WHERE fts MATCH ?) AND kind='text' ORDER BY ts DESC LIMIT 5000`,
		`password OR passwords OR passcode OR passphrase OR pwd OR pw OR pin OR login OR cvv OR code OR otp OR contraseña OR clave OR passwort OR senha OR mdp`)
	if err != nil {
		return nil, err
	}
	var found []*Message
	for _, q := range asked {
		if !asksForSecret(q.Text) {
			continue
		}
		l, err := queryMessages(a.store.db, `SELECT doc FROM messages WHERE chat=? AND ts>? AND ts<? ORDER BY ts LIMIT 3`, q.Chat, q.TS, q.TS+answerWithin)
		if err != nil {
			return nil, err
		}
		for _, m := range l {
			if m.Kind == "text" && m.Secret == "" && !m.Safe && !m.Revoked && !isChannel(m.Chat) && shortAnswer(m.Text) {
				found = append(found, m)
			}
		}
	}
	if len(found) > 0 {
		a.update(false, func(t *Tx) {
			for _, m := range found {
				if r := t.Get(m.Chat, m.ID); r != nil && !r.Msg.Safe {
					r.Msg.Secret = "password"
					t.Save(r)
				}
			}
		})
	}
	return queryMessages(a.store.db, `SELECT doc FROM messages WHERE json_extract(doc,'$.secret') IS NOT NULL ORDER BY ts DESC LIMIT 1000`)
}

// NotSecret remembers that a message is fine to show.
func (a *App) NotSecret(chat, id string, fine bool) error {
	found := false
	a.update(false, func(t *Tx) {
		if r := t.Get(chat, id); r != nil {
			found, r.Msg.Safe = true, fine
			t.Save(r)
		}
	})
	if !found {
		return errors.New("that message is gone")
	}
	return nil
}

// scrub makes sure deleted messages are gone from the log and the backups too.
func (a *App) scrub() error {
	if err := a.store.Shred(); err != nil {
		return err
	}
	return a.freshBackup(true)
}

// scrubSoon runs scrub once deletions have settled.
func (a *App) scrubSoon() {
	if a.demo || !a.scrubbing.CompareAndSwap(false, true) {
		return
	}
	go func() {
		sleep(a.ctx, time.Minute)
		a.scrubbing.Store(false)
		if a.ctx.Err() == nil {
			if err := a.scrub(); err != nil {
				a.log("clean backups: %v", err)
			}
		}
	}()
}

// forgetMedia deletes the attachments of messages that are gone.
func (a *App) forgetMedia(l []Removed) {
	for _, m := range l {
		base := a.mediaBase(m.Chat, m.ID)
		_ = os.Remove(base)
		_ = os.Remove(base + ".m4a")
	}
	a.dirty.Store(true)
}

// expire deletes messages that were set to disappear, as WhatsApp does.
func (a *App) expire() {
	l, err := a.store.Expired(nowMS())
	if err != nil {
		a.log("disappearing messages: %v", err)
	}
	if len(l) > 0 {
		a.update(false, func(t *Tx) {
			for _, m := range l {
				t.Remove(m.Chat, m.ID)
			}
		})
	}
	if a.dirty.CompareAndSwap(true, false) {
		if err = a.store.Shred(); err != nil {
			a.log("clean up: %v", err)
		}
	}
}

// ShowInAlerts chooses whether notifications sent through Apple carry names
// and message text.
func (a *App) ShowInAlerts(_ context.Context, on bool) error {
	a.gifMu.Lock()
	a.cfg.ShowText = on
	err := a.saveConfig()
	a.gifMu.Unlock()
	if err == nil {
		a.showText.Store(on)
		a.setState(func(s *State) { s.Previews = on })
	}
	return err
}
