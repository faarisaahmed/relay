package main

// The JSON shapes the phone app sees. Every message and chat is stored as one
// of these documents, so reading a page is a plain index scan plus a copy.

// Delivery states of a message.
const (
	StatusFailed    = -1
	StatusPending   = 0
	StatusSent      = 1
	StatusDelivered = 2
	StatusRead      = 3
	StatusPlayed    = 4
)

const statusChat = "status@broadcast"

type Message struct {
	ID        string         `json:"id"`
	Chat      string         `json:"chat"`
	Sender    string         `json:"sender"`
	FromMe    bool           `json:"fromMe,omitempty"`
	TS        int64          `json:"ts"` // milliseconds, unique within a chat
	Kind      string         `json:"kind"`
	Text      string         `json:"text,omitempty"`
	Status    int            `json:"status"`
	Media     *Media         `json:"media,omitempty"`
	Quote     *Quote         `json:"quote,omitempty"`
	Reactions []Reaction     `json:"reactions,omitempty"`
	Mentions  []string       `json:"mentions,omitempty"`
	Poll      *Poll          `json:"poll,omitempty"`
	Location  *Location      `json:"location,omitempty"`
	Contacts  []ContactCard  `json:"contacts,omitempty"`
	Link      *Link          `json:"link,omitempty"`
	Edited    bool           `json:"edited,omitempty"`
	Revoked   bool           `json:"revoked,omitempty"`
	Starred   bool           `json:"starred,omitempty"`
	Forwarded bool           `json:"forwarded,omitempty"`
	ViewOnce  bool           `json:"viewOnce,omitempty"`
	Color     uint32         `json:"color,omitempty"`  // background of a text status, ARGB
	Post      int            `json:"post,omitempty"`   // number of a channel post
	Views     int            `json:"views,omitempty"`  // how often a channel post was seen
	Counts    map[string]int `json:"counts,omitempty"` // reactions to a channel post
	Pinned    int64          `json:"pinned,omitempty"` // pinned for everyone until then, ms
	Event     *Event         `json:"event,omitempty"`
	Invite    *Invite        `json:"invite,omitempty"`
	Everyone  bool           `json:"everyone,omitempty"` // mentions the whole group
	Opened    bool           `json:"opened,omitempty"`   // a view-once message that was looked at
	Replies   int            `json:"replies,omitempty"`  // in the thread under an announcement
	Secret    string         `json:"secret,omitempty"`   // seems to hold a password, code, card, bank, id, key or file of them
	Expires   int64          `json:"expires,omitempty"`  // disappears then, ms
	Safe      bool           `json:"safe,omitempty"`     // you said it doesn't
	Seq       int64          `json:"seq"`
}

// Event is something people can say they're coming to.
type Event struct {
	Name     string   `json:"name"`
	Desc     string   `json:"desc,omitempty"`
	Start    int64    `json:"start"` // ms
	End      int64    `json:"end,omitempty"`
	Place    string   `json:"place,omitempty"`
	Link     string   `json:"link,omitempty"`
	Canceled bool     `json:"canceled,omitempty"`
	Going    []string `json:"going,omitempty"`
	Maybe    []string `json:"maybe,omitempty"`
	No       []string `json:"no,omitempty"`
	Guests   bool     `json:"guests,omitempty"` // people may bring someone

	Extra map[string]int `json:"extra,omitempty"` // how many each person brings
}

// Invite asks you into a group, sent as a message.
type Invite struct {
	JID       string `json:"jid"`
	Name      string `json:"name"`
	Code      string `json:"code"`
	Expires   int64  `json:"expires,omitempty"`
	Community bool   `json:"community,omitempty"`
}

type Media struct {
	Mime     string `json:"mime,omitempty"`
	Size     int64  `json:"size,omitempty"`
	W        int    `json:"w,omitempty"`
	H        int    `json:"h,omitempty"`
	Duration int    `json:"duration,omitempty"`
	File     string `json:"file,omitempty"`
	Thumb    []byte `json:"thumb,omitempty"`
	Wave     []byte `json:"wave,omitempty"`
	Gif      bool   `json:"gif,omitempty"`
	Animated bool   `json:"animated,omitempty"`
}

type Quote struct {
	ID     string `json:"id"`
	Sender string `json:"sender"`
	Kind   string `json:"kind"`
	Text   string `json:"text,omitempty"`
	Chat   string `json:"chat,omitempty"` // set when the quote points at another chat, e.g. a status
}

type Reaction struct {
	Emoji  string `json:"emoji"`
	Sender string `json:"sender"`
	TS     int64  `json:"ts,omitempty"`
}

type Poll struct {
	Name    string       `json:"name"`
	Multi   bool         `json:"multi,omitempty"`
	Options []PollOption `json:"options"`
	End     int64        `json:"end,omitempty"`  // ms, no votes after this
	Hide    bool         `json:"hide,omitempty"` // who voted for what stays private
	Open    bool         `json:"open,omitempty"` // anyone may add an option
}

type PollOption struct {
	Name   string   `json:"name"`
	Voters []string `json:"voters,omitempty"`
}

type Location struct {
	Lat  float64 `json:"lat"`
	Lng  float64 `json:"lng"`
	Name string  `json:"name,omitempty"`
	Addr string  `json:"addr,omitempty"`
	Live bool    `json:"live,omitempty"`
}

type ContactCard struct {
	Name  string `json:"name"`
	VCard string `json:"vcard"`
}

type Link struct {
	URL   string `json:"url"`
	Title string `json:"title,omitempty"`
	Desc  string `json:"desc,omitempty"`
	Thumb []byte `json:"thumb,omitempty"`
}

// Last is the preview line shown under a chat's name.
type Last struct {
	ID      string `json:"id"`
	Sender  string `json:"sender"`
	FromMe  bool   `json:"fromMe,omitempty"`
	Kind    string `json:"kind"`
	Text    string `json:"text,omitempty"`
	File    string `json:"file,omitempty"`
	Status  int    `json:"status"`
	Revoked bool   `json:"revoked,omitempty"`
	TS      int64  `json:"ts"`
}

type Chat struct {
	JID          string `json:"jid"`
	Name         string `json:"name,omitempty"`
	Group        bool   `json:"group,omitempty"`
	TS           int64  `json:"ts"`
	Last         *Last  `json:"last,omitempty"`
	Unread       int    `json:"unread,omitempty"`
	MarkedUnread bool   `json:"markedUnread,omitempty"`
	Mentioned    bool   `json:"mentioned,omitempty"`
	Pinned       int64  `json:"pinned,omitempty"`
	MutedUntil   int64  `json:"mutedUntil,omitempty"` // ms; -1 means forever
	Archived     bool   `json:"archived,omitempty"`
	Ephemeral    uint32 `json:"ephemeral,omitempty"` // seconds
	ReadOnly     bool   `json:"readOnly,omitempty"`
	ReadTS       int64  `json:"readTs,omitempty"`
	Channel      bool   `json:"channel,omitempty"`
	Followers    int    `json:"followers,omitempty"`
	Community    bool   `json:"community,omitempty"`  // holds groups, has no messages
	Parent       string `json:"parent,omitempty"`     // the community this group belongs to
	News         bool   `json:"news,omitempty"`       // a community's announcements
	Private      bool   `json:"private,omitempty"`    // behind Face ID on the phone
	Highlights   bool   `json:"highlights,omitempty"` // notify only for mentions, replies and contacts
	Avatar       string `json:"avatar,omitempty"`     // picture version, changes when the photo does
	Seq          int64  `json:"seq"`
}

type Contact struct {
	JID   string `json:"jid"`
	Name  string `json:"name,omitempty"` // address-book name
	Push  string `json:"push,omitempty"` // name they chose themselves
	Seq   int64  `json:"seq"`
	Phone string `json:"phone,omitempty"`
}

type Member struct {
	JID   string `json:"jid"`
	Admin bool   `json:"admin,omitempty"`
	Owner bool   `json:"owner,omitempty"`
	Tag   string `json:"tag,omitempty"` // what they call their role in this group
}

type Group struct {
	JID       string   `json:"jid"`
	Name      string   `json:"name"`
	Topic     string   `json:"topic,omitempty"`
	Owner     string   `json:"owner,omitempty"`
	Created   int64    `json:"created,omitempty"`
	Announce  bool     `json:"announce,omitempty"`
	Locked    bool     `json:"locked,omitempty"`
	Ephemeral uint32   `json:"ephemeral,omitempty"`
	LID       bool     `json:"lid,omitempty"` // members are addressed by hidden id
	Community bool     `json:"community,omitempty"`
	Parent    string   `json:"parent,omitempty"`
	News      bool     `json:"news,omitempty"`
	Approval  bool     `json:"approval,omitempty"` // admins let new people in
	AddAll    bool     `json:"addAll,omitempty"`   // any member can add people
	Members   []Member `json:"members"`
}

type Removed struct {
	Chat string `json:"chat"`
	ID   string `json:"id,omitempty"` // empty means the whole chat
}

// Delta is a set of changes, sent live over the socket and from /v1/sync.
type Delta struct {
	T        string     `json:"t"`
	Seq      int64      `json:"seq"`
	Epoch    int64      `json:"epoch"`
	Reset    bool       `json:"reset,omitempty"`
	Chats    []*Chat    `json:"chats,omitempty"`
	Messages []*Message `json:"messages,omitempty"`
	Contacts []*Contact `json:"contacts,omitempty"`
	Removed  []Removed  `json:"removed,omitempty"`
}

type State struct {
	T        string `json:"t"`
	WA       string `json:"wa"` // connecting, connected, unlinked, banned, outdated
	Me       string `json:"me,omitempty"`
	Name     string `json:"name,omitempty"`
	Detail   string `json:"detail,omitempty"`
	QR       string `json:"qr,omitempty"`
	Syncing  int    `json:"syncing,omitempty"` // history import progress, percent
	Push     bool   `json:"push"`
	Previews bool   `json:"previews,omitempty"` // notifications carry names and text
	Version  string `json:"version"`
	Demo     bool   `json:"demo,omitempty"`
}
