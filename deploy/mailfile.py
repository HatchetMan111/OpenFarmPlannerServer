"""Lokaler E-Mail-Ausgang fuer OpenFarmPlanner im LAN (ohne Mailserver).

Django 5.2 bringt keinen Datei-Backend. Dieses Backend schreibt jede Mail als
.eml-Datei in EMAIL_FILE_PATH. Aktivierungs-, Einladungs- und Passwort-Mails
landen so auf der Platte und lassen sich mit `<Einzeiler> --mail` lesen.

Eingebunden per backend/.env:  EMAIL_BACKEND=mailfile.EmailBackend
(PYTHONPATH enthaelt /opt/openfarmplanner/local – siehe start-daphne.sh).
"""

import os
import re
import time

from django.conf import settings
from django.core.mail.backends.base import BaseEmailBackend

_SAFE = re.compile(r"[^A-Za-z0-9._-]+")


class EmailBackend(BaseEmailBackend):
    """Schreibt jede Mail als .eml; Rueckgabe = Anzahl geschriebener Mails."""

    def send_messages(self, email_messages):
        # EMAIL_FILE_PATH ist bewusst EINE Umgebungsvariable (backend/.env wird von
        # Django per load_dotenv in os.environ geladen) und KEIN Django-Setting:
        # settings.py von OpenFarmPlanner liest sie nicht in die Settings-Klasse.
        out_dir = (
            os.environ.get("EMAIL_FILE_PATH")
            or getattr(settings, "EMAIL_FILE_PATH", None)
            or "/var/lib/openfarmplanner/mail"
        )
        os.makedirs(out_dir, mode=0o750, exist_ok=True)
        stamp = time.strftime("%Y%m%d-%H%M%S", time.gmtime())
        written = 0
        for index, message in enumerate(email_messages):
            recipient = _SAFE.sub("_", ",".join(message.to) or "unbekannt")[:80]
            path = os.path.join(out_dir, "%s-%d-%d-%s.eml" % (stamp, os.getpid(), index, recipient))
            # 0600: Mails enthalten Aktivierungs- und Reset-Links.
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as handle:
                handle.write(message.message().as_bytes())
            written += 1
        return written
