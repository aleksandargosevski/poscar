#!/usr/bin/env python3
"""A small mail server with made-up mail, to try things without a real account.

    imap_server.py PORT [MESSAGES] [--gmail]

IMAP is on PORT and SMTP on PORT + 1. It listens on 127.0.0.1 only, takes any password and forgets
everything when it stops. Lines on standard input change the mailbox: `new SUBJECT` delivers a
message and `mail FILE` one from a file, `refuse` makes the next STORE or MOVE fail, `drop` closes every connection,
`slow SECONDS` delays each FETCH, `reject` makes the next message sent be refused,
`sent` prints the messages sent as JSON and `state` prints the folders as JSON.
"""
import base64
import json
import re
import socketserver
import sys
import threading
import time

LOCK = threading.RLock()
GMAIL = "--gmail" in sys.argv
WORDS = [a for a in sys.argv[1:] if not a.startswith("--")]
ALL, TRASH, SPAM = ("[Gmail]/All Mail", "[Gmail]/Trash", "[Gmail]/Spam") if GMAIL else ("INBOX", "Trash", "Junk")


class Folder:
    def __init__(self, attributes):
        self.attributes, self.messages, self.next, self.validity, self.modseq = attributes, [], 1, 77, 1


FOLDERS = {"INBOX": Folder(r"\HasNoChildren")}
if GMAIL:
    FOLDERS |= {"[Gmail]": Folder(r"\Noselect"), ALL: Folder(r"\All"), TRASH: Folder(r"\Trash"), SPAM: Folder(r"\Junk"), "&AWE-kola": Folder(r"\HasNoChildren")}
else:
    FOLDERS |= {"Sent": Folder(r"\Sent"), TRASH: Folder(r"\Trash"), SPAM: Folder(r"\Junk"), "Archive": Folder(""), "Ra&AQ0-uni": Folder("")}
CLIENTS, SENT, STATE = set(), [], {"reject": False, "refuse": False, "slow": 0.0, "count": 0}


def deliver(subject, folder=ALL, age_s=0, raw=None):
    with LOCK:
        STATE["count"] += 1
        n, f = STATE["count"], FOLDERS[folder]
        header = (f"From: =?UTF-8?Q?Po=C5=A1iljalac_{n % 9}?= <p{n % 9}@example.com>\r\nTo: me@example.com\r\n"
                  f"Subject: =?UTF-8?B?{base64.b64encode(subject.encode()).decode()}?=\r\nMessage-ID: <m{n}@example.com>\r\n"
                  "Content-Type: text/html; charset=utf-8\r\n")
        date = time.strftime("%d-%b-%Y %H:%M:%S +0000", time.gmtime(time.time() - age_s))
        f.modseq += 1
        f.messages.append({"uid": f.next, "flags": set(), "labels": {"\\Inbox"}, "date": date, "thread": n, "modseq": f.modseq,
                           "header": header.encode(), "body": f"<p>Zdravo, ovo je poruka {n}: {subject}</p>".encode()})
        if raw:
            head, _, f.messages[-1]["body"] = raw.partition(b"\r\n\r\n")
            f.messages[-1]["header"] = head + b"\r\n"
        f.next += 1
    notify()


def notify():
    for c in list(CLIENTS):
        if c.idling:
            c.say(f"* {len(FOLDERS[c.selected].messages)} EXISTS")


def in_set(uid, spec, top):
    for part in spec.split(","):
        low, _, high = part.partition(":")
        a, b = (top if x == "*" else int(x) for x in (low, high or low))
        if min(a, b) <= uid <= max(a, b):
            return True
    return False


class Client(socketserver.StreamRequestHandler):
    idling, selected = False, None

    def say(self, line):
        try:
            self.wfile.write(line.encode() + b"\r\n" if isinstance(line, str) else line + b"\r\n")
        except OSError:
            pass

    def handle(self):
        CLIENTS.add(self)
        try:
            self.say("* OK Test server ready")
            while True:
                line = self.rfile.readline()
                if not line:
                    return
                text = line.decode().rstrip("\r\n")
                # Literals become quoted strings, which is all the commands below need.
                while (m := re.search(r"\{(\d+)\}$", text)):
                    self.say("+ go on")
                    literal = self.rfile.read(int(m[1])).decode()
                    if " APPEND " in text:
                        with LOCK:
                            self.store(re.search(r'"([^"]*)"', text)[1], literal.encode())
                        literal = ""
                    text = text[:m.start()] + '"' + literal + '"' + self.rfile.readline().decode().rstrip("\r\n")
                tag, _, rest = text.partition(" ")
                if rest.upper() == "IDLE":
                    self.idling = True
                    self.say("+ idling")
                    self.rfile.readline()
                    self.idling = False
                    self.say(f"{tag} OK done")
                    continue
                with LOCK:
                    self.say(f"{tag} {self.answer(rest)}")
        except OSError:
            pass
        finally:
            CLIENTS.discard(self)

    def store(self, path, raw):
        STATE["count"] += 1
        f = FOLDERS[path]
        f.modseq += 1
        header, _, body = raw.partition(b"\r\n\r\n")
        f.messages.append({"uid": f.next, "flags": {"\\Seen"}, "labels": {"\\Sent"}, "date": time.strftime("%d-%b-%Y %H:%M:%S +0000", time.gmtime()),
                           "thread": STATE["count"], "modseq": f.modseq, "header": header + b"\r\n", "body": body})
        f.next += 1

    def answer(self, command):
        upper = command.upper()
        if upper.startswith("APPEND"):
            return "OK stored"
        args = re.findall(r'"([^"]*)"', command)
        if upper.startswith("LOGIN"):
            return "OK in"
        if upper == "CAPABILITY":
            self.say("* CAPABILITY IMAP4rev1 IDLE MOVE UIDPLUS CONDSTORE" + (" X-GM-EXT-1" if GMAIL else ""))
            return "OK"
        if upper.startswith("LIST"):
            for path, f in FOLDERS.items():
                self.say(f'* LIST ({f.attributes}) "/" "{path}"')
            return "OK"
        if upper.startswith("CREATE"):
            FOLDERS.setdefault(args[0], Folder(""))
            return "OK"
        if upper.startswith("SELECT"):
            if args[0] not in FOLDERS or "Noselect" in FOLDERS[args[0]].attributes:
                return "NO no such folder"
            self.selected = args[0]
            f = FOLDERS[self.selected]
            self.say(f"* {len(f.messages)} EXISTS")
            self.say(f"* OK [UIDVALIDITY {f.validity}] ok")
            self.say(f"* OK [UIDNEXT {f.next}] ok")
            self.say(f"* OK [HIGHESTMODSEQ {f.modseq}] ok")
            return "OK [READ-WRITE] selected"
        f = FOLDERS[self.selected]
        top = max([m["uid"] for m in f.messages], default=0)
        if upper.startswith("UID SEARCH"):
            m = re.search(r"UID ([\d:*]+)$", upper)
            # TEXT and X-GM-RAW look for one phrase in the body; other keys match everything.
            words = re.search(r'(?:TEXT|X-GM-RAW) "?([^"]+)"?$', command)
            self.say("* SEARCH " + " ".join(str(x["uid"]) for x in f.messages if (not m or in_set(x["uid"], m[1], top))
                                            and (not words or words[1].encode() in x["body"])))
            return "OK"
        if upper.startswith("UID FETCH"):
            time.sleep(STATE["slow"])
            spec = command.split(" ")[2]
            since = re.search(r"CHANGEDSINCE (\d+)", upper)
            for i, m in enumerate(f.messages):
                if in_set(m["uid"], spec, top) and (not since or m["modseq"] > int(since[1])):
                    self.fetch(i + 1, m, upper)
            return "OK"
        if STATE["refuse"] and ("STORE" in upper or "MOVE" in upper):
            STATE["refuse"] = False
            return "NO [CANNOT] Not today"
        chosen = [m for m in f.messages if in_set(m["uid"], command.split(" ")[2], top)]
        if upper.startswith("UID STORE"):
            f.modseq += 1
            add, names = "+" in command.split(" ")[3], set(re.findall(r'[^\s"()]+', command.split("(", 1)[1]))
            for m in chosen:
                target = m["labels" if "X-GM-LABELS" in upper else "flags"]
                (target.update if add else target.difference_update)(n.replace("\\\\", "\\") for n in names)
                m["modseq"] = f.modseq
            return "OK"
        if upper.startswith("UID MOVE"):
            to = FOLDERS.get(args[0]) or (FOLDERS[ALL] if args[0] == "INBOX" else None)
            if not to:
                return "NO [TRYCREATE] no such folder"
            for m in chosen:
                f.messages.remove(m)
                to.modseq += 1
                to.messages.append({**m, "uid": to.next, "modseq": to.modseq})
                to.next += 1
            return "OK"
        if "EXPUNGE" in upper:
            f.messages = [m for m in f.messages if m not in chosen or "\\Deleted" not in m["flags"]]
            return "OK"
        return "BAD what?"

    def fetch(self, number, m, items):
        out = f'* {number} FETCH (UID {m["uid"]} FLAGS ({" ".join(sorted(m["flags"]))}) INTERNALDATE "{m["date"]}" RFC822.SIZE {len(m["header"]) + len(m["body"])}'
        if "X-GM-LABELS" in items:
            labels = " ".join('"' + label.replace("\\", "\\\\") + '"' for label in sorted(m["labels"]))
            out += f' X-GM-MSGID {m["thread"]} X-GM-THRID {m["thread"]} X-GM-LABELS ({labels})'
        data = None
        if "BODY.PEEK[HEADER" in items:
            data, section = m["header"] + b"\r\n", "BODY[HEADER.FIELDS (FROM TO)]"
        elif "BODY.PEEK[]" in items:
            data, section = m["header"] + b"\r\n" + m["body"], "BODY[]"
        if data is not None:
            self.say(out.encode() + f" {section} {{{len(data)}}}\r\n".encode() + data + b")")
        else:
            self.say(out + ")")


class Mailer(socketserver.StreamRequestHandler):
    def handle(self):
        say = lambda line: self.wfile.write(line.encode() + b"\r\n")
        say("220 Test mailer")
        to = []
        while line := self.rfile.readline().decode().strip():
            word = line.split(" ")[0].upper()
            if word == "EHLO":
                say("250-localhost")
                say("250 AUTH PLAIN LOGIN")
            elif word == "AUTH":
                say("235 in")
            elif word == "RCPT":
                to.append(line[line.index("<") + 1:-1])
                say("250 ok")
            elif word == "DATA":
                say("354 go on")
                lines = []
                while (part := self.rfile.readline()) != b".\r\n":
                    lines.append(part[1:] if part.startswith(b".") else part)
                if STATE["reject"]:
                    STATE["reject"] = False
                    say("554 This looks like spam")
                    to = []
                    continue
                SENT.append({"to": to, "raw": b"".join(lines).decode()})
                say("250 taken")
            else:
                say("221 bye" if word == "QUIT" else "250 ok")


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address, daemon_threads = True, True


def main():
    total = int(WORDS[1]) if len(WORDS) > 1 else 25
    for i in range(total):
        deliver(f"Probna poruka {i + 1}", age_s=(total - i) * 600)
    server = Server(("127.0.0.1", int(WORDS[0])), Client)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    mailer = Server(("127.0.0.1", int(WORDS[0]) + 1), Mailer)
    threading.Thread(target=mailer.serve_forever, daemon=True).start()
    print("ready", flush=True)
    for line in sys.stdin:
        word, _, rest = line.strip().partition(" ")
        if word == "new":
            deliver(rest)
        elif word == "refuse":
            STATE["refuse"] = True
        elif word == "mail":
            with open(rest, "rb") as f:
                deliver("", raw=f.read())
        elif word == "reject":
            STATE["reject"] = True
        elif word == "sent":
            print(json.dumps(SENT), flush=True)
        elif word == "slow":
            STATE["slow"] = float(rest)
        elif word == "drop":
            for c in list(CLIENTS):
                c.request.shutdown(2)
        elif word == "state":
            with LOCK:
                print(json.dumps({p: [{"uid": m["uid"], "flags": sorted(m["flags"]), "labels": sorted(m["labels"]), "n": m["thread"]} for m in f.messages] for p, f in FOLDERS.items()}), flush=True)


if __name__ == "__main__":
    main()
