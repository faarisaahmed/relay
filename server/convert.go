package main

import (
	"fmt"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types/events"
)

func nowMS() int64 { return time.Now().UnixMilli() }

func clip(s string, n int) string {
	if len(s) <= n {
		return s
	}
	for n > 0 && s[n]&0xC0 == 0x80 {
		n--
	}
	return s[:n]
}

// unwrap strips the envelopes whatsmeow's own unwrapping leaves in place.
func unwrap(m *waE2E.Message) *waE2E.Message {
	for range 6 {
		m = events.UnwrapMessage(m)
		switch {
		case m.GetAssociatedChildMessage().GetMessage() != nil:
			m = m.GetAssociatedChildMessage().GetMessage()
		case m.GetPollCreationMessageV4().GetMessage() != nil:
			m = m.GetPollCreationMessageV4().GetMessage()
		case m.GetPollCreationOptionImageMessage().GetMessage() != nil:
			m = m.GetPollCreationOptionImageMessage().GetMessage()
		default:
			return m
		}
	}
	return m
}

func pollOf(m *waE2E.Message) *waE2E.PollCreationMessage {
	for _, p := range []*waE2E.PollCreationMessage{m.GetPollCreationMessage(), m.GetPollCreationMessageV2(), m.GetPollCreationMessageV3(), m.GetPollCreationMessageV5(), m.GetPollCreationMessageV6()} {
		if p != nil {
			return p
		}
	}
	return nil
}

func contextOf(m *waE2E.Message) *waE2E.ContextInfo {
	for _, c := range []interface{ GetContextInfo() *waE2E.ContextInfo }{
		m.GetExtendedTextMessage(), m.GetImageMessage(), m.GetVideoMessage(), m.GetPtvMessage(), m.GetAudioMessage(),
		m.GetDocumentMessage(), m.GetStickerMessage(), m.GetLocationMessage(), m.GetLiveLocationMessage(),
		m.GetContactMessage(), m.GetContactsArrayMessage(), pollOf(m), m.GetGroupInviteMessage(), m.GetEventMessage(),
	} {
		if ci := c.GetContextInfo(); ci != nil {
			return ci
		}
	}
	return nil
}

// downloadable is the attachment of a message, if it has one.
func downloadable(m *waE2E.Message) whatsmeow.DownloadableMessage {
	switch {
	case m.GetImageMessage() != nil:
		return m.GetImageMessage()
	case m.GetVideoMessage() != nil:
		return m.GetVideoMessage()
	case m.GetPtvMessage() != nil:
		return m.GetPtvMessage()
	case m.GetAudioMessage() != nil:
		return m.GetAudioMessage()
	case m.GetDocumentMessage() != nil:
		return m.GetDocumentMessage()
	case m.GetStickerMessage() != nil:
		return m.GetStickerMessage()
	}
	return nil
}

// fill copies the content of a WhatsApp message into ours. It returns false
// for protocol traffic that should not appear in the chat at all.
func (a *App) fill(out *Message, m *waE2E.Message) bool {
	m = unwrap(m)
	if m == nil {
		return false
	}
	switch {
	case m.GetConversation() != "":
		out.Kind, out.Text = "text", m.GetConversation()
	case m.GetExtendedTextMessage() != nil:
		x := m.GetExtendedTextMessage()
		out.Kind, out.Text, out.Color = "text", x.GetText(), x.GetBackgroundArgb()
		if x.GetTitle() != "" || x.GetDescription() != "" {
			out.Link = &Link{URL: x.GetMatchedText(), Title: x.GetTitle(), Desc: clip(x.GetDescription(), 300), Thumb: smallThumb(x.GetJPEGThumbnail())}
			if out.Link.URL == "" {
				out.Link.URL = firstURL(x.GetText())
			}
		}
	case m.GetImageMessage() != nil:
		x := m.GetImageMessage()
		out.Kind, out.Text, out.ViewOnce = "image", x.GetCaption(), out.ViewOnce || x.GetViewOnce()
		out.Media = &Media{Mime: x.GetMimetype(), Size: int64(x.GetFileLength()), W: int(x.GetWidth()), H: int(x.GetHeight()), Thumb: smallThumb(x.GetJPEGThumbnail())}
	case m.GetVideoMessage() != nil, m.GetPtvMessage() != nil:
		x := m.GetVideoMessage()
		out.Kind = "video"
		if x == nil {
			x, out.Kind = m.GetPtvMessage(), "ptv"
		}
		out.Text, out.ViewOnce = x.GetCaption(), out.ViewOnce || x.GetViewOnce()
		out.Media = &Media{Mime: x.GetMimetype(), Size: int64(x.GetFileLength()), W: int(x.GetWidth()), H: int(x.GetHeight()), Duration: int(x.GetSeconds()), Gif: x.GetGifPlayback(), Thumb: smallThumb(x.GetJPEGThumbnail())}
	case m.GetAudioMessage() != nil:
		x := m.GetAudioMessage()
		out.Kind, out.ViewOnce = "audio", out.ViewOnce || x.GetViewOnce()
		if x.GetPTT() {
			out.Kind = "voice"
		}
		out.Media = &Media{Mime: x.GetMimetype(), Size: int64(x.GetFileLength()), Duration: int(x.GetSeconds()), Wave: x.GetWaveform()}
	case m.GetDocumentMessage() != nil:
		x := m.GetDocumentMessage()
		name := x.GetFileName()
		if name == "" {
			name = x.GetTitle()
		}
		if name == "" {
			name = "Document"
		}
		out.Kind, out.Text = "document", x.GetCaption()
		out.Media = &Media{Mime: x.GetMimetype(), Size: int64(x.GetFileLength()), File: name, Thumb: smallThumb(x.GetJPEGThumbnail())}
	case m.GetStickerMessage() != nil:
		x := m.GetStickerMessage()
		out.Kind = "sticker"
		out.Media = &Media{Mime: x.GetMimetype(), Size: int64(x.GetFileLength()), W: int(x.GetWidth()), H: int(x.GetHeight()), Animated: x.GetIsAnimated()}
	case m.GetRichResponseMessage() != nil:
		if out.Kind, out.Text = "text", botText(m.GetRichResponseMessage()); out.Text == "" {
			return false
		}
	case m.GetLocationMessage() != nil:
		x := m.GetLocationMessage()
		out.Kind, out.Text = "location", x.GetComment()
		out.Location = &Location{Lat: x.GetDegreesLatitude(), Lng: x.GetDegreesLongitude(), Name: x.GetName(), Addr: x.GetAddress()}
	case m.GetLiveLocationMessage() != nil:
		x := m.GetLiveLocationMessage()
		out.Kind, out.Text = "location", x.GetCaption()
		out.Location = &Location{Lat: x.GetDegreesLatitude(), Lng: x.GetDegreesLongitude(), Live: true}
	case m.GetContactMessage() != nil:
		x := m.GetContactMessage()
		out.Kind, out.Contacts = "contact", []ContactCard{{Name: x.GetDisplayName(), VCard: x.GetVcard()}}
	case m.GetContactsArrayMessage() != nil:
		out.Kind = "contact"
		for _, x := range m.GetContactsArrayMessage().GetContacts() {
			out.Contacts = append(out.Contacts, ContactCard{Name: x.GetDisplayName(), VCard: x.GetVcard()})
		}
	case pollOf(m) != nil:
		x := pollOf(m)
		out.Kind, out.Poll = "poll", &Poll{Name: x.GetName(), Multi: x.GetSelectableOptionsCount() != 1, End: toMS(x.GetEndTime()), Open: x.GetAllowAddOption(), Hide: x.GetHideParticipantName()}
		for _, o := range x.GetOptions() {
			out.Poll.Options = append(out.Poll.Options, PollOption{Name: o.GetOptionName()})
		}
	case m.GetGroupInviteMessage() != nil:
		x := m.GetGroupInviteMessage()
		out.Kind, out.Text = "invite", x.GetCaption()
		out.Invite = &Invite{JID: x.GetGroupJID(), Name: x.GetGroupName(), Code: x.GetInviteCode(), Expires: toMS(x.GetInviteExpiration()), Community: x.GetGroupType() == waE2E.GroupInviteMessage_PARENT}
	case m.GetEventMessage() != nil:
		x := m.GetEventMessage()
		out.Kind = "event"
		out.Event = &Event{Name: x.GetName(), Desc: x.GetDescription(), Start: toMS(x.GetStartTime()), End: toMS(x.GetEndTime()), Link: x.GetJoinLink(), Canceled: x.GetIsCanceled(), Guests: x.GetExtraGuestsAllowed(),
			Place: join(x.GetLocation().GetName(), x.GetLocation().GetAddress())}
	case m.GetTemplateMessage() != nil:
		t := m.GetTemplateMessage().GetHydratedTemplate()
		out.Kind, out.Text = "text", join(t.GetHydratedTitleText(), t.GetHydratedContentText(), t.GetHydratedFooterText())
	case m.GetButtonsMessage() != nil:
		out.Kind, out.Text = "text", join(m.GetButtonsMessage().GetText(), m.GetButtonsMessage().GetContentText(), m.GetButtonsMessage().GetFooterText())
	case m.GetListMessage() != nil:
		out.Kind, out.Text = "text", join(m.GetListMessage().GetTitle(), m.GetListMessage().GetDescription(), m.GetListMessage().GetFooterText())
	case m.GetInteractiveMessage() != nil:
		x := m.GetInteractiveMessage()
		out.Kind, out.Text = "text", join(x.GetHeader().GetTitle(), x.GetBody().GetText(), x.GetFooter().GetText())
	case m.GetTemplateButtonReplyMessage() != nil:
		out.Kind, out.Text = "text", m.GetTemplateButtonReplyMessage().GetSelectedDisplayText()
	case m.GetButtonsResponseMessage() != nil:
		out.Kind, out.Text = "text", m.GetButtonsResponseMessage().GetSelectedDisplayText()
	case m.GetListResponseMessage() != nil:
		out.Kind, out.Text = "text", m.GetListResponseMessage().GetTitle()
	case m.GetInteractiveResponseMessage() != nil:
		out.Kind, out.Text = "text", m.GetInteractiveResponseMessage().GetBody().GetText()
	case m.GetStickerPackMessage() != nil:
		out.Kind, out.Text = "text", "Sticker pack: "+m.GetStickerPackMessage().GetName()
	case m.GetCall() != nil, m.GetAlbumMessage() != nil, m.GetPinInChatMessage() != nil, m.GetKeepInChatMessage() != nil,
		m.GetSenderKeyDistributionMessage() != nil, m.GetProtocolMessage() != nil, m.GetMessageHistoryNotice() != nil, m.GetMessageHistoryBundle() != nil:
		return false
	default:
		if isEmpty(m) {
			return false
		}
		out.Kind = "unsupported"
	}
	if out.Kind == "text" && out.Text == "" {
		out.Kind = "unsupported"
	}
	if ci := contextOf(m); ci != nil {
		out.Forwarded, out.Everyone = ci.GetIsForwarded(), ci.GetNonJIDMentions()&1 != 0
		for _, raw := range ci.GetMentionedJID() {
			full := a.canon(raw)
			if u, v := userPart(raw), userPart(full); u != v {
				out.Text = strings.ReplaceAll(out.Text, "@"+u, "@"+v)
			}
			out.Mentions = append(out.Mentions, full)
		}
		if ci.GetStanzaID() != "" && ci.GetQuotedMessage() != nil {
			q := &Message{}
			if a.fill(q, ci.GetQuotedMessage()) {
				out.Quote = &Quote{ID: ci.GetStanzaID(), Sender: a.canon(ci.GetParticipant()), Kind: q.Kind, Text: clip(preview(q), 300)}
				if r := ci.GetRemoteJID(); r != "" && a.canon(r) != out.Chat {
					out.Quote.Chat = a.canon(r)
				}
			}
		}
	}
	return true
}

// toMS turns WhatsApp's seconds into milliseconds. Some senders already use those.
func toMS(t int64) int64 { return pick(t > 1e11, t, t*1000) }

func isEmpty(m *waE2E.Message) bool {
	return protoSize(m) == protoSize(&waE2E.Message{MessageContextInfo: m.GetMessageContextInfo()})
}

func join(parts ...string) string {
	var out []string
	for _, p := range parts {
		if p = strings.TrimSpace(p); p != "" {
			out = append(out, p)
		}
	}
	return strings.Join(out, "\n")
}

func userPart(jid string) string {
	u, _, _ := strings.Cut(jid, "@")
	u, _, _ = strings.Cut(u, ":")
	return u
}

// preview is the one-line form used in quotes and notifications.
func preview(m *Message) string {
	icon := map[string]string{"image": "📷 Photo", "video": "🎥 Video", "ptv": "🎥 Video note", "voice": "🎤 Voice message", "audio": "🎵 Audio", "sticker": "💟 Sticker", "location": "📍 Location", "contact": "👤 Contact", "poll": "📊 Poll", "unsupported": "Unsupported message"}[m.Kind]
	switch {
	case m.Revoked:
		return "This message was deleted"
	case m.Kind == "poll" && m.Poll != nil:
		return "📊 " + m.Poll.Name
	case m.Event != nil:
		return "📅 " + m.Event.Name
	case m.Invite != nil:
		return "✉️ Invitation to " + m.Invite.Name
	case m.Opened:
		return "Opened"
	case m.Kind == "document" && m.Media != nil:
		return "📄 " + m.Media.File
	case m.Kind == "contact" && len(m.Contacts) > 0:
		return "👤 " + m.Contacts[0].Name
	case m.Kind == "gif":
		return "GIF"
	case m.Text != "" && icon != "":
		return strings.Fields(icon)[0] + " " + m.Text
	case m.Text != "":
		return m.Text
	}
	return icon
}

func firstURL(text string) string {
	for _, w := range strings.Fields(text) {
		if strings.HasPrefix(w, "https://") || strings.HasPrefix(w, "http://") {
			return strings.TrimRight(w, ".,;:!?)]}'\"")
		}
	}
	return ""
}

// stubText describes the group and call events that history carries.
func (a *App) stubText(w *waWeb.WebMessageInfo) string {
	who := w.GetParticipant()
	if who == "" {
		who = w.GetKey().GetParticipant()
	}
	actor := "Someone"
	if who != "" {
		actor = "@" + userPart(a.canon(who))
	}
	var names []string
	for _, p := range w.GetMessageStubParameters() {
		if strings.Contains(p, "@") {
			names = append(names, "@"+userPart(a.canon(strings.Trim(p, `"`))))
		}
	}
	people := strings.Join(names, ", ")
	first := ""
	if p := w.GetMessageStubParameters(); len(p) > 0 {
		first = p[0]
	}
	switch w.GetMessageStubType() {
	case waWeb.WebMessageInfo_GROUP_CREATE:
		return actor + " created the group"
	case waWeb.WebMessageInfo_GROUP_CHANGE_SUBJECT:
		return fmt.Sprintf("%s changed the group name to “%s”", actor, first)
	case waWeb.WebMessageInfo_GROUP_CHANGE_ICON:
		return actor + " changed the group photo"
	case waWeb.WebMessageInfo_GROUP_CHANGE_DESCRIPTION:
		return actor + " changed the group description"
	case waWeb.WebMessageInfo_GROUP_PARTICIPANT_ADD:
		if people != "" {
			return actor + " added " + people
		}
	case waWeb.WebMessageInfo_GROUP_PARTICIPANT_INVITE, waWeb.WebMessageInfo_GROUP_PARTICIPANT_LINKED_GROUP_JOIN:
		if people != "" {
			return people + " joined"
		}
	case waWeb.WebMessageInfo_GROUP_PARTICIPANT_REMOVE:
		if people != "" {
			return actor + " removed " + people
		}
	case waWeb.WebMessageInfo_GROUP_PARTICIPANT_LEAVE:
		if people != "" {
			return people + " left"
		}
	case waWeb.WebMessageInfo_GROUP_PARTICIPANT_PROMOTE:
		if people != "" {
			return people + " is now an admin"
		}
	case waWeb.WebMessageInfo_CALL_MISSED_VOICE, waWeb.WebMessageInfo_CALL_MISSED_GROUP_VOICE:
		return "📞 Missed voice call"
	case waWeb.WebMessageInfo_CALL_MISSED_VIDEO, waWeb.WebMessageInfo_CALL_MISSED_GROUP_VIDEO:
		return "📹 Missed video call"
	}
	return ""
}
