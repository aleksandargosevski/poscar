import Foundation
import Testing
@testable import PoscarCore

@Suite struct RendererTests {
    @Test func escapesCharactersJoinedWithCombiningMarks() {
        #expect(HTMLText.escape("a\"\u{34F}b>\u{200D}c<\u{301}&'š") == "a&quot;\u{34F}b&gt;\u{200D}c&lt;\u{301}&amp;&#39;š")
    }

    @Test func wrapsPlainTextQuoteWithItsAttribution() {
        let text = "Hvala!\n\nOn Thu, Oct 29, Ana wrote:\n> Prva linija\n>\n> Druga\n\nPotpis"
        let (html, hasQuotes) = ThreadRenderer.plainTextBody(text)
        #expect(hasQuotes)
        #expect(html.hasPrefix("Hvala!\n\n<div class=\"q\">On Thu, Oct 29, Ana wrote:\n"))
        #expect(html.hasSuffix("&gt; Druga</span>\n</div>\nPotpis"))
    }

    @Test func leavesTextWithoutQuotesAlone() {
        let (html, hasQuotes) = ThreadRenderer.plainTextBody("Samo tekst:\nbez citata")
        #expect(!hasQuotes)
        #expect(!html.contains("class=\"q\""))
    }

    @Test func showsWhichAddressReceivedTheMail() {
        let me = EmailAddress(name: "Aleksandar", email: "Me@x.com")
        #expect(ThreadRenderer.recipientHTML(me, accountEmail: "me@x.com") == "me <span class=\"addr\">Me@x.com</span>")
        let ana = EmailAddress(name: "Ana <B>", email: "ana@x.com")
        #expect(ThreadRenderer.recipientHTML(ana, accountEmail: "me@x.com") == "Ana &lt;B&gt; <span class=\"addr\">ana@x.com</span>")
        let bare = EmailAddress(email: "info@x.com")
        #expect(ThreadRenderer.recipientHTML(bare, accountEmail: "me@x.com") == "info@x.com")
    }

    @Test func offersOpenAndDownloadForAttachments() {
        var record = MessageRecord.sample
        record.id = 7
        let file = MailAttachment(id: 2, filename: "ponuda.zip", mimeType: "application/zip", data: Data([1]), contentID: nil, isInline: false)
        let parsed = ParsedMessage(headers: MIMEHeaders(), html: "<p>Hi</p>", text: nil, attachments: [file])
        let html = ThreadRenderer.render(
            subject: "S", messages: [RenderableMessage(record: record, parsed: parsed)],
            expanded: [], loadImages: false, accountEmail: "me@x.com"
        ).html
        #expect(html.contains("href=\"poscar://attachment/7/2\">Open</a>"))
        #expect(html.contains("href=\"poscar://save-attachment/7/2\">Download</a>"))
    }

    @Test func addsToggleOnlyForQuotedHTML() {
        func render(_ html: String) -> String {
            var record = MessageRecord.sample
            record.id = 1
            let parsed = ParsedMessage(headers: MIMEHeaders(), html: html, text: nil, attachments: [])
            return ThreadRenderer.render(
                subject: "S", messages: [RenderableMessage(record: record, parsed: parsed)],
                expanded: [], loadImages: false, accountEmail: "me@x.com"
            ).html
        }
        #expect(render("<p>Hi</p><div class=\"gmail_quote\">old</div>").contains("poscar://quotes/1"))
        #expect(render("<BLOCKQUOTE TYPE=CITE>old</BLOCKQUOTE>").contains("poscar://quotes/1"))
        #expect(!render("<p>Hi</p>").contains("poscar://quotes/1"))
    }

    @Test func findsRemoteContentButNotLinks() {
        func isRemote(_ html: String) -> Bool {
            BodyDocument(ParsedMessage(headers: MIMEHeaders(), html: html, text: nil, attachments: []), messageID: 1).hasRemoteContent
        }
        #expect(isRemote("<IMG SRC='HTTPS://x.rs/a.png'>"))
        #expect(isRemote("<p style=\"background:url(http://x.rs/a.png)\">"))
        #expect(!isRemote("<a href=\"https://x.rs\">x</a>"))
        #expect(!isRemote("<img src=\"cid:a\">"))
    }
}

extension MessageRecord {
    static var sample: MessageRecord {
        MessageRecord(
            id: nil, accountId: "a", folder: "INBOX", uid: 1, gmailMessageId: nil, threadKey: "t", messageId: nil,
            inReplyTo: nil, references: "", subject: "S", fromName: "Ana", fromEmail: "ana@x.com", toAddresses: "me@x.com",
            ccAddresses: "", replyTo: "", date: Date(), size: 1, seen: true, flagged: false, answered: false, draft: false,
            labels: "", hasAttachments: false, snippet: "", hasBody: true, hidden: false
        )
    }
}
