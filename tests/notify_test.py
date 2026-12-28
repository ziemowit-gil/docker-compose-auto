"""Test wysyłki e-mail z podstawionym serwerem SMTP. Uruchamia go tests/run.sh."""
import sys
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import notify  # noqa: E402

email = notify.check_email({"host": "smtp.example.com", "port": "587", "user": "u", "password": "p", "security": "starttls",
                            "from": "serwer@example.com", "to": "a@example.com,b@example.com"}, None)
with mock.patch("notify.smtplib.SMTP") as smtp:
    server = smtp.return_value
    server.__enter__.return_value = server
    notify.send_email(email, "Problem: żółw", "Usługa nie działa")
names = [call[0] for call in server.method_calls]
assert names.index("starttls") < names.index("login") < names.index("send_message"), names
sent = server.send_message.call_args[0][0]
assert sent["To"] == "a@example.com, b@example.com" and "Usługa" in sent.get_content()
assert notify.check_email({**email, "password": ""}, email)["password"] == "p"
for change in ({"host": "inny.example.com"}, {"to": "zly"}, {"port": "x"}, {"security": "none"}):
    try:
        notify.check_email({**email, "password": "", **change}, email)
        raise SystemExit(f"przyjęto {change}")
    except notify.NotifyError:
        pass
