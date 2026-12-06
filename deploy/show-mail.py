#!/usr/bin/env python3
"""Zeigt die Mails im lokalen Ausgang von OpenFarmPlanner (LAN ohne Mailserver).

Aufruf im Container (der Installer macht das ueber `--mail`):

    /opt/openfarmplanner/venv/bin/python /opt/openfarmplanner/local/show-mail.py [--limit N]

Je Mail: Datum, An, Betreff und alle Links (Konto-Aktivierung, Projekteinladung,
Passwort-Reset). `--links-only` gibt nur die Links der neuesten Mail aus.
"""

import argparse
import email
import email.policy
import os
import re
import sys

LINK = re.compile(r"https?://[^\s<>\"')\]]+")


def mail_links(message):
    """Alle Links aus text/plain- und text/html-Teilen, in Reihenfolge, ohne Dubletten."""
    found = []
    for part in message.walk():
        if part.get_content_type() not in ("text/plain", "text/html"):
            continue
        try:
            content = part.get_content()
        except Exception:  # kaputter Teil darf die übrigen nicht verdecken
            continue
        for link in LINK.findall(content):
            link = link.rstrip(".,;")
            if link not in found:
                found.append(link)
    return found


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--dir", default=os.environ.get("OPENFARMPLANNER_MAIL_DIR", "/var/lib/openfarmplanner/mail"),
                        help="Ausgangsordner (Standard: /var/lib/openfarmplanner/mail)")
    parser.add_argument("--limit", type=int, default=5, help="hoechstens so viele Mails (neueste zuerst)")
    parser.add_argument("--links-only", action="store_true", help="nur die Links der neuesten Mail ausgeben")
    args = parser.parse_args()

    try:
        names = [name for name in os.listdir(args.dir) if name.endswith(".eml")]
    except OSError as error:
        print("Ausgangsordner nicht lesbar: %s (%s)" % (args.dir, error), file=sys.stderr)
        return 2
    paths = sorted((os.path.join(args.dir, name) for name in names), key=os.path.getmtime, reverse=True)
    paths = paths[: max(args.limit, 0)]

    if not paths:
        if not args.links_only:
            print("Noch keine Mails im Ausgang (%s)." % args.dir)
            print("Mails entstehen erst durch Registrierung, Einladung oder Passwort-Reset in der App.")
        return 0

    for path in paths:
        with open(path, "rb") as handle:
            message = email.message_from_binary_file(handle, policy=email.policy.default)
        links = mail_links(message)
        if args.links_only:
            for link in links:
                print(link)
            continue
        print("=" * 72)
        print("Datei    : %s" % os.path.basename(path))
        print("Datum    : %s" % (message.get("Date", "?")))
        print("An       : %s" % (message.get("To", "?")))
        print("Betreff  : %s" % (message.get("Subject", "?")))
        print("Links    :")
        for link in links:
            print("  " + link)
    return 0


if __name__ == "__main__":
    sys.exit(main())
